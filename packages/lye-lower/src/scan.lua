--[[
	The lowering scan: one `while id <= hi` loop that fires the events registered at an id
	through `onEvent`, then emits the node through `emitNode`.

	Expressions are emitted in post-order; every expression writes its value slot in `valueOf`.
	Short-circuit and branch constructs open their blocks from the events, so no expression stack
	and no task records exist. Statements are the same nodes: a declaration reads the slots its
	initializer already wrote.
]]

local ffi = require("ffi")
local ast = require("lye-parser.ast")
local ops = require("lye-lower.ops")
local emit = require("lye-lower.emit")
local state = require("lye-lower.state")
local events = require("lye-lower.events")
local conditions = require("lye-lower.conditions")
local binder = require("lye-lower.binder")

local note = state.note

local K, C, F = ast.KIND, ast.COLUMN, ast.FLAG
---@type lye.lower.Scratch
local S = state.S
local L = emit.L

local scan = { labels = {}, gotos = {}, gotoCount = 0 }
local bit = require("bit")
local C_KIND, C_FLAGS, C_START, C_STOP = C.kind, C.flags, C.start, C.stop
local C_A, C_B, C_C, C_D, C_E, C_F, C_G, C_H, C_I, C_CHILD =
	C.a, C.b, C.c, C.d, C.e, C.f, C.g, C.h, C.i, C.child
local C_PARENT = C.parent
---@type ffi.array<ffi.int32_t>
local nodeColumns
---@type ffi.array<ffi.uint32_t>
local ids, sliceHeads, sliceLengths
---@type ffi.array<lye_ast_decl>
local declarations
---@type ffi.array<lye_ast_else_if>
local elseIfs
---@type ffi.array<lye_ast_field>
local fields
---@type ffi.array<lye_ast_map_entry>
local mapEntries
---@type integer
local stride
---@type string[]
local strings
---@type number[]
local numbers

---@param id integer
---@return integer
local function nodeKind(id) return nodeColumns[id * stride + C_KIND] end
---@param id integer
---@return boolean
local function live(id)
	return bit.band(nodeColumns[id * stride + C_FLAGS], ast.FLAG.DISCARDED) == 0
end
---@param id integer
---@param column integer
---@return integer
local function nodeSlot(id, column) return nodeColumns[id * stride + column] end
---@param id integer
---@param flag integer
---@return boolean
local function nodeIs(id, flag) return bit.band(nodeColumns[id * stride + C_FLAGS], flag) ~= 0 end
---@param id integer
---@return integer
local function nodeStart(id) return nodeColumns[id * stride + C_START] end
---@param id integer
---@return integer
local function nodeStop(id) return nodeColumns[id * stride + C_STOP] end

--- The dotted base of a function statement (`a` in `function a.b()`). The parser allocates its
--- name node before the function node and parents it to that node; the statement's own
--- `emitClosure` reads it directly. Its id can sit outside the child body's id range, so the
--- enclosing body's scan would otherwise lower it as a standalone read.
---@param id integer
---@return boolean
local function isFunctionBase(id)
	if nodeKind(id) ~= K.prefix then return false end
	local parent = nodeSlot(id, C_PARENT)
	return parent ~= 0 and nodeKind(parent) == K["function"] and nodeSlot(parent, C_I) == id
end
---@param id integer
---@param column integer
---@return integer
local function listLen(id, column) return sliceLengths[nodeSlot(id, column)] end
---@param id integer
---@param column integer
---@param index integer
---@return integer
local function listAt(id, column, index)
	return ids[sliceHeads[nodeSlot(id, column)] + index - 1]
end
---@param id integer
---@return integer
local function nodeTextId(id) return nodeSlot(id, C_A) end
---@param id integer
---@return string?
local function nodeText(id) return strings[nodeTextId(id)] end
---@param id integer
---@return integer
local function nodeOpId(id)
	if nodeKind(id) == K.assignment then return nodeSlot(id, C_H) end
	return nodeSlot(id, C_A)
end
---@param id integer
---@return string?
local function nodeOp(id) return strings[nodeOpId(id)] end
---@param id integer
---@return integer
local function nodeFieldId(id)
	local kind = nodeKind(id)
	if kind == K.call then return nodeSlot(id, C_C) end
	if kind ~= K.index then return 0 end
	return nodeSlot(id, C_B)
end
---@param id integer
---@return integer
local function nodeCalleeId(id)
	local kind = nodeKind(id)
	if kind == K.call then return nodeSlot(id, C_B) end
	if kind ~= K.prefix then return 0 end
	return nodeSlot(id, C_A)
end
---@param id integer
---@return integer
local function nodeNameId(id)
	local kind = nodeKind(id)
	if kind == K["function"] then return nodeSlot(id, C_E) end
	if kind == K.gotoStmt or kind == K.label then return nodeSlot(id, C_A) end
	return 0
end
---@param id integer
---@return integer
local function nodeKeywordId(id) return nodeSlot(id, C_A) end
---@param id integer
---@return string?
local function nodeKeyword(id) return strings[nodeKeywordId(id)] end
---@param id integer
---@return string|number|nil
local function nodeValue(id)
	local kind = nodeKind(id)
	if kind == K.number then
		if bit.band(nodeColumns[id * stride + C_FLAGS], F.HAS_VALUE) == 0 then return nil end
		return numbers[id]
	end
	if kind == K.string then return strings[nodeSlot(id, C_A)] end
	return nil
end




---@param column integer
---@param id integer
---@return integer
local function listLen2(column, id) return listLen(id, column) end
---@param column integer
---@param id integer
---@param index integer
---@return integer
local function listAt2(column, id, index) return listAt(id, column, index) end
---@param id integer
---@return integer
local function __elseIfCount(id) return listLen(id, C_D) end
---@param id integer
---@param index integer
---@return integer
local function __elseIfCondition(id, index)
	return elseIfs[listAt(id, C_D, index)].condition
end


---@type lye.Tree
local blockSpanStart, blockSpanStop = {}, {}
---@type lye.Tree
local tree
---@type lye.lower.Body
local body
---@type lye.lower.BindingIndex
local bindingIndex
---@type integer
local fnNode
---@type integer
local lo
---@type integer
local hi
---@type ffi.array<ffi.int32_t>
local valueOf
---@type ffi.array<ffi.int32_t>
local forced
---@type lye.lower.Columns
local columns
local currentId = 0

local LOOP_WHILE = 1
local LOOP_NUMERIC = 2
local LOOP_GENERIC = 3
local LOOP_REPEAT = 4

---@return integer
local function liveTop()
	local high = L.localHigh
	if L.tempTop > high then high = L.tempTop end
	return high
end

---@return nil
local function ensureBlock()
	if L.block ~= 0 then return end
	local block = emit.newBlock()
	emit.startBlock(block, liveTop())
	L.block = block
end

--- A statement-list block's span, recorded while scanning. `body.blocks` does not exist
--- until `ir.commit`, so the spans live in this scratch until `lower.body` copies them.
---@param block integer
---@param start integer?
---@param stop integer?
---@return nil
local function setBlockSpan(block, start, stop)
	if block == 0 or start == nil or stop == nil then return end
	blockSpanStart[block] = start
	blockSpanStop[block] = stop
end

---@param block integer
---@return integer?
---@return integer?
function scan.blockSpan(block)
	return blockSpanStart[block], blockSpanStop[block]
end

---@param block integer
---@param spanStart integer?
---@param spanStop integer?
---@return nil
local function startBlock(block, spanStart, spanStop)
	emit.startBlock(block, liveTop())
	L.block = block
	setBlockSpan(block, spanStart, spanStop)
end

---@param kind integer
---@param target integer
---@param factStart integer
---@param factLength integer
---@param instruction integer
---@return nil
local function closeEdge(kind, target, factStart, factLength, instruction)
	local from = L.block
	emit.endBlock(from, instruction)
	emit.addEdge(from, target, kind, factStart, factLength, instruction)
	L.block = 0
end

---@param kind integer
---@param target integer
---@param node integer
---@return integer
local function jumpKind(kind, target, node)
	ensureBlock()
	local instruction = emit.emit(ops.OP_JUMP, 0, target, 0, 0, node)
	closeEdge(kind, target, 0, 0, instruction)
	return instruction
end

---@param target integer
---@param node integer
---@return integer
local function jump(target, node)
	return jumpKind(ops.EK_JUMP, target, node)
end

---@param instruction integer
---@return nil
local function endNoEdge(instruction)
	if L.block ~= 0 then
		emit.endBlock(L.block, instruction or 0)
		L.block = 0
	end
end

---@param op integer
---@param dst integer
---@param a integer
---@param b integer
---@param c integer
---@param node integer
---@param trueBlock integer
---@param falseBlock integer
---@param trueStart integer
---@param trueLength integer
---@param falseStart integer
---@param falseLength integer
---@return integer
local function branch(op, dst, a, b, c, node, trueBlock, falseBlock, trueStart, trueLength,
	falseStart, falseLength)
	ensureBlock()
	local from = L.block
	local instruction = emit.emit(op, dst, a, b, c, node)
	emit.endBlock(from, instruction)
	emit.addEdge(from, trueBlock, ops.EK_TRUE, trueStart, trueLength, instruction)
	emit.addEdge(from, falseBlock, ops.EK_FALSE, falseStart, falseLength, instruction)
	L.block = 0
	return instruction
end

---@param slot integer
---@param node integer
---@param trueBlock integer
---@param falseBlock integer
---@param trueStart integer
---@param trueLength integer
---@param falseStart integer
---@param falseLength integer
---@return integer
local function branchSlot(slot, node, trueBlock, falseBlock, trueStart, trueLength, falseStart,
	falseLength)
	return branch(ops.OP_BRANCH, 0, slot, 0, 0, node, trueBlock, falseBlock, trueStart,
		trueLength, falseStart, falseLength)
end

---@param count integer
---@return integer
local function allocTemp(count)
	local base = L.tempTop + 1
	L.tempTop = base + count - 1
	while L.slotCount < L.tempTop do
		local slot = L.slotCount + 1
		emit.newSlot(0, 0, 0, ops.SLOT_TEMP, 0, 0, 0)
		emit.extendSlot(slot, L.instrCount + 1, 0)
	end
	if L.tempTop > L.localHigh then L.localHigh = L.tempTop end
	return base
