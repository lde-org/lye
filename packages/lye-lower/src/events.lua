--[[
	The pre-pass: the first-node range of every subtree, the control events the
	scan fires, and the slot plan (which declarations get which slot, and when a scope returns
	them).

	All of it is one linear pass per stage over the body's node range. The events are FFI
	columns: `evKind`, `evArg`, `evNext`, with `evHead[id - lo]` as the head of the list at an id.
]]

local ffi = require("ffi")
local ast = require("lye-parser.ast")
local ops = require("lye-lower.ops")
local state = require("lye-lower.state")
local note = state.note

local emit = require("lye-lower.emit")
local binder = require("lye-lower.binder")

local K, C, F = ast.KIND, ast.COLUMN, ast.FLAG
---@type lye.lower.Scratch
local S = state.S

local events = {}

---@type fun(tree: lye.Tree, lo: integer, hi: integer): nil
local planNeeds
---@type fun(id: integer): nil
local planNeed

events.EV_SC_RIGHT = 1
events.EV_TERN_THEN = 2
events.EV_TERN_ELSE = 3
events.EV_IF_ARM = 4
events.EV_IF_BODY = 5
events.EV_IF_ELSE = 6
events.EV_LOOP_HEAD = 7
events.EV_LOOP_BODY = 8
events.EV_REPEAT_COND = 9
events.EV_FOR_BODY = 10
events.EV_GFOR_BODY = 11
events.EV_SCOPE_OPEN = 12
events.EV_SKIP = 13
events.EV_SC_SAFE = 14
events.EV_STMT_START = 15
events.EV_IF_COND = 16
events.EV_COND_PREP = 17
events.EV_COND_NOT = 18
events.EV_SELF = 19
events.EV_FOR_VALUES = 20

---@class lye.lower.EventPlan
---@field lo integer
---@field count integer
---@field first ffi.array<ffi.int32_t>
---@field evHead ffi.array<ffi.int32_t>
---@field evTail ffi.array<ffi.int32_t>
---@field evKind ffi.array<ffi.int32_t>
---@field evArg ffi.array<ffi.int32_t>
---@field evNext ffi.array<ffi.int32_t>
---@field evCount integer
---@field forControlStart ffi.array<ffi.int32_t>
---@field forControlCount ffi.array<ffi.int32_t>
---@field forInternalStart ffi.array<ffi.int32_t>
---@field forInternalCount ffi.array<ffi.int32_t>
---@field forResultBase ffi.array<ffi.int32_t>
---@field forResultCount ffi.array<ffi.int32_t>
---@field forControl ffi.array<ffi.int32_t>
---@field forControlTotal integer
---@field forInternal ffi.array<ffi.int32_t>
---@field forInternalTotal integer
---@field planSkip integer
local P = {
	lo = 0, count = 0, bodyFn = 0,
	evCount = 0, forControlTotal = 0, forInternalTotal = 0,
	planSkip = 0,
}
events.P = P
local capacities

-- Drop the planning columns and the tree references they point into when the last document
-- closes; a 4k-line file's event arrays are sized for that file and are pure high-water after.
---@return nil
function events.release()
	local fields = { "evHead", "evTail", "evKind", "evArg", "evNext", "forControlStart",
		"forControlCount", "forInternalStart", "forInternalCount", "forResultBase",
		"forResultCount" }
	for index = 1, #fields do P[fields[index]] = ffi.new("int32_t[?]", 1) end
	capacities.node, capacities.events, capacities.forControl, capacities.forInternal = 0, 0, 0, 0
	P.lo, P.count, P.evCount, P.forControlTotal, P.forInternalTotal, P.planSkip = 0, 0, 0, 0, 0, 0
	evColumns, evIds, evHeads, evLengths, evElseIfs, evFields, evMaps, evStrings = nil, nil, nil,
		nil, nil, nil, nil, nil
end

local bit = require("bit")
local C_KIND, C_FLAGS = ast.COLUMN.kind, ast.COLUMN.flags
local DISCARDED = ast.FLAG.DISCARDED
local C_A, C_B, C_C, C_D, C_F, C_G, C_H, C_I, C_CHILD = ast.COLUMN.a, ast.COLUMN.b,
	ast.COLUMN.c, ast.COLUMN.d, ast.COLUMN.f, ast.COLUMN.g, ast.COLUMN.h,
	ast.COLUMN.i, ast.COLUMN.child
