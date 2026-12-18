--[[
	Where a resumed lower can carry a body's checked prefix over an edit.

	A body re-lowered after an edit is the same program up to the first instruction the edit
	changed. `prefix` answers the highest instruction through which the new body is identical to
	the old one, or nil when the two bodies cannot be lined up at all. The answer is conservative:
	it also bounds at a closure whose body contains the edit and at a constant whose meaning
	changed, so a caller may resume at any checkpoint whose block starts at or before it.

	Positions in the source (slot/binding/child spans, block spans) are compared shift-aware: a
	position before the edit must be equal, one after it must be the old position plus `delta`.
]]

local ops = require("lye-lower.ops")

local resume = {}

---@param body lye.lower.Body
---@param word integer
---@return integer start
---@return integer length
local function listOf(body, word)
	if word == 0 then return 0, 0 end
	if word & ops.LIST_OVERFLOW ~= 0 then
		local index = word & 0x7FFFFFFF
		return body.overflowStart[index], body.overflowLen[index]
	end
	return math.floor(word / 256), word % 256
end

---@param old lye.lower.Body
---@param new lye.lower.Body
---@param wordOld integer
---@param wordNew integer
---@param nodeDelta integer
---@return boolean
local function operandsEqual(old, new, wordOld, wordNew, nodeDelta)
	local oldStart, oldLen = listOf(old, wordOld)
	local newStart, newLen = listOf(new, wordNew)
	if oldLen ~= newLen then return false end
	for index = 0, oldLen - 1 do
		local left, right = old.operands[oldStart + index], new.operands[newStart + index]
		if index % 2 == 0 then left = left + nodeDelta end
		if left ~= right then return false end
	end
	return true
end

---@param position integer
---@param editStart integer
---@param delta integer
---@return integer
local function shifted(position, editStart, delta)
	if position >= editStart then return position + delta end
	return position
end

---@param old lye.lower.Body
---@param new lye.lower.Body
---@param index integer
---@param nodeDelta integer
---@param declDelta integer
---@return boolean
local function slotEqual(old, new, index, nodeDelta, declDelta)
	local a, b = old.slots[index], new.slots[index]
	if a == nil or b == nil then return false end
	return a.name == b.name and a.node + nodeDelta == b.node
		and a.decl + declDelta == b.decl and a.annot == b.annot
		and a.fieldBase == b.fieldBase and a.fieldName == b.fieldName and a.flags == b.flags
end

---@param old lye.lower.Body
---@param new lye.lower.Body
---@param shift fun(position: integer): integer
---@param before number
---@param nodeDelta integer
---@param declDelta integer
---@return boolean
local function prefixRowsEqual(old, new, shift, before, nodeDelta, declDelta)
	-- Slots: every slot declared before the edit is the same slot in the new lowering. A slot
	-- declared at or after it can be renumbered, so only the prefix is compared.
	local index = 1
	while index <= old.slotCount do
		local held = old.slots[index]
		if held.start >= before then break end
		if index > new.slotCount or not slotEqual(old, new, index, nodeDelta, declDelta) then return false end
		if shift(held.start) ~= new.slots[index].start then return false end
		index = index + 1
	end
	-- Bindings: same identity and scope before the edit.
	index = 1
	while index <= old.bindingCount do
		local a = old.bindings[index]
		if a.first >= before then break end
		local b = new.bindings[index]
		if b == nil or a.slot ~= b.slot or a.decl + declDelta ~= b.decl or a.name ~= b.name
			or a.node + nodeDelta ~= b.node or a.flags ~= b.flags or a.annot ~= b.annot then return false end
		if shift(a.first) ~= b.first or shift(a.last) ~= b.last
			or shift(a.annotStart) ~= b.annotStart or shift(a.annotStop) ~= b.annotStop then
			return false
		end
		index = index + 1
	end
	-- Upvalues, aliases and children: the entries wholly before the edit line up in order.
	index = 1
	while index <= old.upvalueCount do
		local a = old.upvalues[index]
		if a.declStart >= before then break end
		local b = new.upvalues[index]
		if b == nil or a.decl + declDelta ~= b.decl or a.depth ~= b.depth or a.flags ~= b.flags then return false end
		if shift(a.declStart) ~= b.declStart then return false end
		index = index + 1
	end
	index = 1
	while index <= old.aliasCount do
		local a = old.aliases[index]
		if a.node >= before then break end
		local b = new.aliases[index]
		if b == nil or a.slot ~= b.slot or a.node + nodeDelta ~= b.node or a.instr ~= b.instr
			or a.trueLen ~= b.trueLen or a.falseLen ~= b.falseLen then return false end
		index = index + 1
	end
	index = 1
	while index <= old.childCount do
		local a = old.children[index]
		if a.start >= before then break end
		local b = new.children[index]
		if b == nil or a.node + nodeDelta ~= b.node or a.instr ~= b.instr then return false end
		if shift(a.start) ~= b.start or shift(a.stop) ~= b.stop then return false end
		index = index + 1
	end
	return true
end

