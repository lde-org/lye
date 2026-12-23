--[[
	Flat expression summaries for soft inference.

	One expression is an integer root into a skeleton's shared pool: parallel `int32_t` columns
	for the kind, up to three operands, a text string id and a name binding, plus two shared
	integer arrays for call arguments/table values and for table field-name string ids. Node ids
	inside one root are 1..count, so a root can be copied and compared without knowing its slots.

	Encoding is iterative. A work stack assigns local ids in pre-order and a fill pass reads the
	tree's raw columns back, so an edit never recurses over an AST and never calls a node
	accessor. Every kind is evaluable without the source. A root holds every node of its
	expression, whatever its size, so a long table literal is summarized like a short one.

	Name nodes carry the binding kind and index that the caller's binder resolved; a function
	local's summary index is assigned lazily by the encoding context, so only locals that a
	return expression references get a summary.
]]

local ffi = require("ffi")
local bit = require("bit")
local ast = require("lye-parser.ast")
local hash = require("lye-skeleton.hash")
local columns = require("lye-skeleton.columns")



local KIND, FLAG, QUALIFIER = ast.KIND, ast.FLAG, ast.QUALIFIER
local COLUMN, STRIDE = ast.COLUMN, ast.STRIDE
local C_KIND, C_FLAGS, C_A, C_B, C_C, C_D = COLUMN.kind, COLUMN.flags, COLUMN.a, COLUMN.b,
	COLUMN.c, COLUMN.d
local C_E, C_F, C_H = COLUMN.e, COLUMN.f, COLUMN.h

local EXPR = {
	nilLiteral = 1, trueLiteral = 2, falseLiteral = 3, numberLiteral = 4, stringLiteral = 5,
	table = 6, name = 7, field = 8, index = 9, call = 10, methodCall = 11, setmetatable = 12,
	binary = 13, unary = 14, conditional = 15, functionLiteral = 16, vararg = 17, other = 18,
	-- An inline cast `expr --[[@as T]]`: `a` is the inner expression, `text` the cast's type.
	cast = 19,
}
local REF = { param = 1, moduleLocal = 2, functionLocal = 3, global = 4, self = 5 }
-- Marks the stack entry that encodes the expression a cast wrapper wraps; tree node ids stay
-- far below it, so one positive integer carries both.
local CAST_INNER = 0x40000000
local INITIAL_CAPACITY = 256
-- The smallest columns a completed pool keeps. Most signatures hold a handful of roots; the
-- initial capacity is for a build in progress, while a completed pool only needs its used slots.
local SHRINK_MIN = 16

-- Slot columns whose encoded range fits a byte are stored as one, so a slot pays 4 bytes only
-- for the absolute operand/string/list indices and the lengths. The serialized form already
-- packs kind and ref into one byte.
local SLOT_COLUMNS = { "kind", "a", "b", "c", "text", "ref", "refIndex", "refFunc", "listStart",
	"listLen", "namesStart", "namesLen", "rootCount", "safe" }
---@type table<string, string>
local SLOT_TYPE = {
	kind = "uint8_t[?]", a = "int32_t[?]", b = "int32_t[?]", c = "int32_t[?]",
	text = "int32_t[?]", ref = "uint8_t[?]", refIndex = "int32_t[?]", refFunc = "int32_t[?]",
	listStart = "int32_t[?]", listLen = "int32_t[?]", namesStart = "int32_t[?]",
	namesLen = "int32_t[?]", rootCount = "int32_t[?]", safe = "uint8_t[?]",
}
---@type table<string, integer>
local SLOT_SIZE = {
	kind = 1, a = 4, b = 4, c = 4, text = 4, ref = 1, refIndex = 4, refFunc = 4,
	listStart = 4, listLen = 4, namesStart = 4, namesLen = 4, rootCount = 4, safe = 1,
}

---@class lye.skeleton.ExprPool
---@field kind ffi.array<ffi.uint8_t>
---@field a ffi.array<ffi.int32_t>
---@field b ffi.array<ffi.int32_t>
---@field c ffi.array<ffi.int32_t>
---@field text ffi.array<ffi.int32_t>
---@field ref ffi.array<ffi.uint8_t>
---@field refIndex ffi.array<ffi.int32_t>
---@field refFunc ffi.array<ffi.int32_t> declaring function index for a `REF.param` or `REF.functionLocal`, 0 otherwise; an index into this skeleton's `functions` and invalid across skeletons
---@field listStart ffi.array<ffi.int32_t>
---@field listLen ffi.array<ffi.int32_t>
---@field namesStart ffi.array<ffi.int32_t>
---@field namesLen ffi.array<ffi.int32_t>
---@field rootCount ffi.array<ffi.int32_t>
---@field safe ffi.array<ffi.uint8_t> 1 when the node is part of a safe-navigation chain (`?.`)
---@field count integer slots in use
---@field capacity integer
---@field listValues ffi.array<ffi.int32_t>
---@field listCount integer
---@field listCapacity integer
---@field listNames ffi.array<ffi.int32_t>
---@field listNameCount integer
---@field listNameCapacity integer
---@field emptyRoot integer
---@field guardMarkRoot integer

---@class lye.skeleton.ExprContext
---@field state lye.skeleton.State
---@field position ffi.array<ffi.int32_t> function node to function index, or 0
---@field functionIndex integer
---@field params table<integer, integer> parameter declaration to 1-based position
---@field locals lye.skeleton.LocalSummary[]?
---@field localIndex table<integer, integer>
---@field pending integer[]
---@field pendingCount integer
---@field writes table<integer, integer>?
---@field writeNodes table<integer, { node: integer, start: integer }[]>?
---@field trackLocals boolean?
---@field carried table<integer, lye.skeleton.LocalSummary>?
---@field fieldWrites table<integer, { field: string, node: integer, learned: boolean?, typeText: string?, conditional: boolean? }[]>?

local expr = {}
expr.EXPR = EXPR
expr.REF = REF

---@return lye.skeleton.ExprPool
function expr.newPool()
	local capacity = INITIAL_CAPACITY
	local listCapacity = INITIAL_CAPACITY
	local pool = {
		count = 0, capacity = capacity,
		listValues = ffi.new("int32_t[?]", listCapacity + 64), listCount = 0,
		listCapacity = listCapacity,
		listNames = ffi.new("int32_t[?]", listCapacity + 64), listNameCount = 0,
		listNameCapacity = listCapacity, emptyRoot = 0, guardMarkRoot = 0,
	} --[[@as lye.skeleton.ExprPool]]
	for index = 1, #SLOT_COLUMNS do
		local name = SLOT_COLUMNS[index]
		pool[name] = ffi.new(SLOT_TYPE[name] --[[@as ffi.ct* ]], capacity + 64)
	end
	return pool
end