---@type ffi.array<ffi.int32_t>
local evColumns
---@type ffi.array<ffi.uint32_t>
local evIds, evHeads, evLengths
---@type ffi.array<lye_ast_else_if>
local evElseIfs
---@type ffi.array<lye_ast_field>
local evFields
---@type ffi.array<lye_ast_map_entry>
local evMaps
---@type integer
local evStride
---@type string[]
local evStrings

---@param id integer
---@return integer
local function evKind(id) return evColumns[id * evStride + C_KIND] end
---@param id integer
---@return boolean
local function live(id)
	return bit.band(evColumns[id * evStride + C_FLAGS], DISCARDED) == 0
end
---@param id integer
---@param column integer
---@return integer
local function evSlot(id, column) return evColumns[id * evStride + column] end
---@param id integer
---@param flag integer
---@return boolean
local function evIs(id, flag) return bit.band(evColumns[id * evStride + C_FLAGS], flag) ~= 0 end
---@param slice integer
---@return integer
local function sliceLen(slice) return evLengths[slice] end
---@param slice integer
---@param index integer
---@return integer
local function sliceAt(slice, index) return evIds[evHeads[slice] + index - 1] end
---@param id integer
---@param column integer
---@return integer
local function evLen(id, column) return evLengths[evSlot(id, column)] end
---@param id integer
---@param column integer
---@param index integer
---@return integer
local function evAt(id, column, index) return evIds[evHeads[evSlot(id, column)] + index - 1] end

---@param id integer
---@return integer
local function evOpId(id)
	local kind = evKind(id)
	if kind == K.assignment then return evSlot(id, C_H) end
	return evSlot(id, C_A)
end
---@param id integer
---@return string?
local function evOp(id) return evStrings[evOpId(id)] end
---@param id integer
---@return integer
local function evElseIfCount(id) return evLen(id, C_D) end
---@param id integer
---@param index integer
---@return integer
local function evElseIfCondition(id, index)
	return evElseIfs[evAt(id, C_D, index)].condition
end

---@param column integer
---@param id integer
---@return integer
local function evLen2(column, id) return evLen(id, column) end
---@param column integer
---@param id integer
---@param index integer
---@return integer
local function evAt2(column, id, index) return evAt(id, column, index) end

---@param tree lye.Tree
---@return nil
local function bindRaw(tree)
	evColumns, evStride = tree.columns, ast.STRIDE
	evIds, evHeads, evLengths = tree.ids, tree.sliceHeads, tree.sliceLengths
	evStrings, evElseIfs, evFields, evMaps = tree.strings, tree.elseIfs, tree.fields,
		tree.mapEntries
end

capacities = { node = 0, events = 0, forControl = 0, forInternal = 0 }

---@param wanted integer
---@return nil
local function reserveNodes(wanted)
	if wanted <= capacities.node then return end
	local size = capacities.node > 0 and capacities.node or 64
	while size < wanted do size = size * 2 end
	P.evHead = ffi.new("int32_t[?]", size)
	P.evTail = ffi.new("int32_t[?]", size)
	P.forControlStart = ffi.new("int32_t[?]", size)
	P.forControlCount = ffi.new("int32_t[?]", size)
	P.forInternalStart = ffi.new("int32_t[?]", size)
	P.forInternalCount = ffi.new("int32_t[?]", size)
	P.forResultBase = ffi.new("int32_t[?]", size)
	P.forResultCount = ffi.new("int32_t[?]", size)
	capacities.node = size
end

---@param wanted integer
---@return nil
local function reserveEvents(wanted)
	if wanted <= capacities.events then return end
	local size = capacities.events > 0 and capacities.events or 64
	while size < wanted do size = size * 2 end
	P.evKind = ffi.new("int32_t[?]", size)
	P.evArg = ffi.new("int32_t[?]", size)
	P.evNext = ffi.new("int32_t[?]", size)
	capacities.events = size
end

---@param wanted integer
---@return nil
local function reserveForControl(wanted)
	if wanted <= capacities.forControl then return end
	local old = capacities.forControl
	local size = old > 0 and old or 16
	while size < wanted do size = size * 2 end
	local fresh = ffi.new("int32_t[?]", size)
	if old > 0 then ffi.copy(fresh, P.forControl, old * 4) end
	P.forControl = fresh
	capacities.forControl = size
end