--- The highest instruction of `new` whose meaning is identical to `old`'s at the same index.
--- `log` (optional) is every edit made since `old` was lowered; without it the two arguments
--- describe one edit and are applied as one shift.
---@param old lye.lower.Body
---@param new lye.lower.Body
---@param editStart integer
---@param delta integer
---@param log {start: integer, stop: integer, delta: integer}[]?
---@return integer?
function resume.prefix(old, new, editStart, delta, log)
	if old.kind ~= new.kind or old.fnNode ~= new.fnNode then return nil end
	local shift, before
	if log ~= nil and #log > 0 then
		before = math.huge
		for index = 1, #log do
			if log[index].start < before then before = log[index].start end
		end
		---@param position integer
		---@return integer
		shift = function(position)
			if position == 0 then return 0 end
			for index = 1, #log do
				local held = log[index]
				if position >= held.start then position = position + held.delta end
			end
			return position
		end
	else
		before = editStart
		---@param position integer
		---@return integer
		shift = function(position) return shifted(position, editStart, delta) end
	end
	-- Node and declaration ids are renumbered by a resumed parse; the first pair that carries one
	-- says by how much. Row equality below rejects a shift that is not uniform.
	local nodeDelta, declDelta = 0, 0
	for index = 1, math.min(old.instrCount, new.instrCount) do
		if old.node[index] ~= 0 and new.node[index] ~= 0 then
			nodeDelta = new.node[index] - old.node[index]; break
		end
	end
	for index = 1, math.min(old.slotCount, new.slotCount) do
		if old.slots[index].decl ~= 0 and new.slots[index].decl ~= 0 then
			declDelta = new.slots[index].decl - old.slots[index].decl; break
		end
	end
	if not prefixRowsEqual(old, new, shift, before, nodeDelta, declDelta) then return nil end
	local count = math.min(old.instrCount, new.instrCount)
	local first = count + 1
	for index = 1, count do
		if old.op[index] ~= new.op[index] or old.dst[index] ~= new.dst[index]
			or old.a[index] ~= new.a[index] or old.b[index] ~= new.b[index]
			or old.c[index] ~= new.c[index]
			or old.node[index] + nodeDelta ~= new.node[index]
			or old.decl[index] + declDelta ~= new.decl[index]
			or old.callOf[index] ~= new.callOf[index]
			or old.instrFlags[index] ~= new.instrFlags[index]
			or shift(old.closureStart[index]) ~= new.closureStart[index] then
			first = index
			break
		end
		if old.op[index] == ops.OP_CALL or old.op[index] == ops.OP_CALLM then
			if not operandsEqual(old, new, old.argMap[index], new.argMap[index], nodeDelta) then
				first = index
				break
			end
		end
		-- A constant is read by an instruction's `a` field and by an equality fact. A renumbered
		-- constant whose text changed is not the same value even when indices line up.
		if old.op[index] == ops.OP_CONST then
			local oldId, newId = old.a[index], new.a[index]
			if old.constKind[oldId] ~= new.constKind[newId]
				or old.constNumber[oldId] ~= new.constNumber[newId]
				or old.constString[oldId] ~= new.constString[newId]
				or old.constText[oldId] ~= new.constText[newId] then
				first = index
				break
			end
		end
	end
	-- A closure child holding the edit re-lowers from its own start; nothing after its closure
	-- instruction is trustworthy.
	for index = 1, old.childCount do
		local child = old.children[index]
		local held = false
		if log ~= nil and #log > 0 then
			for entry = 1, #log do
				local e = log[entry]
				if child.start <= e.start and e.start <= child.stop then held = true; break end
			end
		else
			held = child.start <= editStart and editStart <= child.stop
		end
		if held and child.instr > 0 and child.instr < first then
			-- Bound there only when the child itself moved. The instruction scan above already
			-- compared every field up to `first`, including the CLOSURE's node, decl and start; a
			-- digit flip inside the child's body changes none of them, and bounding anyway replayed
			-- thousands of unchanged instructions (a 7.4k body resumed at 2260 instead of 5703).
			local fresh = new.children[index]
			if fresh == nil or shift(child.start) ~= fresh.start or shift(child.stop) ~= fresh.stop
				or child.instr ~= fresh.instr or child.node + nodeDelta ~= fresh.node then
				first = child.instr
			end
		end
	end
	-- Blocks wholly before the first change keep their identity and their saved slot lists.
	local limit = first - 1
	if limit <= 0 then return nil end
	for block = 1, old.blockCount do
		local a = old.blocks[block]
		if a.first == 0 then
			if block <= new.blockCount and new.blocks[block].first ~= 0 then return nil end
		elseif a.last >= first then
			break
		else
			local b = new.blocks[block]
			if b == nil or b.first ~= a.first or b.last ~= a.last or b.terminator ~= a.terminator
				or b.loopEnd ~= a.loopEnd or b.succStart ~= a.succStart or b.succLen ~= a.succLen
				or b.predStart ~= a.predStart or b.predLen ~= a.predLen
				or b.backStart ~= a.backStart or b.backLen ~= a.backLen
				or b.liveTop ~= a.liveTop or b.flags ~= a.flags
				or shift(a.start) ~= b.start
				or shift(a.stop) ~= b.stop then
				return nil
			end
			if old.blockLiveStart[block] ~= new.blockLiveStart[block]
				or old.blockLiveLen[block] ~= new.blockLiveLen[block] then
				return nil
			end
			local oldStart, oldLen = old.blockLiveStart[block], old.blockLiveLen[block]
			for offset = 0, oldLen - 1 do
				if old.liveSlots[oldStart + offset] ~= new.liveSlots[oldStart + offset] then
					return nil
				end
			end
			for offset = 0, a.succLen - 1 do
				local edgeId = old.blockSucc[a.succStart + offset]
				local edge = old.edges[edgeId]
				if edge.to <= block and edge.from <= block then
					local newEdge = new.edges[new.blockSucc[b.succStart + offset]]
					if newEdge == nil or newEdge.from ~= edge.from or newEdge.to ~= edge.to
						or newEdge.kind ~= edge.kind then
						return nil
					end
				end
			end
		end
	end
	local bodyDelta = 0
	if log == nil or #log == 0 then
		bodyDelta = editStart < old.fnStart and delta or 0
	end
	return limit, nodeDelta, declDelta, bodyDelta
end

return resume