end

---@return integer
local function newTemp()
	return allocTemp(1)
end

---@return nil
local function resetTemps()
	L.tempTop = L.localHigh
end

---@return nil
local function openScope()
	local top = L.bindScopeTop + 1
	L.bindScopeTop = top
	emit.setBindScopeStart(top, L.bindingCount + 1)
end

--- Drop the field-fact pseudo-slots of a base whose binding ended. A later scope that reuses
--- the slot must create fresh pseudo-slots instead of inheriting the old binding's facts.
---@param base integer
---@return nil
local function releaseFieldRefs(base)
	local count = emit.fieldRefCount
	if count == 0 then return end
	local fieldSlots = emit.fieldSlots
	local write = 0
	for read = 1, count do
		local slot = fieldSlots[read]
		local keyed = columns.slotFlags[slot] & ops.SLOT_INDEXREF ~= 0
			and columns.slotFieldName[slot] == 0x80000000 + base
		if columns.slotFieldBase[slot] ~= base and not keyed then
			write = write + 1
			fieldSlots[write] = slot
		end
	end
	for at = write + 1, count do fieldSlots[at] = 0 end
	emit.fieldRefCount = write
end

---@return nil
local function closeScope()
	local top = L.bindScopeTop
	if top == 0 then return end
	local first = emit.bindScopeStartAt(top)
	local at = L.instrCount
	for index = first, L.bindingCount do
		-- A nested scope has already closed its own bindings; leave their exact range alone.
		if columns.bindingLast[index] == 0 then
			local bindingSlot = columns.bindingSlot[index]
			emit.setBindingLast(index, at)
			releaseFieldRefs(bindingSlot)
			local start = columns.slotStart[bindingSlot]
			if start == 0 then start = at end
			emit.extendSlot(bindingSlot, start, at)
		end
	end
	L.bindScopeTop = top - 1
end

---@param decl integer
---@param node integer
---@param isParam boolean
---@return integer
local function bindingFor(decl, node, isParam)
	local held = state.bindingOf(decl)
	if held ~= 0 then return held end
	local slot = state.slotOf(decl)
	if slot == 0 then return 0 end
	local row = tree.declarations[decl]
	local flags = emit.slotFlags(slot)
	-- The slot column carries the annotation of whichever declaration was planned last for the
	-- register, so a reused slot hands a live binding a sibling scope's `---@type`. Resolve the
	-- annotation from this declaration instead.
	local annot = binder.annotationOf(binder.new(tree), decl)
	local binding = emit.addBinding(slot, node, decl, flags, annot, 0, 0, row.name)
	emit.setBindingFirst(binding, L.instrCount + 1)
	local slotStart = columns.slotStart[slot]
	if slotStart == 0 then emit.extendSlot(slot, L.instrCount + 1, 0) end
	state.setBindingOf(decl, binding)
	return binding
end

---@param name integer
---@param node integer
---@return integer kind
---@return integer index
local function resolveName(name, node)
	local declaration = binder.resolveNode(bindingIndex, node)
	if declaration == 0 then return ops.R_GLOBAL, name end
	local slot = state.slotOf(declaration)
	if slot ~= 0 then return ops.R_LOCAL, slot end
	local depth = binder.depthFor(bindingIndex, fnNode, declaration)
	local index = emit.upvalueFor(declaration, binder.declStart(bindingIndex, declaration), depth, false)
	return ops.R_UPVALUE, index, declaration
end

---@param name integer
---@param node integer
---@param dst integer
---@return integer kind
---@return integer index
local function readName(name, node, dst)
	local kind, index, declaration = resolveName(name, node)
	if kind == ops.R_LOCAL then
		emit.emit(ops.OP_GETLOCAL, dst, index, 0, 0, node)
	elseif kind == ops.R_UPVALUE then
		---@cast declaration integer
		emit.emitDecl(ops.OP_GETUPVALUE, dst, index, 0, 0, node, declaration)
	else
		emit.emit(ops.OP_GETGLOBAL, dst, index, 0, 0, node)
		note(tree, index)
	end
	return kind, index
end

--- Invalidate the field facts of one base after a write to it, or after a write to one of its
--- fields when `field` is not 0. Emitted as the operand list of an OP_INVALIDATE.
---@param base integer
---@param field integer
---@param node integer
---@return boolean
local function invalidateFieldRefs(base, field, node)
	if base == 0 or emit.fieldRefCount == 0 then return false end
	local count = emit.fieldRefCount
	local fieldSlots = emit.fieldSlots
	local start = 0
	for at = 1, count do
		local slot = fieldSlots[at]
		if columns.slotFieldBase[slot] == base
			and (field == 0 or columns.slotFieldName[slot] == field) then
			if start == 0 then start = emit.listStart() end
			emit.listPush(slot)
		end
	end
	if start ~= 0 then
		local list = emit.listCommit(start)
		emit.emit(ops.OP_INVALIDATE, 0, 0, list, 0, node)
		return true
	end
	return false
end

--- Invalidate index paths whose key is the body-local or upvalue named by `keyTag`.
---@param keyTag integer
---@param node integer
---@return nil
local function invalidateIndexKeyRefs(keyTag, node)
	if keyTag == 0 or emit.fieldRefCount == 0 then return end
	local count = emit.fieldRefCount
	local fieldSlots = emit.fieldSlots
	local start = 0
	for at = 1, count do
		local slot = fieldSlots[at]
		if columns.slotFlags[slot] & ops.SLOT_INDEXREF ~= 0
			and columns.slotFieldName[slot] == keyTag then
			if start == 0 then start = emit.listStart() end
			emit.listPush(slot)
		end
	end
	if start ~= 0 then
		local list = emit.listCommit(start)
		emit.emit(ops.OP_INVALIDATE, 0, 0, list, 0, node)
	end
end

---@param name integer
---@param node integer
---@param value integer
---@return nil
local function writeName(name, node, value)
	local declaration = binder.resolveNode(bindingIndex, node)
	if declaration == 0 then
		emit.emit(ops.OP_SETGLOBAL, 0, name, value, 0, node)
		note(tree, name)
		return
	end
	local slot = state.slotOf(declaration)
	if slot ~= 0 then
		state.setAliasOf(slot, 0)
		state.setLocalTable(slot, false)
		emit.emit(ops.OP_SETLOCAL, 0, slot, value, 0, node)
		invalidateFieldRefs(slot, 0, node)
		invalidateIndexKeyRefs(0x80000000 + slot, node)
		return
	end
	local depth = binder.depthFor(bindingIndex, fnNode, declaration)
	local index = emit.upvalueFor(declaration, binder.declStart(bindingIndex, declaration), depth, true)
	emit.emitDecl(ops.OP_SETUPVALUE, 0, index, value, 0, node, declaration)
	invalidateIndexKeyRefs(0x90000000 + index, node)
end

---@param node integer
---@return boolean
local function isVararg(node)
	return nodeKind(node) == K.literal and nodeText(node) == "..."
end

---@param node integer
---@return boolean
local function isMultiValue(node)
	if isVararg(node) then return not nodeIs(node, F.GROUPED) end
	if nodeKind(node) ~= K.call then return false end
	return not nodeIs(node, F.GROUPED)
end

---@param valueNode integer
---@param position integer
---@return integer
local function valueForPosition(valueNode, position)
	local base = valueOf[valueNode]
	if base == 0 then return 0 end
	local want = S.multiWant[valueNode]
	if want >= 0 and position > 1 then return base + position - 1 end
	return base
end

---@param node integer
---@return integer
local function constantFor(node)
	local kind = nodeKind(node)
	if kind == K.literal then
		local text = nodeText(node)
		if text == "nil" then return emit.constant(ops.K_NIL, 0, 0, 0) end
		if text == "true" then return emit.constant(ops.K_TRUE, 0, 0, 0) end
		return emit.constant(ops.K_FALSE, 0, 0, 0)
	elseif kind == K.number then
		local value = nodeValue(node)
		local text = nodeText(node) or ""
		local id = tree:stringId(text)
		note(tree, id)
		if type(value) == "number" then return emit.constant(ops.K_NUMBER, value, 0, id) end
		return emit.constant(ops.K_RAW, 0, 0, id)
	else
		local value = nodeValue(node)
		local text = type(value) == "string" and value or ""
		local id = tree:stringId(text)
		note(tree, id)
		return emit.constant(ops.K_STRING, 0, id, 0)
	end
end

---@param node integer
---@return nil
local function emitConstant(node)
	local dst = forced[node]
	if dst == 0 then dst = newTemp() end
	valueOf[node] = dst
	local constant = constantFor(node)
	local instruction = emit.emit(ops.OP_CONST, dst, constant, 0, 0, node)
	emit.nodeInstr(node, instruction)
end

---@param node integer
---@return nil
local function emitPrefix(node)
	if S.callCallee[node] ~= 0 or S.targetPrefix[node] ~= 0 then return end
	if S.compoundTarget[node] ~= 0 then
		local dst = newTemp()
		readName(nodeSlot(node, C.a), node, dst)
		S.targetRead[node] = dst
		return
	end
	local group = nodeSlot(node, C.b)
	if group ~= 0 then
		local dst = forced[node]
		if dst ~= 0 and dst ~= valueOf[group] then
			emit.emit(ops.OP_MOVE, dst, valueOf[group], 0, 0, node)
			valueOf[node] = dst
		else
			valueOf[node] = valueOf[group]
		end
		return
	end
	local name = nodeSlot(node, C.a)
	if name == 0 then
		emitConstant(node)
		return
	end
	local dst = forced[node]
	if dst == 0 then dst = newTemp() end
	valueOf[node] = dst
	readName(name, node, dst)
end

---@param node integer
---@return integer
local function fieldNameId(node)
	local field = nodeFieldId(node)
	if field ~= 0 then return field end
	local key = nodeSlot(node, C.c)
	if key ~= 0 and nodeKind(key) == K.string then
		local text = nodeValue(key)
		if type(text) == "string" then return tree:stringId(text) end
	end
	return 0