---@param wanted integer
---@return nil
local function reserveForInternal(wanted)
	if wanted <= capacities.forInternal then return end
	local old = capacities.forInternal
	local size = old > 0 and old or 16
	while size < wanted do size = size * 2 end
	local fresh = ffi.new("int32_t[?]", size)
	-- The bases recorded for loops planned before the growth live here; a fresh zeroed array
	-- made those loops read base 0 and write their start/limit/step into slots 0..2.
	if old > 0 then ffi.copy(fresh, P.forInternal, old * 4) end
	P.forInternal = fresh
	capacities.forInternal = size
end

---@param at integer
---@param kind integer
---@param arg integer
---@return nil
local function appendEvent(at, kind, arg)
	local offset = at - P.lo
	if offset < 0 or offset >= P.count then return end
	local index = P.evCount + 1
	P.evCount = index
	P.evKind[index] = kind
	P.evArg[index] = arg
	P.evNext[index] = 0
	local tail = P.evTail[offset]
	if tail == 0 then
		P.evHead[offset] = index
	else
		P.evNext[tail] = index
	end
	P.evTail[offset] = index
end

---@param tree lye.Tree
---@param first ffi.array<ffi.uint32_t>
---@param id integer
---@return nil
local function registerNode(tree, first, id)
	local kind = evKind(id)
	-- A statement resets the temporary area before its first operand is emitted.
	if evIs(id, F.STATEMENT) then
		appendEvent(first[id], events.EV_STMT_START, id)
	end
	-- Ranges whose opening must fire before the subtree is scanned.
	if kind == K.binary then
		local opText = evOp(id)
		if opText == "and" or opText == "&&" or opText == "or" or opText == "||" then
			local left = evSlot(id, C.b)
			local right = evSlot(id, C.c)
			if left ~= 0 then appendEvent(first[left], events.EV_COND_PREP, id) end
			if right ~= 0 then appendEvent(first[right], events.EV_SC_RIGHT, id) end
		elseif opText == "??" then
			local right = evSlot(id, C.c)
			if right ~= 0 then appendEvent(first[right], events.EV_SC_RIGHT, id) end
		end
	elseif kind == K.unary then
		local opText = evOp(id)
		if opText == "not" or opText == "!" then
			local operand = evSlot(id, C.b)
			if operand ~= 0 then appendEvent(first[operand], events.EV_COND_NOT, id) end
		end
	elseif kind == K.ternary then
		appendEvent(first[evSlot(id, C.b)], events.EV_TERN_THEN, id)
		appendEvent(first[evSlot(id, C.c)], events.EV_TERN_ELSE, id)
	elseif kind == K["if"] then
		local condition = evSlot(id, C.a)
		local elseIfCount = evElseIfCount(id)
		local hasElse = evSlot(id, C.f) ~= 0
		appendEvent(first[condition], events.EV_IF_COND, id)
		appendEvent(condition + 1, events.EV_IF_BODY, id * 256)
		for index = 1, elseIfCount do
			local clause = evElseIfCondition(id, index)
			appendEvent(first[clause], events.EV_IF_ARM, id * 256 + index)
			appendEvent(clause + 1, events.EV_IF_BODY, id * 256 + index)
		end
		if hasElse then
			local elseBody = evSlot(id, C.e)
			local elseCount = sliceLen(elseBody)
			-- An empty `else` is the if's exit: the if node's own end closes the last arm and
			-- starts that block. An early else event here would close the last arm before its
			-- statements were scanned, and they would be emitted into the else block.
			if elseCount > 0 then
				appendEvent(first[sliceAt(elseBody, 1)], events.EV_IF_ELSE, id * 256)
			end
		end
	elseif kind == K["while"] then
		appendEvent(first[evSlot(id, C.a)], events.EV_LOOP_HEAD, id)
		local body = evSlot(id, C.b)
		local count = sliceLen(body)
		local at = count > 0 and first[sliceAt(body, 1)] or id
		appendEvent(at, events.EV_LOOP_BODY, id)
	elseif kind == K["repeat"] then
		local body = evSlot(id, C.b)
		local count = sliceLen(body)
		local at = count > 0 and first[sliceAt(body, 1)] or id
		appendEvent(at, events.EV_LOOP_HEAD, id)
		appendEvent(first[evSlot(id, C.a)], events.EV_REPEAT_COND, id)
	elseif kind == K.forLoop then
		local body = evSlot(id, C.e)
		local count = sliceLen(body)
		local at = count > 0 and first[sliceAt(body, 1)] or id
		local kindEvent = evIs(id, F.NUMERIC) and events.EV_FOR_BODY or events.EV_GFOR_BODY
		appendEvent(at, kindEvent, id)
		if evIs(id, F.NUMERIC) then
			local from = evSlot(id, C.a)
			if from ~= 0 then appendEvent(first[from], events.EV_FOR_VALUES, id) end
		else
			local iterators = evSlot(id, C.d)
			local iteratorCount = sliceLen(iterators)
			if iteratorCount > 0 then
				appendEvent(first[sliceAt(iterators, 1)], events.EV_FOR_VALUES, id)
			end
		end
	elseif kind == K.doBlock then
		local body = evSlot(id, C.a)
		local count = sliceLen(body)
		local at = count > 0 and first[sliceAt(body, 1)] or id
		appendEvent(at, events.EV_SCOPE_OPEN, id)
	elseif kind == K["function"] then
		local base = evSlot(id, C_I)
		if base ~= 0 and base < first[id] then appendEvent(base, events.EV_SKIP, id) end
		if id ~= P.bodyFn then appendEvent(first[id], events.EV_SKIP, id) end
	end
	if kind == K.index or kind == K.call then
		if evIs(id, F.SAFE) then
			local target = evSlot(id, C.a)
			appendEvent(target + 1, events.EV_SC_SAFE, id)
		end
	end
	if kind == K.call and evIs(id, F.METHOD) then
		local count = evLen2(C_D,id)
		local at = id
		if count > 0 then at = first[evAt2(C_D,id, 1)] end
		appendEvent(at, events.EV_SELF, id)
	end
