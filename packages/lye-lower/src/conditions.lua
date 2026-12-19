--[[
	Condition facts: the ranges an expression guarantees when it is true and when it is false.
	The facts are appended to the body's flat fact pool and referred to by (start, length); a
	branch edge takes the range of its side.

	`and` combines both true sides, `or` both false sides, and the other two directions keep
	only the facts both sides state. A field is expressed through one FIELDREF pseudo-slot per
	(base slot, field name), which also lets the checker narrow reads of that field.
]]

local ast = require("lye-parser.ast")
local ops = require("lye-lower.ops")
local emit = require("lye-lower.emit")
local state = require("lye-lower.state")
local note = state.note
local binder = require("lye-lower.binder")

local K, C = ast.KIND, ast.COLUMN

local conditions = {}

---@class lye.lower.FactsContext
---@field tree lye.Tree
---@field binding lye.lower.BindingIndex
---@field columns lye.lower.Columns
local context = {
	tree = nil --[[@as lye.Tree]],
	binding = nil --[[@as lye.lower.BindingIndex]],
	columns = nil --[[@as lye.lower.Columns]],
}

--- Drop the tree and column references a finished workspace kept alive.
---@return nil
function conditions.release()
	context.tree = nil --[[@as lye.Tree]]
	context.binding = nil --[[@as lye.lower.BindingIndex]]
	context.columns = nil --[[@as lye.lower.Columns]]
end

---@param tree lye.Tree
---@param binding lye.lower.BindingIndex
---@return nil
function conditions.begin(tree, binding)
	context.tree = tree
	context.binding = binding
	context.columns = emit.columns()
end

---@return integer
---@return integer
local function empty()
	return emit.factTop(), 0
end

---@param tree lye.Tree
---@param node integer
---@return boolean
local function isNilLiteral(tree, node)
	return tree:kind(node) == K.literal and tree:text(node) == "nil"
end

---@param tree lye.Tree
---@param node integer
---@return boolean
local function isLiteralValue(tree, node)
	local kind = tree:kind(node)
	if kind == K.string or kind == K.number then return true end
	if kind ~= K.literal then return false end
	local text = tree:text(node)
	return text == "true" or text == "false"
end


--- The sentinel that separates an index field from a named one.
local INDEX_TAG = 0x80000000

---@param node integer
---@param base integer local slot, or upvalue ordinal when `up`
---@param field integer
---@param up boolean? the base is an upvalue ordinal, not a body slot
---@return integer
local function pseudoSlot(node, base, field, up)
	local columns = context.columns
	local count = emit.fieldRefCount
	local fieldSlots = emit.fieldSlots
	local upFlag = up and ops.SLOT_FIELDUP or 0
	local index = field >= INDEX_TAG
	local flags = ops.SLOT_FIELDREF + upFlag + (index and ops.SLOT_INDEXREF or 0)
	for at = 1, count do
		local slot = fieldSlots[at]
		if columns.slotFieldBase[slot] == base
			and columns.slotFieldName[slot] == field
			and columns.slotFlags[slot] & (ops.SLOT_FIELDUP + ops.SLOT_INDEXREF)
				== (upFlag + (index and ops.SLOT_INDEXREF or 0)) then
			local instruction = emit.instrOf(node)
			if instruction ~= 0 then
				local op = columns.op[instruction]
				if op == ops.OP_GETFIELD or op == ops.OP_GETINDEX then
					columns.c[instruction] = slot
				end
			end
			return slot
		end
	end
	local slot = emit.newSlot(index and 0 or field, node, 0, flags, 0, base, field)
	if slot > emit.L.localHigh then emit.L.localHigh = slot end
	if not index then note(context.tree, field) end
	local instruction = emit.instrOf(node)
	if instruction ~= 0 then
		local op = columns.op[instruction]
		if op == ops.OP_GETFIELD or op == ops.OP_GETINDEX then
			columns.c[instruction] = slot
		end
	end
	return slot
end

--- The field name an index node reads, as a tree string id.
---@param node integer
---@return integer
local function indexField(node)
	local tree = context.tree
	local field = tree:fieldId(node)
	if field == 0 then
		local key = tree:slot(node, C.c)
		if key ~= 0 and tree:kind(key) == K.string then
			local text = tree:value(key)
			if type(text) == "string" then field = tree:stringId(text) end
		end
	end
	return field
end

--- The value a prefix node names, as a slot, 0 when it is not a usable local.
---@param node integer
---@return integer
local function prefixSlot(node)
	local tree = context.tree
	local name = tree:slot(node, C.a)
	if name == 0 then return 0 end
	local declaration = binder.resolveNode(context.binding, node)
	if declaration == 0 then return 0 end
	return state.slotOf(declaration)
