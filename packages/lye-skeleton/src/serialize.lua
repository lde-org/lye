--[[
	Structural binary encoding for the skeleton.

	Every string is written once into a string table built by walking the records in a fixed
	order, then referenced by id; every expression root is written as a compact node block whose
	operands are root-local ids. The buffer is filled through `reserve`/`commit` writes. Encoding
	the same skeleton twice produces the same bytes, and a decoded skeleton re-encodes to them,
	which is what `update == build` is compared against in the tests.
]]

local ffi = require("ffi")
local serialFormat = require("lye-types.serial.format")
local hash = require("lye-skeleton.hash")
local expr = require("lye-skeleton.expr")
local offset = require("lye-skeleton.offset")
local shared = require("lye-skeleton.shared")
local columns = require("lye-skeleton.columns")

local serialize = {}
-- How many lazy skeletons have been fully decoded. A test reads it to prove a decoded skeleton
-- answers a missing key without decoding the tree again.
serialize.materializations = 0
-- Bumped when the meaning of a serialized record changes: the annotated-local binding applies to
-- every initializer, the expression pool carries the inline-cast kind, function records carry
-- their annotation type spans in a dedicated section, table records include the nested
-- constructors reachable from the module export value, class records include the
-- `---@interface` flag, the expression pool carries the `refFunc` declaring-function index,
-- function annotations carry an optional callback guard, and class index rows carry their total
-- flag and source span. An entry written before any of those rules must be rebuilt, not read
-- back.
local MAGIC = 0x4C534B48
local EMPTY_GUARDS = {} --[[@as lye.skeleton.Guard[] ]]

---@param writer lye.types.BinaryWriter
---@param number integer
local function putU8(writer, number)
	local pointer = serialFormat.reserve(writer, 1)
	ffi.cast("uint8_t*", pointer)[0] = number
	writer.buf:commit(1)
end

---@param writer lye.types.BinaryWriter
---@param number integer
local function putU16(writer, number)
	local pointer = serialFormat.reserve(writer, 2)
	ffi.cast("uint16_t*", pointer)[0] = number
	writer.buf:commit(2)
end

local putU32 = serialFormat.u32
local putI32 = serialFormat.i32
local putBytes = serialFormat.text

---@param writer lye.types.BinaryWriter
---@param number integer
local function putHash(writer, number)
	local low = number % 4294967296
	serialFormat.u32(writer, low)
	serialFormat.u32(writer, (number - low) / 4294967296)
end

---@param writer lye.types.BinaryWriter
---@param number integer
local function putVar(writer, number)
	if number < 128 then putU8(writer, number); return end
	putU8(writer, number % 128 + 128)
	number = math.floor(number / 128)
	if number < 128 then putU8(writer, number); return end
	putU8(writer, number % 128 + 128)
	number = math.floor(number / 128)
	if number < 128 then putU8(writer, number); return end
	putU8(writer, number % 128 + 128)
	number = math.floor(number / 128)
	if number < 128 then putU8(writer, number); return end
	putU8(writer, number % 128 + 128)
	number = math.floor(number / 128)
	if number < 128 then putU8(writer, number); return end
	while number >= 128 do
		putU8(writer, number % 128 + 128)
		number = math.floor(number / 128)
	end
	putU8(writer, number)
end

---@class lye.skeleton.EncodeState
---@field index table<string, integer>
---@field count integer
---@field pool lye.skeleton.ExprPool
---@field strings string[]
---@field source string[]

---@return lye.skeleton.EncodeState
local function encodeState()
	local state = { index = {}, count = 0, pool = nil, strings = {}, source = {} }
	return state --[[@as lye.skeleton.EncodeState]]
end

---@param state lye.skeleton.EncodeState
---@param text string?
---@return integer
local function stringId(state, text)
	if text == nil then return 0 end
	local id = state.index[text]
	if id then return id end
	id = state.count + 1
	state.count = id
	state.index[text] = id
	state.strings[id] = text
	return id
end

---@param state lye.skeleton.EncodeState
---@param root integer
local function rootStrings(state, root)
	if root == 0 then return end
	local pool = state.pool
	local base = root - 1
	local nodes = pool.rootCount[root]
	local source = state.source
	for at = 1, nodes do
		local slot = base + at
		local text = pool.text[slot]
		if text ~= 0 then stringId(state, source[text]) end
		local names = pool.namesLen[slot]
		if names > 0 then
			local start = pool.namesStart[slot]
			for index = 1, names do
				local id = pool.listNames[start + index - 1]
				if id ~= 0 then stringId(state, source[id]) end
			end
		end
	end
end

---@param state lye.skeleton.EncodeState
---@param record lye.skeleton.Function
local function recordParamStrings(state, record)
	local count = columns.paramCount(record)
	for index = 1, count do
		stringId(state, columns.paramName(record, index))
		stringId(state, columns.paramTypeText(record, index))
	end
end

---@param state lye.skeleton.EncodeState
---@param list lye.skeleton.Generic[]
local function genericStrings(state, list)
	for _, generic in ipairs(list) do
		stringId(state, generic.name)
		stringId(state, generic.constraintText)
		stringId(state, generic.defaultText)
	end
end

---@param state lye.skeleton.EncodeState
---@param list (string?)[]
local function textStrings(state, list)
	for _, text in ipairs(list) do
		if text ~= nil then stringId(state, text) end
	end
end

---@param state lye.skeleton.EncodeState
---@param record lye.skeleton.Function
local function annotationStrings(state, record)
	local paramCount = columns.annotationParamCount(record)
	for index = 1, paramCount do
		local name, typeText = columns.annotationParam(record, index)
		stringId(state, name)
		stringId(state, typeText)
	end
	local returnCount = columns.annotationReturnCount(record)
	for index = 1, returnCount do stringId(state, columns.annotationReturn(record, index)) end
	local genericCount = columns.annotationGenericCount(record)
	for index = 1, genericCount do
		local name, constraintText, defaultText = columns.annotationGeneric(record, index)
		stringId(state, name)
		stringId(state, constraintText)
		stringId(state, defaultText)
	end
	local overloadCount = columns.annotationOverloadCount(record)
	for index = 1, overloadCount do stringId(state, columns.annotationOverload(record, index)) end
	stringId(state, columns.annotationVararg(record))
	local operatorCount = columns.annotationOperatorCount(record)
	for index = 1, operatorCount do
		local op, paramText, typeText = columns.annotationOperator(record, index)
		stringId(state, op)
		stringId(state, paramText)
		stringId(state, typeText)
	end
	local predicateName, predicateType = columns.annotationPredicate(record)
	if predicateName then
		stringId(state, predicateName)
		stringId(state, predicateType)
	end
	local guardName = columns.annotationGuard(record)
	if guardName then stringId(state, guardName) end
	stringId(state, columns.annotationForward(record))
	stringId(state, columns.annotationModuleLoad(record))
	stringId(state, columns.annotationNonnil(record))
end

---@param state lye.skeleton.EncodeState
---@param record lye.skeleton.Function
local function returnStrings(state, record)
	local statementCount = columns.returnCount(record)
	for statementIndex = 1, statementCount do
		local valueCount = columns.returnValueCount(record, statementIndex)
		for valueIndex = 1, valueCount do
			local kind, expr = columns.returnValue(record, statementIndex, valueIndex)
			stringId(state, kind)
			rootStrings(state, expr)
		end
		local guardCount = columns.returnGuardCount(record, statementIndex)
		for guardIndex = 1, guardCount do
			local _, expr = columns.returnGuard(record, statementIndex, guardIndex)
			rootStrings(state, expr)
		end
	end
end