end

---@param tree lye.Tree
---@param body lye.lower.Body
---@param lo integer
---@param hi integer
---@param fnNode integer
---@param first integer[]
---@return integer
function events.plan(tree, body, lo, hi, fnNode, first)
	bindRaw(tree)
	local start = lo
	-- Event heads are indexed by `id - lo` by the scan, so the event range must start where the
	-- body starts, not where the whole arena starts.
	P.lo = start
	P.count = hi - start + 1
	reserveNodes(P.count)
	reserveEvents(P.count * 4 + 16)
	ffi.fill(P.evHead, P.count * 4)
	ffi.fill(P.evTail, P.count * 4)
	P.evCount = 0
	P.forControlTotal = 0
	P.forInternalTotal = 0
	P.planSkip = 0
	P.bodyFn = fnNode
	planNeeds(tree, start, hi)
	-- A nested function's nodes belong to the child body, and the scan jumps over them when it
	-- meets the function node (`EV_SKIP`). Planning them here as well planned every nested node
	-- once per enclosing body, which for a file whose functions nest is most of the plan phase.
	local id = hi
	-- A node the platform fold replaced is not lowered and must not schedule events on its
	-- children: the folded node carries the active arm's copied shape and is the one that
	-- lowers it. Without this guard the arm's chain ran twice (two seeds and two result slots,
	-- with the join reading the one the false arm never writes).
	local skipNodes = tree --[[@as { platformSkipNodes: table<integer, boolean>? }]].platformSkipNodes
	while id >= start do
		if live(id) then
			if skipNodes == nil or not skipNodes[id] then registerNode(tree, first, id) end
			planNeed(id)
		end
		local low = first[id]
		if low ~= nil and low > start and id ~= P.bodyFn and evKind(id) == K["function"] then
			id = low - 1
		else
			id = id - 1
		end
	end
	return start
end

-- Multi-value requirements --------------------------------------------------------------


---@type ffi.array<ffi.int32_t>
local needsWant
---@type ffi.array<ffi.uint8_t>
local needsMode, needsPrefix, needsCompound, needsCallee, needsSkip
---@type ffi.array<lye_ast_decl>
local needsDeclarations

---@param tree lye.Tree
---@param lo integer
---@param hi integer
---@return nil
planNeeds = function(tree, lo, hi)
	local want, mode, prefix, compound, callee, skip = S.multiWant, S.targetMode,
		S.targetPrefix, S.compoundTarget, S.callCallee, S.skipNode
	local declarations = tree.declarations --[[@as ffi.array<lye_ast_decl>]]
	needsWant, needsMode, needsPrefix = want, mode, prefix
	needsCompound, needsCallee, needsSkip = compound, callee, skip
	needsDeclarations = declarations
end