end

--- The upvalue ordinal a prefix node reads, or 0 when it names a local of this body.
---@param node integer
---@return integer
local function prefixUpvalue(node)
	local declaration = binder.resolveNode(context.binding, node)
	if declaration == 0 then return 0 end
	local fnNode = state.fnNode or 0
	if fnNode == 0 then return 0 end
	local depth = binder.depthFor(context.binding, fnNode, declaration)
	if depth <= 0 then return 0 end
	return emit.upvalueFor(declaration, binder.declStart(context.binding, declaration), depth, false)
end
conditions.prefixUpvalue = prefixUpvalue

-- Index keys are compared by a stable tag in the same field column named fields use. A tag
-- with the high bit set is an index key, never a field name:
--   0x8xxxxxxx body-local key slot      0x9xxxxxxx upvalue key ordinal
--   0xAxxxxxxx number literal value     0xBxxxxxxx expression node id
---@param text string
---@return integer
local function keyHash(text)
	local hash = 0
	for index = 1, #text do
		hash = (hash * 131 + text:byte(index)) % 0x10000000
	end
	return hash
end

local pseudoOf

---@param value unknown
---@return integer
local function numberKeyTag(value)
	return 0xA0000000 + keyHash(tostring(value))
end

---@param node integer
---@return integer
local function prefixKeyTag(node)
	local slot = prefixSlot(node)
	if slot ~= 0 then return 0x80000000 + slot end
	local up = prefixUpvalue(node)
	if up ~= 0 then return 0x90000000 + up end
	return 0
end

---@param node integer
---@return integer
local function lengthKeyTag(node)
	local tree = context.tree
	local operand = tree:operand(node)
	if operand == nil or operand == 0 then return 0 end
	local kind = tree:kind(operand)
	if kind == K.prefix then
		local slot = prefixSlot(operand)
		if slot ~= 0 then return 0xC0000000 + slot end
		local up = prefixUpvalue(operand)
		if up ~= 0 then return 0xD0000000 + up end
		return 0
	elseif kind == K.index then
		local slot = pseudoOf(operand)
		if slot ~= 0 then return 0xE0000000 + (slot % 0x0FFFFFFF) end
	end
	return 0
end

---@param node integer
---@return integer
local function indexKeyTag(node)
	local tree = context.tree
	local key = tree:slot(node, C.c)
	if key == 0 then return 0 end
	local kind = tree:kind(key)
	if kind == K.prefix then
		return prefixKeyTag(key)
	elseif kind == K.unary and tree:op(key) == "#" then
		local tag = lengthKeyTag(key)
		if tag ~= 0 then return tag end
	elseif kind == K.number then
		return 0xA0000000 + keyHash(tostring(tree:value(key)))
	end
	return 0xB0000000 + (key % 0x10000000)
end
conditions.indexKeyTag = indexKeyTag

-- Reused per-level stacks: building a path must not allocate on the lowering path.
local levelNodes, levelFields = {}, {}

--- The pseudo-slot holding the value of a path expression (`a.b.c`), creating the chain when it
--- is absent. Each level is keyed by the pseudo-slot before it, so a fact about `a.b` and a read
--- of `a.b.c` resolve the same slots.
---@param node integer
---@return integer
pseudoOf = function(node)
	local tree = context.tree
	local kind = tree:kind(node)
	if kind == K.prefix then return 0 end
	if kind ~= K.index then return 0 end
	local levels = 0
	local current = node
	while levels < 8 do
		local held = tree:kind(current)
		if held == K.prefix then break end
		if held ~= K.index then return 0 end
		local field = indexField(current)
		if field == 0 then field = indexKeyTag(current) end
		local baseNode = tree:slot(current, C.a)
		if field == 0 or baseNode == 0 then return 0 end
		levels = levels + 1
		levelNodes[levels] = current
		levelFields[levels] = field
		current = baseNode
	end
	if tree:kind(current) ~= K.prefix then return 0 end
	local slot = prefixSlot(current)
	local up = false
	if slot == 0 then
		slot = prefixUpvalue(current)
		if slot == 0 then return 0 end
		up = true
	end
	-- The innermost index is the one whose base is the captured name, so it is the only level
	-- keyed by an upvalue ordinal; the levels wrapped around it are body pseudo-slots.
	for level = levels, 1, -1 do
		slot = pseudoSlot(assert(levelNodes[level]), slot, assert(levelFields[level]), up and level == levels)
	end
	return slot
end
conditions.pseudoOf = pseudoOf

