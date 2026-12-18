--[[
	Environment pools.

	One flat `cur` column is the current slot -> type environment. A block that needs its entry
	state kept (the entry, a join, a loop header, or a successor that is not the next block in RPO)
	gets a slice of `envPool`. The slice holds only the slots live at that block's entry, in the
	block's `liveSlots` order, so the pool is `liveSlotCount` words for the body instead of
	blocks x slots. `arrived` says whether a block has been reached, `iter` counts loop iterations
	and `diagMark`/`retMark` are the diagnostic and inferred-return marks taken when a loop header
	was first entered.

	Each nested body check owns its own frame of C-heap columns. `env.depth` selects the active
	frame; the module fields `cur`, `scratch`, `envPool` and the rest are views re-pointed from
	the active frame. Only the frame owns a C pointer, so pushing a child never touches the
	parent's buffers and popping restores them by selecting the parent frame again.
]]

local ffi = require("ffi")
local ops = require("lye-lower.ops")
local loops = require("lye-check.loops")
local types = require("lye-types")
local storeMethods = require("lye-types.store").Methods
local alloc = require("lye-lexer.alloc")
local KIND = types.KIND

local kindOf = storeMethods.kindOf
local fieldCount = storeMethods.fieldCount
local indexOf = storeMethods.indexOf
local union2 = storeMethods.union2
local widen = loops.widen

local OWNED_FIELDS = {
	"cur", "scratch", "envPool", "originPool", "arrived", "iter", "diagMark", "retMark",
	"capOwner", "bindHead", "bindNext",
}

---@class lye.check.Env
---@field cur ffi.array<ffi.uint32_t> current environment, slot -> type id
---@field scratch ffi.array<ffi.uint32_t> edge-transfer scratch
---@field envPool ffi.array<ffi.uint32_t> saved environments, concatenated live slices
---@field origin ffi.array<ffi.uint32_t> current origins, slot -> the local the slot copies (0 for none)
---@field originPool ffi.array<ffi.uint32_t> saved origins, same live-slice layout as `envPool`
---@field liveStart ffi.array<ffi.uint32_t> per block: pool word offset of its live slice
---@field liveLen ffi.array<ffi.uint32_t> per block: number of live entry slots
---@field liveSlots ffi.array<ffi.uint32_t> the concatenated live slot lists, in block order
---@field arrived ffi.array<ffi.uint8_t> u8 per block
---@field iter ffi.array<ffi.uint8_t> u8 per loop header: back-edge passes, for the test-only convergence assert
---@field diagMark ffi.array<ffi.uint32_t> u32 per loop header
---@field retMark ffi.array<ffi.uint32_t> u32 per loop header
---@field capOwner ffi.array<ffi.uint32_t> per pool word: the binding owning that slot at the header
---@field bindHead ffi.array<ffi.uint32_t> scratch: first binding of each slot
---@field bindNext ffi.array<ffi.uint32_t> scratch: next binding of the same slot
---@field slotCount integer
---@field blockCount integer
---@field localHigh integer
---@field envWords integer words of `envPool` this body used
---@field envPoolCapacity integer
---@field originPoolCapacity integer
---@field slotCapacity integer
---@field blockCapacity integer
---@field saveDepth integer
---@field poolHigh integer
---@field depth integer
---@field epoch integer
local env = {
	cur = ffi.new("uint32_t[1]"),
	scratch = ffi.new("uint32_t[1]"),
	envPool = ffi.new("uint32_t[1]"),
	origin = ffi.new("uint32_t[1]"),
	originPool = ffi.new("uint32_t[1]"),
	liveStart = ffi.new("uint32_t[1]"),
	liveLen = ffi.new("uint32_t[1]"),
	liveSlots = ffi.new("uint32_t[1]"),
	arrived = ffi.new("uint8_t[1]"),
	iter = ffi.new("uint8_t[1]"),
	diagMark = ffi.new("uint32_t[1]"),
	retMark = ffi.new("uint32_t[1]"),
	capOwner = ffi.new("uint32_t[1]"),
	bindHead = ffi.new("uint32_t[1]"),
	bindNext = ffi.new("uint32_t[1]"),
	slotCount = 0,
	blockCount = 0,
	localHigh = 0,
	envWords = 0,
	envPoolCapacity = 0,
	originPoolCapacity = 0,
	slotCapacity = 0,
	saveDepth = 0,
	blockCapacity = 0,
	capOwnerCapacity = 0,
	bindHeadCapacity = 0,
	bindNextCapacity = 0,
	poolHigh = 0,
	depth = 1,
	epoch = 0,
}