---@param id integer
---@return nil
planNeed = function(id)
	local want, mode, prefix, compound = needsWant, needsMode, needsPrefix, needsCompound
	local callee, skip = needsCallee, needsSkip
	local declarations = needsDeclarations
	local kind = evKind(id)
			if kind == K.call then
				local target = evSlot(id, C_A)
				if evSlot(id, C_B) ~= 0 and not evIs(id, F.SAFE) then callee[target] = 1 end
				local count = evLen(id, C_D)
				for index = 1, count do
					local argument = evAt(id, C_D, index)
					if evKind(argument) == K.literal
						and evStrings[evSlot(argument, C_A)] == "..." then
						skip[argument] = 1
					end
				end
				if count > 0 then
					local last = evAt(id, C_D, count)
					if evKind(last) == K.call and not evIs(last, F.GROUPED) then want[last] = 0
					elseif evKind(last) == K.literal and evStrings[evSlot(last, C_A)] == "..."
						and not evIs(last, F.GROUPED) then want[last] = 0 end
				end
			elseif kind == K.assignment then
				if evSlot(id, C_H) == ast.STR["="] then
					local count = evLen(id, C_C)
					for index = 1, count do
						local target = evAt(id, C_C, index)
						local targetKind = evKind(target)
						if targetKind == K.index then mode[target] = 1
						elseif targetKind == K.prefix then prefix[target] = 1 end
					end
					local written = evLen(id, C_D)
					local last = written > 0 and evAt(id, C_D, written) or 0
					local maxPosition = 1
					for index = 1, count do
						local position = evAt(id, C_F, index)
						if position > maxPosition then maxPosition = position end
					end
					if last ~= 0 and (evKind(last) == K.call or evKind(last) == K.literal) then
						if count > written then
							local needed = count - written + 1
							if maxPosition < needed then maxPosition = needed end
							want[last] = maxPosition
						elseif maxPosition > 1 then
							want[last] = maxPosition
						end
					end
				else
					local target = evSlot(id, C_A)
					if target ~= 0 then
						if evKind(target) == K.index then mode[target] = 2
						elseif evKind(target) == K.prefix then compound[target] = 1 end
					end
				end
			elseif kind == K.localName or kind == K.const then
				local count = evLen(id, C_A)
				local written = evLen(id, C_CHILD)
				local last = written > 0 and evAt(id, C_CHILD, written) or 0
				local maxPosition = 1
				for index = 1, count do
					local row = declarations[evAt(id, C_A, index)]
					if row.value == last and row.valuePosition > maxPosition then
						maxPosition = row.valuePosition
					end
				end
				if last ~= 0 then
					local lastKind = evKind(last)
					local isMulti = (lastKind == K.call and not evIs(last, F.GROUPED))
						or (lastKind == K.literal and evStrings[evSlot(last, C_A)] == "..."
							and not evIs(last, F.GROUPED))
					if isMulti then
						if count > written then
							local needed = count - written + 1
							if maxPosition < needed then maxPosition = needed end
							want[last] = maxPosition
						elseif maxPosition > 1 then
							want[last] = maxPosition
						end
					end
				end
			elseif kind == K.returnStmt then
				local count = evLen(id, C_CHILD)
				for index = 1, count do
					local value = evAt(id, C_CHILD, index)
					if evKind(value) == K.literal and evStrings[evSlot(value, C_A)] == "..." then
						skip[value] = 1
					end
				end
				if count > 0 then
					local last = evAt(id, C_CHILD, count)
					if (evKind(last) == K.call and not evIs(last, F.GROUPED))
						or (evKind(last) == K.literal and evStrings[evSlot(last, C_A)] == "..."
							and not evIs(last, F.GROUPED)) then
						want[last] = 0
					end
				end
			elseif kind == K.table then
				local count = evLen(id, C_A)
				for index = 1, count do
					local record = evFields[evAt(id, C_A, index)]
					if record.kind == ast.FIELD_KIND.key and record.key ~= 0
						and evKind(record.key) == K.string then
						skip[record.key] = 1
					end
				end
				if count > 0 then
					local record = evFields[evAt(id, C_A, count)]
					if record.kind == ast.FIELD_KIND.element then
						local value = record.value
						if (evKind(value) == K.call and not evIs(value, F.GROUPED))
							or (evKind(value) == K.literal
								and evStrings[evSlot(value, C_A)] == "..."
								and not evIs(value, F.GROUPED)) then
							want[value] = 0
						end
					end
				end
			elseif kind == K.forLoop then
				local count = evLen(id, C_D)
				if count > 0 and count <= 3 then
					local last = evAt(id, C_D, count)
					if (evKind(last) == K.call and not evIs(last, F.GROUPED))
						or (evKind(last) == K.literal and evStrings[evSlot(last, C_A)] == "..."
							and not evIs(last, F.GROUPED)) then
						want[last] = 4 - count
					end
				end
			end