--- The upvalue ordinal a name reads when it is a capture of an enclosing body's local, 0 when it
--- names no capture. A captured name has no slot in this body: a fact about it names the
--- upvalue, and the checker narrows `ctx.upCur` so every later read of the capture sees it.
---@param node integer a prefix node
---@return integer
local function captureOrdinal(node)
	local declaration = binder.resolveNode(context.binding, node)
	local fnNode = state.fnNode or 0
	if declaration == 0 or fnNode == 0 then return 0 end
	local depth = binder.depthFor(context.binding, fnNode, declaration)
	if depth <= 0 then return 0 end
	return emit.upvalueFor(declaration, binder.declStart(context.binding, declaration), depth, false)
end

--- The base slot and field a fact can be about. A path builds one pseudo-slot per level, so the
--- returned slot is the pseudo-slot of everything before the last field.
---@param node integer
---@return integer slot
---@return integer field
---@return boolean usable
---@return boolean up the slot is an upvalue ordinal, not a body slot
local function refOf(node)
	local tree = context.tree
	local kind = tree:kind(node)
	if kind == K.prefix then
		local slot = prefixSlot(node)
		if slot == 0 then return 0, 0, false, false end
		return slot, 0, true, false
	end
	if kind ~= K.index then return 0, 0, false, false end
	local field = indexField(node)
	if field == 0 then field = indexKeyTag(node) end
	if field == 0 then return 0, 0, false, false end
	local baseNode = tree:slot(node, C.a)
	if baseNode == 0 then return 0, 0, false, false end
	local slot, up = 0, false
	if tree:kind(baseNode) == K.prefix then
		slot = prefixSlot(baseNode)
		if slot == 0 then
			slot = prefixUpvalue(baseNode)
			up = slot ~= 0
		end
	else
		slot = pseudoOf(baseNode)
	end
	if slot == 0 then return 0, 0, false, false end
	return slot, field, true, up
end

conditions.refOf = refOf

--- The existing index pseudo-slot for a dynamic index read, 0 when no condition or write
--- created one. The read then attaches to the same path the fact narrows.
---@param node integer
---@return integer
function conditions.findIndexPseudo(node)
	local slot, field, usable, up = refOf(node)
	if not usable or field < INDEX_TAG then return 0 end
	local columns = context.columns
	local count = emit.fieldRefCount
	local fieldSlots = emit.fieldSlots
	local upFlag = up and ops.SLOT_FIELDUP or 0
	local wantFlags = ops.SLOT_FIELDUP + ops.SLOT_INDEXREF
	for at = 1, count do
		local pseudo = fieldSlots[at]
		if columns.slotFieldBase[pseudo] == slot
			and columns.slotFieldName[pseudo] == field
			and columns.slotFlags[pseudo] & wantFlags == upFlag + ops.SLOT_INDEXREF then
			return pseudo
		end
	end
	return 0
end

---@param node integer
---@param field integer
---@param kind integer
---@param value integer
---@param aux integer
---@return integer
---@return integer
local function rangeOf(node, field, kind, value, aux)
	local slot, refField, usable, up = refOf(node)
	if not usable then return empty() end
	if field ~= 0 then refField = field end
	local factSlot = slot
	if refField ~= 0 and (kind == ops.F_TRUTHY or kind == ops.F_FALSY) then
		factSlot = pseudoSlot(node, slot, refField, up)
		kind = kind == ops.F_TRUTHY and ops.F_FIELD_TRUTHY or ops.F_FIELD_FALSY
		refField = 0
	elseif refField ~= 0 and kind ~= ops.F_FIELDEQ and kind ~= ops.F_FIELDNE then
		factSlot = pseudoSlot(node, slot, refField, up)
		refField = 0
	end
	local start = emit.factTop() + 1
	emit.fact(kind, factSlot, refField, value, aux)
	if refField ~= 0 and (kind == ops.F_FIELDEQ or kind == ops.F_FIELDNE) then
		-- A literal comparison on a field also narrows the field itself: a `tag` that is a
		-- literal union keeps the compared literal on the true edge (and loses it on the false
		-- one), so a disjunction of comparisons joins into the union it proved.
		local pseudo = pseudoSlot(node, slot, refField, up)
		emit.fact(kind == ops.F_FIELDEQ and ops.F_EQLIT or ops.F_NELIT, pseudo, 0, value, aux)
		return start, 2
	end
	return start, 1
end

---@param node integer
---@param wantNonNil boolean
---@return integer
---@return integer
local function nilFacts(node, wantNonNil)
	return rangeOf(node, 0, wantNonNil and ops.F_NONNIL or ops.F_NIL, 0, 0)
end
conditions.nilFacts = nilFacts