end

---@param node integer
---@return nil
local function emitIndex(node)
	local mode = S.targetMode[node]
	local baseNode = nodeSlot(node, C.a)
	local base = valueOf[baseNode]
	local keyNode = nodeSlot(node, C.c)
	local key = keyNode ~= 0 and valueOf[keyNode] or 0
	local field = fieldNameId(node)
	if field ~= 0 then note(tree, field) end
	if mode == 1 then
		S.targetBase[node] = base
		S.targetKey[node] = key
		return
	end
	if mode == 2 then
		S.targetBase[node] = base
		S.targetKey[node] = key
	end
	local dst = forced[node]
	if dst == 0 then dst = newTemp() end
	valueOf[node] = dst
	local instruction
	if field ~= 0 then
		-- A read of a field with a fact pair reads that pair's pseudo-slot, which the checker
		-- may have narrowed. A path (`a.b.c`) keys each level by the pseudo-slot before it, so
		-- the fact chain and the read chain meet at the same slots.
		local pseudo = 0
		if emit.fieldRefCount > 0 then
			local baseSlot, baseUp = 0, false
			if nodeKind(baseNode) == K.prefix then
				local slot, _, usable, up = conditions.refOf(baseNode)
				if usable then
					baseSlot, baseUp = slot, up
				else
					-- A captured name has no body slot; its field path is keyed by the upvalue
					-- ordinal, the way the condition facts key it.
					baseSlot = conditions.prefixUpvalue(baseNode)
					baseUp = baseSlot ~= 0
				end
			else
				baseSlot = conditions.pseudoOf(baseNode)
			end
			if baseSlot ~= 0 then
				local count = emit.fieldRefCount
				local fieldSlots = emit.fieldSlots
				local upFlag = baseUp and ops.SLOT_FIELDUP or 0
				-- One candidate is the usual case, and a loop here ends the trace the node loop is
				-- recording: a straight comparison keeps it, and the walk stays for the rare second.
				if count == 1 then
					local slot = fieldSlots[1]
					if columns.slotFieldBase[slot] == baseSlot
						and columns.slotFieldName[slot] == field
						and columns.slotFlags[slot] & ops.SLOT_FIELDUP == upFlag then
						pseudo = slot
					end
				else
					for at = 1, count do
						local slot = fieldSlots[at]
						if columns.slotFieldBase[slot] == baseSlot
							and columns.slotFieldName[slot] == field
							and columns.slotFlags[slot] & ops.SLOT_FIELDUP == upFlag then
							pseudo = slot
							break
						end
					end
				end
			end
		end
		instruction = emit.emit(ops.OP_GETFIELD, dst, base, field, pseudo, node)
	else
		-- A dynamic read attaches only when a condition or write already materialised its path
		-- pseudo-slot. The condition itself initialises the path from the base and key types.
		local pseudo = emit.fieldRefCount > 0 and conditions.findIndexPseudo(node) or 0
		instruction = emit.emit(ops.OP_GETINDEX, dst, base, key, pseudo, node)
	end
	emit.nodeInstr(node, instruction)
	if S.safeJoin[node] ~= 0 then
		emit.orInstrFlag(instruction, ops.INSTR_SAFE)
	end
	if mode == 2 then S.targetRead[node] = dst end
	if S.safeJoin[node] ~= 0 then
		if L.block ~= 0 then jump(S.safeJoin[node], node) end
		startBlock(S.safeJoin[node])
		valueOf[node] = S.safeResult[node]
	end
end

--- One argument's operand. Split out so the single-argument call, which is most calls, emits
--- without a loop: a loop inside the node loop ends the trace that covers the statement.
---@param node integer
---@param index integer
---@param count integer
---@return nil
local function fillArgument(node, index, count)
	local argument = listAt2(C_D,node, index)
	if isVararg(argument) then
		emit.listPush(ops.ENTRY_VARARG)
	elseif index == count and S.multiWant[argument] == 0 and isMultiValue(argument) then
		emit.listPush(ops.ENTRY_MULTI | valueOf[argument])
	else
		emit.listPush(valueOf[argument])
	end
end

---@param node integer
---@return integer
local function fillArgumentList(node)
	local count = listLen2(C_D,node)
	if count < 0 then count = 0 end
	if count == 0 then return 0 end
	if count == 1 then
		fillArgument(node, 1, 1)
		return 1
	end
	for index = 1, count do fillArgument(node, index, count) end
	return count
end

---@param node integer
---@param closure integer
---@param call integer
---@param position integer
---@return nil
local function markClosureArgument(node, closure, call, position)
	local flags = ops.CLOSURE_CALL_ARG | (position << ops.CLOSURE_ARG_SHIFT)
	emit.setB(closure, flags)
	emit.setCallOf(closure, call)
end

--- The argument map's entries past the first: node id and parameter position per operand.
---@param node integer
---@param count integer
---@param position integer
---@return nil
local function pushArgMap(node, count, position)
	for index = 1, count do
		emit.listPush(listAt2(C_D,node, index))
		emit.listPush(position)
		position = position + 1
	end
end

-- Argument slots of the call being emitted, reused per call site.
local argumentSlotScratch, argumentScratchCapacity = {}, 0
local argumentDeclScratch, argumentDeclCapacity = {}, 0

---@param node integer
---@return nil
local function emitCall(node)
	local nargs = listLen2(C_D,node)
	if nargs < 0 then nargs = 0 end
	local isStatement = nodeIs(node, F.STATEMENT)
	local isMethod = nodeIs(node, F.METHOD)
	local want = S.multiWant[node]
	local multi = want >= 0
	local dst = forced[node]
	local isSafe = nodeIs(node, F.SAFE) and S.safeJoin[node] ~= 0
	local callee
	local selfSlot = 0
	local receiverNode = 0
	if isMethod then
		receiverNode = nodeSlot(node, C.a)
		if S.selfDone[node] ~= 0 then
			callee = S.selfFn[node]
			selfSlot = S.selfRecv[node]
		else
			local receiver = valueOf[nodeSlot(node, C.a)]
			local functionSlot = newTemp()
			local field = nodeFieldId(node)
			note(tree, field)
			emit.emit(ops.OP_SELF, functionSlot, receiver, field, receiver, node)
			callee = functionSlot
			selfSlot = receiver
		end
	else
		local direct = nodeCalleeId(node)
		if direct ~= 0 and not isSafe then
			-- `direct` is the callee's name id; the binding column names the prefix node the call
			-- was written on (`C_A`), not the call node, so that node answers local/upvalue/global.
			callee = newTemp()
			readName(direct, nodeSlot(node, C_A), callee)
		else
			callee = valueOf[nodeSlot(node, C.a)]
		end
	end
	if dst == 0 then
		if multi then
			local count = want
			if count == 0 then count = 1 end
			dst = allocTemp(count)
		else
			dst = newTemp()
		end
	end
	valueOf[node] = dst
	-- A call argument that is a field path may be what a predicate proves (`test.truthy(v.f)`).
	-- Materialise the path's fact chain before the argument is emitted, so the read instruction
	-- names the same pseudo-slot the checker narrows; a later read of the path then joins it.
	for argIndex = 1, nargs do
		local argument = listAt2(C_D, node, argIndex)
		if argument ~= 0 then conditions.pseudoOf(argument) end
	end
	local start = emit.listStart()
	if selfSlot ~= 0 then emit.listPush(selfSlot) end
	local count = fillArgumentList(node)
	local argumentSlots = argumentSlotScratch
	local argumentDecls = argumentDeclScratch
	if count > argumentScratchCapacity then
		local size = argumentScratchCapacity > 0 and argumentScratchCapacity or 8
		while size < count do size = size * 2 end
		argumentSlotScratch = {}
		argumentDeclScratch = {}
		argumentScratchCapacity = size
		argumentSlots = argumentSlotScratch
		argumentDecls = argumentDeclScratch
	end
	for index = 1, count do
		local argument = listAt2(C_D, node, index)
		argumentSlots[index] = valueOf[argument]
		local declaration = argument ~= 0 and tree:kind(argument) == K.prefix
			and tree.binding[argument] or 0
		argumentDecls[index] = declaration or 0
	end
	local list = emit.listCommit(start)
	-- The argument map runs parallel to the list: node id and parameter position per operand.
	local argMap = 0
	if selfSlot ~= 0 or count > 0 then
		local mapStart = emit.listStart()
		if selfSlot ~= 0 then
			emit.listPush(receiverNode)
			emit.listPush(1)
		end
		local position = isMethod and 2 or 1
		if count == 1 then
			emit.listPush(listAt2(C_D,node, 1))
			emit.listPush(position)
		elseif count > 1 then
			pushArgMap(node, count, position)
		end
		argMap = emit.listCommit(mapStart)
	end
	local argFacts = 0
	if count > 0 then
		local factsStart = emit.listStart()
		local hasFacts = false
		local position = isMethod and 2 or 1
		for index = 1, count do
			local argument = listAt2(C_D,node, index)
			if argument ~= 0 then
				local factStart, factLength = conditions.argumentFactsFor(argument)
				if factLength > 0 then
					hasFacts = true
					emit.listPush(position)
					emit.listPush(factStart)
					emit.listPush(factLength)
				end
			end
			position = position + 1
		end
		if hasFacts then argFacts = emit.listCommit(factsStart) end
	end
	local resultCount = multi and want or 1
	local flags = resultCount * 4
	if isMethod then flags = flags | ops.CALL_METHOD end
	if isStatement then flags = flags | ops.CALL_STATEMENT end
	local op = multi and ops.OP_CALLM or ops.OP_CALL
	local instruction = emit.emit(op, dst, callee, list, flags, node)
	emit.nodeInstr(node, instruction)
	emit.setArgMap(instruction, argMap)
	emit.setArgFacts(instruction, argFacts)
	if isSafe then emit.orInstrFlag(instruction, ops.INSTR_SAFE) end
	-- A closure argument names its call and position.
	for index = 1, count do
		local argument = listAt2(C_D,node, index)
		if nodeKind(argument) == K["function"] then
			local closure = emit.instrOf(argument)
			if closure ~= 0 then markClosureArgument(argument, closure, instruction, index) end
		end
	end
	-- setmetatable(t, {...}) marks the NEWTABLE that reaches argument 2.
	local direct = nodeCalleeId(node)
	if direct ~= 0 and direct == ast.STR.setmetatable and count >= 2 then
		local argument = listAt2(C_D,node, 2)
		if nodeKind(argument) == K.table then
			local tableInstruction = emit.instrOf(argument)
			if tableInstruction ~= 0 then
				columns.c[tableInstruction] = columns.c[tableInstruction] | ops.TABLE_METATABLE
			end
		end
	end
	if direct ~= 0 and direct == ast.STR.error and isStatement then
		endNoEdge(0)
	end
	if isSafe then
		if L.block ~= 0 then jump(S.safeJoin[node], node) end
		startBlock(S.safeJoin[node])
		valueOf[node] = S.safeResult[node]
	end