---@param pool lye.skeleton.ExprPool
---@param needed integer
local function reserveSlots(pool, needed)
	if needed < pool.capacity then return end
	local capacity = pool.capacity
	while capacity <= needed do capacity = capacity + math.floor(capacity / 2) + 1 end
	for index = 1, #SLOT_COLUMNS do
		local name = SLOT_COLUMNS[index]
		local grown = ffi.new(SLOT_TYPE[name] --[[@as ffi.ct* ]], capacity + 64)
		if pool[name] ~= nil then ffi.copy(grown, pool[name], pool.capacity * (SLOT_SIZE[name] --[[@as integer ]])) end
		pool[name] = grown
	end
	pool.capacity = capacity
end

---@param pool lye.skeleton.ExprPool
---@param needed integer
local function reserveListValues(pool, needed)
	if needed < pool.listCapacity then return end
	local capacity = pool.listCapacity
	while capacity <= needed do capacity = capacity + math.floor(capacity / 2) + 1 end
	local grown = ffi.new("int32_t[?]", capacity + 64)
	if pool.listValues ~= nil then ffi.copy(grown, pool.listValues, pool.listCapacity * 4) end
	pool.listValues = grown
	pool.listCapacity = capacity
end

---@param pool lye.skeleton.ExprPool
---@param needed integer
local function reserveListNames(pool, needed)
	if needed < pool.listNameCapacity then return end
	local capacity = pool.listNameCapacity
	while capacity <= needed do capacity = capacity + math.floor(capacity / 2) + 1 end
	local grown = ffi.new("int32_t[?]", capacity + 64)
	if pool.listNames ~= nil then ffi.copy(grown, pool.listNames, pool.listNameCapacity * 4) end
	pool.listNames = grown
	pool.listNameCapacity = capacity
end



---@param pool lye.skeleton.ExprPool
---@param kind integer
---@return integer
local function addSingleton(pool, kind)
	reserveSlots(pool, pool.count + 1)
	local slot = pool.count + 1
	pool.count = slot
	pool.kind[slot] = kind
	pool.a[slot] = 0
	pool.b[slot] = 0
	pool.c[slot] = 0
	pool.text[slot] = 0
	pool.ref[slot] = 0
	pool.refIndex[slot] = 0
	pool.refFunc[slot] = 0
	pool.listStart[slot] = 0
	pool.listLen[slot] = 0
	pool.namesStart[slot] = 0
	pool.namesLen[slot] = 0
	pool.rootCount[slot] = 1
	pool.safe[slot] = 0
	return slot
end

--- An expression summary for a value that is not there.
---@param pool lye.skeleton.ExprPool
---@return integer
function expr.empty(pool)
	if pool.emptyRoot == 0 then pool.emptyRoot = addSingleton(pool, EXPR.other) end
	return pool.emptyRoot
end

--- A sentinel root that only the returns hash reads: a function's `returnsHash` includes each
--- guard condition's root preceded by the sentinel for its polarity, so `if x then return x end`
--- and `if x then ... else return x end` hash differently. Records never reference it and it is
--- never persisted.
---@param pool lye.skeleton.ExprPool
---@param positive boolean
---@return integer
function expr.guardMark(pool, positive)
	if positive then return expr.empty(pool) end
	if pool.guardMarkRoot == 0 then pool.guardMarkRoot = addSingleton(pool, EXPR.stringLiteral) end
	return pool.guardMarkRoot
end

-- Builders queue their roots instead of encoding inside their per-record loops: one flat flush
-- then encodes every root, so no builder loop holds a second, nested encode loop.
---@type integer[]
local queueNodes = {}
---@type (lye.skeleton.ExprContext?)[]
local queueContexts = {}
---@type unknown[]
local queueContainers = {}
---@type (integer|string)[]
local queueKeys = {}
local queueCount = 0

--- Encode `node` later and store its root in `container[key]`.
---@param node integer
---@param context lye.skeleton.ExprContext
---@param container unknown
---@param key integer|string
---@return nil
function expr.defer(node, context, container, key)
	queueCount = queueCount + 1
	queueNodes[queueCount] = node
	queueContexts[queueCount] = context
	queueContainers[queueCount] = container
	queueKeys[queueCount] = key
end

--- Store the root of the previous deferred entry in another slot.
---@param container unknown
---@param key integer
---@return nil
function expr.deferAlias(container, key)
	queueCount = queueCount + 1
	queueNodes[queueCount] = 0
	queueContexts[queueCount] = nil
	queueContainers[queueCount] = container
	queueKeys[queueCount] = key
end