--- A truthiness fact about a value slot rather than a named expression. The value form of `or`
--- keeps its left operand in a temporary, so narrowing that temporary is what makes the value
--- that flows into the join non-nil.
---@param slot integer
---@param wantTruthy boolean
---@return integer
---@return integer
function conditions.truthinessOfSlot(slot, wantTruthy)
	if slot == 0 then return empty() end
	local start = emit.factTop() + 1
	emit.fact(wantTruthy and ops.F_TRUTHY or ops.F_FALSY, slot, 0, 0, 0)
	return start, 1
end

---@param node integer
---@return integer
local function literalConstant(node)
	local tree = context.tree
	local kind = tree:kind(node)
	if kind == K.string then
		local value = tree:value(node)
		local text = type(value) == "string" and value or ""
		local id = tree:stringId(text)
		note(tree, id)
		return emit.constant(ops.K_STRING, 0, id, 0)
	end
	if kind == K.number then
		local value = tree:value(node)
		local text = tree:text(node) or ""
		local id = tree:stringId(text)
		note(tree, id)
		if type(value) == "number" then
			return emit.constant(ops.K_NUMBER, value, 0, id)
		end
		return emit.constant(ops.K_RAW, 0, 0, id)
	end
	local text = tree:text(node)
	if text == "true" then return emit.constant(ops.K_TRUE, 0, 0, 0) end
	if text == "false" then return emit.constant(ops.K_FALSE, 0, 0, 0) end
	return 0
end

---@param node integer
---@return boolean
local function isTypeCall(node)
	local tree = context.tree
	if tree:kind(node) ~= K.call then return false end
	if tree:calleeId(node) ~= ast.STR.type then return false end
	local target = tree:slot(node, C.a)
	return target ~= 0 and binder.resolveNode(context.binding, target) == 0
end

--- `getmetatable(v)` with the global function, not a local that shadows it.
---@param node integer
---@return boolean
local function isGetmetatableCall(node)
	local tree = context.tree
	if tree:kind(node) ~= K.call then return false end
	if tree:calleeId(node) ~= ast.STR.getmetatable then return false end
	local target = tree:slot(node, C.a)
	return target ~= 0 and binder.resolveNode(context.binding, target) == 0
end

---@param node integer
---@return integer platformField
---@return integer literalString
local function platformOf(node)
	local tree = context.tree
	local kind = tree:kind(node)
	if kind ~= K.index then return 0, 0 end
	local base = tree:slot(node, C.a)
	if base == 0 or tree:kind(base) ~= K.prefix then return 0, 0 end
	local name = tree:slot(base, C.a)
	if name == 0 then return 0, 0 end
	local text = tree:string(name)
	if text ~= "jit" and text ~= "ffi" then return 0, 0 end
	if binder.resolveNode(context.binding, base) ~= 0 then return 0, 0 end
	local field = tree:fieldId(node)
	local fieldText = tree:string(field)
	if fieldText ~= "os" and fieldText ~= "arch" then return 0, 0 end
	return field, 0
end

local MAX_INDEX_BOUND = 64

--- A numeric literal's value in a branch expression.
---@param node integer
---@return number?
local function numberValue(node)
	local tree = context.tree
	if tree:kind(node) ~= K.number then return nil end
	local value = tree:value(node)
	return type(value) == "number" and value or tonumber(value)
end

--- The `#expr` a branch expression denotes, following a local initialised to a length
--- (`local count = #cells`). The alias rows live in the lowering state and are rewritten when
--- the local is written, so this resolves the value the guard actually compares.
---@param node integer
---@param depth integer?
---@return integer
local function lengthNode(node, depth)
	depth = depth or 0
	if node == 0 or depth > 8 then return 0 end
	local tree = context.tree
	local kind = tree:kind(node)
	if kind == K.unary and tree:op(node) == "#" then
		local operand = tree:operand(node)
		if operand == nil or operand == 0 then return 0 end
		local operandKind = tree:kind(operand)
		if operandKind == K.prefix or operandKind == K.index then return node end
		return 0
	end
	if kind == K.prefix then
		local slot = prefixSlot(node)
		if slot ~= 0 then
			local alias = state.aliasOf(slot)
			local init = alias ~= 0 and context.columns.aliasNode[alias] or 0
			if init ~= 0 then return lengthNode(init, depth + 1) end
		end
	end
	return 0
end

---@param node integer
---@return boolean
function conditions.isLengthValue(node)
	return lengthNode(node, 0) ~= 0
end

--- The base a `#expr` measures: a body slot or upvalue ordinal and its pseudo path slot.
---@param lengthExpr integer the `#...` unary node
---@return integer baseSlot
---@return boolean up
local function lengthBase(lengthExpr)
	local tree = context.tree
	local operand = tree:operand(lengthExpr)
	if operand == nil or operand == 0 then return 0, false end
	local kind = tree:kind(operand)
	if kind == K.prefix then
		local slot = prefixSlot(operand)
		if slot ~= 0 then return slot, false end
		local up = prefixUpvalue(operand)
		if up ~= 0 then return up, true end
		return 0, false
	elseif kind == K.index then
		local slot = pseudoOf(operand)
		if slot ~= 0 then return slot, false end
	end
	return 0, false