end

---@param node integer
---@return nil
local function emitTable(node)
	local fieldCount = listLen2(C_A,node)
	if fieldCount < 0 then fieldCount = 0 end
	local arrayCount = 0
	local hashCount = 0
	for index = 1, fieldCount do
		local record = tree.fields[listAt2(C_A,node, index)]
		if record.kind == ast.FIELD_KIND.element then
			arrayCount = arrayCount + 1
		else
			hashCount = hashCount + 1
		end
	end
	local dst = forced[node]
	if dst == 0 then dst = newTemp() end
	valueOf[node] = dst
	local instruction = emit.emit(ops.OP_NEWTABLE, dst, arrayCount, hashCount, 0, node)
	emit.nodeInstr(node, instruction)
	state.setLocalTable(dst, true)
	local arrayIndex = 0
	for index = 1, fieldCount do
		local record = tree.fields[listAt2(C_A,node, index)]
		local valueSlot = valueOf[record.value]
		if record.kind == ast.FIELD_KIND.element then
			arrayIndex = arrayIndex + 1
			local flag = arrayIndex
			if index == fieldCount and S.multiWant[record.value] == 0 and isMultiValue(record.value) then
				flag = ops.ENTRY_MULTI | valueSlot
			end
			emit.emit(ops.OP_TABLEELEM, 0, dst, valueSlot, flag, node)
		elseif record.kind == ast.FIELD_KIND.name then
			note(tree, record.name)
			emit.emit(ops.OP_TABLENAME, 0, dst, record.name, valueSlot, node)
		else
			local keyNode = record.key
			if nodeKind(keyNode) == K.string then
				local text = nodeValue(keyNode)
				local name = tree:stringId(type(text) == "string" and text or "")
				note(tree, name)
				emit.emit(ops.OP_TABLENAME, 0, dst, name, valueSlot, node)
			else
				emit.emit(ops.OP_TABLEKEY, 0, dst, valueOf[keyNode], valueSlot, node)
			end
		end
	end
end

