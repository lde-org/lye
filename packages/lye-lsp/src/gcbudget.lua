--[[
Safe-point GC governor for batch checks.

`setpause` keeps LuaJIT's incremental collector as a rare backstop. During preparation a full
collection runs only when growth passes a hard 96 MB cap; chunk boundaries and the pre-fork
point still collect explicitly. During checking the threshold is proportional to the live
heap, clamped to 24–64 MB, so a full mark stays a bounded fraction of the work that produced
the garbage.
]]

local gc = collectgarbage
local alloc = require("lye-lexer.alloc")
local ffi = require("ffi")
local trace = require("lye-lsp.trace")
pcall(ffi.cdef, [[int malloc_trim(size_t pad);]])
local trimOk = ffi.os ~= "Windows" and pcall(function() return ffi.C.malloc_trim end)

--- Return freed allocator pages to the system. LuaJIT frees with malloc, which otherwise keeps
--- early chunk peaks resident in its arenas and makes the process peak depend on collection timing.
---@return nil
local function trimFree()
	if trimOk then pcall(ffi.C.malloc_trim, 0) end
end

local MIN_HEADROOM = 24 * 1024
local MAX_HEADROOM = 64 * 1024
local PREP_HEADROOM = 96 * 1024
local prepHeadroom = PREP_HEADROOM
local batchFixedHeadroom = nil
local batchChildHeadroom = nil
local bytesSinceCollect = 0
local byteInterval = nil

---@class lye.check.Budget
---@field headroom integer
---@field baseHeadroom integer
---@field fixedHeadroom integer?
---@field threshold integer
---@field phase string
---@field role string
---@field skipFirst boolean
---@field live number?
---@type lye.check.Budget
local budget = {
	headroom = 32 * 1024,
	baseHeadroom = 32 * 1024,
	fixedHeadroom = nil,
	threshold = 32 * 1024,
	phase = "prep",
	role = "parent",
	skipFirst = false,
	live = nil,
}

---@param liveKB number
---@return integer
local function proportionalHeadroom(liveKB)
	local ratio = budget.role == "child" and 0.25 or 0.40
	local wanted = math.floor(liveKB * ratio)
	if wanted < MIN_HEADROOM then return MIN_HEADROOM end
	if wanted > MAX_HEADROOM then return MAX_HEADROOM end
	return wanted
end

--- Configure the collector for a batch process. `role` is "parent" by default and
--- "child" for fork/thread workers. Both phases use the same base during preparation;
--- a child skips its first collection after inheriting the parent's just-collected heap.
---@param role string?
---@param files integer? retained for callers and the LYE_GC_HEADROOM_MB override
---@return nil
function budget.configure(role, files)
	budget.role = role or "parent"
	local override = tonumber(os.getenv("LYE_GC_HEADROOM_MB") or "")
	if override ~= nil and override > 0 then
		if override < 16 then override = 16 elseif override > 96 then override = 96 end
		local fixed = override * 1024
		budget.fixedHeadroom = fixed
		budget.baseHeadroom = fixed
	elseif batchFixedHeadroom ~= nil then
		local fixed = batchFixedHeadroom
		if role == "child" and batchChildHeadroom ~= nil then fixed = batchChildHeadroom end
		budget.fixedHeadroom = fixed
		budget.baseHeadroom = fixed
	elseif role == "child" then
		budget.fixedHeadroom = nil
		budget.baseHeadroom = 24 * 1024
	elseif files ~= nil and files <= 256 then
		budget.fixedHeadroom = nil
		budget.baseHeadroom = 24 * 1024
	else
		budget.fixedHeadroom = nil
		budget.baseHeadroom = 32 * 1024
	end
	budget.phase = "prep"
	budget.threshold = budget.baseHeadroom
	-- The child starts from the parent's freshly collected heap; configure resets the growth
	-- baseline, so its first collection already waits for a full headroom of new garbage.
	budget.skipFirst = false
	gc("setpause", 200)
	gc("setstepmul", 200)
	budget.live = gc("count")
	alloc.afterCollect()
end

--- Set the preparation-phase headroom for this run. Single-root batches keep their
--- workspace across chunks, so a lower cap keeps the pre-fork heap small; multi-root runs
--- build a workspace per chunk and keep the wider default to avoid repeated collections.
---@param kb integer? headroom in KiB; nil restores the default
---@return nil
function budget.setPrepareHeadroom(kb)
	prepHeadroom = kb ~= nil and kb * 1024 or PREP_HEADROOM