---@class lye.check.EnvFrame
---@field cur ffi.array<ffi.uint32_t>
---@field scratch ffi.array<ffi.uint32_t>
---@field envPool ffi.array<ffi.uint32_t>
---@field originPool ffi.array<ffi.uint32_t>
---@field arrived ffi.array<ffi.uint8_t>
---@field iter ffi.array<ffi.uint8_t>
---@field diagMark ffi.array<ffi.uint32_t>
---@field retMark ffi.array<ffi.uint32_t>
---@field capOwner ffi.array<ffi.uint32_t>
---@field bindHead ffi.array<ffi.uint32_t>
---@field bindNext ffi.array<ffi.uint32_t>
---@field curCapacity integer
---@field scratchCapacity integer
---@field envPoolCapacity integer
---@field originPoolCapacity integer
---@field arrivedCapacity integer
---@field iterCapacity integer
---@field diagMarkCapacity integer
---@field retMarkCapacity integer
---@field capOwnerCapacity integer
---@field bindHeadCapacity integer
---@field bindNextCapacity integer
---@field curBytes integer?
---@field scratchBytes integer?
---@field envPoolBytes integer?
---@field originPoolBytes integer?
---@field arrivedBytes integer?
---@field iterBytes integer?
---@field diagMarkBytes integer?
---@field retMarkBytes integer?
---@field capOwnerBytes integer?
---@field bindHeadBytes integer?
---@field bindNextBytes integer?
---@field epoch integer
---@field origin ffi.array<ffi.uint32_t>
---@field liveStart ffi.array<ffi.uint32_t>
---@field liveLen ffi.array<ffi.uint32_t>
---@field liveSlots ffi.array<ffi.uint32_t>
---@type lye.check.EnvFrame[]
local frames = {}

---@return lye.check.EnvFrame
local function newFrame()
	return {
		cur = ffi.new("uint32_t[1]"), scratch = ffi.new("uint32_t[1]"),
		envPool = ffi.new("uint32_t[1]"), originPool = ffi.new("uint32_t[1]"),
		arrived = ffi.new("uint8_t[1]"), iter = ffi.new("uint8_t[1]"),
		diagMark = ffi.new("uint32_t[1]"), retMark = ffi.new("uint32_t[1]"),
		capOwner = ffi.new("uint32_t[1]"), bindHead = ffi.new("uint32_t[1]"),
		bindNext = ffi.new("uint32_t[1]"),
		origin = ffi.new("uint32_t[1]"),
		liveStart = ffi.new("uint32_t[1]"), liveLen = ffi.new("uint32_t[1]"),
		liveSlots = ffi.new("uint32_t[1]"),
		curCapacity = 0, scratchCapacity = 0, envPoolCapacity = 0, originPoolCapacity = 0,
		arrivedCapacity = 0, iterCapacity = 0, diagMarkCapacity = 0, retMarkCapacity = 0,
		capOwnerCapacity = 0, bindHeadCapacity = 0, bindNextCapacity = 0,
		epoch = 0,
	} --[[@as lye.check.EnvFrame]]
end