---@param state lye.skeleton.EncodeState
---@param functionRecord lye.skeleton.Function
local function functionStrings(state, functionRecord)
	stringId(state, functionRecord.id)
	stringId(state, functionRecord.name)
	recordParamStrings(state, functionRecord)
	annotationStrings(state, functionRecord)
	returnStrings(state, functionRecord)
	stringId(state, functionRecord.className)
	local summaryCount = columns.localCount(functionRecord)
	for summaryIndex = 1, summaryCount do
		stringId(state, columns.localName(functionRecord, summaryIndex))
		stringId(state, columns.localAnnotation(functionRecord, summaryIndex))
		local init = columns.localInit(functionRecord, summaryIndex)
		if init then rootStrings(state, init) end
		local writeCount = columns.localWriteCount(functionRecord, summaryIndex)
		for writeIndex = 1, writeCount do
			rootStrings(state, columns.localWriteExpr(functionRecord, summaryIndex, writeIndex))
		end
	end
	for writeIndex = 1, columns.fieldWriteCount(functionRecord) do
		stringId(state, state.source[columns.fieldWriteName(functionRecord, writeIndex)])
		stringId(state, columns.fieldWriteType(functionRecord, writeIndex))
		rootStrings(state, columns.fieldWriteBase(functionRecord, writeIndex))
		rootStrings(state, columns.fieldWriteValue(functionRecord, writeIndex))
	end
end