end

-- Slot planning ---------------------------------------------------------------------------

---@param tree lye.Tree
---@param decl integer
---@param node integer
---@param isParam boolean
---@param isConst boolean
---@param isLoop boolean
---@return integer
local function planDeclaration(tree, decl, node, isParam, isConst, isLoop)
	local row = tree.declarations[decl]
	local name = row.name
	local index = binder.new(tree)
	local captured = binder.isCaptured(index, decl)
	local flags = 0
	if isParam then flags = flags | ops.SLOT_PARAM end
	if isConst then flags = flags | ops.SLOT_CONST end
	if isLoop then flags = flags | ops.SLOT_LOOP end
	if captured then flags = flags | ops.SLOT_CAPTURED end
	local slot
	if captured or S.freeTop == 0 then
		slot = emit.L.slotCount + 1
		emit.newSlot(name, node, decl, flags, 0, 0, 0)
	else
		slot = S.freeSlot[S.freeTop]
		S.freeTop = S.freeTop - 1
		emit.setSlot(slot, name, node, decl, flags, 0, 0, 0)
	end
	if slot > emit.L.localHigh then emit.L.localHigh = slot end
	local freeIndex = S.slotFreeTop + 1
	S.slotFreeTop = freeIndex
	S.slotFree[freeIndex] = slot
	state.setSlotOf(decl, slot)
	note(tree, name)
	return slot
end

---@param tree lye.Tree
---@param declaration integer
---@return integer
local function annotationId(tree, declaration)
	local id = binder.annotationOf(binder.new(tree), declaration)
	if id ~= 0 then note(tree, id) end
	return id
end

---@param tree lye.Tree
---@param body lye.lower.Body
---@param fnNode integer
---@param lo integer
---@return nil
local function planParameters(tree, body, fnNode, lo)
	if fnNode == 0 then return end
	local count = tree:parameterCount(fnNode)
	for index = 1, count do
		local decl = tree:parameterIdAt(fnNode, index)
		local slot = planDeclaration(tree, decl, fnNode, true, false, false)
		local annot = annotationId(tree, decl)
		emit.setSlot(slot, tree.declarations[decl].name, fnNode, decl,
			emit.slotFlags(slot), annot, 0, 0)
	end
end

---@param tree lye.Tree
---@param node integer
---@return nil
local function planLocals(tree, node)
	local kind = evKind(node)
	local count = evLen2(C_A,node)
	for index = 1, count do
		local decl = evAt2(C_A,node, index)
		local row = tree.declarations[decl]
		local isConst = kind == K.const or (row.flags & 2) ~= 0
		local slot = planDeclaration(tree, decl, node, false, isConst, false)
		local annot = annotationId(tree, decl)
		emit.setSlot(slot, row.name, node, decl, emit.slotFlags(slot), annot, 0, 0)
	end
end

---@param tree lye.Tree
---@param node integer
---@param index lye.lower.BindingIndex
---@return nil
local function planFunctionStatement(tree, node, index)
	local decl = binder.declValueOf(index, node)
	if decl == 0 then return end
	local row = tree.declarations[decl]
	local slot = planDeclaration(tree, decl, node, false, false, false)
	local annot = annotationId(tree, decl)
	emit.setSlot(slot, row.name, node, decl, emit.slotFlags(slot), annot, 0, 0)
end