---@param depth integer
---@return lye.check.EnvFrame
local function ensureFrame(depth)
	if depth < 1 then error("env depth " .. depth .. " is below 1", 2) end
	local frame = frames[depth]
	if frame == nil then
		frame = newFrame()
		frames[depth] = frame
	end
	return frame
end

---@return nil
local function refreshViews()
	local frame = ensureFrame(env.depth)
	for index = 1, #OWNED_FIELDS do
		local field = OWNED_FIELDS[index]
		env[field] = frame[field] --[[@as ffi.array<unknown>]]
	end
	env.origin = frame.origin
	env.liveStart, env.liveLen, env.liveSlots = frame.liveStart, frame.liveLen, frame.liveSlots
	env.slotCapacity = frame.curCapacity or 0
	env.blockCapacity = frame.arrivedCapacity or 0
	env.envPoolCapacity = frame.envPoolCapacity or 0
	env.originPoolCapacity = frame.originPoolCapacity or 0
	env.capOwnerCapacity = frame.capOwnerCapacity or 0
	env.bindHeadCapacity = frame.bindHeadCapacity or 0
	env.bindNextCapacity = frame.bindNextCapacity or 0
end

frames[1] = newFrame()
refreshViews()

---@param frame lye.check.EnvFrame
---@param field string
---@param needed integer
---@param element string
---@return ffi.array<unknown>
local function growField(frame, field, needed, element)
	local capacity = frame[field .. "Capacity"] --[[@as integer?]] or 0
	if needed <= capacity then return frame[field] --[[@as ffi.array<unknown>]] end
	local next = capacity > 0 and capacity or 1
	while next < needed do next = next * 2 end
	local width = ffi.sizeof(element)
	local previousBytes = frame[field .. "Bytes"] --[[@as integer?]]
	local oldBytes = capacity > 0 and (previousBytes or ((capacity + 1) * width)) or 0
	local bytes = (next + 1) * width
	local oldPointer = capacity > 0 and frame[field] --[[@as ffi.ptr<unknown>?]] or nil
	local oldAddress = capacity > 0 and tonumber(ffi.cast("uintptr_t", oldPointer)) or 0
	local raw = alloc.realloc(oldPointer, oldBytes, bytes)
	alloc.zero(raw, oldBytes, bytes - oldBytes)
	local fresh = ffi.cast(element .. "*", raw) --[[@as ffi.array<unknown>]]
	local newAddress = tonumber(ffi.cast("uintptr_t", raw))
	frame[field] = fresh
	frame[field .. "Capacity"] = next
	frame[field .. "Bytes"] = bytes
	if newAddress ~= oldAddress then frame.epoch = frame.epoch + 1 end
	return fresh
end

---@param frame lye.check.EnvFrame
---@return nil
local function freeFrame(frame)
	for index = 1, #OWNED_FIELDS do
		local field = OWNED_FIELDS[index]
		local capacity = frame[field .. "Capacity"] --[[@as integer?]] or 0
		if capacity > 0 then
			local pointer = frame[field] --[[@as ffi.ptr<unknown>]]
			local bytes = frame[field .. "Bytes"] --[[@as integer?]] or 0
			alloc.free(pointer, bytes)
			frame[field] = nil
			frame[field .. "Capacity"] = 0
			frame[field .. "Bytes"] = nil
		end
	end
	frame.epoch = frame.epoch + 1
end

local POOL_FLOOR = 65536

--- Number of elements a frame's column can hold, for checkpoint validation.
---@param name string
---@return integer
function env.capacity(name)
	local frame = ensureFrame(env.depth)
	return frame[name .. "Capacity"] or 0
end

---@return lye.check.EnvFrame
function env.currentFrame()
	return ensureFrame(env.depth)
end

---@return integer
function env.currentEpoch()
	local frame = ensureFrame(env.depth)
	return frame.epoch
end