---@param value lye.skeleton.Skeleton
---@return table<string, integer>
---@return string[]
---@return integer
local function collectStrings(value)
	local state = encodeState()
	state.pool = value.pool
	state.source = value.strings
	for _, functionRecord in ipairs(value.functions) do
		functionStrings(state, functionRecord)
		stringId(state, columns.ownerGlobal(functionRecord))
	end
	if value.returnExpr then
		stringId(state, value.returnExpr.kind)
		rootStrings(state, value.returnExpr.expr)
	end
	local localCount = value.columns.fileLocalTotal
	for index = 1, localCount do
		stringId(state, columns.fileLocalName(value, index))
		stringId(state, columns.fileLocalValueKind(value, index))
		stringId(state, columns.fileLocalRequireName(value, index))
		stringId(state, columns.fileLocalAnnotation(value, index))
		local init = columns.fileLocalInit(value, index)
		if init then rootStrings(state, init) end
		local writeCount = columns.fileLocalWriteCount(value, index)
		for writeIndex = 1, writeCount do
			rootStrings(state, columns.fileLocalWriteExpr(value, index, writeIndex))
		end
	end
	for _, record in ipairs(value.exports) do
		stringId(state, record.base)
		stringId(state, record.field)
		stringId(state, record.valueKind)
		rootStrings(state, record.expr)
	end
	for _, record in ipairs(value.tables) do
		stringId(state, record.name)
		stringId(state, record.exportPath)
		textStrings(state, record.fields)
		for _, root in ipairs(record.fieldExprs) do rootStrings(state, root) end
		textStrings(state, record.writes)
		textStrings(state, record.writeTypes or {})
		for _, root in ipairs(record.writeExprs) do rootStrings(state, root) end
	end
	for _, class in ipairs(value.classes) do
		stringId(state, class.name)
		stringId(state, class.declaredBy)
		stringId(state, class.annotatedGlobal)
		for _, field in ipairs(class.fields) do
			stringId(state, field.name)
			stringId(state, field.type)
			stringId(state, field.visibility)
		end
		for _, write in ipairs(class.selfWrites) do
			stringId(state, write.field)
			rootStrings(state, write.expr)
		end
		genericStrings(state, class.generics)
		textStrings(state, class.parents)
		for _, operator in ipairs(class.operators) do
			stringId(state, operator.op)
			stringId(state, operator.paramText)
			stringId(state, operator.typeText)
		end
		if class.index then
			stringId(state, class.index.keyText)
			stringId(state, class.index.valueText)
		end
	end
	for _, record in ipairs(value.requires) do stringId(state, record.name) end
	for _, record in ipairs(value.globals) do stringId(state, record.name) end
	for _, record in ipairs(value.captures) do
		stringId(state, record.name)
		for _, root in ipairs(record.writes) do rootStrings(state, root) end
	end
	for _, record in ipairs(value.importWrites or {}) do
		stringId(state, record.module)
		stringId(state, record.path)
		stringId(state, record.field)
		rootStrings(state, record.expr)
	end
	for _, cast in ipairs(value.casts) do
		stringId(state, cast.name)
		stringId(state, cast.spec)
	end
	for _, cast in ipairs(value.inlineCasts) do stringId(state, cast.typeText) end
	for _, alias in ipairs(value.aliases) do
		stringId(state, alias.name)
		genericStrings(state, alias.generics)
		stringId(state, alias.typeText)
	end
	local localNames = {}
	for name in pairs(value.localByName or {}) do localNames[#localNames + 1] = name end
	table.sort(localNames)
	for _, name in ipairs(localNames) do stringId(state, name) end
	-- The source string pool is insertion-ordered: a patch appends new names, a cold build
	-- meets them in source order. Serializing the pool index would then make equal skeletons
	-- encode differently. Sort the used strings so the encoding is canonical.
	local list = {}
	for text, id in pairs(state.index) do
		list[#list + 1] = { id = id, text = text }
	end
	table.sort(list, function(a, b)
		if a.text ~= b.text then return a.text < b.text end
		return a.id < b.id
	end)
	local canonical = {}
	for rank = 1, #list do
		canonical[list[rank].text] = rank
		state.strings[rank] = list[rank].text
	end
	return canonical, state.strings, #list
end

---@param buffer_ lye.types.BinaryWriter
---@param state lye.skeleton.EncodeState
---@param root integer
local function putRoot(buffer_, state, root)
	local pool = state.pool
	if root == 0 then
		putU8(buffer_, 0)
		return
	end
	local base = root - 1
	local nodes = pool.rootCount[root]
	putVar(buffer_, nodes)
	for at = 1, nodes do
		local slot = base + at
		putU8(buffer_, pool.kind[slot] + pool.ref[slot] * 32)
		putU8(buffer_, pool.safe[slot])
		local operand = pool.a[slot]
		if pool.kind[slot] == expr.EXPR.functionLiteral then
			putVar(buffer_, operand)
		else
			putVar(buffer_, operand == 0 and 0 or operand - base)
		end
		operand = pool.b[slot]
		putVar(buffer_, operand == 0 and 0 or operand - base)
		operand = pool.c[slot]
		putVar(buffer_, operand == 0 and 0 or operand - base)
		local text = pool.text[slot]
		local textId = text == 0 and 0 or state.index[state.source[text]] --[[@as integer? ]]
		putVar(buffer_, textId or 0)
		putVar(buffer_, pool.refIndex[slot])
		putVar(buffer_, pool.refFunc[slot])
		local listLen = pool.listLen[slot]
		putVar(buffer_, listLen)
		if listLen > 0 then
			local start = pool.listStart[slot]
			for index = 1, listLen do
				local item = pool.listValues[start + index - 1]
				putVar(buffer_, item == 0 and 0 or item - base)
			end
		end
		local namesLen = pool.namesLen[slot]
		putVar(buffer_, namesLen)
		if namesLen > 0 then
			local start = pool.namesStart[slot]
			for index = 1, namesLen do
				local id = pool.listNames[start + index - 1]
				local nameId = id == 0 and 0 or state.index[state.source[id]] --[[@as integer? ]]
				putVar(buffer_, nameId or 0)
			end
		end
	end
end


---@param buffer_ lye.types.BinaryWriter
---@param state lye.skeleton.EncodeState
---@param record lye.skeleton.Function
local function putRecordParams(buffer_, state, record)
	local count = columns.paramCount(record)
	putU16(buffer_, count)
	for index = 1, count do
		putVar(buffer_, stringId(state, columns.paramName(record, index)))
		putVar(buffer_, stringId(state, columns.paramTypeText(record, index)))
		putU8(buffer_, (columns.paramOptional(record, index) and 1 or 0)
			+ (columns.paramNoescape(record, index) and 2 or 0))
	end
end

---@param buffer_ lye.types.BinaryWriter
---@param state lye.skeleton.EncodeState
---@param list lye.skeleton.Generic[]
local function putGenerics(buffer_, state, list)
	putU16(buffer_, #list)
	for _, generic in ipairs(list) do
		putVar(buffer_, stringId(state, generic.name))
		putVar(buffer_, stringId(state, generic.constraintText))
		putVar(buffer_, stringId(state, generic.defaultText))
		-- One byte of flags: 1 a pack (`A...`), 2 a `const` parameter.
		putU8(buffer_, (generic.pack and 1 or 0) + (generic.const and 2 or 0))
	end
end

---@param buffer_ lye.types.BinaryWriter
---@param state lye.skeleton.EncodeState
---@param list string[]
local function putTexts(buffer_, state, list)
	putU16(buffer_, #list)
	for _, text in ipairs(list) do putVar(buffer_, stringId(state, text)) end
end

---@param buffer_ lye.types.BinaryWriter
---@param state lye.skeleton.EncodeState
---@param list integer[]
local function putRoots(buffer_, state, list)
	putU16(buffer_, #list)
	for _, root in ipairs(list) do putRoot(buffer_, state, root) end
end

---@param buffer_ lye.types.BinaryWriter
---@param state lye.skeleton.EncodeState
---@param record lye.skeleton.Function
local function putAnnotations(buffer_, state, record)
	local paramCount = columns.annotationParamCount(record)
	putU16(buffer_, paramCount)
	for index = 1, paramCount do
		local name, typeText, optional, noescape = columns.annotationParam(record, index)
		putVar(buffer_, stringId(state, name))
		putVar(buffer_, stringId(state, typeText))
		putU8(buffer_, (optional and 1 or 0) + (noescape and 2 or 0))
	end
	local returnCount = columns.annotationReturnCount(record)
	putU16(buffer_, returnCount)
	for index = 1, returnCount do
		putVar(buffer_, stringId(state, columns.annotationReturn(record, index)))
	end
	local genericCount = columns.annotationGenericCount(record)
	putU16(buffer_, genericCount)
	for index = 1, genericCount do
		local name, constraintText, defaultText, pack, isConst = columns.annotationGeneric(record, index)
		putVar(buffer_, stringId(state, name))
		putVar(buffer_, stringId(state, constraintText))
		putVar(buffer_, stringId(state, defaultText))
		putU8(buffer_, (pack and 1 or 0) + (isConst and 2 or 0))
	end
	local overloadCount = columns.annotationOverloadCount(record)
	putU16(buffer_, overloadCount)
	for index = 1, overloadCount do
		putVar(buffer_, stringId(state, columns.annotationOverload(record, index)))
	end
	putVar(buffer_, stringId(state, columns.annotationVararg(record)))
	putU8(buffer_, columns.annotationDeprecated(record) and 1 or 0)
	putU8(buffer_, columns.annotationNodiscard(record) and 1 or 0)
	putU8(buffer_, columns.annotationAsync(record) and 1 or 0)
	local operatorCount = columns.annotationOperatorCount(record)
	putU16(buffer_, operatorCount)
	for index = 1, operatorCount do
		local op, paramText, typeText = columns.annotationOperator(record, index)
		putVar(buffer_, stringId(state, op))
		putVar(buffer_, stringId(state, paramText))
		putVar(buffer_, stringId(state, typeText))
	end
	local predicateName, predicateType, predicateNegated, predicateAsserts =
		columns.annotationPredicate(record)
	putU8(buffer_, predicateName and 1 or 0)
	if predicateName then
		putVar(buffer_, stringId(state, predicateName))
		putVar(buffer_, stringId(state, predicateType))
		putU8(buffer_, predicateNegated and 1 or 0)
		putU8(buffer_, predicateAsserts and 1 or 0)
	end
	local guardName, guardTruth = columns.annotationGuard(record)
	putU8(buffer_, guardName and 1 or 0)
	if guardName then
		putVar(buffer_, stringId(state, guardName))
		putU8(buffer_, guardTruth and 1 or 0)
	end
	local forward = columns.annotationForward(record)
	putU8(buffer_, forward and 1 or 0)
	if forward then putVar(buffer_, stringId(state, forward)) end
	local moduleLoad = columns.annotationModuleLoad(record)
	putU8(buffer_, moduleLoad and 1 or 0)
	if moduleLoad then putVar(buffer_, stringId(state, moduleLoad)) end
	local nonnil = columns.annotationNonnil(record)
	putU8(buffer_, nonnil and 1 or 0)
	if nonnil then putVar(buffer_, stringId(state, nonnil)) end
end

---@param value lye.skeleton.Skeleton
---@return string
function serialize.encode(value)
	local index, strings, count = collectStrings(value)
	local state = { index = index, strings = strings, count = count, pool = value.pool,
		source = value.strings }
	local output = serialFormat.newWriter()
	putU32(output, MAGIC)
	putU32(output, #value.functions)
	putU32(output, value.columns.fileLocalTotal)
	putI32(output, value.textLength)
	putHash(output, value.hash)
	putHash(output, value.declHash)
	putHash(output, value.learnedHash or 0)
	putU8(output, value.definition and 1 or 0)
	putU16(output, count)
	for id = 1, count do putBytes(output, strings[id] --[[@as string ]]) end
	for _, functionRecord in ipairs(value.functions) do
		putVar(output, stringId(state, functionRecord.id))
		putVar(output, stringId(state, functionRecord.name))
		putI32(output, functionRecord.start)
		putI32(output, functionRecord.stop)
		putI32(output, functionRecord.bodyStart)
		putI32(output, functionRecord.bodyStop)
		putU8(output, functionRecord.isMethod and 1 or 0)
		putU8(output, functionRecord.isVararg and 1 or 0)
		putU32(output, functionRecord.parent)
		putHash(output, functionRecord.bodyHash)
		putHash(output, functionRecord.annotationHash or 0)
		putHash(output, functionRecord.sigHash)
		putHash(output, functionRecord.returnsHash)
		putU8(output, functionRecord.fallsOffEnd and 1 or 0)
		putVar(output, stringId(state, functionRecord.className))
		putRecordParams(output, state, functionRecord)
		putAnnotations(output, state, functionRecord)
		local statementCount = columns.returnCount(functionRecord)
		putU16(output, statementCount)
		for statementIndex = 1, statementCount do
			local valueCount = columns.returnValueCount(functionRecord, statementIndex)
			putU16(output, valueCount)
			for valueIndex = 1, valueCount do
				local kind, expr = columns.returnValue(functionRecord, statementIndex, valueIndex)
				putVar(output, stringId(state, kind))
				putRoot(output, state, expr)
			end
			local guardCount = columns.returnGuardCount(functionRecord, statementIndex)
			putU16(output, guardCount)
			for guardIndex = 1, guardCount do
				local positive, expr = columns.returnGuard(functionRecord, statementIndex, guardIndex)
				putU8(output, positive and 1 or 0)
				putRoot(output, state, expr)
			end
		end
		local summaryCount = columns.localCount(functionRecord)
		putU16(output, summaryCount)
		for summaryIndex = 1, summaryCount do
			putVar(output, stringId(state, columns.localName(functionRecord, summaryIndex)))
			putVar(output, stringId(state, columns.localAnnotation(functionRecord, summaryIndex)))
			putU32(output, columns.localWrites(functionRecord, summaryIndex))
			local init = columns.localInit(functionRecord, summaryIndex)
			putU8(output, init and 1 or 0)
			if init then putRoot(output, state, init) end
			local writeCount = columns.localWriteCount(functionRecord, summaryIndex)
			putU16(output, writeCount)
			for writeIndex = 1, writeCount do
				putRoot(output, state, columns.localWriteExpr(functionRecord, summaryIndex, writeIndex))
			end
			putVar(output, columns.localTableIndex(functionRecord, summaryIndex) or 0)
			putVar(output, columns.localResultPosition(functionRecord, summaryIndex) or 0)
		end
		local fieldWriteCount = columns.fieldWriteCount(functionRecord)
		putU16(output, fieldWriteCount)
		for writeIndex = 1, fieldWriteCount do
			local fieldId = state.index[state.source[columns.fieldWriteName(functionRecord, writeIndex)]] --[[@as integer ]]
			putVar(output, fieldId)
			putVar(output, stringId(state, columns.fieldWriteType(functionRecord, writeIndex)))
			putRoot(output, state, columns.fieldWriteBase(functionRecord, writeIndex))
			putRoot(output, state, columns.fieldWriteValue(functionRecord, writeIndex))
		end
		putHash(output, functionRecord.fieldWritesHash)
	end
	for index = 1, #value.functions do
		local record = value.functions[index]
		putU32(output, columns.ownerExecution(record))
		putU32(output, columns.ownerLocal(record))
		putVar(output, stringId(state, columns.ownerGlobal(record)))
	end
	putU8(output, value.returnExpr and 1 or 0)
	if value.returnExpr then
		putVar(output, stringId(state, value.returnExpr.kind))
		putRoot(output, state, value.returnExpr.expr)
	end
	for index = 1, value.columns.fileLocalTotal do
		putVar(output, stringId(state, columns.fileLocalName(value, index)))
		putI32(output, columns.fileLocalStart(value, index))
		putVar(output, stringId(state, columns.fileLocalValueKind(value, index)))
		putVar(output, stringId(state, columns.fileLocalRequireName(value, index)))
		putVar(output, stringId(state, columns.fileLocalAnnotation(value, index)))
		putU8(output, columns.fileLocalOneAssignment(value, index) and 1 or 0)
		putU32(output, columns.fileLocalWrites(value, index))
		local init = columns.fileLocalInit(value, index)
		putU8(output, init and 1 or 0)
		if init then putRoot(output, state, init) end
		local writeCount = columns.fileLocalWriteCount(value, index)
		putU16(output, writeCount)
		for writeIndex = 1, writeCount do
			putRoot(output, state, columns.fileLocalWriteExpr(value, index, writeIndex))
		end
		putU16(output, writeCount)
		for writeIndex = 1, writeCount do
			putU32(output, columns.fileLocalWriteOwner(value, index, writeIndex))
		end
		putU32(output, columns.fileLocalFunction(value, index) or 0)
		putU32(output, columns.fileLocalTable(value, index) or 0)
		putU32(output, columns.fileLocalResultPosition(value, index))
	end
	putU32(output, #value.exports)
	for _, record in ipairs(value.exports) do
		putVar(output, stringId(state, record.base))
		putVar(output, stringId(state, record.field))
		putVar(output, stringId(state, record.valueKind))
		putU32(output, record.functionIndex or 0)
		putRoot(output, state, record.expr)
	end
	putU32(output, #value.tables)
	for _, record in ipairs(value.tables) do
		putVar(output, stringId(state, record.name))
		putI32(output, record.start)
		putVar(output, record.functionIndex or 0)
		putU8(output, record.definite and 1 or 0)
		putU8(output, record.dynamicWrites and 1 or 0)
		putU8(output, record.metatable and 1 or 0)
		putVar(output, stringId(state, record.exportPath))
		putTexts(output, state, record.fields)
		putRoots(output, state, record.fieldExprs)
		putTexts(output, state, record.writes)
		putRoots(output, state, record.writeExprs)
		local writeTypes, typeCount = record.writeTypes, 0
		if writeTypes then
			for index = 1, #record.writes do if writeTypes[index] ~= nil then typeCount = typeCount + 1 end end
		end
		putU16(output, typeCount)
		if typeCount > 0 and writeTypes then
			for index = 1, #record.writes do
				local text = writeTypes[index]
				if text ~= nil then
					putU16(output, index)
					putVar(output, stringId(state, text))
				end
			end
		end
		local writeLearned, learnedCount = record.writeLearned, 0
		if writeLearned then
			for index = 1, #record.writes do if writeLearned[index] ~= nil then learnedCount = learnedCount + 1 end end
		end
		putU16(output, learnedCount)
		if learnedCount > 0 and writeLearned then
			for index = 1, #record.writes do
				local learned = writeLearned[index]
				if learned ~= nil then
					putU16(output, index)
					putU8(output, learned and 1 or 0)
				end
			end
		end
		local writeNil, nilCount = record.writeNil, 0
		if writeNil then
			for index = 1, #record.writes do if writeNil[index] ~= nil then nilCount = nilCount + 1 end end
		end
		putU16(output, nilCount)
		if nilCount > 0 and writeNil then
			for index = 1, #record.writes do
				local isNil = writeNil[index]
				if isNil ~= nil then
					putU16(output, index)
					putU8(output, isNil and 1 or 0)
				end
			end
		end
		local writeConditional, conditionalCount = record.writeConditional, 0
		if writeConditional then
			for index = 1, #record.writes do
				if writeConditional[index] ~= nil then conditionalCount = conditionalCount + 1 end
			end
		end
		putU16(output, conditionalCount)
		if conditionalCount > 0 and writeConditional then
			for index = 1, #record.writes do
				local conditional = writeConditional[index]
				if conditional ~= nil then
					putU16(output, index)
					putU8(output, conditional and 1 or 0)
				end
			end
		end
	end
	putU32(output, #value.classes)
	for _, class in ipairs(value.classes) do
		putVar(output, stringId(state, class.name))
		putVar(output, stringId(state, class.declaredBy))
		putVar(output, stringId(state, class.annotatedGlobal))
		putU8(output, class.interface and 1 or 0)
		putI32(output, class.start or 0)
		putI32(output, class.stop or 0)
		putU32(output, class.annotatedLocal or 0)
		putI32(output, class.annotatedStart or 0)
		putU32(output, class.methodTable or 0)
		putHash(output, class.learnedHash or 0)
		putU16(output, #class.fields)
		for _, field in ipairs(class.fields) do
			putVar(output, stringId(state, field.name))
			putVar(output, stringId(state, field.type))
			putU8(output, field.optional and 1 or 0)
			putVar(output, stringId(state, field.visibility))
			putU8(output, field.const and 1 or 0)
			putU8(output, field.deprecated and 1 or 0)
		end
		putU16(output, #class.selfWrites)
		for _, write in ipairs(class.selfWrites) do
			putVar(output, stringId(state, write.field))
			putU32(output, write.functionIndex)
			putRoot(output, state, write.expr)
		end
		putGenerics(output, state, class.generics)
		putTexts(output, state, class.parents)
		-- One start/stop pair per parent, in the same order as the texts. A synthesized class has
		-- none, and an annotation whose parent could not be located in the text writes zeroes; the
		-- decoder answers `nil` for those, which is the same absence a full build leaves.
		for index = 1, #class.parents do
			putI32(output, (class.parentStarts and class.parentStarts[index]) or 0)
		end
		for index = 1, #class.parents do
			putI32(output, (class.parentStops and class.parentStops[index]) or 0)
		end
		putU16(output, #class.operators)
		for _, operator in ipairs(class.operators) do
			putVar(output, stringId(state, operator.op))
			putVar(output, stringId(state, operator.paramText))
			putVar(output, stringId(state, operator.typeText))
		end
		putU8(output, class.index and 1 or 0)
		if class.index then
			putVar(output, stringId(state, class.index.keyText))
			putVar(output, stringId(state, class.index.valueText))
			putU8(output, class.index.total and 1 or 0)
			putI32(output, class.index.start or 0)
			putI32(output, class.index.stop or 0)
		end
		putU16(output, #class.constructorIndex)
		for _, index in ipairs(class.constructorIndex) do putU32(output, index) end
	end
	putU32(output, #value.requires)
	for _, record in ipairs(value.requires) do
		putVar(output, stringId(state, record.name))
		putI32(output, record.start)
	end
	putU32(output, #value.globals)
	for _, record in ipairs(value.globals) do
		putVar(output, stringId(state, record.name))
		putI32(output, record.start)
	end
	putU32(output, #value.cdefs)
	for _, record in ipairs(value.cdefs) do
		putI32(output, record.start)
		putI32(output, record.stop)
	end
	putU32(output, #value.captures)
	for _, record in ipairs(value.captures) do
		putVar(output, stringId(state, record.name))
		putI32(output, record.declStart)
		putU16(output, #record.owners)
		for _, owner in ipairs(record.owners) do putU32(output, owner) end
		putRoots(output, state, record.writes)
	end
	putU32(output, #(value.importWrites or {}))
	for _, record in ipairs(value.importWrites or {}) do
		putVar(output, stringId(state, record.module))
		putVar(output, stringId(state, record.path))
		putVar(output, stringId(state, record.field))
		putRoot(output, state, record.expr)
		putU32(output, record.owner or 0)
	end
	putU32(output, #value.aliases)
	for _, alias in ipairs(value.aliases) do
		putVar(output, stringId(state, alias.name))
		putGenerics(output, state, alias.generics)
		putVar(output, stringId(state, alias.typeText))
		putI32(output, alias.start)
		putI32(output, alias.stop)
		putU32(output, alias.opaque and 1 or 0)
	end
	putU32(output, #value.casts)
	for _, cast in ipairs(value.casts) do
		putVar(output, stringId(state, cast.name))
		putI32(output, cast.offset)
		putVar(output, stringId(state, cast.spec))
	end
	putU32(output, #value.inlineCasts)
	for _, cast in ipairs(value.inlineCasts) do
		putI32(output, cast.exprStart)
		putI32(output, cast.exprStop)
		putVar(output, stringId(state, cast.typeText))
	end
	-- The name-to-table map a table local and an alias of one add. Built records hold the table
	-- record itself; the encoded form stores its index so a decoded skeleton answers the same.
	local tableIndexByName = {}
	for index = 1, #value.tables do tableIndexByName[value.tables[index]] = index end
	local sortedLocalNames = {}
	local localByName = value.localByName --[[@as table<string, lye.skeleton.Table>? ]]
	for name in pairs(localByName or {}) do sortedLocalNames[#sortedLocalNames + 1] = name end
	table.sort(sortedLocalNames)
	local localNameCount = 0
	for index = 1, #sortedLocalNames do
		if tableIndexByName[(localByName --[[@as table<string, lye.skeleton.Table> ]])[sortedLocalNames[index]]] ~= nil then
			localNameCount = localNameCount + 1
		end
	end
	putU32(output, localNameCount)
	if localNameCount > 0 then
		local namesMap = localByName --[[@as table<string, lye.skeleton.Table> ]]
		for index = 1, #sortedLocalNames do
			local name = sortedLocalNames[index]
			local at = tableIndexByName[namesMap[name]]
			if at ~= nil then
				putVar(output, stringId(state, name))
				putU16(output, at)
			end
		end
	end
	-- Annotation type spans are their own section: the annotation wire format stays as it was,
	-- and a decoded function reads the same columns a built one does.
	for index = 1, #value.functions do
		local record = value.functions[index]
		local paramCount = columns.annotationParamCount(record)
		putU16(output, paramCount)
		for item = 1, paramCount do
			local start, stop = columns.annotationParamTypeSpan(record, item)
			putI32(output, start or -1)
			putI32(output, stop or -1)
		end
		local returnCount = columns.annotationReturnCount(record)
		putU16(output, returnCount)
		for item = 1, returnCount do
			local start, stop = columns.annotationReturnSpan(record, item)
			putI32(output, start or -1)
			putI32(output, stop or -1)
		end
		local overloadCount = columns.annotationOverloadCount(record)
		putU16(output, overloadCount)
		for item = 1, overloadCount do
			local start, stop = columns.annotationOverloadSpan(record, item)
			putI32(output, start or -1)
			putI32(output, stop or -1)
		end
	end
	return output.buf:tostring()
end

-- ---------------------------------------------------------------------------
-- Decoding

---@class lye.skeleton.Reader
---@field ptr ffi.ptr<ffi.uint8_t>
---@field len integer
---@field at integer

---@param reader lye.skeleton.Reader
---@param size integer
---@return ffi.ptr<ffi.uint8_t>
local function take(reader, size)
	local at = reader.at
	assert(at >= 0 and size >= 0 and at + size <= reader.len, "skeleton record is truncated")
	reader.at = at + size
	return reader.ptr + at
end

---@param reader lye.skeleton.Reader
---@return integer
local function getU8(reader)
	return ffi.cast("const uint8_t*", take(reader, 1))[0]
end

---@param reader lye.skeleton.Reader
---@return integer
local function getU16(reader)
	return ffi.cast("const uint16_t*", take(reader, 2))[0]
end

---@param reader lye.skeleton.Reader
---@return integer
local function getU32(reader)
	local at = reader.at
	assert(at >= 0 and at + 4 <= reader.len, "skeleton record is truncated")
	local value = serialFormat.readU32(reader)
	assert(reader.at == at + 4)
	return value
end

---@param reader lye.skeleton.Reader
---@return integer
local function getVar(reader)
	local byte = getU8(reader)
	local value = (byte % 128)
	if byte < 128 then return value end
	local shift = 128
	byte = getU8(reader)
	value = value + (byte % 128) * shift
	if byte < 128 then return value end
	shift = shift * 128
	byte = getU8(reader)
	value = value + (byte % 128) * shift
	if byte < 128 then return value end
	shift = shift * 128
	byte = getU8(reader)
	value = value + (byte % 128) * shift
	if byte < 128 then return value end
	shift = shift * 128
	byte = getU8(reader)
	value = value + (byte % 128) * shift
	if byte < 128 then return value end
	shift = shift * 128
	while true do
		byte = getU8(reader)
		value = value + (byte % 128) * shift
		if byte < 128 then return value end
		shift = shift * 128
	end
end

---@param reader lye.skeleton.Reader
---@return integer
local function getI32(reader)
	local at = reader.at
	assert(at >= 0 and at + 4 <= reader.len, "skeleton record is truncated")
	local value = serialFormat.readI32(reader)
	assert(reader.at == at + 4)
	return value
end

---@param reader lye.skeleton.Reader
---@return number
local function getHash(reader)
	local low = getU32(reader)
	local high = getU32(reader)
	return high * 4294967296 + low
end

---@param reader lye.skeleton.Reader
---@return string
local function getBytes(reader)
	local length = getU32(reader)
	if length == 0 then return "" end
	assert(length <= reader.len - reader.at, "skeleton string is truncated")
	local pointer = take(reader, length)
	return ffi.string(pointer, length)
end

---@param reader lye.skeleton.Reader
---@param strings string[]
---@return string?
local function optString(reader, strings)
	local id = getVar(reader)
	if id == 0 then return nil end
	return strings[id]
end

---@param reader lye.skeleton.Reader
---@param strings string[]
---@return string
local function requiredString(reader, strings)
	return strings[getVar(reader)] or ""
end

---@param reader lye.skeleton.Reader
---@param pool lye.skeleton.ExprPool
---@param strings string[]
---@return integer
local function getRoot(reader, pool, strings)
	local nodes = getVar(reader)
	if nodes == 0 then return 0 end
	local base = pool.count
	expr.reservePool(pool, nodes, 0, 0)
	for at = 1, nodes do
		local slot = base + at
		local packed = getU8(reader)
		pool.kind[slot] = packed % 32
		pool.ref[slot] = math.floor(packed / 32)
		pool.safe[slot] = getU8(reader)
		local operand
		if pool.kind[slot] == expr.EXPR.functionLiteral then
			pool.a[slot] = getVar(reader)
		else
			operand = getVar(reader)
			pool.a[slot] = operand == 0 and 0 or base + operand
		end
		operand = getVar(reader)
		pool.b[slot] = operand == 0 and 0 or base + operand
		operand = getVar(reader)
		pool.c[slot] = operand == 0 and 0 or base + operand
		pool.text[slot] = getVar(reader)
		pool.refIndex[slot] = getVar(reader)
		pool.refFunc[slot] = getVar(reader)
		local listLen = getVar(reader)
		pool.listLen[slot] = listLen
		pool.listStart[slot] = 0
		if listLen > 0 then
			expr.reservePool(pool, 0, listLen, 0)
			local start = pool.listCount + 1
			pool.listStart[slot] = start
			for index = 1, listLen do
				local item = getVar(reader)
				pool.listValues[start + index - 1] = item == 0 and 0 or base + item
			end
			pool.listCount = start + listLen - 1
		end
		local namesLen = getVar(reader)
		pool.namesLen[slot] = namesLen
		pool.namesStart[slot] = 0
		if namesLen > 0 then
			expr.reservePool(pool, 0, 0, namesLen)
			local start = pool.listNameCount + 1
			pool.namesStart[slot] = start
			for index = 1, namesLen do
				pool.listNames[start + index - 1] = getVar(reader)
			end
			pool.listNameCount = start + namesLen - 1
		end
	end
	pool.count = base + nodes
	local root = base + 1
	pool.rootCount[root] = nodes
	return root
end

---@param reader lye.skeleton.Reader
---@param strings string[]
---@return lye.skeleton.Param[]
local function getRecordParams(reader, strings)
	local count = getU16(reader)
	if count == 0 then return shared.EMPTY_LIST end
	local list = {}
	for index = 1, count do
		local name = requiredString(reader, strings)
		local typeText = optString(reader, strings)
		local flags = getU8(reader)
		list[index] = {
			name = name,
			typeText = typeText,
			optional = flags % 2 == 1,
			noescape = flags >= 2 or nil,
		}
	end
	return list
end

---@param reader lye.skeleton.Reader
---@param strings string[]
---@return lye.skeleton.Param[]
local function getParams(reader, strings)
	local count = getU16(reader)
	if count == 0 then return shared.EMPTY_LIST end
	local list = {}
	for index = 1, count do
		local name = requiredString(reader, strings)
		local typeText = optString(reader, strings)
		local flags = getU8(reader)
		list[index] = {
			name = name,
			typeText = typeText,
			optional = flags % 2 == 1,
			noescape = flags >= 2 or nil,
		}
	end
	return list
end

---@param reader lye.skeleton.Reader
---@param strings string[]
---@return lye.skeleton.Generic[]
local function getGenerics(reader, strings)
	local count = getU16(reader)
	if count == 0 then return shared.EMPTY_LIST end
	local list = {}
	for index = 1, count do
		local name = requiredString(reader, strings)
		local constraintText = optString(reader, strings)
		local defaultText = optString(reader, strings)
		local flags = getU8(reader)
		list[index] = {
			name = name,
			constraintText = constraintText,
			defaultText = defaultText,
			pack = flags % 2 == 1 or nil,
			const = math.floor(flags / 2) % 2 == 1 or nil,
		}
	end
	return list
end

---@param reader lye.skeleton.Reader
---@param strings string[]
---@return string[]
local function getTexts(reader, strings)
	local count = getU16(reader)
	if count == 0 then return shared.EMPTY_LIST end
	local list = {}
	for index = 1, count do list[index] = requiredString(reader, strings) end
	return list
end

---@param reader lye.skeleton.Reader
---@param pool lye.skeleton.ExprPool
---@param strings string[]
---@return integer[]
local function getRoots(reader, pool, strings)
	local count = getU16(reader)
	local list = {}
	for index = 1, count do list[index] = getRoot(reader, pool, strings) end
	return list
end

---@param reader lye.skeleton.Reader
---@param pool lye.skeleton.ExprPool
---@param strings string[]
---@return lye.skeleton.Annotations
local function getAnnotations(reader, pool, strings)
	---@type lye.skeleton.Annotations
	local annotations = {
		params = getParams(reader, strings),
		returns = getTexts(reader, strings),
		generics = getGenerics(reader, strings),
		overloads = getTexts(reader, strings),
		varargTypeText = optString(reader, strings),
		deprecated = getU8(reader) ~= 0,
		nodiscard = getU8(reader) ~= 0,
		async = getU8(reader) ~= 0,
		operators = {},
		predicate = nil,
	}
	local operatorCount = getU16(reader)
	for index = 1, operatorCount do
		annotations.operators[index] = {
			op = requiredString(reader, strings),
			paramText = requiredString(reader, strings),
			typeText = requiredString(reader, strings),
		}
	end
	if getU8(reader) ~= 0 then
		annotations.predicate = {
			name = requiredString(reader, strings),
			typeText = requiredString(reader, strings),
			negated = getU8(reader) ~= 0,
			asserts = getU8(reader) ~= 0,
		}
	end
	if getU8(reader) ~= 0 then
		annotations.guardParam = requiredString(reader, strings)
		annotations.guardTruth = getU8(reader) ~= 0
	end
	if getU8(reader) ~= 0 then annotations.forward = requiredString(reader, strings) end
	if getU8(reader) ~= 0 then annotations.moduleLoad = requiredString(reader, strings) end
	if getU8(reader) ~= 0 then annotations.nonnil = requiredString(reader, strings) end
	return shared.annotations(annotations)
end

--- Decode the full record tree. Opened files call this through the lazy proxy below.
---@param pointer ffi.ptr<ffi.uint8_t>
---@param length integer
---@return lye.skeleton.Skeleton
local function materialize(pointer, length)
	local reader = { ptr = ffi.cast("const uint8_t*", pointer), len = length, at = 0 }
	assert(getU32(reader) == MAGIC, "not a skeleton")
	local functionCount = getU32(reader)
	local localCount = getU32(reader)
	local textLength = getI32(reader)
	local moduleHash = getHash(reader)
	local declHash = getHash(reader)
	local learnedHash = getHash(reader)
	local definition = getU8(reader) ~= 0
	local stringCount = getU16(reader)
	local strings = {}
	for id = 1, stringCount do strings[id] = getBytes(reader) end
	local stringHashes = {}
	for id = 1, stringCount do stringHashes[id] = hash.textHash(strings[id] --[[@as string ]]) end
	local pool = expr.newPool()
	---@type lye.skeleton.FunctionBuild[]
	local functions = {}
	for index = 1, functionCount do
		local record = {
			id = requiredString(reader, strings),
			name = optString(reader, strings),
			start = getI32(reader),
			stop = getI32(reader),
			bodyStart = getI32(reader),
			bodyStop = getI32(reader),
			isMethod = getU8(reader) ~= 0,
			isVararg = getU8(reader) ~= 0,
			parent = getU32(reader),
			bodyHash = getHash(reader),
			annotationHash = getHash(reader),
			sigHash = getHash(reader),
			returnsHash = getHash(reader),
			fallsOffEnd = getU8(reader) ~= 0,
			className = optString(reader, strings),
			params = getRecordParams(reader, strings),
			annotations = getAnnotations(reader, pool, strings),
			returns = {},
			locals = {},
		}
		local returnCount = getU16(reader)
		for returnIndex = 1, returnCount do
			local statement = { values = shared.EMPTY_LIST, guards = EMPTY_GUARDS }
			local valueCount = getU16(reader)
			if valueCount > 0 then statement.values = {} end
			for valueIndex = 1, valueCount do
				statement.values[valueIndex] = {
					kind = requiredString(reader, strings),
					expr = getRoot(reader, pool, strings),
				}
			end
			local guardCount = getU16(reader)
			if guardCount > 0 then
				local guards = {}
				for guardIndex = 1, guardCount do
					guards[guardIndex] = {
						positive = getU8(reader) ~= 0,
						expr = getRoot(reader, pool, strings),
					}
				end
				statement.guards = guards
			end
			record.returns[returnIndex] = statement
		end
		if returnCount == 0 then record.returns = shared.EMPTY_LIST end
			local summaryCount = getU16(reader)
		for summaryIndex = 1, summaryCount do
			local summary = {
				name = requiredString(reader, strings),
				annotationType = optString(reader, strings),
				writes = getU32(reader),
			}
			if getU8(reader) ~= 0 then summary.init = getRoot(reader, pool, strings) end
			summary.writeExprs = getRoots(reader, pool, strings)
			local tableIndex = getVar(reader)
			summary.tableIndex = tableIndex ~= 0 and tableIndex or nil
			local resultPosition = getVar(reader)
			summary.resultPosition = resultPosition ~= 0 and resultPosition or nil
			record.locals[summaryIndex] = summary
		end
		if summaryCount == 0 then record.locals = shared.EMPTY_LIST end
		local fieldWriteCount = getU16(reader)
		if fieldWriteCount > 0 then
			local writes = {}
			for writeIndex = 1, fieldWriteCount do
				writes[writeIndex] = {
					name = getVar(reader),
					typeText = optString(reader, strings),
					base = getRoot(reader, pool, strings),
					value = getRoot(reader, pool, strings),
				}
			end
			record.fieldWrites = writes
		end
		record.fieldWritesHash = getHash(reader)
		functions[index] = record --[[@as lye.skeleton.FunctionBuild]]
	end
	local ownerExecution = ffi.new("uint32_t[?]", functionCount)
	local ownerLocal = ffi.new("uint32_t[?]", functionCount)
	local ownerGlobal = {}
	for index = 1, functionCount do
		ownerExecution[index - 1] = getU32(reader)
		ownerLocal[index - 1] = getU32(reader)
		ownerGlobal[index] = optString(reader, strings)
	end
	local store = columns.packReturns(functions, functions)
	columns.packParams(store, functions, functions)
	columns.packLocals(store, functions, functions)
	columns.packAnnotations(store, functions, functions)
	store.functionOwnerExecution = ownerExecution
	store.functionOwnerLocal = ownerLocal
	store.functionOwnerGlobal = ownerGlobal --[[@as string[] ]]
	-- A built record carries its owner base as fields, and the consumers that attach a
	-- definition's methods to its class read those fields, not the columns. A decoded skeleton
	-- must answer like the build it came from.
	for index = 1, functionCount do
		local record = functions[index] --[[@as lye.skeleton.FunctionBuild]]
		local execution = ownerExecution[index - 1]
		local localOwner = ownerLocal[index - 1]
		record.ownerExecution = execution ~= 0 and execution or nil
		record.ownerLocal = localOwner ~= 0 and localOwner or nil
		record.ownerGlobal = ownerGlobal[index]
	end
	columns.packFieldWrites(store, functions, functions)
	for index = 1, functionCount do
		local clearing = functions[index] --[[@as table<string, unknown> ]]
		clearing.returns = nil
		clearing.params = nil
		clearing.locals = nil
		clearing.annotations = nil
		clearing.fieldWrites = nil
	end
	local returnExpr = nil
	if getU8(reader) ~= 0 then
		returnExpr = {
			kind = requiredString(reader, strings),
			expr = getRoot(reader, pool, strings),
		}
	end
	---@type lye.skeleton.Local[]
	local locals = {}
	for index = 1, localCount do
		local record = {
			name = requiredString(reader, strings),
			start = getI32(reader),
			valueKind = requiredString(reader, strings),
			requireName = optString(reader, strings),
			annotationType = optString(reader, strings),
			oneAssignment = getU8(reader) ~= 0,
			writes = getU32(reader),
		}
		if getU8(reader) ~= 0 then record.init = getRoot(reader, pool, strings) end
		record.writeExprs = getRoots(reader, pool, strings)
		local ownerCount = getU16(reader)
		record.writeOwners = {}
		for ownerIndex = 1, ownerCount do record.writeOwners[ownerIndex] = getU32(reader) end
		local functionIndex = getU32(reader)
		record.functionIndex = functionIndex ~= 0 and functionIndex or nil
		record.tableIndex = getU32(reader)
		record.resultPosition = getU32(reader)
		locals[index] = record --[[@as lye.skeleton.Local]]
	end
	columns.packFileLocals(store, locals)
	local exports = {}
	local exportCount = getU32(reader)
	for index = 1, exportCount do
		local functionIndex = 0
		local record = {
			base = requiredString(reader, strings),
			field = requiredString(reader, strings),
			valueKind = requiredString(reader, strings),
		}
		functionIndex = getU32(reader)
		record.functionIndex = functionIndex ~= 0 and functionIndex or nil
		record.expr = getRoot(reader, pool, strings)
		exports[index] = record
	end
	local tables = {}
	local tableCount = getU32(reader)
	for index = 1, tableCount do
		local name = requiredString(reader, strings)
		local start = getI32(reader)
		local functionIndex = getVar(reader)
		local definite = getU8(reader) ~= 0
		local record = {
			name = name,
			start = start,
			functionIndex = functionIndex ~= 0 and functionIndex or nil,
			definite = definite or nil,
			dynamicWrites = getU8(reader) ~= 0 or nil,
			metatable = getU8(reader) ~= 0 or nil,
			exportPath = optString(reader, strings),
			fields = getTexts(reader, strings),
			fieldExprs = getRoots(reader, pool, strings),
			writes = getTexts(reader, strings),
			writeExprs = getRoots(reader, pool, strings),
		}
		local typeCount = getU16(reader)
		if typeCount > 0 then
			record.writeTypes = {}
			for typeIndex = 1, typeCount do
				local slot = getU16(reader)
				record.writeTypes[slot] = requiredString(reader, strings)
			end
		end
		local learnedCount = getU16(reader)
		if learnedCount > 0 then
			record.writeLearned = {}
			for learnedIndex = 1, learnedCount do
				local slot = getU16(reader)
				record.writeLearned[slot] = getU8(reader) ~= 0
			end
		end
		local nilCount = getU16(reader)
		if nilCount > 0 then
			record.writeNil = {}
			for nilIndex = 1, nilCount do
				local slot = getU16(reader)
				record.writeNil[slot] = getU8(reader) ~= 0
			end
		end
		local conditionalCount = getU16(reader)
		if conditionalCount > 0 then
			record.writeConditional = {}
			for conditionalIndex = 1, conditionalCount do
				local slot = getU16(reader)
				record.writeConditional[slot] = getU8(reader) ~= 0
			end
		end
		tables[index] = record
	end
	local classes = {}
	local classCount = getU32(reader)
	for index = 1, classCount do
		local name = requiredString(reader, strings)
		local declaredBy = optString(reader, strings)
		local annotatedGlobal = optString(reader, strings)
		local interface = getU8(reader) ~= 0
		local start = getI32(reader)
		local stop = getI32(reader)
		local annotatedLocal = getU32(reader)
		local annotatedStart = getI32(reader)
		local methodTable = getU32(reader)
		local classLearnedHash = getHash(reader)
		local class = {
			name = name,
			declaredBy = declaredBy,
			interface = interface or nil,
			annotatedGlobal = annotatedGlobal,
			start = start ~= 0 and start or nil,
			stop = stop ~= 0 and stop or nil,
			annotatedLocal = annotatedLocal ~= 0 and annotatedLocal or nil,
			annotatedStart = annotatedStart ~= 0 and annotatedStart or nil,
			methodTable = methodTable ~= 0 and methodTable or nil,
			learnedHash = classLearnedHash,
			fields = {},
			selfWrites = {},
		}
		local fieldCount = getU16(reader)
		for fieldIndex = 1, fieldCount do
			class.fields[fieldIndex] = {
				name = requiredString(reader, strings),
				type = requiredString(reader, strings),
				optional = getU8(reader) ~= 0,
				visibility = optString(reader, strings),
				const = getU8(reader) ~= 0,
				deprecated = getU8(reader) ~= 0,
			}
		end
		local writeCount = getU16(reader)
		for writeIndex = 1, writeCount do
			class.selfWrites[writeIndex] = {
				field = requiredString(reader, strings),
				functionIndex = getU32(reader),
				expr = getRoot(reader, pool, strings),
			}
		end
		class.generics = getGenerics(reader, strings)
		class.parents = getTexts(reader, strings)
		class.parentStarts, class.parentStops = {}, {}
		for parentIndex = 1, #class.parents do
			local at = getI32(reader)
			class.parentStarts[parentIndex] = at ~= 0 and at or nil
		end
		for parentIndex = 1, #class.parents do
			local at = getI32(reader)
			class.parentStops[parentIndex] = at ~= 0 and at or nil
		end
		class.operators = {}
		local operatorCount = getU16(reader)
		for operatorIndex = 1, operatorCount do
			class.operators[operatorIndex] = {
				op = requiredString(reader, strings),
				paramText = requiredString(reader, strings),
				typeText = requiredString(reader, strings),
			}
		end
		if getU8(reader) ~= 0 then
			local keyText = requiredString(reader, strings)
			local valueText = requiredString(reader, strings)
			local total = getU8(reader) ~= 0
			local start = getI32(reader)
			local stop = getI32(reader)
			class.index = {
				keyText = keyText,
				valueText = valueText,
				total = total or nil,
				start = start ~= 0 and start or nil,
				stop = stop ~= 0 and stop or nil,
			}
		end
		class.constructorIndex = {}
		local constructorCount = getU16(reader)
		for constructor = 1, constructorCount do
			class.constructorIndex[constructor] = getU32(reader)
		end
		classes[index] = class
	end
	-- A synthesized table class inherits the owner base of the function statements that write
	-- its fields, which is how a build links `function M.f` to the table `M`. The link is not
	-- serialized separately; restore it from the methods' owner fields decoded above, with the
	-- same first-owner rule the build uses, so a decoded class answers like its build.
	---@type table<string, lye.skeleton.Class>
	local classesByName = {}
	for index = 1, #classes do
		local class = classes[index] --[[@as lye.skeleton.Class]]
		if class.name ~= nil and classesByName[class.name] == nil then classesByName[class.name] = class end
	end
	for index = 1, #functions do
		local record = functions[index]
		local class = record.className and classesByName[record.className] or nil
		if class ~= nil then
			if class.ownerLocal == nil and record.ownerLocal ~= nil then class.ownerLocal = record.ownerLocal end
			if class.ownerGlobal == nil and record.ownerGlobal ~= nil then class.ownerGlobal = record.ownerGlobal end
		end
	end
	local requires = {}
	local requireCount = getU32(reader)
	for index = 1, requireCount do
		requires[index] = { name = requiredString(reader, strings), start = getI32(reader) }
	end
	local globals = {}
	local globalCount = getU32(reader)
	for index = 1, globalCount do
		globals[index] = { name = requiredString(reader, strings), start = getI32(reader) }
	end
	local cdefs = {}
	local cdefCount = getU32(reader)
	for index = 1, cdefCount do
		cdefs[index] = { start = getI32(reader), stop = getI32(reader) }
	end
	local captures = {}
	local captureCount = getU32(reader)
	for index = 1, captureCount do
		local capture = { name = requiredString(reader, strings), declStart = getI32(reader) }
		local ownerCount = getU16(reader)
		capture.owners = {}
		for ownerIndex = 1, ownerCount do capture.owners[ownerIndex] = getU32(reader) end
		capture.writes = getRoots(reader, pool, strings)
		captures[index] = capture
	end
	local importWrites = {}
	local importCount = getU32(reader)
	for index = 1, importCount do
		importWrites[index] = {
			module = requiredString(reader, strings),
			path = requiredString(reader, strings),
			field = requiredString(reader, strings),
			expr = getRoot(reader, pool, strings),
			owner = getU32(reader),
		}
	end
	local aliases = {}
	local aliasCount = getU32(reader)
	for index = 1, aliasCount do
			aliases[index] = {
				name = requiredString(reader, strings),
				generics = getGenerics(reader, strings),
				typeText = requiredString(reader, strings),
				start = getI32(reader),
				stop = getI32(reader),
				opaque = getU32(reader) ~= 0 or nil,
			}
	end
	local casts = {}
	local castCount = getU32(reader)
	for index = 1, castCount do
		casts[index] = {
			name = requiredString(reader, strings), offset = getI32(reader),
			spec = requiredString(reader, strings),
		}
	end
	local inlineCasts = {}
	local inlineCount = getU32(reader)
	for index = 1, inlineCount do
		inlineCasts[index] = {
			exprStart = getI32(reader), exprStop = getI32(reader),
			typeText = requiredString(reader, strings),
		}
	end
	-- Leave room for a few patches before the pool has to grow: the first update on a decoded
	-- skeleton must not copy the whole pool, or its cost would scale with the file.
	expr.reservePool(pool, pool.count + 64, pool.listCount + 64, pool.listNameCount + 64)
	local stringIndex = {}
	for index = 1, stringCount do stringIndex[strings[index]] = index end
	local localByName = {}
	local localNameCount = getU32(reader)
	for index = 1, localNameCount do
		local name = requiredString(reader, strings)
		local tableIndex = getU16(reader)
		localByName[name] = tables[tableIndex]
	end
	for index = 1, functionCount do
		local slot = index - 1
		local paramCount = getU16(reader)
		for item = 1, paramCount do
			local start, stop = getI32(reader), getI32(reader)
			if start >= 0 then
				local at = store.annParamStart[slot] + item
				store.annParamTypeStart[at], store.annParamTypeStop[at] = start, stop
			end
		end
		local returnCount = getU16(reader)
		for item = 1, returnCount do
			local start, stop = getI32(reader), getI32(reader)
			if start >= 0 then
				local at = store.annReturnStart[slot] + item
				store.annReturnSpanStart[at], store.annReturnSpanStop[at] = start, stop
			end
		end
		local overloadCount = getU16(reader)
		for item = 1, overloadCount do
			local start, stop = getI32(reader), getI32(reader)
			if start >= 0 then
				local at = store.annOverloadStart[slot] + item
				store.annOverloadSpanStart[at], store.annOverloadSpanStop[at] = start, stop
			end
		end
	end
	local result = {
		functions = functions, columns = store, returnExpr = returnExpr, exports = exports,
		tables = tables, classes = classes, requires = requires, globals = globals,
		cdefs = cdefs, captures = captures, aliases = aliases, importWrites = importWrites, casts = casts,
		inlineCasts = inlineCasts, strings = strings, stringHashes = stringHashes, pool = pool,
		stringIndex = stringIndex, localByName = localByName,
		textLength = textLength, hash = moduleHash, moduleHash = moduleHash,
		declHash = declHash, learnedHash = learnedHash, definition = definition or nil,
		offsetLog = {}, offsetCount = 0, editCount = 0,
	} --[[@as lye.skeleton.Skeleton]]
	offset.stampSkeleton(result)
	return result
end

--- A closed file keeps the encoded bytes only. The record tables are built on the first field
--- read, which is what an opened file does; a skeleton that is decoded and not read stays at the
--- encoded size.
---@param text string
---@return lye.skeleton.Skeleton
function serialize.decode(text)
	local length = #text
	local buffer = ffi.new("uint8_t[?]", length)
	ffi.copy(buffer, text, length)
	text = nil --[[@as string ]]
	local lazy = {}
	---@param self table<string, unknown>
	---@param key string
	---@return unknown
	local function lazyIndex(self, key)
		local full = materialize(buffer, length)
		serialize.materializations = (serialize.materializations or 0) + 1
		for field, value in pairs(full) do rawset(self, field, value) end
		-- The skeleton is complete now: a key it does not carry is absent, not a reason to
		-- decode the whole tree again. Drop the proxy and release the encoded bytes.
		setmetatable(self, nil)
		buffer = nil
		return rawget(self, key)
	end
	return setmetatable(lazy, { __index = lazyIndex }) --[[@as lye.skeleton.Skeleton]]
end

return serialize