end

--- Fix the checking headroom for every process of this batch when the root layout makes
--- one measured value better than a live-heap ratio. Inherited by forked children.
---@param kb integer? parent headroom in KiB; nil restores the proportional rule
---@param childKB integer? child headroom in KiB; defaults to the parent value
---@return nil
function budget.setBatchHeadroom(kb, childKB)
	batchFixedHeadroom = kb ~= nil and kb * 1024 or nil
	batchChildHeadroom = childKB ~= nil and childKB * 1024 or nil
	budget.fixedHeadroom = batchFixedHeadroom
	if batchFixedHeadroom ~= nil then
		budget.baseHeadroom = batchFixedHeadroom
		budget.threshold = batchFixedHeadroom
	end
end

--- Reset the governor for a serial preparation window. The baseline is the current heap,
--- so the first collection measures growth since the last slice or collection.
---@return nil
function budget.beginPrepare()
	budget.phase = "prep"
	budget.threshold = budget.fixedHeadroom or prepHeadroom
	budget.live = gc("count")
	alloc.afterCollect()
end

--- Reset the governor at the start of a checking slice. From here the threshold is
--- proportional to live heap (Lua heap plus allocated C columns), clamped 24–64 MB.
---@return nil
function budget.beginSlice()
	budget.phase = "slice"
	local now = gc("count")
	local live = now + alloc.live / 1024
	budget.threshold = budget.fixedHeadroom or proportionalHeadroom(live)
	budget.live = now
	alloc.afterCollect()
	if trace.gc then
		io.stderr:write(string.format("gc slice live=%.1fMB H=%.1fMB\n", live / 1024, budget.threshold / 1024))
	end
end

--- Run the full collection the governor uses, and rebase both budgets on what survived.
---@return integer reclaimedKB
function budget.collect()
	bytesSinceCollect = 0
	local before = gc("count") + alloc.live / 1024
	gc("collect")
	alloc.afterCollect()
	trimFree()
	local after = gc("count")
	budget.live = after
	return before - (after + alloc.live / 1024)
end

--- A checked file boundary: the regular growth check, plus a bound on source bytes checked
--- without a full collection. A short chunk can otherwise stay below the growth threshold and
--- accumulate its whole slice as uncollected garbage before the worker exits.
---@param bytes integer? source bytes of the file just checked
---@return nil
function budget.tickFile(bytes)
	bytesSinceCollect = bytesSinceCollect + (bytes or 0)
	budget.tick()
	if byteInterval ~= nil and bytesSinceCollect >= byteInterval then budget.collect() end
end

--- Bound source bytes checked between forced full collections. Multi-root checks use this so a
--- chunk that stays under the heap-growth threshold cannot accumulate its whole slice before exit.
---@param bytes integer? source bytes between forced collections; nil disables the bound
---@return nil
function budget.setByteInterval(bytes)
	byteInterval = bytes
	if bytes == nil then bytesSinceCollect = 0 end
end

--- Run a full collection only when the Lua heap or C-heap object garbage has grown past
--- the current threshold. Called at file boundaries, never per instruction.
---@return nil
function budget.tick()
	local live = budget.live
	if live == nil then
		budget.live = gc("count")
		alloc.afterCollect()
		return
	end
	local now = gc("count")
	local cMemory = alloc.sinceCollect / 1024
	if cMemory < 0 then cMemory = 0 end
	if (now - live) + cMemory * 0.5 > budget.threshold then
		if budget.skipFirst then
			budget.skipFirst = false
			budget.live = now
			alloc.afterCollect()
			return
		end
		local cBefore = alloc.live / 1048576
		local luaBefore = now / 1024
		local reclaimed = budget.collect()
		if trace.gc then
			io.stderr:write(string.format(
				"gc collect phase=%s lua=%.1f->%.1fMB c=%.1f->%.1fMB H=%.1fMB reclaimed=%.1fMB\n",
				budget.phase, luaBefore, (budget.live or 0) / 1024, cBefore,
				alloc.live / 1048576, budget.threshold / 1024, reclaimed / 1024))
		end
		if budget.phase == "prep" then
			budget.threshold = budget.fixedHeadroom or prepHeadroom
		else
			local live = (budget.live or now) + alloc.live / 1024
			budget.threshold = budget.fixedHeadroom or proportionalHeadroom(live)
		end
	end
end

return budget
