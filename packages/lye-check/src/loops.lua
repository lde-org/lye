--[[
	Loop widening.

	The join into a loop header widens the first time a slot's value changes, and the widened
	value is a function of the joined values alone: a literal becomes its base kind, an integer
	becomes `number`, two or more shapes fold field-wise, and every other member becomes its base
	kind. No pass counter feeds in, so every visit order reaches the same fixpoint.

	A declaration bounds a slot from above only when the value is already inside it: a value the
	declaration does not accept stays the joined union, because the assignment that wrote it is
	where the mismatch is reported. The bound never pulls a value down.
]]

local bit = require("bit")
local types = require("lye-types")
local kind = require("lye-types.kind")
local ops = require("lye-lower.ops")

local FLAG = kind.FLAG

local loops = {}


--- Fold object members into one shape, field-wise: every field is the union of that field in
--- the members, widened at the member kind. Never widens a field to `any`.
---@param store lye.types.Store
---@param members integer[]
---@param count integer
---@return integer?
local function foldObjects(store, members, count)
	local fields, objects = {}, 0
	local index, indexSeen = nil, false
	local flags = 0
	for position = 1, count do
		local member = members[position] --[[@as integer]]
		if store:kindOf(member) == types.KIND.object then
			objects = objects + 1
			local memberIndex = store:indexOf(member)
			if not indexSeen then
				index, indexSeen = memberIndex, true
			elseif index ~= memberIndex then
				index = nil
			end
			flags = bit.bor(flags, bit.band(store:flagsOf(member), FLAG.INFERRED))
			for field = 1, store:fieldCount(member) do
				local name = store:fieldNameAt(member, field)
				local held = store:fieldTypeAt(member, field)
				local previous = fields[name]
				fields[name] = previous and store:union({ previous, held }, 2) or held
			end
		end
	end
	if objects == 0 then return nil end
	for name, held in pairs(fields) do fields[name] = store:widenKinds(held) end
	return store:object(fields, index, flags)
end


-- A recursive constructor (`range = { range = mine, parent = range }`) grows the joined shape one
-- level per pass: every pass adds a deeper object and the union keeps the earlier members. The
-- widening itself must reach a fixpoint, so a value nested past this bound is widened to `any`,
-- the lattice top. The depth is a property of the value, never of the pass that produced it.
local MAX_SHAPE_DEPTH = 12

--- Deepest object nesting in a value. Unions contribute their deepest member; arrays and tables
--- count one level without descending, so a pathological element chain still terminates.
---@param store lye.types.Store
---@param id integer
---@param depth integer
---@return integer
local function shapeDepth(store, id, depth)
	if depth > MAX_SHAPE_DEPTH then return depth end
	local held = store:kindOf(id)
	if held == types.KIND.union then
		local deepest = depth
		for index = 1, store:memberCount(id) do
			local child = shapeDepth(store, store:memberAt(id, index), depth)
			if child > deepest then deepest = child end
			if deepest > MAX_SHAPE_DEPTH then return deepest end
		end
		return deepest
	end
	if held == types.KIND.object then
		local deepest = depth + 1
		for index = 1, store:fieldCount(id) do
			local child = shapeDepth(store, store:fieldTypeAt(id, index), deepest)
			if child > deepest then deepest = child end
			if deepest > MAX_SHAPE_DEPTH then return deepest end
		end
		return deepest
	end
	if held == types.KIND.array or held == types.KIND.table or held == types.KIND.class then
		return depth + 1
	end
	return depth
end

--- Fold a union holding two or more shapes into one shape, field-wise, keeping the other
--- members as written. A union with fewer than two shapes keeps its id: rebuilding a stable
--- union would change its id on every pass.
---@param store lye.types.Store
---@param id integer
---@return integer
local function foldShapes(store, id)
	if store:kindOf(id) ~= types.KIND.union then return id end
	local count = store:memberCount(id)
	local objects, members, others = {}, {}, 0
	for position = 1, count do
		local member = store:memberAt(id, position)
		if store:kindOf(member) == types.KIND.object then
			objects[#objects + 1] = member
		else
			others = others + 1
			members[#members + 1] = member
		end
	end
	if #objects < 2 then return id end
	local folded = foldObjects(store, objects, #objects)
	if folded == nil then return id end
	members[#members + 1] = folded
	return store:union(members, #members)
end

--- The canonical widening of one loop-header value: literals to base kinds, shapes folded, and
--- bounded by `declared` only from above. `declared` is `types.ANY` when the slot has none.
---@param ctx lye.check.Context
---@param slot lye.SlotId
---@param joined integer
---@param declared integer
---@return integer
function loops.widen(ctx, slot, joined, declared)
	if ctx.ir.slots[slot].flags & ops.SLOT_LOOP ~= 0 then return joined end
	local store = ctx.store
	if shapeDepth(store, joined, 0) > MAX_SHAPE_DEPTH then return types.ANY end
	-- A union of written literals is a tag set, not one mutable location: widening it to its
	-- family would lose the members a disjunction proved. Keep it, bounded by the declaration.
	if store:kindOf(joined) == types.KIND.union then
		local allLiteral = true
		for index = 1, store:vecCount(1, joined) do
			local memberKind = store:kindOf(store:vecAt(1, joined, index))
			if memberKind ~= types.KIND.stringLiteral and memberKind ~= types.KIND.numberLiteral
				and memberKind ~= types.KIND.booleanLiteral then
				allLiteral = false
				break
			end
		end
		if allLiteral then
			if declared ~= types.ANY and not store:isAssignable(joined, declared) then return joined end
			return joined
		end
	end
	local widened = store:widenKinds(foldShapes(store, joined))
	if declared ~= types.ANY then
		if not store:isAssignable(joined, declared) then return joined end
		if not store:isAssignable(widened, declared) then return declared end
	end
	return widened
end

return loops