---@return nil
function env.release()
	for index = 1, #frames do
		if frames[index] ~= nil then freeFrame(frames[index]) end
	end
	frames = {}
	env.depth, env.saveDepth, env.poolHigh = 1, 0, 0
	env.slotCount, env.blockCount, env.localHigh = 0, 0, 0
	env.envWords = 0
	frames[1] = newFrame()
	refreshViews()
	env.epoch = env.epoch + 1
end

--- Push a nested body's frame and select it. The parent frame is untouched.
---@return integer depth
function env.push()
	env.depth = env.depth + 1
	env.saveDepth = env.depth - 1
	local frame = ensureFrame(env.depth)
	local parent = ensureFrame(env.depth - 1)
	env.epoch = env.epoch + 1
	refreshViews()
	return env.depth
end

--- Drop the active nested frame and restore the parent's views.
---@return integer depth
function env.pop()
	if env.depth <= 1 then error("env.pop at depth " .. env.depth, 2) end
	env.depth = env.depth - 1
	env.saveDepth = env.depth - 1
	env.epoch = env.epoch + 1
	refreshViews()
	return env.depth
end

--- Point the shared origin view at the current context's owned local origins. The frame
--- stores the view so popping restores the parent's origin too, but never owns it.
---@param origin ffi.array<ffi.uint32_t>
---@return nil
function env.setOrigin(origin)
	local frame = ensureFrame(env.depth)
	frame.origin = origin
	env.origin = origin
end

--- Reset the environment cursors between files while keeping every frame's columns at its
--- high-water capacity. The next `begin` overwrites the active range; no column is reallocated.
---@return nil
function env.resetReuse()
	env.slotCount, env.blockCount, env.localHigh = 0, 0, 0
	env.envWords, env.saveDepth, env.poolHigh = 0, 0, 0
	env.depth = 1
	local frame = ensureFrame(1)
	frame.liveStart, frame.liveLen, frame.liveSlots = frame.cur, frame.cur, frame.cur
	refreshViews()
end

--- Resolve, for every loop header's saved slice, the binding that owns the register at the
--- header's first instruction. A register reused by a later scope must not cap the join at the
--- later binding's declaration; a slot no binding covers (a temporary, or a register free at the
--- header) keeps the undeclared cap.
---@param ir lye.lower.Body
---@param frame lye.check.EnvFrame
---@return nil
local function buildOwners(ir, frame)
	local slotCount, bindingCount = ir.slotCount, ir.bindingCount
	local head = growField(frame, "bindHead", slotCount, "uint32_t")
	local next = growField(frame, "bindNext", bindingCount, "uint32_t")
	refreshViews()
	ffi.fill(head, (slotCount + 1) * 4)
	ffi.fill(next, (bindingCount + 1) * 4)
	local bindings = ir.bindings
	for binding = 1, bindingCount do
		local slot = bindings[binding].slot
		if slot ~= 0 then
			next[binding] = head[slot]
			head[slot] = binding
		end
	end
	local owners = frame.capOwner
	ffi.fill(owners, env.envWords * 4)
	local blocks, starts, lengths, slots = ir.blocks, frame.liveStart, frame.liveLen, frame.liveSlots
	for block = 1, env.blockCount do
		local held = blocks[block]
		if held.flags & ops.BLOCK_ENV ~= 0 and held.flags & ops.BLOCK_LOOP_HEADER ~= 0 then
			local first = held.first
			local start, length = starts[block], lengths[block]
			for index = 0, length - 1 do
				local slot = slots[start + index]
				local binding = head[slot]
				while binding ~= 0 do
					local range = bindings[binding]
					if first >= range.first and first <= range.last then
						owners[start + index] = binding
						break
					end
					binding = next[binding]
				end
			end
		end
	end
end

