--[[
	Narrowing glue for control-flow edges: truth narrowing of a branch slot, correlation restore
	on a leaving edge, and truncating a restarted loop header's diagnostics and cast marks.

	`leave` and `pushEdge` live with the dispatch loop in run.lua; these helpers are called from
	there by local aliases.
]]

local ffi = require("ffi")
local ops = require("lye-lower.ops")
local types = require("lye-types")
local env = require("lye-check.env")

local KIND = types.KIND
local flow = {}

---@param ctx lye.check.Context
---@param block integer
---@param kind integer
---@param target ffi.array<ffi.uint32_t>
---@return boolean
function flow.branchTruthFallback(ctx, block, kind, target)
	local ir = ctx.ir
	local terminator = ir.blocks[block].terminator
	if terminator == 0 or ir.op[terminator] ~= ops.OP_BRANCH then return true end
	local slot = ir.a[terminator]
	if slot == 0 then return true end
	local current = target[slot]
	if current == 0 then return true end
	local store = ctx.store
	-- Narrow by the edge's truth, and treat "no such value" as the edge being unreachable.
	-- Writing this as `kind == EK_FALSE and narrowFalsy(...) or narrowTruthy(...)` falls through
	-- to the truthy narrowing when the falsy one answers nil, which is exactly the unreachable
	-- case: the false edge of a value that is always truthy stayed live and joined its `nil`.
	local narrowed
	if kind == ops.EK_FALSE then
		narrowed = store:narrowFalsy(current)
	else
		narrowed = store:narrowTruthy(current)
	end
	if narrowed == nil or store:kindOf(narrowed) == KIND.never then return false end
	target[slot] = narrowed
	-- Origens are joined with the environments, so a temporary that copies one local on every
	-- path here still stands for it; a joined temporary (`a and b`) is an alias of nothing.
	local origin = ctx.localOrigin[slot]
	if origin ~= 0 and origin ~= slot then target[origin] = narrowed end
	return true
end

--- Put a region's restored base values back on an edge that leaves it. A row written on a
--- dominated edge is visible only while that edge's region runs; every edge into a join (or any
--- block with more than one predecessor) leaves the region, so its env is the base again.
---@param ctx lye.check.Context
---@param block integer source block holding the restore list
---@param target integer
---@param env ffi.array<ffi.uint32_t>
function flow.applyCorrRestore(ctx, block, target, env)
	local restore = ctx.corrRestore[block]
	if restore == nil or ctx.ir.blocks[target].predLen <= 1 then return end
	for index = 1, #restore, 2 do env[restore[index]] = restore[index + 1] end
end

---@param ctx lye.check.Context
---@param header integer
---@return nil
function flow.restart(ctx, header)
	local mark = env.diagMark[header]
	local oldCount = ctx.res.diagCount
	if ctx.diagSeen ~= nil and ctx.diagSeenSlot ~= nil and oldCount > mark then
		local seen, slotOf = ctx.diagSeen, assert(ctx.diagSeenSlot)
		for row = mark + 1, oldCount do
			local recorded = slotOf[row]
			if recorded ~= 0 then seen[recorded - 1] = 0 end
		end
	end
	ctx.res.diagCount = mark
	if ctx.corrRestore then
		for block in pairs(ctx.corrRestore) do ctx.corrRestore[block] = nil end
	end
	-- A named cast narrows a slot once per pass, but a restarted block replays from a header
	-- whose saved environment predates the cast: a later statement's read would see the value
	-- before the directive. Let every named cast apply again on the replay; applying it to a
	-- slot that is still narrowed is a no-op, and a slot rewritten after the directive is what
	-- the directive is about.
	for castIndex = 1, ctx.castCount do
		if ctx.castSlot[castIndex] ~= 0 or ctx.castUp[castIndex] ~= 0 then
			ctx.castInstr[castIndex] = 0
		end
	end
	env.resetInner(header, ctx.ir)
end

return flow