end

--- Emit non-nil facts for positions 1..minCount of a length-measured table, plus its last
--- position (`t[#t]`) when a lower bound proves the length positive.
---@param conditionNode integer
---@param lengthExpr integer
---@param minCount integer
---@param includeLast boolean
---@return integer count
local function appendIndexFacts(conditionNode, lengthExpr, minCount, includeLast)
	if minCount <= 0 then return 0 end
	local baseSlot, up = lengthBase(lengthExpr)
	if baseSlot == 0 then return 0 end
	local start = emit.factTop() + 1
	local limit = minCount
	if limit > MAX_INDEX_BOUND then limit = MAX_INDEX_BOUND end
	for position = 1, limit do
		local pseudo = pseudoSlot(conditionNode, baseSlot, numberKeyTag(position), up)
		emit.fact(ops.F_NONNIL, pseudo, 0, 0, 0)
	end
	if includeLast then
		local keyTag = lengthKeyTag(lengthExpr)
		if keyTag ~= 0 then
			local pseudo = pseudoSlot(conditionNode, baseSlot, keyTag, up)
			emit.fact(ops.F_NONNIL, pseudo, 0, 0, 0)
		end
	end
	return emit.factTop() - start + 1
end

--- Relational bounds that prove an index is in range: `i <= #t` proves `t[i]`, and a length
--- compared against a positive literal proves positions `1..n` (including via a local length
--- alias). Only the true edge states the bound.
---@param node integer
---@param wantTruthy boolean
---@return integer
---@return integer
local function boundFacts(node, wantTruthy)
	if not wantTruthy then return empty() end
	local tree = context.tree
	local op = tree:op(node) or ""
	if op ~= "<" and op ~= "<=" and op ~= ">" and op ~= ">=" then return empty() end
	local left = tree:slot(node, C.b)
	local right = tree:slot(node, C.c)
	if left == 0 or right == 0 then return empty() end
	local leftLength = lengthNode(left)
	local rightLength = lengthNode(right)
	local leftValue = numberValue(left)
	local rightValue = numberValue(right)
	-- `#t >= n`, `#t > n`, `n <= #t`, `n < #t`: length at least n (or n + 1).
	local lengthExpr, minCount = 0, nil
	if leftLength ~= 0 and rightValue ~= nil then
		if op == ">=" then minCount = math.ceil(rightValue)
		elseif op == ">" then minCount = math.floor(rightValue) + 1 end
		if minCount ~= nil and minCount > 0 then lengthExpr = leftLength end
	elseif rightLength ~= 0 and leftValue ~= nil then
		if op == "<=" then minCount = math.ceil(leftValue)
		elseif op == "<" then minCount = math.floor(leftValue) + 1 end
		if minCount ~= nil and minCount > 0 then lengthExpr = rightLength end
	end
	if lengthExpr ~= 0 and minCount ~= nil then
		local start = emit.factTop() + 1
		local count = appendIndexFacts(node, lengthExpr, minCount, true)
		if count > 0 then return start, count end
		return empty()
	end
	local len, keyNode = 0, 0
	-- `i <= #t` / `i < #t` and the reversed `#t >= i` / `#t > i`.
	if (op == "<=" or op == "<") and tree:kind(left) == K.prefix then
		if rightLength ~= 0 then len, keyNode = rightLength, left end
	elseif (op == ">=" or op == ">") and tree:kind(right) == K.prefix then
		if leftLength ~= 0 then len, keyNode = leftLength, right end
	end
	if len ~= 0 then
		local baseSlot, up = lengthBase(len)
		local keyTag = prefixKeyTag(keyNode)
		if baseSlot ~= 0 and keyTag ~= 0 then
			local pseudo = pseudoSlot(node, baseSlot, keyTag, up)
			local start = emit.factTop() + 1
			emit.fact(ops.F_NONNIL, pseudo, 0, 0, 0)
			return start, 1
		end
		return empty()
	end
	return empty()
end