---@param node integer
---@return nil
local function emitClosure(node)
	if node == hi then return end
	local dst = forced[node]
	if dst == 0 and nodeIs(node, F.LOCAL) and nodeIs(node, F.FUNCTION_STATEMENT) then
		local declaration = binder.declValueOf(bindingIndex, node)
		if declaration ~= 0 then
			dst = state.slotOf(declaration)
			bindingFor(declaration, node, false)
		end
	end
	if dst == 0 then dst = newTemp() end
	valueOf[node] = dst
	local instruction = emit.emit(ops.OP_CLOSURE, dst, 0, 0, node, node)
	emit.nodeInstr(node, instruction)
	columns.closureStart[instruction] = nodeStart(node)
	emit.addChild(node, nodeStart(node), nodeStop(node), instruction)
	if nodeIs(node, F.FUNCTION_STATEMENT) and not nodeIs(node, F.LOCAL) then
		local name = strings[nodeNameId(node)]
		if name then
			local separator = name:find("[%.:]")
			if not separator then
				writeName(tree:stringId(name), node, dst)
			else
				local baseName = tree:stringId(name:sub(1, separator - 1))
				local current = newTemp()
				-- The parser emits the dotted base as a bound name node; its binding says whether
				-- the receiver is a local, an upvalue or a global.
				readName(baseName, nodeSlot(node, C_I), current)
				local position = separator
				while true do
					local nextSeparator = name:find("[%.:]", position + 1)
					local segment = name:sub(position + 1, (nextSeparator or #name + 1) - 1)
					local segmentId = tree:stringId(segment)
					note(tree, segmentId)
					if nextSeparator then
						local nextSlot = newTemp()
						emit.emit(ops.OP_GETFIELD, nextSlot, current, segmentId, 0, node)
						current = nextSlot
						position = nextSeparator
					else
						emit.emit(ops.OP_SETFIELD, 0, current, segmentId, dst, node)
						return
					end
				end
			end
		end
	end
end

---@param node integer
---@return nil
local function emitUnary(node)
	if S.condNode[node] ~= 0 then return end
	local operand = nodeSlot(node, C.b)
	local base = valueOf[operand]
	local dst = forced[node]
	if dst == 0 then dst = newTemp() end
	valueOf[node] = dst
	local op = nodeOp(node) or ""
	if op == "!" then op = "not" end
	local opId = tree:intern(op)
	note(tree, opId)
	local instruction = emit.emit(ops.OP_UNARY, dst, opId, base, 0, node)
	emit.nodeInstr(node, instruction)
end

---@param node integer
---@return nil
local function emitBinary(node)
	if S.condNode[node] ~= 0 then return end
	local op = nodeOp(node) or ""
	if op == "&&" then op = "and" elseif op == "||" then op = "or" end
	local left = nodeSlot(node, C.b)
	local right = nodeSlot(node, C.c)
	local dst = forced[node]
	if dst == 0 then dst = newTemp() end
	valueOf[node] = dst
	local instruction
	if op == "and" or op == "or" or op == "??" then
		if L.block ~= 0 then jump(S.scJoin[node], node) end
		startBlock(S.scJoin[node])
		valueOf[node] = S.scResult[node]
		return
	end
	local opId = tree:intern(op)
	note(tree, opId)
	if op == "==" or op == "~=" or op == "<" or op == ">" or op == "<=" or op == ">=" then
		instruction = emit.emit(ops.OP_COMPARE, dst, opId, valueOf[left], valueOf[right], node)
	else
		instruction = emit.emit(ops.OP_ARITH, dst, opId, valueOf[left], valueOf[right], node)
	end
	emit.nodeInstr(node, instruction)
end

---@param node integer
---@return nil
local function emitTernary(node)
	local result = S.ternResult[node]
	if L.block ~= 0 then jump(S.ternJoin[node], node) end
	startBlock(S.ternJoin[node])
	valueOf[node] = result
end

---@type fun(slot: integer, valueNode: integer, position: integer): nil
local rememberAlias

---@param node integer
---@return nil
local function emitLocal(node)
	local count = listLen2(C_A,node)
	local nilValue = 0
	for index = 1, count do
		local decl = listAt2(C_A,node, index)
		local row = tree.declarations[decl]
		local slot = state.slotOf(decl)
		local valueNode = row.value
		local position = row.valuePosition
		if position == 0 then position = 1 end
		local value = 0
		if valueNode ~= 0 then
			-- A declarator past the first is a value only when the expression can give more than
			-- one: `local a, b = f()` expands, while `local a, b = 1` leaves b nil.
			if position <= 1 or isMultiValue(valueNode) then
				value = valueForPosition(valueNode, position)
			end
		end
		if value == 0 then
			if nilValue == 0 then
				nilValue = newTemp()
				local constant = emit.constant(ops.K_NIL, 0, 0, 0)
				emit.emit(ops.OP_CONST, nilValue, constant, 0, 0, 0)
			end
			value = nilValue
		end
		bindingFor(decl, node, false)
		state.setAliasOf(slot, 0)
		emit.emit(ops.OP_SETLOCAL, 0, slot, value, 0, node)
		invalidateFieldRefs(slot, 0, node)
		state.setLocalTable(slot, valueNode ~= 0 and nodeKind(valueNode) == K.table)
		if valueNode ~= 0 and position <= 1 then rememberAlias(slot, valueNode, position) end
	end
end

---@param slot integer
---@param valueNode integer
---@param position integer
---@return nil
rememberAlias = function(slot, valueNode, position)
	if position > 1 or valueNode == 0 then
		state.setAliasOf(slot, 0)
		return
	end
	local trueStart, trueLength = conditions.aliasFactsFor(valueNode, true)
	local falseStart, falseLength = conditions.aliasFactsFor(valueNode, false)
	if trueLength == 0 and falseLength == 0 and not conditions.isLengthValue(valueNode) then
		state.setAliasOf(slot, 0)
		return
	end
	local alias = emit.addAlias(slot, valueNode, L.instrCount, trueStart, trueLength,
		falseStart, falseLength)
	state.setAliasOf(slot, alias)
end

--- The value a target position reads. Called for every target before any store of a parallel
--- assignment, so `l, r = r, l` reads both old values rather than a value already overwritten.
---@param node integer
---@param index integer
---@return integer value
---@return integer valueNode
---@return integer position
local function targetValue(node, index)
	local valueNode = listAt2(C_E,node, index)
	local position = listAt2(C_F,node, index)
	if position == 0 then position = 1 end
	local value = 0
	if valueNode ~= 0 then value = valueForPosition(valueNode, position) end
	if value == 0 then
		value = newTemp()
		local constant = emit.constant(ops.K_NIL, 0, 0, 0)
		emit.emit(ops.OP_CONST, value, constant, 0, 0, 0)
	end
	return value, valueNode, position
end

---@param node integer
---@param index integer
---@param value integer
---@param valueNode integer
---@param position integer
---@return nil
local function storeTarget(node, index, value, valueNode, position)
	local target = listAt2(C_C,node, index)
	local targetKind = nodeKind(target)
	if targetKind == K.prefix then
		local name = nodeSlot(target, C.a)
		if name ~= 0 then writeName(name, target, value) end
	elseif targetKind == K.index then
		local base = S.targetBase[target]
		local key = S.targetKey[target]
		local field = fieldNameId(target)
		if field ~= 0 then
			emit.emit(ops.OP_SETFIELD, 0, base, field, value, node)
			local refSlot, refField, refUsable = conditions.refOf(target)
			if refUsable then invalidateFieldRefs(refSlot, refField, node) end
		else
			local instruction = emit.emit(ops.OP_SETINDEX, 0, base, key, value, node)
			conditions.pseudoOf(target)
			local refSlot, refField, refUsable = conditions.refOf(target)
			if refUsable and invalidateFieldRefs(refSlot, refField, node) then
				emit.orInstrFlag(instruction, ops.INSTR_INDEX_WRITE)
			end
		end
	end
	if targetKind == K.prefix and position <= 1 then
		local name = nodeSlot(target, C.a)
		if name ~= 0 then
			local declaration = binder.resolveNode(bindingIndex, target)
			if declaration ~= 0 then
				local slot = state.slotOf(declaration)
				if slot ~= 0 and valueNode ~= 0 then rememberAlias(slot, valueNode, position) end
			end
		end
	end
end

--- One target of a plain `=` assignment: the value at its position, then the store.
---@param node integer
---@param index integer
---@return nil
local function assignTarget(node, index)
	local value, valueNode, position = targetValue(node, index)
	storeTarget(node, index, value, valueNode, position)
end

---@param node integer
---@return nil
local function emitAssignment(node)
	local op = nodeOp(node) or "="
	if op == "=" then
		local targetCount = listLen2(C_C,node)
		if targetCount < 0 then targetCount = 0 end
		if targetCount == 1 then
			assignTarget(node, 1)
			return
		end
		-- Lua evaluates every right-hand side before any store: keep the values in target order
		-- and store them in a second pass.
				---@type integer[]
		local values = {}
		---@type integer[]
		local valueNodes = {}
		---@type integer[]
		local positions = {}
		for index = 1, targetCount do
			values[index], valueNodes[index], positions[index] = targetValue(node, index)
		end
		for index = 1, targetCount do
			storeTarget(node, index, assert(values[index]), assert(valueNodes[index]),
				assert(positions[index]))
		end
		return
	end
	local target = nodeSlot(node, C.a)
	local targetKind = nodeKind(target)
	-- A broken assignment recovered from a malformed line (`a() ~= b` parsed with an `=` operator)
	-- has no writable target and therefore no slot holding the old value. Emitting the operator
	-- with an empty operand would hand the checker a slot 0 it cannot read.
	if targetKind ~= K.prefix and targetKind ~= K.index then return end
	local valueNode = nodeSlot(node, C.b)
	local base = 0
	local key = 0
	local field = 0
	if nodeKind(target) == K.index then
		base = S.targetBase[target]
		key = S.targetKey[target]
		field = fieldNameId(target)
	end
	local readSlot = S.targetRead[target]
	if readSlot == 0 and nodeKind(target) == K.prefix then
		readSlot = newTemp()
		readName(nodeSlot(target, C.a), target, readSlot)
	end
	local value = valueOf[valueNode]
	local result = newTemp()
	local baseOp = op
	if op == "&&=" then baseOp = "and" elseif op == "||=" then baseOp = "or" end
	baseOp = baseOp:gsub("=$", "")
	if baseOp == "!" then baseOp = "not" end
	local opId = tree:intern(baseOp)
	note(tree, opId)
	emit.emit(ops.OP_ARITH, result, opId, readSlot, value, node)
	if nodeKind(target) == K.prefix then
		writeName(nodeSlot(target, C.a), target, result)
	elseif field ~= 0 then
		emit.emit(ops.OP_SETFIELD, 0, base, field, result, node)
		local refSlot, refField, refUsable = conditions.refOf(target)
		if refUsable then invalidateFieldRefs(refSlot, refField, node) end
	else
		local instruction = emit.emit(ops.OP_SETINDEX, 0, base, key, result, node)
		conditions.pseudoOf(target)
		local refSlot, refField, refUsable = conditions.refOf(target)
		if refUsable and invalidateFieldRefs(refSlot, refField, node) then
			emit.orInstrFlag(instruction, ops.INSTR_INDEX_WRITE)
		end
	end
end

---@param node integer
---@return nil
local function emitReturn(node)
	local count = listLen2(C_CHILD,node)
	if count < 0 then count = 0 end
	local start = emit.listStart()
	local multi = false
	for index = 1, count do
		local value = listAt2(C_CHILD,node, index)
		if isVararg(value) then
			emit.listPush(ops.ENTRY_VARARG)
		elseif index == count and S.multiWant[value] == 0 and isMultiValue(value) then
			emit.listPush(ops.ENTRY_MULTI | valueOf[value])
			multi = true
		else
			emit.listPush(valueOf[value])
		end
	end
	local list = count > 0 and emit.listCommit(start) or 0
	local instruction = emit.emit(ops.OP_RETURN, 0, list, 0, multi and 1 or 0, node)
	endNoEdge(instruction)
end

---@param node integer
---@return nil
local function emitBreak(node)
	local top = S.loopTop
	if top == 0 then
		endNoEdge(0)
		return
	end
	local keyword = nodeKeyword(node)
	if keyword == "continue" then
		jumpKind(ops.EK_JUMP, S.loopContinue[top], node)
	else
		jumpKind(ops.EK_BREAK, S.loopExit[top], node)
	end
end

---@param node integer
---@return nil
local function emitGoto(node)
	ensureBlock()
	local instruction = emit.emit(ops.OP_JUMP, 0, 0, 0, 0, node)
	local from = L.block
	emit.endBlock(from, instruction)
	L.block = 0
	local name = nodeNameId(node)
	local known = scan.labels[name] --[[@as integer?]]
	if known then
		emit.setA(instruction, known)
		if known <= from then
			columns.blockFlags[known] = columns.blockFlags[known] | ops.BLOCK_LOOP_HEADER
		end
		emit.addEdge(from, known, ops.EK_JUMP, 0, 0, instruction)
		return
	end
	local index = scan.gotoCount + 1
	scan.gotoCount = index
	scan.gotos[index] = { name = name, instruction = instruction, block = from }
end

---@param node integer
---@return nil
local function emitLabel(node)
	local name = nodeNameId(node)
	ensureBlock()
	local block = L.block
	if L.instrCount >= columns.blockFirst[block] and columns.blockFirst[block] ~= 0 then
		local nextBlock = emit.newBlock()
		jump(nextBlock, node)
		startBlock(nextBlock)
		block = nextBlock
	end
	scan.labels[name] = block
	local index = scan.gotoCount
	while index >= 1 do
		local pending = scan.gotos[index]
		if pending.name == name then
			emit.setA(pending.instruction, block)
			emit.addEdge(pending.block, block, ops.EK_JUMP, 0, 0, pending.instruction)
			scan.gotos[index] = scan.gotos[scan.gotoCount]
			scan.gotoCount = scan.gotoCount - 1
		end
		index = index - 1
	end
end

---@type fun(node: integer)
local emitIf, emitWhile, emitRepeat, emitFor

---@param node integer
---@param kind integer
---@return nil
local function emitNodeCommon(node, kind)
	if S.skipNode[node] ~= 0 then return end
	if kind == K.string or kind == K.number or kind == K.literal then
		if kind == K.literal and nodeText(node) == "..." and S.skipNode[node] ~= 0 then
			valueOf[node] = 0
			return
		end
		if kind == K.literal and nodeText(node) == "..." then
			local dst = forced[node]
			if dst == 0 then dst = newTemp() end
			valueOf[node] = dst
			local want = S.multiWant[node]
			local instruction = emit.emit(ops.OP_VARARG, dst, 0, 0, want >= 0 and want or 1, node)
			emit.nodeInstr(node, instruction)
			return
		end
		emitConstant(node)
		return
	end
	if kind == K.prefix then
		emitPrefix(node)
		return
	end
	if kind == K.index then
		emitIndex(node)
		return
	end
	if kind == K.call then
		emitCall(node)
		return
	end
	if kind == K.table then
		emitTable(node)
		return
	end
	if kind == K["function"] then
		emitClosure(node)
		return
	end
	if kind == K.unary then
		emitUnary(node)
		return
	end
	if kind == K.binary then
		emitBinary(node)
		return
	end
	if kind == K.ternary then
		emitTernary(node)
		return
	end
	if kind == K.localName or kind == K.const then
		emitLocal(node)
		return
	end
	if kind == K.assignment then
		emitAssignment(node)
		return
	end
	if kind == K.returnStmt then
		emitReturn(node)
		return
	end
	if kind == K["if"] then
		emitIf(node)
		return
	end
	if kind == K["while"] then
		emitWhile(node)
		return
	end
	if kind == K["repeat"] then
		emitRepeat(node)
		return
	end
	if kind == K.forLoop then
		emitFor(node)
		return
	end
	if kind == K.doBlock then
		closeScope()
		return
	end
	if kind == K.breakStmt then
		emitBreak(node)
		return
	end
	if kind == K.gotoStmt then
		emitGoto(node)
		return
	end
	if kind == K.label then
		emitLabel(node)
		return
	end
end


--- If blocks: [body0, cond1, body1, ..., else, exit].
---@param node integer
---@return integer
local function createIfBlocks(node)
	local elseIfCount = __elseIfCount(node)
	local hasElse = nodeSlot(node, C_F) ~= 0
	local count = 1 + elseIfCount * 2 + (hasElse and 1 or 0) + 1
	while S.ifBlockTop + count > S.ifBlockCapacity do
		local size = S.ifBlockCapacity * 2
		local fresh = ffi.new("int32_t[?]", size)
		ffi.copy(fresh, S.ifBlocks, S.ifBlockCapacity * 4)
		S.ifBlocks, S.ifBlockCapacity = fresh, size
	end
	local base = S.ifBlockTop + 1
	S.ifBlockTop = base + count - 1
	local at = base
	S.ifBlocks[at] = 0
	for index = 1, 1 + elseIfCount * 2 do
		S.ifBlocks[at] = emit.newBlock()
		at = at + 1
	end
	if hasElse then S.ifBlocks[at] = emit.newBlock(); at = at + 1 end
	S.ifBlocks[at] = emit.newBlock()
	S.ifBase[node] = base
	return count
end

---@param node integer
---@param arm integer
---@return integer
local function ifBodyBlock(node, arm)
	local base = S.ifBase[node]
	if arm == 0 then return S.ifBlocks[base] end
	return S.ifBlocks[base + arm * 2]
end

---@param node integer
---@param arm integer
---@return integer
local function ifCondBlock(node, arm)
	return S.ifBlocks[S.ifBase[node] + arm * 2 - 1]
end

---@param node integer
---@return integer
local function ifElseBlock(node)
	local elseIfCount = __elseIfCount(node)
	return S.ifBlocks[S.ifBase[node] + elseIfCount * 2 + 1]
end

---@param node integer
---@return integer
local function ifExitBlock(node)
	local elseIfCount = __elseIfCount(node)
	local hasElse = nodeSlot(node, C_F) ~= 0
	return S.ifBlocks[S.ifBase[node] + elseIfCount * 2 + (hasElse and 2 or 1)]
end

---@param node integer
---@param arm integer
---@return integer
local function ifNextBlock(node, arm)
	local elseIfCount = __elseIfCount(node)
	local hasElse = nodeSlot(node, C_F) ~= 0
	if arm < elseIfCount then return ifCondBlock(node, arm + 1) end
	if hasElse then return ifElseBlock(node) end
	return ifExitBlock(node)
end

---@param node integer
---@param arm integer
---@return integer
local function ifConditionNode(node, arm)
	if arm == 0 then return nodeSlot(node, C.a) end
	return __elseIfCondition(node, arm)
end

---@param node integer
---@return nil
function emitIf(node)
	if S.skipNode[node] == 0 then state.aliasFrameEnd(L.block ~= 0) end
	if L.block ~= 0 then jump(ifExitBlock(node), node) end
	closeScope()
	local exit = ifExitBlock(node)
	-- An empty `else` has no event of its own (it has no first statement to carry one), so its
	-- block opens here: the last arm's false edge enters it and its span answers the arm's own
	-- reachability, which the exit block's does not when another arm falls through.
	local hasElse = nodeSlot(node, C_F) ~= 0
	if hasElse and sliceLengths[nodeSlot(node, C.e)] == 0 then
		local previous = __elseIfCount(node) > 0
			and tree:elseIfBodyStop(node, __elseIfCount(node)) or tree:thenStop(node)
		local from = (previous or tree:stop(ifConditionNode(node, 0))) + 1
		local spanStart, spanStop = tree:elseStart(node), tree:elseStop(node)
		if spanStart ~= nil and from < spanStart then spanStart = from end
		startBlock(ifElseBlock(node), spanStart, spanStop)
		jump(exit, node)
	end
	startBlock(exit)
end

---@param node integer
---@return nil
function emitWhile(node)
	if S.skipNode[node] == 0 then state.aliasFrameEnd(true) end
	local entry = S.loopEntry[node]
	if L.block ~= 0 then jump(S.loopHead[entry], node) end
	S.loopTop = S.loopTop - 1
	closeScope()
	startBlock(S.loopExit[entry])
end

---@param node integer
---@return nil
function emitRepeat(node)
	if S.skipNode[node] == 0 then state.aliasFrameEnd(true) end
	local entry = S.loopEntry[node]
	local exit = S.loopExit[entry]
	S.loopTop = S.loopTop - 1
	closeScope()
	startBlock(exit)
end

---@param node integer
---@return nil
function emitFor(node)
	if S.skipNode[node] == 0 then state.aliasFrameEnd(true) end
	local entry = S.loopEntry[node]
	local numeric = nodeIs(node, F.NUMERIC)
	local exit = S.loopExit[entry]
	if numeric then
		local step = S.loopBody[entry]
		local body = S.loopHead[entry]
		if L.block ~= 0 then jump(step, node) end
		startBlock(step)
		local control = S.loopControl[node]
		local base = S.loopInternal[node]
		branch(ops.OP_FORSTEP, 0, control, base + 1, base + 2, node, body, exit, 0, 0, 0, 0)
	else
		local latch = S.loopBody[entry]
		local header = S.loopHead[entry]
		if L.block ~= 0 then jump(latch, node) end
		startBlock(latch)
		local base = S.loopInternal[node]
		emit.emit(ops.OP_MOVE, base + 2, S.loopControl[node], 0, 0, node)
		jump(header, node)
	end
	S.loopTop = S.loopTop - 1
	closeScope()
	startBlock(exit)
end


---@param kind integer
---@param arg integer
---@return nil
--- A value-context short-circuit chain whose left operand is itself `and`/`or` is lowered in
--- condition form: every leaf writes the outer result slot, and its true/false edge targets the
--- outer operator's blocks. The join then merges the paths with their own facts.
---@param node integer
---@param result integer
local function forceScLeaves(node, result)
	if not node or node == 0 then return end
	if nodeKind(node) == K.binary then
		local op = nodeOp(node)
		if op == "and" or op == "&&" or op == "or" or op == "||" then
			forceScLeaves(nodeSlot(node, C.b), result)
			forceScLeaves(nodeSlot(node, C.c), result)
			return
		end
	end
	forced[node] = result
end

---@param kind integer
---@param arg integer
local function onEvent(kind, arg)
	if kind == events.EV_STMT_START then
		resetTemps()
		-- A statement that starts a fresh block after `return`/`break` is the rest of the
		-- enclosing statement list: its span runs from this statement to the body's end.
		local fresh = L.block == 0
		ensureBlock()
		if fresh then setBlockSpan(L.block, nodeStart(arg), body.spanStop) end
		return
	end
	if kind == events.EV_FOR_VALUES then
		local node = arg
		local offset = node - lo
		local base = events.P.forInternal[events.P.forInternalStart[offset]]
		if nodeIs(node, F.NUMERIC) then
			local from = nodeSlot(node, C.a)
			local to = nodeSlot(node, C.b)
			local step = nodeSlot(node, C.c)
			if from ~= 0 then forced[from] = base end
			if to ~= 0 then forced[to] = base + 1 end
			if step ~= 0 then forced[step] = base + 2 end
		else
			local count = listLen2(C_D,node)
			for index = 1, count do
				if index <= 3 then forced[listAt2(C_D,node, index)] = base + index - 1 end
			end
		end
		return
	end
	if kind == events.EV_SELF then
		local node = arg
		local receiver = valueOf[nodeSlot(node, C.a)]
		local functionSlot = newTemp()
		local field = nodeFieldId(node)
		note(tree, field)
		emit.emit(ops.OP_SELF, functionSlot, receiver, field, receiver, node)
		S.selfFn[node] = functionSlot
		S.selfRecv[node] = receiver
		S.selfDone[node] = 1
		return
	end
	if kind == events.EV_COND_PREP then
		local node = arg
		local op = nodeOp(node)
		local left = nodeSlot(node, C.b)
		if S.condTrue[node] ~= 0 or S.condFalse[node] ~= 0 then
			local rightBlock = emit.newBlock()
			S.condRight[node] = rightBlock
			S.condNode[node] = 1
			if op == "and" or op == "&&" then
				S.condTrue[left] = rightBlock
				S.condFalse[left] = S.condFalse[node]
			else
				S.condTrue[left] = S.condTrue[node]
				S.condFalse[left] = rightBlock
			end
		elseif left ~= nil and left ~= 0 and nodeKind(left) == K.binary
			and (nodeOp(left) == "and" or nodeOp(left) == "&&"
				or nodeOp(left) == "or" or nodeOp(left) == "||") then
			-- Value context with an `and`/`or` chain on the left: lower that chain in condition
			-- form so its false (or true) paths reach the outer blocks directly with their facts,
			-- instead of materialising the chain and branching on a merged value.
			local result = forced[node]
			if result == 0 then result = newTemp() end
			local join = emit.newBlock()
			local rightBlock = emit.newBlock()
			S.scFlat[node] = 1
			S.scJoin[node] = join
			S.scResult[node] = result
			S.condRight[node] = rightBlock
			if op == "and" or op == "&&" then
				S.condTrue[left] = rightBlock
				S.condFalse[left] = join
			else
				S.condTrue[left] = join
				S.condFalse[left] = rightBlock
			end
			forceScLeaves(left, result)
		end
		return
	end
	if kind == events.EV_COND_NOT then
		local node = arg
		if S.condTrue[node] ~= 0 or S.condFalse[node] ~= 0 then
			local operand = nodeSlot(node, C.b)
			S.condNode[node] = 1
			S.condTrue[operand] = S.condFalse[node]
			S.condFalse[operand] = S.condTrue[node]
		end
		return
	end
	if kind == events.EV_SC_RIGHT then
		local node = arg
		local left = nodeSlot(node, C.b)
		local right = nodeSlot(node, C.c)
		if S.scFlat[node] ~= 0 then
			startBlock(S.condRight[node])
			forced[right] = S.scResult[node]
			return
		end
		if (S.condTrue[node] ~= 0 or S.condFalse[node] ~= 0) and S.condNode[node] ~= 0 then
			local rightBlock = S.condRight[node]
			S.condTrue[right] = S.condTrue[node]
			S.condFalse[right] = S.condFalse[node]
			startBlock(rightBlock)
			return
		end
		local result = forced[node]
		if result == 0 then result = newTemp() end
		forced[left] = 0
		local leftSlot = valueOf[left]
		local join = emit.newBlock()
		local rightBlock = emit.newBlock()
		S.scJoin[node] = join
		S.scResult[node] = result
		local op = nodeOp(node)
		local seed = emit.emit(ops.OP_MOVE, result, leftSlot, 0, 0, node)
		emit.orInstrFlag(seed, ops.INSTR_JOINSEED)
		local trueStart, trueLength = conditions.factsFor(left, true)
		local falseStart, falseLength = conditions.factsFor(left, false)
		if op == "and" or op == "&&" then
			-- The false edge carries the left operand's value into the join. Narrow that value
			-- slot: a string or number is never falsy, and a boolean keeps only `false`, so
			-- `x = flag and t` joins `false|t` rather than leaving the written `string`/`boolean`
			-- in the result.
			local heldStart, heldLength = conditions.truthinessOfSlot(result, false)
			local bothStart, bothLength = emit.concatFacts(heldStart, heldLength,
				falseStart, falseLength)
			branchSlot(result, node, rightBlock, join, trueStart, trueLength, bothStart, bothLength)
		elseif op == "or" or op == "||" then
			-- The true edge carries the left operand's value into the join, so it must narrow
			-- that value slot: `x = x or {}` then assigns truthy-x or the default.
			local heldStart, heldLength = conditions.truthinessOfSlot(result, true)
			local bothStart, bothLength = emit.concatFacts(heldStart, heldLength,
				trueStart, trueLength)
			branchSlot(result, node, join, rightBlock, bothStart, bothLength,
				falseStart, falseLength)
		else
			local nonNilStart, nonNilLength = conditions.nilFacts(left, true)
			local nilStart, nilLength = conditions.nilFacts(left, false)
			branchSlot(result, node, join, rightBlock, nonNilStart, nonNilLength, nilStart, nilLength)
		end
		forced[right] = result
		startBlock(rightBlock)
		return
	end
	if kind == events.EV_TERN_THEN then
		local node = arg
		local conditionNode = nodeSlot(node, C.a)
		local thenNode = nodeSlot(node, C.b)
		local elseNode = nodeSlot(node, C.c)
		local result = forced[node]
		if result == 0 then result = newTemp() end
		local thenBlock = emit.newBlock()
		local elseBlock = emit.newBlock()
		local join = emit.newBlock()
		S.ternJoin[node] = join
		S.ternResult[node] = result
		S.ternElse[node] = elseBlock
		local trueStart, trueLength = conditions.factsFor(conditionNode, true)
		local falseStart, falseLength = conditions.factsFor(conditionNode, false)
		branchSlot(valueOf[conditionNode], node, thenBlock, elseBlock, trueStart, trueLength,
			falseStart, falseLength)
		forced[thenNode] = result
		forced[elseNode] = result
		startBlock(thenBlock)
		return
	end
	if kind == events.EV_TERN_ELSE then
		local node = arg
		if L.block ~= 0 then jump(S.ternJoin[node], node) end
		startBlock(S.ternElse[node])
		return
	end
	if kind == events.EV_SC_SAFE then
		local node = arg
		local target = nodeSlot(node, C.a)
		local result = forced[node]
		if result == 0 then result = newTemp() end
		local join = emit.newBlock()
		local alive = emit.newBlock()
		S.safeJoin[node] = join
		S.safeResult[node] = result
		branchSlot(valueOf[target], node, alive, join, 0, 0, 0, 0)
		forced[node] = result
		startBlock(alive)
		return
	end
	if kind == events.EV_SKIP then
		scan.skipTo = arg
		return
	end
	if kind == events.EV_IF_COND then
		local node = arg
		if S.skipNode[node] == 0 then state.aliasFrameBegin() end
		if S.ifBase[node] == 0 then createIfBlocks(node) end
		local condition = ifConditionNode(node, 0)
		S.condTrue[condition] = ifBodyBlock(node, 0)
		S.condFalse[condition] = ifNextBlock(node, 0)
		return
	end
	if kind == events.EV_IF_BODY then
		local node = math.floor(arg / 256)
		local arm = arg - node * 256
		if arm == 0 and S.ifBase[node] == 0 then createIfBlocks(node) end
		openScope()
		-- From the end of the arm's header to the start of its closing token; an empty arm
		-- still owns the comments between them.
		local from = tree:stop(ifConditionNode(node, arm)) + 1
		local spanStart, spanStop
		if arm == 0 then
			spanStart, spanStop = tree:thenStart(node), tree:thenStop(node)
		else
			spanStart, spanStop = tree:elseIfBodyStart(node, arm), tree:elseIfBodyStop(node, arm)
		end
		if spanStart ~= nil and from < spanStart then spanStart = from end
		startBlock(ifBodyBlock(node, arm), spanStart, spanStop)
		return
	end
	if kind == events.EV_IF_ARM then
		local node = math.floor(arg / 256)
		local arm = arg - node * 256
		if S.skipNode[node] == 0 then state.aliasFrameArm(L.block ~= 0) end
		if L.block ~= 0 then jump(ifExitBlock(node), node) end
		closeScope()
		startBlock(ifCondBlock(node, arm))
		local condition = ifConditionNode(node, arm)
		S.condTrue[condition] = ifBodyBlock(node, arm)
		S.condFalse[condition] = ifNextBlock(node, arm)
		return
	end
	if kind == events.EV_IF_ELSE then
		local node = math.floor(arg / 256)
		if S.skipNode[node] == 0 then state.aliasFrameArm(L.block ~= 0) end
		if L.block ~= 0 then jump(ifExitBlock(node), node) end
		closeScope()
		openScope()
		local previous = tree:elseIfCount(node) > 0
			and tree:elseIfBodyStop(node, tree:elseIfCount(node)) or tree:thenStop(node)
		local from = (previous or tree:stop(ifConditionNode(node, 0))) + 1
		local spanStart, spanStop = tree:elseStart(node), tree:elseStop(node)
		if spanStart ~= nil and from < spanStart then spanStart = from end
		startBlock(ifElseBlock(node), spanStart, spanStop)
		return
	end
	if kind == events.EV_LOOP_HEAD then
		local node = arg
		if S.skipNode[node] == 0 then state.aliasFrameBegin() end
		local loopKind = nodeKind(node)
		if loopKind == K["while"] then
			local header = emit.newBlock()
			local bodyBlock = emit.newBlock()
			local exit = emit.newBlock()
			jump(header, node)
			startBlock(header)
			S.loopEntry[node] = S.loopTop + 1
			S.loopTop = S.loopTop + 1
			local entry = S.loopTop
			state.ensureLoopScratch(entry)
			S.loopNode[entry] = node
			S.loopHead[entry] = header
			S.loopBody[entry] = bodyBlock
			S.loopExit[entry] = exit
			S.loopContinue[entry] = header
			S.loopControl[node] = 0
			local condition = nodeSlot(node, C.a)
			S.condTrue[condition] = bodyBlock
			S.condFalse[condition] = exit
			emit.addLoop(LOOP_WHILE, node, header, exit)
		else
			local bodyBlock = emit.newBlock()
			local condBlock = emit.newBlock()
			local exit = emit.newBlock()
			jump(bodyBlock, node)
			-- `repeat` is the header token; the body runs to the `until` keyword.
			startBlock(bodyBlock, tree:start(node) + 1, tree:bodyStop(node))
			openScope()
			S.loopEntry[node] = S.loopTop + 1
			S.loopTop = S.loopTop + 1
			local entry = S.loopTop
			state.ensureLoopScratch(entry)
			S.loopNode[entry] = node
			S.loopHead[entry] = bodyBlock
			S.loopBody[entry] = bodyBlock
			S.loopExit[entry] = exit
			S.loopContinue[entry] = condBlock
			S.loopCond[entry] = condBlock
			emit.addLoop(LOOP_REPEAT, node, bodyBlock, exit)
		end
		return
	end
	if kind == events.EV_LOOP_BODY then
		local node = arg
		local entry = S.loopEntry[node]
		openScope()
		local from = tree:stop(nodeSlot(node, C.a)) + 1
		local spanStart, spanStop = tree:bodyStart(node), tree:bodyStop(node)
		if spanStart ~= nil and from < spanStart then spanStart = from end
		startBlock(S.loopBody[entry], spanStart, spanStop)
		return
	end
	if kind == events.EV_REPEAT_COND then
		local node = arg
		local entry = S.loopEntry[node]
		local condBlock = S.loopCond[entry]
		if L.block ~= 0 then jump(condBlock, node) end
		startBlock(condBlock)
		local condition = nodeSlot(node, C.a)
		S.condTrue[condition] = S.loopExit[entry]
		S.condFalse[condition] = S.loopHead[entry]
		return
	end
	if kind == events.EV_FOR_BODY then
		local node = arg
		scan.startFor(node, true)
		return
	end
	if kind == events.EV_GFOR_BODY then
		local node = arg
		scan.startFor(node, false)
		return
	end
	if kind == events.EV_SCOPE_OPEN then
		openScope()
		return
	end
end

---@param node integer
---@param numeric boolean
---@return nil
local function startFor(node, numeric)
	local offset = node - lo
	local controlStart = events.P.forControlStart[offset]
	local internalStart = events.P.forInternalStart[offset]
	local controlCount = events.P.forControlCount[offset]
	local control = controlCount > 0 and events.P.forControl[controlStart] or 0
	local base = events.P.forInternal[internalStart]
	S.loopControl[node] = control
	S.loopInternal[node] = base
	local initBlock = numeric and emit.newBlock() or 0
	local bodyBlock = emit.newBlock()
	local stepBlock = emit.newBlock()
	local exit = emit.newBlock()
	if numeric then
		jump(initBlock, node)
		startBlock(initBlock)
		local stepNode = nodeSlot(node, C.c)
		if stepNode == 0 then
			local constant = emit.constant(ops.K_NUMBER, 1, 0, tree:stringId("1"))
			note(tree, tree:stringId("1"))
			emit.emit(ops.OP_CONST, base + 2, constant, 0, 0, node)
		end
		branch(ops.OP_FORINIT, control, base, base + 1, base + 2, node, bodyBlock, exit, 0, 0, 0, 0)
		emit.addLoop(LOOP_NUMERIC, node, bodyBlock, exit)
		S.loopEntry[node] = S.loopTop + 1
		S.loopTop = S.loopTop + 1
		local entry = S.loopTop
		state.ensureLoopScratch(entry)
		S.loopNode[entry] = node
		S.loopHead[entry] = bodyBlock
		S.loopBody[entry] = stepBlock
		S.loopExit[entry] = exit
		S.loopContinue[entry] = stepBlock
	else
		local count = listLen2(C_D,node)
		if count < 0 then count = 0 end
		local header = emit.newBlock()
		jump(header, node)
		startBlock(header)
		local multi = count > 0 and S.multiWant[listAt2(C_D,node, count)] >= 0
		if not multi then
			local nilConstant = emit.constant(ops.K_NIL, 0, 0, 0)
			for index = count + 1, 3 do
				emit.emit(ops.OP_CONST, base + index - 1, nilConstant, 0, 0, node)
			end
		end
		local listStart = emit.listStart()
		emit.listPush(base + 1)
		emit.listPush(base + 2)
		local list = emit.listCommit(listStart)
		local resultBase = events.P.forResultBase[offset]
		local resultSlot = events.P.forInternal[resultBase]
		local resultCount = events.P.forResultCount[offset]
		emit.emit(ops.OP_CALLM, resultSlot, base, list, resultCount * 4, node)
		for index = 1, controlCount do
			emit.emit(ops.OP_MOVE, events.P.forControl[controlStart + index - 1],
				resultSlot + index - 1, 0, 0, node)
		end
		local trueStart = emit.factTop() + 1
		emit.fact(ops.F_NONNIL, control, 0, 0, 0)
		local trueLength = 1
		-- `for k, v in next, t` yields existing keys, whose values cannot be nil.
		local firstIterator = count > 0 and listAt2(C_D, node, 1) or 0
		if firstIterator ~= 0 and nodeKind(firstIterator) == K.prefix
			and strings[nodeSlot(firstIterator, C_A)] == "next"
			and binder.resolveNode(bindingIndex, firstIterator) == 0 then
			for index = 2, controlCount do
				emit.fact(ops.F_NONNIL, events.P.forControl[controlStart + index - 1], 0, 0, 0)
				trueLength = trueLength + 1
			end
		end
		local falseStart = emit.factTop() + 1
		-- The exit edge means "the loop finished"; it must not narrow the control slot, which
		-- lowering may reuse for a local declared after the loop.
		emit.fact(ops.F_LOOPEXIT, control, 0, 0, 0)
		branch(ops.OP_GITER, 0, control, 0, 0, node, bodyBlock, exit, trueStart, trueLength, falseStart, 1)
		emit.addLoop(LOOP_GENERIC, node, header, exit)
		S.loopEntry[node] = S.loopTop + 1
		S.loopTop = S.loopTop + 1
		local entry = S.loopTop
		state.ensureLoopScratch(entry)
		S.loopNode[entry] = node
		S.loopHead[entry] = header
		S.loopBody[entry] = stepBlock
		S.loopExit[entry] = exit
		S.loopContinue[entry] = stepBlock
	end
	openScope()
	for index = 1, controlCount do
		local decl = listAt2(C_G,node, index)
		bindingFor(decl, node, false)
	end
	local lastHeader
	if numeric then
		lastHeader = nodeSlot(node, C.c)
		if lastHeader == 0 then lastHeader = nodeSlot(node, C.b) end
		if lastHeader == 0 then lastHeader = nodeSlot(node, C.a) end
	else
		local count = listLen2(C_D,node)
		if count < 0 then count = 0 end
		lastHeader = count > 0 and listAt2(C_D,node, count) or 0
	end
	local from = lastHeader ~= 0 and tree:stop(lastHeader) + 1 or tree:start(node) + 1
	local spanStart, spanStop = tree:bodyStart(node), tree:bodyStop(node)
	if spanStart ~= nil and from < spanStart then spanStart = from end
	startBlock(bodyBlock, spanStart, spanStop)
end

scan.startFor = startFor

--- If arm scopes are opened by the IF_BODY event and closed by the next arm or the if node.
---@param node integer
---@param kind integer
---@return nil
local function emitNode(node, kind)
	currentId = node
	local group = S.forced[node]
	if group ~= 0 then
		-- forced destination is consumed by the construct that set it
	end
	emitNodeCommon(node, kind)
	if (S.condTrue[node] ~= 0 or S.condFalse[node] ~= 0) and S.condNode[node] == 0
		and kind ~= K.localName and kind ~= K.const and kind ~= K.assignment
		and kind ~= K.returnStmt and kind ~= K["if"] and kind ~= K["while"]
		and kind ~= K["repeat"] and kind ~= K.forLoop and kind ~= K.doBlock
		and kind ~= K.breakStmt and kind ~= K.gotoStmt and kind ~= K.label then
		local value = valueOf[node]
		if value == 0 then
			value = newTemp()
			local constant = emit.constant(ops.K_NIL, 0, 0, 0)
			emit.emit(ops.OP_CONST, value, constant, 0, 0, node)
		end
		if tree:columnAt(node, C_KIND) == K.literal
			and tree:columnAt(node, C_A) == ast.STR["true"] then
			-- `while true do … end` has no false edge (a `break` still jumps out).
			jump(S.condTrue[node], node)
		else
			local trueStart, trueLength = conditions.factsFor(node, true)
			local falseStart, falseLength = conditions.factsFor(node, false)
			branchSlot(value, node, S.condTrue[node], S.condFalse[node], trueStart, trueLength,
				falseStart, falseLength)
		end
	end
end

---@param mainTree lye.Tree
---@param mainBody lye.lower.Body
---@param index lye.lower.BindingIndex
---@param start integer
---@param stop integer
---@param bodyFn integer
---@return nil
-- Drop the tree columns and the label table when no document is open.
---@return nil
---@return nil
function scan.release()
	tree = nil --[[@as lye.Tree]]
	body, columns, nodeColumns = nil --[[@as lye.lower.Body]], nil --[[@as lye.lower.Columns]], nil --[[@as ffi.array<ffi.int32_t>]]
	ids = nil --[[@as ffi.array<ffi.uint32_t>]]
	sliceHeads = nil --[[@as ffi.array<ffi.uint32_t>]]
	sliceLengths = nil --[[@as ffi.array<ffi.uint32_t>]]
	declarations = nil --[[@as ffi.array<lye_ast_decl>]]
	elseIfs = nil --[[@as ffi.array<lye_ast_else_if>]]
	fields = nil --[[@as ffi.array<lye_ast_field>]]
	mapEntries = nil --[[@as ffi.array<lye_ast_map_entry>]]
	strings = nil --[[@as string[] ]]
	numbers = nil --[[@as number[] ]]
	bindingIndex = 0 --[[@as lye.lower.BindingIndex]]
	lo, hi, fnNode = 0, 0, 0
	for name in pairs(scan.labels) do scan.labels[name] = nil end
	scan.gotoCount = 0
	scan.skipTo = 0
end

---@param mainTree lye.Tree
---@param mainBody lye.lower.Body
---@param index lye.lower.BindingIndex
---@param start integer
---@param stop integer
---@param bodyFn integer
---@return nil
function scan.run(mainTree, mainBody, index, start, stop, bodyFn)
	tree, body, bindingIndex, lo, hi, fnNode = mainTree, mainBody, index, start, stop, bodyFn
	for key in pairs(blockSpanStart) do blockSpanStart[key] = nil; blockSpanStop[key] = nil end
	state.fnNode = fnNode
	valueOf, forced = S.valueOf, S.forced
	columns = emit.columns()
	stride = ast.STRIDE
	nodeColumns = tree.columns
	ids, sliceHeads, sliceLengths = tree.ids, tree.sliceHeads, tree.sliceLengths
	strings, numbers = tree.strings, tree.values
	declarations, elseIfs, fields, mapEntries = tree.declarations, tree.elseIfs,
		tree.fields, tree.mapEntries
	for name in pairs(scan.labels) do scan.labels[name] = nil end
	scan.gotoCount = 0
	scan.skipTo = 0
	L.bindScopeTop = 0
	openScope()
	conditions.begin(tree, index)
	-- Parameters: binding rows and an entry live range.
	if fnNode ~= 0 then
		local count = listLen2(C_B,fnNode)
		for index2 = 1, count do
			local decl = listAt2(C_B,fnNode, index2)
			bindingFor(decl, fnNode, true)
		end
	end
	ensureBlock()
	local entryStart, entryStop = body.spanStart, body.spanStop
	if fnNode ~= 0 then
		entryStart = tree:bodyStart(fnNode) or entryStart
		entryStop = tree:bodyStop(fnNode) or entryStop
	end
	setBlockSpan(L.block, entryStart, entryStop)
	local id = start
	local skipNodes = tree --[[@as { platformSkipNodes: table<integer, boolean>? }]].platformSkipNodes
	while id <= hi do
		if skipNodes ~= nil and skipNodes[id] then
			id = id + 1
		else
			local offset = id - lo
			local event = events.P.evHead[offset]
			while event ~= 0 do
				onEvent(events.P.evKind[event], events.P.evArg[event])
				if scan.skipTo ~= 0 then break end
				event = events.P.evNext[event]
			end
			if scan.skipTo ~= 0 then
				id = scan.skipTo
				scan.skipTo = 0
			end
			if live(id) and not isFunctionBase(id) then
				emitNode(id, nodeKind(id))
			end
			id = id + 1
		end
	end
	-- The body's end: an arrow returns its expression, everything else returns nothing.
	if fnNode ~= 0 and nodeIs(fnNode, F.ARROW) then
		resetTemps()
		local expression = nodeSlot(fnNode, C.a)
		local startList = emit.listStart()
		if expression ~= 0 then emit.listPush(valueOf[expression]) else emit.listPush(0) end
		local list = emit.listCommit(startList)
		local instruction = emit.emit(ops.OP_RETURN, 0, list, 0, 0, fnNode)
		endNoEdge(instruction)
	else
		if L.block ~= 0 then
			local instruction = emit.emit(ops.OP_RETURN, 0, 0, 0, 0, fnNode)
			endNoEdge(instruction)
		end
	end
	closeScope()
	-- Every slot that never got an end stops at the last instruction.
	for slot = 1, L.slotCount do
		local startAt = columns.slotStart[slot]
		if startAt == 0 then columns.slotStart[slot] = 1 end
		if columns.slotStop[slot] < columns.slotStart[slot] then columns.slotStop[slot] = L.instrCount end
	end
	-- The lowering is done with this tree: the module state that helpers read as an upvalue would
	-- otherwise keep it (and every trace recorded against that upvalue) alive until the next body.
	conditions.release()
	scan.release()
end

return scan