---@param ir lye.lower.Body
---@return nil
function env.begin(ir)
	local frame = ensureFrame(env.depth)
	local slotCount, blockCount, localHigh = ir.slotCount, ir.blockCount, ir.localHigh
	frame.cur = growField(frame, "cur", slotCount, "uint32_t")
	frame.scratch = growField(frame, "scratch", slotCount, "uint32_t")
	frame.arrived = growField(frame, "arrived", blockCount, "uint8_t")
	frame.iter = growField(frame, "iter", blockCount, "uint8_t")
	frame.diagMark = growField(frame, "diagMark", blockCount, "uint32_t")
	frame.retMark = growField(frame, "retMark", blockCount, "uint32_t")
	env.slotCount = slotCount
	env.blockCount = blockCount
	env.localHigh = localHigh
	frame.liveStart = ir.blockLiveStart
	frame.liveLen = ir.blockLiveLen
	frame.liveSlots = ir.liveSlots
	env.envWords = ir.liveSlotCount or 0
	frame.capOwner = growField(frame, "capOwner", env.envWords, "uint32_t")
	refreshViews()
	buildOwners(ir, frame)
	local needed = env.envWords
	frame.originPool = growField(frame, "originPool", needed, "uint32_t")
	if needed > (frame.envPoolCapacity or 0) then
		frame.envPool = growField(frame, "envPool", needed, "uint32_t")
	elseif env.depth == 1 and (frame.envPoolCapacity or 0) > POOL_FLOOR
		and needed * 8 < (frame.envPoolCapacity or 0) then
		local target = needed * 2
		if target < POOL_FLOOR then target = POOL_FLOOR end
		local oldBytes = frame.envPoolBytes or 0
		local bytes = (target + 1) * 4
		local oldAddress = tonumber(ffi.cast("uintptr_t", frame.envPool))
		local raw = alloc.realloc(ffi.cast("void*", frame.envPool), oldBytes, bytes)
		frame.envPool = ffi.cast("uint32_t*", raw) --[[@as ffi.array<ffi.uint32_t>]]
		frame.envPoolCapacity = target
		frame.envPoolBytes = bytes
		if tonumber(ffi.cast("uintptr_t", raw)) ~= oldAddress then frame.epoch = frame.epoch + 1 end
	end
	refreshViews()
	ffi.fill(frame.cur, (slotCount + 1) * 4)
	ffi.fill(frame.scratch, (slotCount + 1) * 4)
	if needed > 0 then ffi.fill(frame.envPool, needed * 4) end
	if needed > 0 then ffi.fill(frame.originPool, needed * 4) end
	ffi.fill(frame.arrived, blockCount + 1)
	ffi.fill(frame.iter, blockCount + 1)
	ffi.fill(frame.diagMark, (blockCount + 1) * 4)
	ffi.fill(frame.retMark, (blockCount + 1) * 4)
end

---@param block integer
---@return nil
function env.save(block)
	local start, length = env.liveStart[block], env.liveLen[block]
	local slots, cur, pool = env.liveSlots, env.cur, env.envPool
	local origin, originPool = env.origin, env.originPool
	for index = 0, length - 1 do
		local slot = slots[start + index]
		pool[start + index] = cur[slot]
		originPool[start + index] = origin[slot]
	end
end

---@param block integer
---@return nil
function env.load(block)
	local start, length = env.liveStart[block], env.liveLen[block]
	local slots, cur, pool = env.liveSlots, env.cur, env.envPool
	local origin, originPool = env.origin, env.originPool
	for index = 0, length - 1 do
		local slot = slots[start + index]
		cur[slot] = pool[start + index]
		origin[slot] = originPool[start + index]
	end
end




---@param liveTop integer
---@return nil
function env.copyScratch(liveTop)
	ffi.copy(env.scratch + 1, env.cur + 1, liveTop * 4)
end