--- `count == n` or `#t == n` proves positions 1..n exist on the equal edge.
---@param node integer
---@param wantTruthy boolean
---@return integer
---@return integer
local function lengthEqualityFacts(node, wantTruthy)
	local tree = context.tree
	local op = tree:op(node) or ""
	if op == "!=" then op = "~=" end
	if op ~= "==" and op ~= "~=" then return empty() end
	local equalTruth = (op == "==") == wantTruthy
	local left = tree:slot(node, C.b)
	local right = tree:slot(node, C.c)
	if left == 0 or right == 0 then return empty() end
	local lengthExpr = lengthNode(left)
	local value = numberValue(right)
	if lengthExpr == 0 or value == nil then
		lengthExpr = lengthNode(right)
		value = numberValue(left)
	end
	if lengthExpr == 0 or value == nil or value ~= math.floor(value) then
		return empty()
	end
	if value == 0 then
		-- A length is never negative: `#t ~= 0` (or the false edge of `#t == 0`) proves `#t >= 1`.
		if equalTruth then return empty() end
		local start = emit.factTop() + 1
		local count = appendIndexFacts(node, lengthExpr, 1, true)
		if count == 0 then return empty() end
		return start, count
	end
	if not equalTruth then return empty() end
	if value < 0 then return empty() end
	local start = emit.factTop() + 1
	local count = appendIndexFacts(node, lengthExpr, value, true)
	if count == 0 then return empty() end
	return start, count
end

---@param node integer
---@param wantTruthy boolean
---@return integer
---@return integer
local function compareFacts(node, wantTruthy)
	local tree = context.tree
	local op = tree:op(node) or ""
	if op == "!=" then op = "~=" end
	if op ~= "==" and op ~= "~=" then return empty() end
	local left = tree:slot(node, C.b)
	local right = tree:slot(node, C.c)
	if left == 0 or right == 0 then return empty() end
	local isEqual = op == "=="
	local equalTruth = isEqual == wantTruthy
	local leftKind, rightKind = tree:kind(left), tree:kind(right)

	-- Platform gating: `jit.os == "Linux"` and the `~=` form.
	---@type integer?
	local platformNode
	---@type integer?
	local literalNode
	if isLiteralValue(tree, right) then
		platformNode, literalNode = left, right
	elseif isLiteralValue(tree, left) then
		platformNode, literalNode = right, left
	end
	if platformNode ~= nil and literalNode ~= nil and tree:kind(literalNode) == K.string then
		local field, _ = platformOf(platformNode)
		if field ~= 0 then
			local value = tree:value(literalNode)
			if type(value) == "string" then
				local id = tree:stringId(value)
				note(tree, id)
				local start = emit.factTop() + 1
				emit.fact(ops.F_PLATFORM, 0, field, id, equalTruth and 0 or 1)
				return start, 1
			end
		end
	end

	local subject, other
	if isNilLiteral(tree, left) then
		subject, other = right, left
	elseif isNilLiteral(tree, right) then
		subject, other = left, right
	end
	if subject and other then
		if tree:kind(subject) == K.prefix and prefixSlot(subject) == 0 then
			-- A capture compared with nil: the edge that proves it present narrows the upvalue,
			-- and, as for truthiness, the other edge says nothing a later read can use.
			local up = not equalTruth and captureOrdinal(subject) or 0
			if up == 0 then return empty() end
			local start = emit.factTop() + 1
			emit.fact(ops.F_UPNONNIL, up, 0, 0, 0)
			return start, 1
		end
		return rangeOf(subject, 0, equalTruth and ops.F_NIL or ops.F_NONNIL, 0, 0)
	end

	local call, literal
	if isTypeCall(left) and rightKind == K.string then
		call, literal = left, right
	elseif isTypeCall(right) and leftKind == K.string then
		call, literal = right, left
	end
	if call and literal then
		local runtime = tree:value(literal)
		if type(runtime) ~= "string" then return empty() end
		if tree:argCount(call) < 1 then return empty() end
		local argument = tree:argAt(call, 1)
		local slot, field, usable, up = refOf(argument)
		if not usable then return empty() end
		local factSlot = slot
		if field ~= 0 then
			factSlot = pseudoSlot(argument, slot, field, up)
			field = 0
		end
		local name = tree:stringId(runtime)
		note(tree, name)
		local start = emit.factTop() + 1
		emit.fact(equalTruth and ops.F_TYPEIS or ops.F_NOTTYPE, factSlot, field, name, 0)
		return start, 1
	end

	-- `getmetatable(v) == Class`: a value whose metatable is a class table is that class's
	-- instance, so the equal edge gives it the type the class table has. The other edge proves
	-- nothing: a value of the class may still have been given another metatable.
	local metaCall, classNode
	if isGetmetatableCall(left) then
		metaCall, classNode = left, right
	elseif isGetmetatableCall(right) then
		metaCall, classNode = right, left
	end
	if metaCall and classNode then
		if not equalTruth or tree:argCount(metaCall) < 1 then return empty() end
		if tree:kind(classNode) ~= K.prefix then return empty() end
		local classSlot = prefixSlot(classNode)
		local classUp = 0
		if classSlot == 0 then classUp = prefixUpvalue(classNode) end
		if classSlot == 0 and classUp == 0 then return empty() end
		local argument = tree:argAt(metaCall, 1)
		local slot, field, usable, up = refOf(argument)
		if not usable then return empty() end
		local factSlot = slot
		if field ~= 0 then factSlot = pseudoSlot(argument, slot, field, up) end
		local start = emit.factTop() + 1
		emit.fact(ops.F_METAIS, factSlot, 0, classSlot, classUp)
		return start, 1
	end

	local subjectNode, valueNode
	if isLiteralValue(tree, right) then
		subjectNode, valueNode = left, right
	elseif isLiteralValue(tree, left) then
		subjectNode, valueNode = right, left
	else
		return empty()
	end
	local slot, field, usable, up = refOf(subjectNode)
	if not usable then return empty() end
	local constant = literalConstant(valueNode)
	if constant == 0 then return empty() end
	if field ~= 0 then
		local pseudo = pseudoSlot(subjectNode, slot, field, up)
		local start = emit.factTop() + 1
		if field >= INDEX_TAG then
			-- A dynamic index has no named field to discriminate a union on: the read's own
			-- slot is narrowed to the compared literal (including `nil`).
			emit.fact(equalTruth and ops.F_EQLIT or ops.F_NELIT, pseudo, 0, constant, 0)
			return start, 1
		end
		-- An upvalue's field is narrowed through its pseudo-slot; the base ordinal is not a
		-- body slot, so there is no base fact to emit for it.
		if not up then
			local kind = equalTruth and ops.F_FIELDEQ or ops.F_FIELDNE
			emit.fact(kind, slot, field, constant, 0)
		end
		-- The field's own literal fact narrows a literal-union field; a union of shapes is still
		-- discriminated by the base fact above.
		emit.fact(equalTruth and ops.F_EQLIT or ops.F_NELIT, pseudo, 0, constant, 0)
		return start, up and 1 or 2
	end
	local start = emit.factTop() + 1
	emit.fact(equalTruth and ops.F_EQLIT or ops.F_NELIT, slot, 0, constant, 0)
	local length = 1
	local declaration = binder.resolveNode(context.binding, subjectNode)
	local alias = binder.typeAliasOf(context.binding, declaration)
	local aliasSlot = alias ~= 0 and state.slotOf(alias) or 0
	if aliasSlot ~= 0 and tree:kind(valueNode) == K.string then
		local runtime = tree:value(valueNode)
		if type(runtime) == "string" then
			local name = tree:stringId(runtime)
			note(tree, name)
			emit.fact(equalTruth and ops.F_TYPEIS or ops.F_NOTTYPE, aliasSlot, 0, name, 0)
			length = 2
		end
	end
	return start, length