---@param tree lye.Tree
---@param node integer
---@return nil
local function planFor(tree, node)
	local numeric = evIs(node, F.NUMERIC)
	local controlCount = evLen2(C_G,node)
	local controlStart = P.forControlTotal + 1
	reserveForControl(controlStart + controlCount)
	for index = 1, controlCount do
		local decl = evAt2(C_G,node, index)
		local slot = planDeclaration(tree, decl, node, false, true, true)
		P.forControlTotal = P.forControlTotal + 1
		P.forControl[P.forControlTotal] = slot
	end
	local internalStart = P.forInternalTotal + 1
	local internalCount = 3
	local resultCount = 0
	if not numeric then
		resultCount = controlCount < 1 and 1 or controlCount
		internalCount = 3 + resultCount
	end
	reserveForInternal(internalStart + internalCount)
	for index = 1, internalCount do
		local slot = emit.L.slotCount + 1
		emit.newSlot(0, node, 0, ops.SLOT_TEMP, 0, 0, 0)
		P.forInternalTotal = P.forInternalTotal + 1
		P.forInternal[P.forInternalTotal] = slot
		local freeIndex = S.slotFreeTop + 1
		S.slotFreeTop = freeIndex
		S.slotFree[freeIndex] = slot
	end
	local offset = node - P.lo
	P.forControlStart[offset] = controlStart
	P.forControlCount[offset] = controlCount
	P.forInternalStart[offset] = internalStart
	P.forInternalCount[offset] = internalCount
	P.forResultBase[offset] = numeric and 0 or (internalStart + 3)
	P.forResultCount[offset] = resultCount
end

---@return nil
local function openScope()
	S.scopeTop = S.scopeTop + 1
	S.scopeStart[S.scopeTop] = S.slotFreeTop + 1
end

---@return nil
local function closeScope()
	if S.scopeTop == 0 then return end
	local start = S.scopeStart[S.scopeTop]
	for index = S.slotFreeTop, start, -1 do
		local slot = S.slotFree[index]
		if emit.slotFlags(slot) & ops.SLOT_CAPTURED == 0 then
			S.freeTop = S.freeTop + 1
			S.freeSlot[S.freeTop] = slot
		end
	end
	S.slotFreeTop = start - 1
	S.scopeTop = S.scopeTop - 1
end

---@param tree lye.Tree
---@param kind integer
---@param arg integer
---@param id integer
---@param ifOpen ffi.array<ffi.uint8_t>
---@return nil
local function planEvent(tree, kind, arg, id, ifOpen)
	if kind == events.EV_IF_BODY then
		openScope()
		local owner = math.floor(arg / 256)
		ifOpen[owner] = 1
	elseif kind == events.EV_IF_ARM then
		if S.scopeTop > 0 then closeScope() end
	elseif kind == events.EV_IF_ELSE then
		if S.scopeTop > 0 then closeScope() end
		openScope()
		local owner = math.floor(arg / 256)
		ifOpen[owner] = 1
	elseif kind == events.EV_LOOP_BODY then
		if evKind(arg) == K["while"] then openScope() end
	elseif kind == events.EV_LOOP_HEAD then
		if evKind(arg) == K["repeat"] then openScope() end
	elseif kind == events.EV_SCOPE_OPEN then
		openScope()
	elseif kind == events.EV_FOR_BODY or kind == events.EV_GFOR_BODY then
		openScope()
		planFor(tree, arg)
	elseif kind == events.EV_SKIP then
		P.planSkip = arg
	end
end

---@param tree lye.Tree
---@param body lye.lower.Body
---@param start integer
---@param hi integer
---@param fnNode integer
---@return nil
function events.planSlots(tree, body, start, hi, fnNode)
	local lo = P.lo
	local index = binder.new(tree)
	local ifOpen = S.ifOpen
	openScope()
	planParameters(tree, body, fnNode, lo)
	local id = start
	while id <= hi do
		local offset = id - lo
		local event = P.evHead[offset]
		while event ~= 0 do
			planEvent(tree, P.evKind[event], P.evArg[event], id, ifOpen)
			if P.planSkip ~= 0 then break end
			event = P.evNext[event]
		end
		if P.planSkip ~= 0 then
			id = P.planSkip
			P.planSkip = 0
		end
		if live(id) then
			local kind = evKind(id)
			if kind == K.localName or kind == K.const then
				planLocals(tree, id)
			elseif kind == K["function"] and id ~= fnNode and evIs(id, F.LOCAL)
				and evIs(id, F.FUNCTION_STATEMENT) then
				planFunctionStatement(tree, id, index)
			end
		end
		local kind = evKind(id)
		if id ~= hi then
			if kind == K["if"] then
				if ifOpen[id] == 1 then
					closeScope()
					ifOpen[id] = 0
				end
			elseif kind == K["while"] or kind == K["repeat"] or kind == K.forLoop
				or kind == K.doBlock then
				closeScope()
			end
		end
		id = id + 1
	end
	closeScope()
end

events.openScope = openScope
events.closeScope = closeScope




return events