--- The declaration bounding a header slot, or `types.ANY` when no binding owns it. A register
--- reused by a later scope must not bound the join at the later binding's declaration.
---@param ctx lye.check.Context
---@param at integer pool word of the header slice
---@param slot lye.SlotId
---@return integer
local function declaredAt(ctx, at, slot)
	local owner = env.capOwner[at]
	if owner == 0 then return types.ANY end
	local declared = ctx.bindingDeclared[owner]
	-- A parameter or loop control has no declaration instruction to resolve it; the slot
	-- column is its declaration. `bindingDeclared` is -1 for both.
	if declared < 0 then declared = ctx.declared[slot] end
	if declared == 0 then return types.ANY end
	return declared
end

---@param ctx lye.check.Context
---@param block integer
---@return boolean changed
function env.join(ctx, block)
	local start, length = env.liveStart[block], env.liveLen[block]
	local pool, scratch, slots = env.envPool, env.scratch, env.liveSlots
	local origin, originPool = env.origin, env.originPool
	local store = ctx.store
	local isHeader = ctx.ir.blocks[block].flags & ops.BLOCK_LOOP_HEADER ~= 0
	if env.arrived[block] == 0 then
		for index = 0, length - 1 do
			local slot = slots[start + index] --[[@as lye.SlotId]]
			local at = start + index
			local held, arriving = pool[at], scratch[slot]
			-- An inner loop header an outer pass reset keeps what earlier passes gave it: the
			-- fixpoint only climbs. Widening here is a function of the two values, never of the
			-- pass that produced them.
			if isHeader and held ~= 0 and arriving ~= 0 and held ~= arriving then
				pool[at] = widen(ctx, slot, union2(store, held, arriving), declaredAt(ctx, at, slot))
			else
				pool[at] = arriving
			end
			originPool[at] = origin[slot]
		end
		env.arrived[block] = 1
		return true
	end
	local changed = false
	for index = 0, length - 1 do
		local slot = slots[start + index] --[[@as lye.SlotId]]
		local at = start + index
		local old = pool[at]
		local new = scratch[slot]
		local merged
		if old == 0 then
			merged = new
		elseif new == 0 or old == new then
			merged = old
		else
			local oldKind, newKind = kindOf(store, old), kindOf(store, new)
			local oldEmpty = (oldKind == KIND.object or oldKind == KIND.table)
				and fieldCount(store, old) == 0 and indexOf(store, old) == nil
			local newEmpty = (newKind == KIND.object or newKind == KIND.table)
				and fieldCount(store, new) == 0 and indexOf(store, new) == nil
			local oldContainer = oldKind == KIND.array or oldKind == KIND.class
				or oldKind == KIND.object or oldKind == KIND.table
			local newContainer = newKind == KIND.array or newKind == KIND.class
				or newKind == KIND.object or newKind == KIND.table
			if oldEmpty and newContainer and not newEmpty then
				merged = new
			elseif newEmpty and oldContainer and not oldEmpty then
				merged = old
			else
				merged = union2(store, old, new)
			end
		end
		-- A header slot that changed widens now. The widened value depends only on the joined
		-- value, so the pass that produced it and the order the blocks ran in cannot show.
		if isHeader and merged ~= 0 and merged ~= old then
			merged = widen(ctx, slot, merged, declaredAt(ctx, at, slot))
		end
		if merged ~= old then
			pool[at] = merged
			changed = true
		end
		-- An origin is the one local a temporary copies on every path that reaches the block.
		-- Two paths copying different locals (or a joined temporary that no longer stands for
		-- one) make the temporary an alias of nothing.
		local oldOrigin = originPool[at]
		if oldOrigin ~= origin[slot] then
			originPool[at] = 0
			if oldOrigin ~= 0 then changed = true end
		end
	end
	return changed
end

---@param header integer
---@param ir lye.lower.Body
---@return nil
function env.resetInner(header, ir)
	local last = ir.blocks[header].loopEnd
	for block = header + 1, last do
		env.arrived[block] = 0
		if ir.blocks[block].flags & ops.BLOCK_LOOP_HEADER ~= 0 then
			env.iter[block] = 0
		end
	end
end

return env