end

---@param word integer
---@return integer
---@return integer
local function operandRange(word)
	local columns = context.columns
	if word & ops.LIST_OVERFLOW ~= 0 then
		local index = word & 0x7FFFFFFF
		return columns.overflowStart[index], columns.overflowLen[index]
	end
	return math.floor(word / 256), word % 256
end

---@param node integer
---@param wantTruthy boolean
---@param predicates boolean
---@param flip boolean a `not` reversed the edge the facts are being built for
---@return integer
---@return integer
local function factsOf(node, wantTruthy, predicates, flip)
	local tree = context.tree
	local kind = tree:kind(node)
	if kind == K.binary then
		local op = tree:op(node) or ""
		if op == "&&" then op = "and" elseif op == "||" then op = "or" end
		if op == "and" or op == "or" then
			local left = tree:slot(node, C.b)
			local right = tree:slot(node, C.c)
			local leftStart, leftLength = factsOf(left, wantTruthy, predicates, flip)
			local rightStart, rightLength = factsOf(right, wantTruthy, predicates, flip)
			if (op == "and") == wantTruthy then
				return emit.concatFacts(leftStart, leftLength, rightStart, rightLength)
			end
			return emit.intersectFacts(leftStart, leftLength, rightStart, rightLength)
		end
		if op == "==" or op == "~=" or op == "!=" then
			local extraStart, extraLength = lengthEqualityFacts(node, wantTruthy)
			local start, length = compareFacts(node, wantTruthy)
			if extraLength > 0 then
				if length > 0 then
					return emit.concatFacts(extraStart, extraLength, start, length)
				end
				return extraStart, extraLength
			end
			return start, length
		end
		if op == "<" or op == "<=" or op == ">" or op == ">=" then
			return boundFacts(node, wantTruthy)
		end
		return empty()
	end
	if kind == K.unary then
		local op = tree:op(node) or ""
		if op == "not" or op == "!" then
			local operand = tree:slot(node, C.b)
			if operand ~= 0 then return factsOf(operand, not wantTruthy, predicates, not flip) end
		end
		return empty()
	end
	if kind == K.prefix then
		local slot, field, usable = refOf(node)
		if not usable then
			-- Only the truthy edge: `if progress then … progress() end` needs the capture
			-- non-nil. The falsy edge would pin the capture to exactly nil and turn later reads
			-- into "this value is nil" noise.
			local up = wantTruthy and captureOrdinal(node) or 0
			if up ~= 0 then
				local start = emit.factTop() + 1
				emit.fact(ops.F_UPTRUTHY, up, 0, 0, 0)
				return start, 1
			end
			return empty()
		end
		if field == 0 then
			-- The name's own slot carries the fact too. Alias facts point at the value the name
			-- holds (a call's result row, for `local a, b = f()`), and they narrow the other
			-- aliases of that value, but a later read of `a` reads the binding's slot. Without
			-- this fact `a and b and a.modifyTime` left `a` optional in the right operand.
			local start, length = rangeOf(node, 0,
				wantTruthy and ops.F_TRUTHY or ops.F_FALSY, 0, 0)
			local alias = state.aliasOf(slot)
			if alias ~= 0 then
				local columns = context.columns
				local aliasStart, aliasLength
				if wantTruthy then
					aliasStart, aliasLength = columns.aliasTrueStart[alias], columns.aliasTrueLen[alias]
				else
					aliasStart, aliasLength = columns.aliasFalseStart[alias], columns.aliasFalseLen[alias]
				end
				return emit.concatFacts(start, length, aliasStart, aliasLength)
			end
			return start, length
		end
		return rangeOf(node, 0, wantTruthy and ops.F_TRUTHY or ops.F_FALSY, 0, 0)
	end
	if kind == K.index then
		return rangeOf(node, 0, wantTruthy and ops.F_TRUTHY or ops.F_FALSY, 0, 0)
	end
	if kind == K.call then
		local instruction = emit.instrOf(node)
		if instruction == 0 then return empty() end
		local columns = context.columns
		local slot = columns.dst[instruction]
		if slot == 0 then return empty() end
		local start = emit.factTop() + 1
		emit.fact(wantTruthy and ops.F_TRUTHY or ops.F_FALSY, slot, 0, 0, 0)
		local length = 1
		-- The checker also asks whether the callee declares a predicate for one of its
		-- parameters. The argument map gives each written argument's node and parameter
		-- position, so a fact can name the narrowed argument slot (or field pseudo-slot).
		local map = predicates and not flip and columns.argMap[instruction] or 0
		if map ~= 0 then
			local mapStart, mapLength = operandRange(map)
			for offset = 0, mapLength - 2, 2 do
				local argument = columns.operands[mapStart + offset]
				local position = columns.operands[mapStart + offset + 1]
				local refSlot, refField, usable, up = refOf(argument)
				if usable then
					local factSlot = refSlot
					if refField ~= 0 then factSlot = pseudoSlot(argument, refSlot, refField, up) end
					emit.fact(ops.F_PREDICATE, factSlot, 0, position, instruction)
					length = length + 1
				end
			end
		end
		return start, length
	end
	return empty()
end

---@param node integer
---@param wantTruthy boolean
---@return integer
---@return integer
function conditions.factsFor(node, wantTruthy)
	return factsOf(node, wantTruthy, true, false)
end

--- True facts for an assertion call argument, when the expression is condition-shaped. Only
--- conditions record edge facts; arbitrary expressions are not lowered as conditions here.
---@param node integer
---@return integer
---@return integer
function conditions.argumentFactsFor(node)
	local tree = context.tree
	local kind = tree:kind(node)
	if kind == K.binary then
		local op = tree:op(node) or ""
		if op == "and" or op == "or" or op == "&&" or op == "||"
			or op == "==" or op == "~=" or op == "!="
			or op == "<" or op == "<=" or op == ">" or op == ">=" then
			return factsOf(node, true, true, false)
		end
		return empty()
	end
	if kind == K.unary then
		local op = tree:op(node) or ""
		if op == "not" or op == "!" then return factsOf(node, true, true, false) end
		return empty()
	end
	if kind == K.call then
		return factsOf(node, true, true, false)
	end
	if kind == K.prefix or kind == K.index then return factsOf(node, true, true, false) end
	return empty()
end

--- Facts stored on an alias: the value a local holds. Predicate facts are branch facts, not
--- value facts, so a call initializer records only the call result's truthiness.
---@param node integer
---@param wantTruthy boolean
---@return integer
---@return integer
function conditions.aliasFactsFor(node, wantTruthy)
	return factsOf(node, wantTruthy, false, false)
end

return conditions