--- Encode every deferred root and store it. One flat loop; the caller is not looping.
---@param state lye.skeleton.State
---@return nil
function expr.flush(state)
	local count = queueCount
	local previous = 0
	for index = 1, count do
		local node = queueNodes[index] --[[@as integer ]]
		local root
		if node == 0 then
			root = previous
		else
			root = expr.encode(state, node, (queueContexts[index] --[[@as lye.skeleton.ExprContext]]))
			previous = root
		end
		local key = queueKeys[index] --[[@as integer|string ]]
		local container = queueContainers[index] --[[@as table<integer|string, unknown> ]]
		if key == 0 then
			local list = container --[[@as integer[] ]]
			list[#list + 1] = root
		else
			container[key] = root
		end
		queueNodes[index] = nil
		queueContexts[index] = nil
		queueContainers[index] = nil
	end
	queueCount = 0
end

-- Work scratch shared by every encode. A build or update encodes many small roots, so the
-- stack, the node maps and the touched-key list are module-level and reset by count.
local stack = ffi.new("int32_t[?]", 256 + 64)
local stackCapacity = 256
local nodeOf = ffi.new("int32_t[?]", 256 + 64)
local kindOf = ffi.new("int32_t[?]", 256 + 64)
local workCapacity = 256
local nodeLocal = ffi.new("int32_t[?]", 256 + 64)
local nodeLocalCapacity = 256
local calleeLocal = ffi.new("int32_t[?]", 256 + 64)
local castInner = ffi.new("int32_t[?]", 256 + 64)
local castText = ffi.new("int32_t[?]", 256 + 64)
local touched = ffi.new("int32_t[?]", 256 + 64)
local calleeTouched = ffi.new("int32_t[?]", 256 + 64)
local touchedCapacity = 256
local touchedCount = 0
local calleeTouchedCount = 0

---@param needed integer
local function reserveWork(needed)
	if needed < workCapacity then return end
	local capacity = workCapacity
	while capacity <= needed do capacity = capacity + math.floor(capacity / 2) + 1 end
	local grownNode = ffi.new("int32_t[?]", capacity + 64)
	local grownKind = ffi.new("int32_t[?]", capacity + 64)
	local grownInner = ffi.new("int32_t[?]", capacity + 64)
	local grownText = ffi.new("int32_t[?]", capacity + 64)
	ffi.copy(grownNode, nodeOf, workCapacity * 4)
	ffi.copy(grownKind, kindOf, workCapacity * 4)
	ffi.copy(grownInner, castInner, workCapacity * 4)
	ffi.copy(grownText, castText, workCapacity * 4)
	nodeOf, kindOf, workCapacity = grownNode, grownKind, capacity
	castInner, castText = grownInner, grownText
end

---@param needed integer
local function reserveStack(needed)
	if needed < stackCapacity then return end
	local capacity = stackCapacity
	while capacity <= needed do capacity = capacity + math.floor(capacity / 2) + 1 end
	local grown = ffi.new("int32_t[?]", capacity + 64)
	ffi.copy(grown, stack, stackCapacity * 4)
	stack, stackCapacity = grown, capacity
end

---@param count integer
local function reserveMaps(count)
	if count >= nodeLocalCapacity then
		local capacity = nodeLocalCapacity == 0 and 256 or nodeLocalCapacity
		while capacity <= count do capacity = capacity * 2 end
		nodeLocal = ffi.new("int32_t[?]", capacity + 64)
		calleeLocal = ffi.new("int32_t[?]", capacity + 64)
		nodeLocalCapacity = capacity
	end
	if count >= touchedCapacity then
		local capacity = touchedCapacity == 0 and 256 or touchedCapacity
		while capacity <= count do capacity = capacity * 2 end
		touched = ffi.new("int32_t[?]", capacity + 64)
		calleeTouched = ffi.new("int32_t[?]", capacity + 64)
		touchedCapacity = capacity
	end
end

---@param state lye.skeleton.State
---@param text string?
---@return integer
local function internText(state, text)
	if not text then return 0 end
	local id = state.stringIndex[text]
	if id then return id end
	id = #state.strings + 1
	state.strings[id] = text
	state.stringIndex[text] = id
	state.stringHashes[id] = hash.textHash(text)
	return id
end

--- Intern a plain text (a table name or field written by a function-local builder), so the
--- serialized skeleton's string table holds the same entries a build interned.
---@param state lye.skeleton.State
---@param text string?
---@return integer
function expr.noteText(state, text)
	return internText(state, text)
end

--- The annotations a build reads: the doc parse when the text can carry one, an empty set
--- otherwise. A patch and a build both call this, so their cast rows cannot differ.
---@param text string
---@param tree lye.Tree
---@return lye.doc.File
function expr.annotations(text, tree)
	if text:find("@", 1, true) then return require("lye-doc").parse(text, tree.tokens) end
	return { annotations = {} }
end

--- Record the node each inline cast wraps, so `expr.encode` emits a cast node in the
--- expression's place. The type text travels in the pool: no record text is read, and a packed
--- dependency keeps it.
---@param state lye.skeleton.State
---@param casts lye.skeleton.InlineCast[]
---@return nil
function expr.noteInlineCasts(state, casts)
	local map = {}
	for index = 1, #casts do
		local cast = casts[index]
		if cast.node ~= nil and cast.typeText ~= "" then map[cast.node] = cast.typeText end
	end
	state.inlineCastByNode = map
end

---@param state lye.skeleton.State
---@param stringId integer
---@return integer
local function internTreeText(state, stringId)
	if stringId == 0 then return 0 end
	local id = internText(state, state.treeStrings[stringId])
	return id
end

---@param state lye.skeleton.State
---@param text string?
---@return integer
local function internText(state, text)
	if not text then return 0 end
	local id = state.stringIndex[text]
	if id then return id end
	id = #state.strings + 1
	state.strings[id] = text
	state.stringIndex[text] = id
	state.stringHashes[id] = hash.textHash(text)
	return id
end

local band = bit.band

---@param state lye.skeleton.State
---@param node integer
---@return integer
local function kindOfNode(state, node)
	local columns = state.columns
	local kind = columns[node * STRIDE + C_KIND]
	if kind == KIND.literal then
		local text = state.treeStrings[columns[node * STRIDE + C_A]]
		if text == "..." then return EXPR.vararg end
		if text == "true" then return EXPR.trueLiteral end
		if text == "false" then return EXPR.falseLiteral end
		return EXPR.nilLiteral
	elseif kind == KIND.number then return EXPR.numberLiteral
	elseif kind == KIND.string then return EXPR.stringLiteral
	elseif kind == KIND.table then return EXPR.table
	elseif kind == KIND.prefix then
		return columns[node * STRIDE + C_B] ~= 0 and EXPR.other or EXPR.name
	elseif kind == KIND.index then
		return columns[node * STRIDE + C_B] ~= 0 and EXPR.field or EXPR.index
	elseif kind == KIND.call then
		if band(columns[node * STRIDE + C_FLAGS], FLAG.METHOD) ~= 0 then
			return EXPR.methodCall
		end
		if columns[node * STRIDE + C_B] == ast.STR.setmetatable then return EXPR.setmetatable end
		return EXPR.call
	elseif kind == KIND.binary then return EXPR.binary
	elseif kind == KIND.unary then return EXPR.unary
	elseif kind == KIND.ternary then return EXPR.conditional
	elseif kind == KIND["function"] then return EXPR.functionLiteral
	end
	return EXPR.other
end

---@param state lye.skeleton.State
---@param declaration integer
---@return string?
local function declName(state, declaration)
	return state.treeStrings[state.declarations[declaration].name]
end

---@param state lye.skeleton.State
---@param declaration integer
---@return integer
local function declValue(state, declaration)
	return state.declarations[declaration].value
end

--- The module-local index a declaration names, from the skeleton's own local list.
---@param state lye.skeleton.State
---@param declaration integer
---@return integer
local function moduleIndexOf(state, declaration)
	local found = state.moduleIndex[declaration]
	if found then return found end
	local name = declName(state, declaration)
	-- A patch keeps the previous build's packed locals; their name→index map is the only
	-- identity a non-table module local has there (`localByName` holds table records only).
	if name ~= nil and state.moduleIndexByName ~= nil then
		found = state.moduleIndexByName[name]
		if found then
			state.moduleIndex[declaration] = found
			return found
		end
	end
	found = name and state.localByName and state.localByName[name] or nil
	if type(found) == "table" then
		-- The map holds the table record a table local binds; the expression pool wants the
		-- local's index. A patch keeps the previous build's packed locals because a body edit
		-- does not renumber them, so the scan reads their name column directly.
		found = 0
		local skeleton = state.oldSkeleton
		if skeleton ~= nil and name ~= nil then
			for index = 1, columns.fileLocalCount(skeleton) do
				if columns.fileLocalName(skeleton, index) == name then found = index; break end
			end
		end
	end
	found = found or 0
	state.moduleIndex[declaration] = found
	return found
end

--- The binding kind and index of a name node, from the parser's binding column.
---@param state lye.skeleton.State
---@param node integer
---@param nameId integer
---@return integer ref
---@return integer refIndex
local function refOf(state, node, nameId)
	local declaration = state.declOf[node]
	if declaration == 0 then
		if nameId == ast.STR.self then return REF.self, 0 end
		return REF.global, 0
	end
	local row = state.declarations[declaration]
	local qualifier = row.qualifier
	if qualifier == QUALIFIER.param then
		local position = state.paramPosition[declaration]
		if not position then
			local functionNode = row.functionNode
			if functionNode ~= 0 then
				local params = state.tree:columnAt(functionNode, C_B)
				local count = params == 0 and 0 or state.sliceLengths[params]
				for index = 1, count do
					if state.ids[state.sliceHeads[params] + index - 1] == declaration then
						position = index
						break
					end
				end
			end
			position = position or 0
			state.paramPosition[declaration] = position
		end
		local functionNode = row.functionNode or 0
		local declaring = functionNode ~= 0 and (state.position[functionNode] or 0) or 0
		return REF.param, position, declaring
	end
	if qualifier == QUALIFIER.localName then
		if row.depth == 0 then
			return REF.moduleLocal, moduleIndexOf(state, declaration)
		end
		return REF.functionLocal, 0
	end
	if qualifier == QUALIFIER.loop then return REF.functionLocal, 0 end
	return REF.global, 0
end

---@param context lye.skeleton.ExprContext
---@param declaration integer
---@return integer
local function ensureLocal(context, declaration)
	local index = context.localIndex
	local found = index[declaration]
	if found then return found end
	local locals = context.locals
	if not locals then return 0 end
	local state = context.state
	local annotationType
	local localTypeAt = state.localTypeAt
	if localTypeAt then annotationType = localTypeAt(state, declaration) end
	if annotationType == nil and state.loopVarTypes ~= nil then
		annotationType = state.loopVarTypes[declaration]
	end
	local summary = {
		name = declName(state, declaration),
		annotationType = annotationType,
		writes = (context.writes and context.writes[declaration]) or 0,
		init = nil,
		writeExprs = {},
		resultPosition = state.declarations[declaration].valuePosition or 0,
	}
	local tableIndex = state.tableByDeclaration and state.tableByDeclaration[declaration] or 0
	if tableIndex ~= 0 then
		summary.tableIndex = tableIndex
		local tableRecord = state.tables[tableIndex]
		if tableRecord then tableRecord.functionIndex = context.functionIndex end
	end
	local carried = context.carried and context.carried[declaration]
	if carried then
		summary.init = carried.init
		summary.writeExprs = carried.writeExprs
		summary.writes = carried.writes
		summary.carried = true
	end
	locals[#locals + 1] = summary
	local at = #locals
	index[declaration] = at
	if not carried then
		context.pendingCount = context.pendingCount + 1
		context.pending[context.pendingCount] = declaration
	end
	return at
end

---@param state lye.skeleton.State
---@param base integer
---@param node integer
---@return integer
local function childSlot(state, base, node)
	if node == nil or node == 0 then return 0 end
	local localId
	if node > 0 then localId = nodeLocal[node] else localId = calleeLocal[-node] end
	if localId == 0 then return 0 end
	return base + localId
end

--- The integer a constructor entry's key is written as (`[0] = v`), as a shape's field name, or
--- nil for another entry.
---@param state lye.skeleton.State
---@param entry integer a record of the table's own entry list
---@return string?
local function integerKey(state, entry)
	local columns = state.columns
	local key, sign = state.fields[entry].key, 1
	if key ~= 0 and columns[key * STRIDE + C_KIND] == KIND.unary
		and state.treeStrings[columns[key * STRIDE + C_A]] == "-" then
		key, sign = columns[key * STRIDE + C_B], -1
	end
	if key == 0 or columns[key * STRIDE + C_KIND] ~= KIND.number then return nil end
	local value = tonumber(state.treeStrings[columns[key * STRIDE + C_A]])
	if value == nil or value % 1 ~= 0 then return nil end
	return tostring(sign * value)
end

--- How many entries of a constructor are written with an integer key. One with a computed key
--- answers 0: what such a table holds under a number is not all in the literal.
---@param state lye.skeleton.State
---@param node integer
---@return integer
local function integerKeyCount(state, node)
	local columns = state.columns
	local entrySlice = columns[node * STRIDE + C_A]
	local entryCount = entrySlice == 0 and 0 or state.sliceLengths[entrySlice]
	local named = columns[node * STRIDE + C_B]
	local positions = columns[node * STRIDE + C_C]
	-- Every entry is a name, a position or a bracketed key; most literals have none of the last.
	local bracketed = entryCount - (named == 0 and 0 or state.sliceLengths[named])
		- (positions == 0 and 0 or state.sliceLengths[positions])
	if bracketed <= 0 then return 0 end
	local count = 0
	for at = 1, entryCount do
		if integerKey(state, state.ids[state.sliceHeads[entrySlice] + at - 1]) then count = count + 1 end
	end
	return count == bracketed and count or 0
end

---@param state lye.skeleton.State
---@param top integer
---@param node integer
---@return integer
local function pushNode(state, top, node)
	if node ~= 0 then
		reserveStack(top + 1)
		top = top + 1
		stack[top] = node
	end
	return top
end

---@param state lye.skeleton.State
---@param slice integer
---@return integer
local function sliceLength(state, slice)
	if slice == 0 then return 0 end
	return state.sliceLengths[slice]
end

---@param state lye.skeleton.State
---@param slice integer
---@param index integer
---@return integer
local function sliceValue(state, slice, index)
	return state.ids[state.sliceHeads[slice] + index - 1]
end

---@param state lye.skeleton.State
---@param top integer
---@param node integer
---@param kind integer
---@return integer
local function pushChildren(state, top, node, kind)
	local columns = state.columns
	if kind == EXPR.table then
		local mapSlice = columns[node * STRIDE + C_B]
		local mapCount = sliceLength(state, mapSlice)
		if mapCount > 4 then
			for at = mapCount, 5, -1 do
				top = pushNode(state, top, state.mapEntries[sliceValue(state, mapSlice, at)].value)
			end
		end
		if mapCount >= 4 then
			top = pushNode(state, top, state.mapEntries[sliceValue(state, mapSlice, 4)].value)
		end
		if mapCount >= 3 then
			top = pushNode(state, top, state.mapEntries[sliceValue(state, mapSlice, 3)].value)
		end
		if mapCount >= 2 then
			top = pushNode(state, top, state.mapEntries[sliceValue(state, mapSlice, 2)].value)
		end
		if mapCount >= 1 then
			top = pushNode(state, top, state.mapEntries[sliceValue(state, mapSlice, 1)].value)
		end
		local elementSlice = columns[node * STRIDE + C_C]
		local elementCount = sliceLength(state, elementSlice)
		if elementCount > 4 then
			for at = elementCount, 5, -1 do
				top = pushNode(state, top, sliceValue(state, elementSlice, at))
			end
		end
		if elementCount >= 4 then top = pushNode(state, top, sliceValue(state, elementSlice, 4)) end
		if elementCount >= 3 then top = pushNode(state, top, sliceValue(state, elementSlice, 3)) end
		if elementCount >= 2 then top = pushNode(state, top, sliceValue(state, elementSlice, 2)) end
		if elementCount >= 1 then top = pushNode(state, top, sliceValue(state, elementSlice, 1)) end
		if integerKeyCount(state, node) > 0 then
			local entrySlice = columns[node * STRIDE + C_A]
			for at = sliceLength(state, entrySlice), 1, -1 do
				local entry = sliceValue(state, entrySlice, at)
				if integerKey(state, entry) then top = pushNode(state, top, state.fields[entry].value) end
			end
		end
	elseif kind == EXPR.field then
		top = pushNode(state, top, columns[node * STRIDE + C_A])
	elseif kind == EXPR.index then
		top = pushNode(state, top, columns[node * STRIDE + C_A])
		top = pushNode(state, top, columns[node * STRIDE + C_C])
	elseif kind == EXPR.call or kind == EXPR.methodCall then
		local argSlice = columns[node * STRIDE + C_D]
		local argCount = sliceLength(state, argSlice)
		if argCount > 4 then
			for at = argCount, 5, -1 do
				top = pushNode(state, top, sliceValue(state, argSlice, at))
			end
		end
		if argCount >= 4 then top = pushNode(state, top, sliceValue(state, argSlice, 4)) end
		if argCount >= 3 then top = pushNode(state, top, sliceValue(state, argSlice, 3)) end
		if argCount >= 2 then top = pushNode(state, top, sliceValue(state, argSlice, 2)) end
		if argCount >= 1 then top = pushNode(state, top, sliceValue(state, argSlice, 1)) end
		if kind == EXPR.methodCall then
			top = pushNode(state, top, columns[node * STRIDE + C_A])
		elseif columns[node * STRIDE + C_B] == 0 then
			top = pushNode(state, top, columns[node * STRIDE + C_A])
		else
			top = pushNode(state, top, -node)
		end
	elseif kind == EXPR.setmetatable then
		local argSlice = columns[node * STRIDE + C_D]
		local argCount = sliceLength(state, argSlice)
		if argCount >= 2 then top = pushNode(state, top, sliceValue(state, argSlice, 2)) end
		if argCount >= 1 then top = pushNode(state, top, sliceValue(state, argSlice, 1)) end
	elseif kind == EXPR.binary then
		top = pushNode(state, top, columns[node * STRIDE + C_C])
		top = pushNode(state, top, columns[node * STRIDE + C_B])
	elseif kind == EXPR.unary then
		top = pushNode(state, top, columns[node * STRIDE + C_B])
	elseif kind == EXPR.conditional then
		top = pushNode(state, top, columns[node * STRIDE + C_C])
		top = pushNode(state, top, columns[node * STRIDE + C_B])
		top = pushNode(state, top, columns[node * STRIDE + C_A])
	end
	return top
end

--- The summary index an unchanged outer function already gave a captured local. An update only
--- rebuilds the dirty body's summaries, so a reference to a local of an enclosing function reads
--- that function's packed summary slots by name instead of allocating a dirty-body slot.
---@param state lye.skeleton.State
---@param declaration integer
---@param declaring integer
---@return integer
local function outerLocalIndex(state, declaration, declaring)
	local skeleton = state.oldSkeleton
	if skeleton == nil or declaring == 0 then return 0 end
	local record = skeleton.functions[declaring]
	if record == nil then return 0 end
	local name = declName(state, declaration)
	if name == nil then return 0 end
	for index = 1, columns.localCount(record) do
		if columns.localName(record, index) == name then return index end
	end
	return 0
end

--- The summary index and owner function of a function-local reference. A reference from a nested
--- function records the summary on the declaring body (where its initializer and writes live),
--- not on the reading body. During an update the declaring body can be an unchanged outer
--- function with no rebuild context, so its packed summaries answer instead.
---@param state lye.skeleton.State
---@param declaration integer
---@return integer refIndex
---@return integer refFunction
local function functionLocalRef(state, declaration)
	local row = state.declarations[declaration]
	local functionNode = row and row.functionNode or 0
	local declaring = functionNode ~= 0 and state.position[functionNode] or 0
	local owner = declaring ~= 0 and state.contexts[declaring] or nil
	if owner == nil and declaring ~= 0 and state.oldSkeleton ~= nil then
		return outerLocalIndex(state, declaration, declaring), declaring
	end
	if owner == nil then owner = state.context end
	if owner == nil then return 0, 0 end
	return ensureLocal(owner, declaration), owner.functionIndex
end

---@param state lye.skeleton.State
---@param pool lye.skeleton.ExprPool
---@param slot integer
---@param base integer
---@param node integer
---@param kind integer
local function fill(state, pool, slot, base, node, kind)
	local columns = state.columns
	if node < 0 then
		local call = -node
		pool.kind[slot] = EXPR.name
		pool.text[slot] = internTreeText(state, columns[call * STRIDE + C_B])
		local callee = columns[call * STRIDE + C_A]
		local ref, refIndex, refFunc = refOf(state, callee, columns[call * STRIDE + C_B])
		local refFunction = ref == REF.param and (refFunc or 0) or 0
		if ref == REF.functionLocal then
			local declaration = state.declOf[callee]
			if declaration ~= 0 then
				-- The summary index is relative to the declaring function's locals, so the node must
				-- name that function: a write expression into a module table is evaluated outside
				-- the writing body and would otherwise resolve the index against another scope.
				refIndex, refFunction = functionLocalRef(state, declaration)
			else
				refIndex, refFunction = 0, 0
			end
		end
		pool.ref[slot] = ref
		pool.refIndex[slot] = refIndex
		pool.refFunc[slot] = refFunction
		return
	end
	pool.safe[slot] = state.tree:inSafeChain(node) and 1 or 0
	if kind == EXPR.numberLiteral then
		pool.text[slot] = internTreeText(state, columns[node * STRIDE + C_A])
	elseif kind == EXPR.stringLiteral then
		pool.text[slot] = internTreeText(state, columns[node * STRIDE + C_A])
	elseif kind == EXPR.table then
		local valueStart = pool.listCount + 1
		local nameStart = pool.listNameCount + 1
		local mapSlice = columns[node * STRIDE + C_B]
		local mapCount = sliceLength(state, mapSlice)
		local elementSlice = columns[node * STRIDE + C_C]
		local elementCount = sliceLength(state, elementSlice)
		local keyedCount = integerKeyCount(state, node)
		local total = keyedCount + mapCount + elementCount
		reserveListValues(pool, valueStart + total - 1)
		reserveListNames(pool, nameStart + total - 1)
		-- Integer keys come first and `refIndex` counts them: their names are digits, which a
		-- string key can spell too.
		if keyedCount > 0 then
			local entrySlice = columns[node * STRIDE + C_A]
			local written = 0
			for at = 1, sliceLength(state, entrySlice) do
				local entry = sliceValue(state, entrySlice, at)
				local name = integerKey(state, entry)
				if name then
					pool.listValues[valueStart + written] = childSlot(state, base, state.fields[entry].value)
					pool.listNames[nameStart + written] = internText(state, name)
					written = written + 1
				end
			end
			pool.refIndex[slot] = keyedCount
		end
		for at = 1, mapCount do
			local record = state.mapEntries[sliceValue(state, mapSlice, at)]
			pool.listValues[valueStart + keyedCount + at - 1] = childSlot(state, base, record.value)
			pool.listNames[nameStart + keyedCount + at - 1] = internTreeText(state, record.name)
		end
		for at = 1, elementCount do
			local position = keyedCount + mapCount + at - 1
			pool.listValues[valueStart + position] = childSlot(state, base, sliceValue(state, elementSlice, at))
			pool.listNames[nameStart + position] = 0
		end
		pool.listStart[slot] = valueStart
		pool.listLen[slot] = total
		pool.namesStart[slot] = nameStart
		pool.namesLen[slot] = total
		pool.listCount = valueStart + total - 1
		pool.listNameCount = nameStart + total - 1
	elseif kind == EXPR.name then
		pool.text[slot] = internTreeText(state, columns[node * STRIDE + C_A])
		local ref, refIndex, refFunc = refOf(state, node, columns[node * STRIDE + C_A])
		local refFunction = ref == REF.param and (refFunc or 0) or 0
		if ref == REF.functionLocal then
			local declaration = state.declOf[node]
			if declaration ~= 0 then
				-- The summary index is relative to the declaring function's locals, so the node must
				-- name that function: a write expression into a module table is evaluated outside
				-- the writing body and would otherwise resolve the index against another scope.
				refIndex, refFunction = functionLocalRef(state, declaration)
			else
				refIndex, refFunction = 0, 0
			end
		end
		pool.ref[slot] = ref
		pool.refIndex[slot] = refIndex
		pool.refFunc[slot] = refFunction
	elseif kind == EXPR.field then
		pool.a[slot] = childSlot(state, base, columns[node * STRIDE + C_A])
		pool.text[slot] = internTreeText(state, columns[node * STRIDE + C_B])
	elseif kind == EXPR.index then
		pool.a[slot] = childSlot(state, base, columns[node * STRIDE + C_A])
		pool.b[slot] = childSlot(state, base, columns[node * STRIDE + C_C])
	elseif kind == EXPR.call or kind == EXPR.methodCall then
		local argSlice = columns[node * STRIDE + C_D]
		local argCount = sliceLength(state, argSlice)
		local start = pool.listCount + 1
		reserveListValues(pool, start + argCount - 1)
		if argCount > 0 then
			pool.listValues[start] = childSlot(state, base, sliceValue(state, argSlice, 1))
		end
		if argCount > 1 then
			pool.listValues[start + 1] = childSlot(state, base, sliceValue(state, argSlice, 2))
		end
		if argCount > 2 then
			pool.listValues[start + 2] = childSlot(state, base, sliceValue(state, argSlice, 3))
		end
		if argCount > 3 then
			pool.listValues[start + 3] = childSlot(state, base, sliceValue(state, argSlice, 4))
		end
		if argCount > 4 then
			for at = 5, argCount do
				pool.listValues[start + at - 1] = childSlot(state, base, sliceValue(state, argSlice, at))
			end
		end
		pool.listStart[slot] = start
		pool.listLen[slot] = argCount
		pool.listCount = start + argCount - 1
		if kind == EXPR.methodCall then
			pool.a[slot] = childSlot(state, base, columns[node * STRIDE + C_A])
			pool.text[slot] = internTreeText(state, columns[node * STRIDE + C_C])
		elseif columns[node * STRIDE + C_B] == 0 then
			pool.a[slot] = childSlot(state, base, columns[node * STRIDE + C_A])
		else
			pool.a[slot] = childSlot(state, base, -node)
		end
	elseif kind == EXPR.setmetatable then
		local argSlice = columns[node * STRIDE + C_D]
		local argCount = sliceLength(state, argSlice)
		pool.a[slot] = argCount >= 1 and childSlot(state, base, sliceValue(state, argSlice, 1)) or 0
		pool.b[slot] = argCount >= 2 and childSlot(state, base, sliceValue(state, argSlice, 2)) or 0
	elseif kind == EXPR.binary then
		pool.text[slot] = internTreeText(state, columns[node * STRIDE + C_A])
		pool.a[slot] = childSlot(state, base, columns[node * STRIDE + C_B])
		pool.b[slot] = childSlot(state, base, columns[node * STRIDE + C_C])
	elseif kind == EXPR.unary then
		pool.text[slot] = internTreeText(state, columns[node * STRIDE + C_A])
		pool.a[slot] = childSlot(state, base, columns[node * STRIDE + C_B])
	elseif kind == EXPR.conditional then
		pool.a[slot] = childSlot(state, base, columns[node * STRIDE + C_A])
		pool.b[slot] = childSlot(state, base, columns[node * STRIDE + C_B])
		pool.c[slot] = childSlot(state, base, columns[node * STRIDE + C_C])
	elseif kind == EXPR.functionLiteral then
		pool.a[slot] = state.position[node] or 0
	end
end

--- Encode one root expression into the pool and return its slot.
---@param state lye.skeleton.State
---@param node integer
---@param context lye.skeleton.ExprContext
---@return integer
function expr.encode(state, node, context)
	local pool = state.pool
	reserveMaps(state.tree.count)
	state.context = context
	touchedCount, calleeTouchedCount = 0, 0
	local castMap = state.inlineCastByNode
	local nodeMap = nodeLocal
	local calleeMap = calleeLocal
	local touchedList = touched
	local calleeTouchedList = calleeTouched
	local top, count = 1, 0
	stack[1] = node
	while top > 0 do
		local astNode = stack[top]
		top = top - 1
		-- A node above CAST_INNER marks the inner expression of a cast wrapper, which was
		-- emitted in the wrapper's place: the wrapper is the value every parent refers to.
		local fromCast = astNode > CAST_INNER
		if fromCast then astNode = astNode - CAST_INNER end
		local castType = not fromCast and astNode > 0 and castMap ~= nil and castMap[astNode] or nil
		count = count + 1
		reserveWork(count)
		if castType ~= nil and castType ~= "" and nodeMap[astNode] == 0 then
			-- `expr --[[@as T]]`: the wrapper is encoded where the expression stands, and
			-- the expression itself follows it so pre-order keeps children below parents.
			nodeOf[count] = 0
			kindOf[count] = EXPR.cast
			castInner[count] = 0
			castText[count] = internText(state, castType)
			nodeMap[astNode] = count
			touchedCount = touchedCount + 1
			touchedList[touchedCount] = astNode
			reserveStack(top + 1)
			top = top + 1
			stack[top] = CAST_INNER + astNode
		else
			nodeOf[count] = astNode
			if fromCast then
				castInner[nodeMap[astNode]] = count
				kindOf[count] = kindOfNode(state, astNode)
				top = pushChildren(state, top, astNode, kindOf[count])
			elseif astNode > 0 then
				if nodeMap[astNode] == 0 then
					touchedCount = touchedCount + 1
					touchedList[touchedCount] = astNode
				end
				nodeMap[astNode] = count
				kindOf[count] = kindOfNode(state, astNode)
				top = pushChildren(state, top, astNode, kindOf[count])
			else
				if calleeMap[-astNode] == 0 then
					calleeTouchedCount = calleeTouchedCount + 1
					calleeTouchedList[calleeTouchedCount] = -astNode
				end
				calleeMap[-astNode] = count
				kindOf[count] = EXPR.name
			end
		end
	end
	if count == 0 then
		-- an empty root still needs one node so its slot range is non-empty
		count = 1
		kindOf[1] = EXPR.other
		nodeOf[1] = 0
	end
	local base = pool.count
	reserveSlots(pool, base + count)
	if count == 1 then
		local slot = base + 1
		pool.kind[slot] = kindOf[1]
		pool.a[slot] = 0
		pool.b[slot] = 0
		pool.c[slot] = 0
		pool.text[slot] = 0
		pool.ref[slot] = 0
		pool.refIndex[slot] = 0
		pool.listStart[slot] = 0
		pool.listLen[slot] = 0
		pool.namesStart[slot] = 0
		pool.namesLen[slot] = 0
		pool.rootCount[slot] = 0
	else
		for at = 1, count do
			local slot = base + at
			local kind = kindOf[at]
			pool.kind[slot] = kind
			pool.a[slot] = 0
			pool.b[slot] = 0
			pool.c[slot] = 0
			pool.text[slot] = 0
			pool.ref[slot] = 0
			pool.refIndex[slot] = 0
			pool.listStart[slot] = 0
			pool.listLen[slot] = 0
			pool.namesStart[slot] = 0
			pool.namesLen[slot] = 0
			pool.rootCount[slot] = 0
		end
	end
	pool.count = base + count
	local root = base + 1
	pool.rootCount[root] = count
	for at = 1, count do
		local astNode = nodeOf[at]
		if astNode ~= 0 then
			fill(state, pool, base + at, base, astNode, kindOf[at])
		elseif kindOf[at] == EXPR.cast then
			local slot = base + at
			pool.a[slot] = castInner[at] ~= 0 and base + castInner[at] or 0
			pool.text[slot] = castText[at] or 0
		end
	end
	if touchedCount > 0 then nodeMap[touchedList[1]] = 0 end
	if touchedCount > 1 then nodeMap[touchedList[2]] = 0 end
	if touchedCount > 2 then
		for at = 3, touchedCount do nodeMap[touchedList[at]] = 0 end
	end
	if calleeTouchedCount > 0 then calleeMap[calleeTouchedList[1]] = 0 end
	if calleeTouchedCount > 1 then calleeMap[calleeTouchedList[2]] = 0 end
	if calleeTouchedCount > 2 then
		for at = 3, calleeTouchedCount do calleeMap[calleeTouchedList[at]] = 0 end
	end
	state.context = nil
	return root
end

--- Fill every local summary a set of encoded roots referenced. Called once all writes are known,
--- so a summary's initializer and write expressions are complete.
---@param state lye.skeleton.State
---@param context lye.skeleton.ExprContext
---@return nil
function expr.fillLocals(state, context)
	state.context = context
	while context.pendingCount > 0 do
		local declaration = context.pending[context.pendingCount] --[[@as integer ]]
		context.pendingCount = context.pendingCount - 1
		local contextLocals = context.locals
		local contextLocalIndex = context.localIndex
		local summary = contextLocals and contextLocalIndex and contextLocalIndex[declaration]
			and contextLocals[contextLocalIndex[declaration]]
		if summary and not summary.filled then
			summary.filled = true
			summary.writes = (context.writes and context.writes[declaration]) or summary.writes
			local initial = declValue(state, declaration)
			if initial ~= 0 then summary.init = expr.encode(state, initial, context) end
			local writes = context.writeNodes and context.writeNodes[declaration]
			if writes then
				local list = {}
				for at = 1, #writes do list[at] = expr.encode(state, writes[at].node, context) end
				summary.writeExprs = list
			end
			summary.filled = nil
		end
	end
	state.context = nil
end

--- Fill the summaries of every context and the module context in one loop: a per-context loop
--- that called this one would nest two loops, and each encode is deferred to the next flush.
---@param state lye.skeleton.State
---@param contexts lye.skeleton.ExprContext[]
---@param moduleContext lye.skeleton.ExprContext
---@return nil
function expr.fillLocalsAll(state, contexts, moduleContext)
	local contextIndex, contextCount = 1, #contexts + 1
	while contextIndex <= contextCount do
		local context = contextIndex <= #contexts and contexts[contextIndex] or moduleContext
		if context.pendingCount > 0 then
			local declaration = context.pending[context.pendingCount] --[[@as integer ]]
			context.pendingCount = context.pendingCount - 1
			local contextLocals = context.locals
			local contextLocalIndex = context.localIndex
			local summary = contextLocals and contextLocalIndex and contextLocalIndex[declaration]
				and contextLocals[contextLocalIndex[declaration]]
			if summary and not summary.filled then
				summary.filled = true
				summary.writes = (context.writes and context.writes[declaration]) or summary.writes
				local tableIndex = summary.tableIndex
				if tableIndex and tableIndex ~= 0 and context.functionIndex ~= 0 then
					local tableRecord = state.tables[tableIndex]
					local value = declValue(state, declaration)
					if tableRecord and value ~= 0 and #tableRecord.fieldExprs == 0
						and state.tree:columnAt(value, C_KIND) == KIND.table then
						local slice = state.tree:columnAt(value, C_A)
						local fieldCount = slice == 0 and 0 or state.sliceLengths[slice]
						local exprs = {}
						for fieldIndex = 1, fieldCount do
							local fieldRecord = state.ids[state.sliceHeads[slice] + fieldIndex - 1]
							local fieldValue = state.fields[fieldRecord].value
							exprs[fieldIndex] = fieldValue ~= 0 and expr.encode(state, fieldValue, context) or 0
						end
						tableRecord.fieldExprs = exprs
					end
					local writes = context.fieldWrites and context.fieldWrites[declaration]
					if tableRecord and writes and #writes > 0 and #tableRecord.writeExprs == 0 then
						local names, exprs, learned, types = {}, {}, {}, {}
						local definite = true
						for writeIndex = 1, #writes do
							local write = writes[writeIndex]
							names[writeIndex] = write.field
							exprs[writeIndex] = write.node ~= 0 and expr.encode(state, write.node, context) or 0
							learned[writeIndex] = write.learned or nil
							types[writeIndex] = write.typeText
							if write.conditional then definite = false end
						end
						tableRecord.writes = names
						tableRecord.writeExprs = exprs
						tableRecord.writeLearned = learned
						tableRecord.writeTypes = types
						tableRecord.definite = definite or nil
					end
					-- `function t.f` statements are fields of the returned table, beside the
					-- assignment writes: the constructor's value carries them.
					local functionFields = state.functionFieldsByTable
					functionFields = functionFields and functionFields[tableIndex]
					if tableRecord and functionFields and not tableRecord.functionFieldsAdded then
						tableRecord.functionFieldsAdded = true
						local before = #tableRecord.writes
						local straight = true
						for fieldIndex = 1, #functionFields do
							local field = functionFields[fieldIndex]
							tableRecord.writes[#tableRecord.writes + 1] = field.field
							tableRecord.writeExprs[#tableRecord.writeExprs + 1] = 0
							expr.defer(field.node, field.context, tableRecord.writeExprs,
								#tableRecord.writeExprs)
							if field.conditional then
								straight = false
								if not tableRecord.writeConditional then tableRecord.writeConditional = {} end
								tableRecord.writeConditional[#tableRecord.writes] = true
							end
						end
						if tableRecord.definite == nil and before == 0 and straight then
							-- No assignment write decided this table: each field it returns is a
							-- statement in the constructing function, so the shape is definite.
							tableRecord.definite = true
						end
					end
				end
				local initial = declValue(state, declaration)
				if initial ~= 0 then expr.defer(initial, context, summary, "init") end
				local writes = context.writeNodes and context.writeNodes[declaration]
				if writes then
					---@type integer[]
					local list = {}
					local writeCount = #writes
					if writeCount > 0 then expr.defer(writes[1].node, context, list, 0) end
					if writeCount > 1 then expr.defer(writes[2].node, context, list, 0) end
					if writeCount > 2 then expr.defer(writes[3].node, context, list, 0) end
					if writeCount > 3 then expr.defer(writes[4].node, context, list, 0) end
					if writeCount > 4 then
						for at = 5, writeCount do
							expr.defer(writes[at].node, context, list, 0)
						end
					end
					summary.writeExprs = list
				end
				summary.filled = nil
			end
		else
			contextIndex = contextIndex + 1
		end
	end
end

local mixLow, mixHigh = hash.mixLow, hash.mixHigh

--- Mix one pool slot into the streaming hash. Both hash paths call this, so the two cannot
--- disagree. `a` is a child slot offset for every kind but a function literal, whose `a` is the
--- function index the body was recorded at: subtracting the root's base from it would mix the
--- pool layout into the hash.
---@param state lye.skeleton.State
---@param pool lye.skeleton.ExprPool
---@param slot integer
---@param base integer
---@param lo integer
---@param hi integer
---@return integer lo
---@return integer hi
local function mixSlot(state, pool, slot, base, lo, hi)
	local hashes = state.stringHashes
	local kind = pool.kind[slot]
	lo = mixLow(kind, lo)
	hi = mixHigh(kind, hi)
	lo = mixLow(pool.safe[slot], lo)
	lo = mixLow(pool.ref[slot], lo)
	lo = mixLow(pool.refIndex[slot], lo)
	lo = mixLow(pool.refFunc[slot], lo)
	-- The final hash keeps only a 20-bit window of `lo`, so a change followed by enough later
	-- mixes can rotate out of it. Reference fields also enter `hi`, whose whole word survives.
	hi = mixHigh(pool.ref[slot], hi)
	hi = mixHigh(pool.refIndex[slot], hi)
	hi = mixHigh(pool.refFunc[slot], hi)
	local a = pool.a[slot]
	if kind == EXPR.functionLiteral then
		lo = mixLow(a, lo)
	else
		lo = mixLow(a == 0 and 0 or a - base, lo)
	end
	local b = pool.b[slot]
	lo = mixLow(b == 0 and 0 or b - base, lo)
	local c = pool.c[slot]
	lo = mixLow(c == 0 and 0 or c - base, lo)
	local text = pool.text[slot]
	if text ~= 0 then
		local hashed = hashes[text] --[[@as integer ]]
		lo = mixLow(hashed, lo)
		hi = mixHigh(hashed, hi)
	end
	local listLen = pool.listLen[slot]
	if listLen > 0 then
		local start = pool.listStart[slot]
		local listValues = pool.listValues
		for index = 1, listLen do
			local value = listValues[start + index - 1]
			lo = mixLow(value == 0 and 0 or value - base, lo)
		end
	end
	local namesLen = pool.namesLen[slot]
	if namesLen > 0 then
		local start = pool.namesStart[slot]
		local listNames = pool.listNames
		for index = 1, namesLen do
			local name = listNames[start + index - 1]
			lo = mixLow(hashes[name] or 0, lo)
		end
	end
	return lo, hi
end

--- A stable 52-bit hash of a list of roots, iterating the pool columns.
---@param state lye.skeleton.State
---@param pool lye.skeleton.ExprPool
---@param roots integer[]
---@param count integer
---@return integer
function expr.hashRoots(state, pool, roots, count)
	if count == 0 then return 0 end
	local lo, hi = 0, 0
	local rootIndex, root = 1, roots[1] --[[@as integer ]]
	local base, nodes, at = root - 1, pool.rootCount[root], 1
	while true do
		lo, hi = mixSlot(state, pool, base + at, base, lo, hi)
		at = at + 1
		if at > nodes then
			rootIndex = rootIndex + 1
			if rootIndex > count then break end
			root = roots[rootIndex] --[[@as integer ]]
			base, nodes, at = root - 1, pool.rootCount[root], 1
		end
	end
	return bit.band(lo % 4294967296, 0xFFFFF) * 4294967296 + hi % 4294967296
end

--- Hash several root lists in one pass: each group starts fresh, and groups are visited in
--- order by a single loop, so no caller loop contains this one.
---@param state lye.skeleton.State
---@param pool lye.skeleton.ExprPool
---@param groupsRoots integer[][]
---@param groupsFunctions integer[]
---@param out integer[]
---@param groupCount integer
---@return nil
function expr.hashGroups(state, pool, groupsRoots, groupsFunctions, out, groupCount)
	if groupCount == 0 then return end
	local group = 1
	local roots = groupsRoots[1] --[[@as integer[] ]]
	local rootCount = #roots
	local rootIndex, root = 1, roots[1] --[[@as integer ]]
	local base, nodes, at = root - 1, pool.rootCount[root], 1
	local lo, hi = 0, 0
	while true do
		lo, hi = mixSlot(state, pool, base + at, base, lo, hi)
		at = at + 1
		if at > nodes then
			rootIndex = rootIndex + 1
			if rootIndex > rootCount then
				out[groupsFunctions[group]] = bit.band(lo % 4294967296, 0xFFFFF) * 4294967296
					+ hi % 4294967296
				group = group + 1
				if group > groupCount then break end
				roots = groupsRoots[group] --[[@as integer[] ]]
				rootCount = #roots
				rootIndex = 1
				lo, hi = 0, 0
			end
			root = roots[rootIndex] --[[@as integer ]]
			base, nodes, at = root - 1, pool.rootCount[root], 1
		end
	end
end

--- Ensure a function-local declaration has a summary in its declaring body. Method owners
--- (`function app:m`) are resolved from the owner local's type, even when the local is only
--- named by the method statement and never appears as an expression.
---@param state lye.skeleton.State
---@param declaration integer
---@return nil
function expr.ensureLocalSummary(state, declaration)
	if state.contexts == nil or declaration == 0 then return end
	local row = state.declarations[declaration]
	local functionNode = row and row.functionNode or 0
	local declaring = functionNode ~= 0 and state.position[functionNode] or 0
	local context = declaring ~= 0 and state.contexts[declaring] or nil
	if context ~= nil then ensureLocal(context, declaration) end
end

--- Reserve pool and list slots for a decoded root block.
---@param pool lye.skeleton.ExprPool
---@param slots integer
---@param values integer
---@param names integer
---@return nil
function expr.reservePool(pool, slots, values, names)
	reserveSlots(pool, pool.count + slots)
	reserveListValues(pool, pool.listCount + values)
	reserveListNames(pool, pool.listNameCount + names)
end

return expr
