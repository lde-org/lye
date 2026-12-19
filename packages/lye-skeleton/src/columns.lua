--[[
	Flat FFI columns for the return statements a function record used to hold as Lua tables.

	A function record keeps only the slice bounds (`returnStart`/`returnCount`). The skeleton's
	`columns` table owns the statement, value and guard arrays. Slice starts are zero-based; a count
	of zero names no slot. Return value kinds are a one-byte enum, value expressions are pool roots.

	Each per-function slice is `(start, count)`: `start` is the first slot in a 0-based FFI
	column, so numeric columns are read at `start + index - 1` and the per-slot string tables,
	which are 1-based Lua arrays, at `start + index`. No accessor mixes the two bases.

	Every reader goes through the typed accessors below: they never build a record table, never
	close over the skeleton, and return leaves (number, string, boolean) only.
]]

local ffi = require("ffi")
local offset = require("lye-skeleton.offset")

local columns = {}
-- Empty columns are immutable during a build and the span shifter only writes through nonempty
-- pairs iteration, so all files can share this one table.
local EMPTY_COLUMN = {}

--- Return kinds in the order their codes are stored.
local RETURN_KINDS = { "literal", "function", "table", "call", "name", "field", "other" }

---@param kind string
---@return integer
local function kindCode(kind)
	if kind == "literal" then return 1 end
	if kind == "function" then return 2 end
	if kind == "table" then return 3 end
	if kind == "call" then return 4 end
	if kind == "name" then return 5 end
	if kind == "field" then return 6 end
	return 7
end

--- Module-local value kinds in the order their codes are stored.
local LOCAL_KINDS = { "function", "table", "call", "require", "other" }

---@param kind string
---@return integer
local function localKindCode(kind)
	if kind == "function" then return 1 end
	if kind == "table" then return 2 end
	if kind == "call" then return 3 end
	if kind == "require" then return 4 end
	return 5
end

---@class lye.skeleton.Columns
---@field count integer number of function records
---@field returnStart ffi.array<ffi.uint32_t> # statement slice start per function
---@field returnCount ffi.array<ffi.uint32_t> # statement slice length per function
---@field returnTotal integer return statements in use
---@field valueStart ffi.array<ffi.uint32_t> # value slice start per statement
---@field valueCount ffi.array<ffi.uint32_t> # value slice length per statement
---@field valueKind ffi.array<ffi.uint8_t> # code of the value kind
---@field valueExpr ffi.array<ffi.uint32_t> # expression root per value, 0 when absent
---@field valueTotal integer return values in use
---@field guardStart ffi.array<ffi.uint32_t> # guard slice start per statement
---@field guardCount ffi.array<ffi.uint32_t> # guard slice length per statement
---@field guardExpr ffi.array<ffi.uint32_t> # expression root per guard
---@field guardPositive ffi.array<ffi.uint8_t> # 1 when the guard's condition held
---@field guardTotal integer guards in use
---@field paramStart ffi.array<ffi.uint32_t> # parameter slice start per function
---@field paramCount ffi.array<ffi.uint32_t> # parameter slice length per function
---@field paramName string[] parameter name per slot
---@field paramTypeText (string|false)[] parameter type text per slot, false when none was written
---@field paramFlags ffi.array<ffi.uint8_t> # bit 0 optional, bit 1 noescape
---@field paramTotal integer parameters in use
---@field summaryStart ffi.array<ffi.uint32_t> # local-summary slice start per function
---@field summaryCount ffi.array<ffi.uint32_t> # local-summary slice length per function
---@field summaryName string[] local name per slot
---@field summaryType (string|false)[] written annotation type per slot, false when none
---@field summaryWrites ffi.array<ffi.uint32_t> # syntactic writes per slot
---@field summaryInit ffi.array<ffi.uint32_t> # initializer root per slot, 0 when none
---@field summaryTable ffi.array<ffi.uint32_t> # table index per slot, 0 when none
---@field summaryCarried ffi.array<ffi.uint8_t> # 1 when the summary was carried from an outer build
---@field summaryWriteStart ffi.array<ffi.uint32_t> # write-root slice start per slot
---@field summaryWriteCount ffi.array<ffi.uint32_t> # write-root slice length per slot
---@field summaryWriteExpr ffi.array<ffi.uint32_t> # write root per write slot
---@field summaryTotal integer local summaries in use
---@field summaryResultPosition ffi.array<ffi.uint32_t> # target position in a shared initializer, 0 when none
---@field summaryWriteTotal integer write roots in use
---@field annParamStart ffi.array<ffi.uint32_t> # annotation-parameter slice start per function
---@field annParamCount ffi.array<ffi.uint32_t> # annotation-parameter slice length per function
---@field annParamName string[] annotation parameter name per slot
---@field annParamType (string|false)[] annotation parameter type text per slot, false when none
---@field annParamOptional ffi.array<ffi.uint8_t> # bit 0 optional, bit 1 noescape
---@field annParamTypeStart (integer?)[] annotation type start per parameter slot
---@field annParamTypeStop (integer?)[] annotation type stop per parameter slot
---@field annReturnStart ffi.array<ffi.uint32_t> # annotation-return slice start per function
---@field annReturnCount ffi.array<ffi.uint32_t> # annotation-return slice length per function
---@field annReturn string[] annotation return text per slot
---@field annReturnSpanStart integer[] annotation return line start per slot
---@field annReturnSpanStop integer[] annotation return line stop per slot
---@field annGenericStart ffi.array<ffi.uint32_t> # annotation-generic slice start per function
---@field annGenericCount ffi.array<ffi.uint32_t> # annotation-generic slice length per function
---@field annGenericName string[] annotation generic name per slot
---@field annGenericConstraint (string|false)[] annotation generic constraint per slot, false when none
---@field annGenericDefault (string|false)[] annotation generic default per slot, false when none
---@field annGenericPack table<integer, true> annotation generic slots that declare a pack (`A...`)
---@field annGenericConst table<integer, true> annotation generic slots written `const T`
---@field annOverloadStart ffi.array<ffi.uint32_t> # annotation-overload slice start per function
---@field annOverloadCount ffi.array<ffi.uint32_t> # annotation-overload slice length per function
---@field annOverload string[] annotation overload text per slot
---@field annOverloadSpanStart integer[] annotation overload line start per slot
---@field annOverloadSpanStop integer[] annotation overload line stop per slot
---@field annOperatorStart ffi.array<ffi.uint32_t> # annotation-operator slice start per function
---@field annOperatorCount ffi.array<ffi.uint32_t> # annotation-operator slice length per function
---@field annOperatorOp string[] annotation operator name per slot
---@field annOperatorParam string[] annotation operator operand text per slot
---@field annOperatorType string[] annotation operator result text per slot
---@field annVararg (string|false)[] vararg type text per function, false when none
---@field annType (string|false)[] `---@type fun(...)` text per function, false when none
---@field annFlags ffi.array<ffi.uint8_t> # bit 0 deprecated, bit 1 nodiscard, bit 2 async, bit 3 predicate
---@field functionOwnerExecution ffi.array<ffi.uint32_t> # owner declaration per function
---@field functionOwnerLocal ffi.array<ffi.uint32_t> # owner module-local index per function
---@field functionOwnerGlobal (string|false)[] owner global spelling per function
---@field annPredicateName (string|false)[] predicate name per function, false when none
---@field annPredicateType (string|false)[] predicate type text per function, false when none
---@field annPredicateFlags ffi.array<ffi.uint8_t> # bit 0 negated, bit 1 asserts
---@field annGuardName (string|false)[] guard parameter name per function, false when none
---@field annGuardTruth ffi.array<ffi.uint8_t> # 1 when the registrar callback runs for a truthy parameter
---@field annForward (string|false)[] `---@forward` text per function, false when none
---@field annModuleLoad (string|false)[] `---@module-load` parameter name per function, false when none
---@field annNonnil (string|false)[] `---@nonnil` parameter name per function, false when none
---@field fileLocalTotal integer module locals in use
---@field fileLocalName string[] module-local name per slot
---@field fileLocalKind ffi.array<ffi.uint8_t> # code of the module-local value kind
---@field fileLocalStart ffi.array<ffi.uint32_t> # declaration start per slot, base coordinate
---@field fileLocalRequire (string|false)[] require operand per slot, false when none
---@field fileLocalAnnotation (string|false)[] written annotation per slot, false when none
---@field fileLocalFlags ffi.array<ffi.uint8_t> # bit 0 set when the local is written once
---@field fileLocalWrites ffi.array<ffi.uint32_t> # syntactic writes per slot
---@field fileLocalInit ffi.array<ffi.uint32_t> # initializer root per slot, 0 when none
---@field fileLocalFunction ffi.array<ffi.uint32_t> # owning function index per slot, 0 when none
---@field fileLocalTable ffi.array<ffi.uint32_t> # table record bound by the declaration, 0 when none
---@field fileLocalResult ffi.array<ffi.uint32_t> # target position in a shared initializer, 0 when none
---@field fileLocalWriteStart ffi.array<ffi.uint32_t> # write-root slice start per slot
---@field fileLocalWriteCount ffi.array<ffi.uint32_t> # write-root slice length per slot
---@field fileLocalWriteExpr ffi.array<ffi.uint32_t> # expression root per write slot
---@field fileLocalWriteOwner ffi.array<ffi.uint32_t> # function index per write slot
---@field fileLocalWriteTotal integer write roots in use
---@field fieldWriteStart ffi.array<ffi.uint32_t> # field-write slice start per function
---@field fieldWriteCount ffi.array<ffi.uint32_t> # field-write slice length per function
---@field fieldWriteName ffi.array<ffi.uint32_t> # field name per slot, an id in the skeleton's strings
---@field fieldWriteBase ffi.array<ffi.uint32_t> # base expression root per slot
---@field fieldWriteValue ffi.array<ffi.uint32_t> # value expression root per slot
---@field fieldWriteType (string|false)[] written `---@type` text per slot, false when none
---@field fieldWriteTotal integer field writes in use

-- One array type per element name; a build and an update reuse it instead of spelling the
-- `element[?]` type again.
local UINT32_ARRAY_TYPE = ffi.typeof("uint32_t[?]")
local UINT8_ARRAY_TYPE = ffi.typeof("uint8_t[?]")

---@overload fun(count: integer, element: "uint32_t"): ffi.array<ffi.uint32_t>
---@overload fun(count: integer, element: "uint8_t"): ffi.array<ffi.uint8_t>
---@param count integer
---@param element string
---@return ffi.array<unknown>
local function allocate(count, element)
	if element == "uint32_t" then
		return ffi.new(UINT32_ARRAY_TYPE, count)
	elseif element == "uint8_t" then
		return ffi.new(UINT8_ARRAY_TYPE, count)
	end
	error("skeleton columns: unknown array element " .. element)
end

--- Count the statement, value and guard slots the source records need.
---@param source lye.skeleton.Function[]
---@return integer statements
---@return integer values
---@return integer guards
local function measure(source)
	local statements, values, guards = 0, 0, 0
	for index = 1, #source do
		local list = source[index].returns
		statements = statements + #list
		for statementIndex = 1, #list do
			values = values + #list[statementIndex].values
			guards = guards + #list[statementIndex].guards
		end
	end
	return statements, values, guards
end

--- Fill one function's statements into the arrays at the returned cursor positions.
---@param record lye.skeleton.Function
---@param statements lye.skeleton.ReturnStatement[]
---@param store lye.skeleton.Columns
---@param statementAt integer
---@param valueAt integer
---@param guardAt integer
---@return integer statementAt
---@return integer valueAt
---@return integer guardAt
local function writeStatements(record, statements, store, statementAt, valueAt, guardAt)
	local functionCount = #statements
	store.returnCount[record.index - 1] = functionCount
	store.returnStart[record.index - 1] = statementAt
	for statementIndex = 1, functionCount do
		local statement = statements[statementIndex]
		local values = statement.values
		local valueCount = #values
		store.valueStart[statementAt] = valueAt
		store.valueCount[statementAt] = valueCount
		for valueIndex = 1, valueCount do
			local value = values[valueIndex]
			store.valueKind[valueAt] = kindCode(value.kind)
			store.valueExpr[valueAt] = value.expr or 0
			valueAt = valueAt + 1
		end
		local guards = statement.guards
		local guardCount = #guards
		store.guardStart[statementAt] = guardAt
		store.guardCount[statementAt] = guardCount
		for guardIndex = 1, guardCount do
			local guard = guards[guardIndex]
			store.guardExpr[guardAt] = guard.expr
			store.guardPositive[guardAt] = guard.positive and 1 or 0
			guardAt = guardAt + 1
		end
		statementAt = statementAt + 1
	end
	return statementAt, valueAt, guardAt
end

--- Pack every function's return statements into one column store and give each target record its
--- slice bounds. `source` holds the build (or decoded) lists; `targets` may be the same array (a
--- decode packs in place) or the stable records of a build, which must share the source order.
---@param source lye.skeleton.Function[]
---@param targets lye.skeleton.Function[]
---@return lye.skeleton.Columns
function columns.packReturns(source, targets)
	local count = #source
	local statementTotal, valueTotal, guardTotal = measure(source)
	local store = {
		count = count,
		returnStart = allocate(count, "uint32_t"), returnCount = allocate(count, "uint32_t"),
		returnTotal = statementTotal,
		valueStart = allocate(statementTotal, "uint32_t"),
		valueCount = allocate(statementTotal, "uint32_t"),
		valueKind = allocate(valueTotal, "uint8_t"),
		valueExpr = allocate(valueTotal, "uint32_t"),
		valueTotal = valueTotal,
		guardStart = allocate(statementTotal, "uint32_t"),
		guardCount = allocate(statementTotal, "uint32_t"),
		guardExpr = allocate(guardTotal, "uint32_t"),
		guardPositive = allocate(guardTotal, "uint8_t"),
		guardTotal = guardTotal,
	} --[[@as lye.skeleton.Columns]]
	local statementAt, valueAt, guardAt = 0, 0, 0
	for index = 1, count do
		local target = targets[index] --[[@as lye.skeleton.Function]]
		target.index = index
		statementAt, valueAt, guardAt =
			writeStatements(target, source[index].returns, store, statementAt, valueAt, guardAt)
		target.returnStart = store.returnStart[index - 1]
		target.returnCount = store.returnCount[index - 1]
	end
	return store
end

--- Replace one function's return statements in place, compacting the statement, value and guard
--- arrays for every function. The dirty function's list is the only one that changes on an update;
--- the other functions' slices are copied.
---@param store lye.skeleton.Columns
---@param record lye.skeleton.Function
---@param index integer
---@param statements lye.skeleton.ReturnStatement[]
---@return nil
function columns.setReturns(store, record, index, statements)
	local newCount = #statements
	local newValues, newGuards = 0, 0
	for statementIndex = 1, newCount do
		local statement = statements[statementIndex]
		newValues = newValues + #statement.values
		newGuards = newGuards + #statement.guards
	end
	local oldSlot = index - 1
	local oldCount = store.returnCount[oldSlot]
	local oldStart = store.returnStart[oldSlot]
	local oldValues, oldGuards = 0, 0
	for statementIndex = oldStart, oldStart + oldCount - 1 do
		oldValues = oldValues + store.valueCount[statementIndex]
		oldGuards = oldGuards + store.guardCount[statementIndex]
	end
	local statementTotal = store.returnTotal - oldCount + newCount
	local valueTotal = store.valueTotal - oldValues + newValues
	local guardTotal = store.guardTotal - oldGuards + newGuards
	-- The dirty function's statement list can grow, pushing every later function's slice to a
	-- higher index. Packing in place would then write ahead of entries still to be read, and an
	-- overwritten count sends the cursor past the end of the columns. Build fresh arrays from the
	-- old ones instead.
	local oldStarts, oldCounts = store.returnStart, store.returnCount
	local oldValueStarts, oldValueCounts = store.valueStart, store.valueCount
	local oldValueKind, oldValueExpr = store.valueKind, store.valueExpr
	local oldGuardStarts, oldGuardCounts = store.guardStart, store.guardCount
	local oldGuardExpr, oldGuardPositive = store.guardExpr, store.guardPositive
	local starts = allocate(store.count, "uint32_t")
	local counts = allocate(store.count, "uint32_t")
	local valueStarts = allocate(statementTotal, "uint32_t")
	local valueCounts = allocate(statementTotal, "uint32_t")
	local valueKind = allocate(valueTotal, "uint8_t")
	local valueExpr = allocate(valueTotal, "uint32_t")
	local guardStarts = allocate(statementTotal, "uint32_t")
	local guardCounts = allocate(statementTotal, "uint32_t")
	local guardExpr = allocate(guardTotal, "uint32_t")
	local guardPositive = allocate(guardTotal, "uint8_t")
	local statementAt, valueAt, guardAt = 0, 0, 0
	for functionIndex = 1, store.count do
		local slot = functionIndex - 1
		local start = oldStarts[slot]
		local count = oldCounts[slot]
		starts[slot] = statementAt
		if functionIndex == index then
			for statementIndex = 1, newCount do
				local statement = statements[statementIndex]
				local values = statement.values
				local valueCount = #values
				valueStarts[statementAt] = valueAt
				valueCounts[statementAt] = valueCount
				for valueIndex = 1, valueCount do
					local value = values[valueIndex]
					valueKind[valueAt] = kindCode(value.kind)
					valueExpr[valueAt] = value.expr or 0
					valueAt = valueAt + 1
				end
				local guards = statement.guards
				local guardCount = #guards
				guardStarts[statementAt] = guardAt
				guardCounts[statementAt] = guardCount
				for guardIndex = 1, guardCount do
					local guard = guards[guardIndex]
					guardExpr[guardAt] = guard.expr
					guardPositive[guardAt] = guard.positive and 1 or 0
					guardAt = guardAt + 1
				end
				statementAt = statementAt + 1
			end
			counts[slot] = newCount
		else
			for statementIndex = start, start + count - 1 do
				local valueCount = oldValueCounts[statementIndex]
				local valueStart = oldValueStarts[statementIndex]
				local guardCount = oldGuardCounts[statementIndex]
				local guardStart = oldGuardStarts[statementIndex]
				valueStarts[statementAt] = valueAt
				valueCounts[statementAt] = valueCount
				for valueIndex = 1, valueCount do
					local source = valueStart + valueIndex - 1
					valueKind[valueAt + valueIndex - 1] = oldValueKind[source]
					valueExpr[valueAt + valueIndex - 1] = oldValueExpr[source]
				end
				guardStarts[statementAt] = guardAt
				guardCounts[statementAt] = guardCount
				for guardIndex = 1, guardCount do
					local source = guardStart + guardIndex - 1
					guardExpr[guardAt + guardIndex - 1] = oldGuardExpr[source]
					guardPositive[guardAt + guardIndex - 1] = oldGuardPositive[source]
				end
				valueAt = valueAt + valueCount
				guardAt = guardAt + guardCount
				statementAt = statementAt + 1
			end
			counts[slot] = count
		end
	end
	store.returnStart, store.returnCount = starts, counts
	store.valueStart, store.valueCount = valueStarts, valueCounts
	store.valueKind, store.valueExpr = valueKind, valueExpr
	store.guardStart, store.guardCount = guardStarts, guardCounts
	store.guardExpr, store.guardPositive = guardExpr, guardPositive
	store.returnStartCapacity, store.returnCountCapacity = store.count, store.count
	store.valueStartCapacity, store.valueCountCapacity = statementTotal, statementTotal
	store.valueKindCapacity, store.valueExprCapacity = valueTotal, valueTotal
	store.guardStartCapacity, store.guardCountCapacity = statementTotal, statementTotal
	store.guardExprCapacity, store.guardPositiveCapacity = guardTotal, guardTotal
	store.returnTotal, store.valueTotal, store.guardTotal = statementAt, valueAt, guardAt
	record.returnStart = starts[oldSlot]
	record.returnCount = counts[oldSlot]
end

--- Count the parameters the source records write and size the flat columns for them.
---@param store lye.skeleton.Columns
---@param source lye.skeleton.FunctionBuild[]
---@param targets lye.skeleton.Function[]
---@return nil
function columns.packParams(store, source, targets)
	local count = #source
	local total = 0
	for index = 1, count do total = total + #source[index].params end
	---@type string[]
	local names = {}
	---@type (string|false)[]
	local types = {}
	local flags = allocate(total, "uint8_t")
	local at = 0
	for index = 1, count do
		local list = source[index].params
		local listCount = #list
		local target = targets[index] --[[@as lye.skeleton.Function]]
		target.paramStart = at
		target.paramCount = listCount
		for paramIndex = 1, listCount do
			local param = list[paramIndex] --[[@as lye.skeleton.Param]]
			names[at + paramIndex] = param.name
			types[at + paramIndex] = param.typeText or false
			flags[at + paramIndex - 1] = (param.optional and 1 or 0) + (param.noescape and 2 or 0)
		end
		at = at + listCount
	end
	store.paramStart = allocate(count, "uint32_t")
	store.paramCount = allocate(count, "uint32_t")
	for index = 1, count do
		local target = targets[index] --[[@as lye.skeleton.Function]]
		store.paramStart[index - 1] = target.paramStart
		store.paramCount[index - 1] = target.paramCount
	end
	store.paramName, store.paramTypeText, store.paramFlags = names, types, flags
	store.paramTotal = at
end

---@param record lye.skeleton.Function
---@return integer
function columns.paramCount(record)
	return record.paramCount
end

---@param record lye.skeleton.Function
---@param index integer
---@return string
function columns.paramName(record, index)
	return record.skeleton.columns.paramName[record.paramStart + index] --[[@as string ]]
end

---@param record lye.skeleton.Function
---@param index integer
---@return string?
function columns.paramTypeText(record, index)
	return record.skeleton.columns.paramTypeText[record.paramStart + index] or nil
end

---@param record lye.skeleton.Function
---@param index integer
---@return boolean
function columns.paramOptional(record, index)
	return record.skeleton.columns.paramFlags[record.paramStart + index - 1] % 2 == 1
end

---@param record lye.skeleton.Function
---@param index integer
---@return boolean
function columns.paramNoescape(record, index)
	return record.skeleton.columns.paramFlags[record.paramStart + index - 1] >= 2
end

--- Pack every function's local summaries into one column store and give each target record its
--- slice bounds.
---@param store lye.skeleton.Columns
---@param source lye.skeleton.FunctionBuild[]
---@param targets lye.skeleton.Function[]
---@return nil
function columns.packLocals(store, source, targets)
	local count = #source
	local total, writeTotal = 0, 0
	for index = 1, count do
		local list = source[index].locals
		total = total + #list
		for summaryIndex = 1, #list do
			local summary = list[summaryIndex] --[[@as lye.skeleton.LocalSummary]]
			writeTotal = writeTotal + #summary.writeExprs
		end
	end
	---@type string[]
	local names = {}
	---@type (string|false)[]
	local types = {}
	local writes = allocate(total, "uint32_t")
	local init = allocate(total, "uint32_t")
	local tableIndex = allocate(total, "uint32_t")
	local resultPosition = allocate(total, "uint32_t")
	local carried = allocate(total, "uint8_t")
	local writeStart = allocate(total, "uint32_t")
	local summaryResultPosition = allocate(total, "uint32_t")
	local writeCount = allocate(total, "uint32_t")
	local writeExpr = allocate(writeTotal, "uint32_t")
	local at, writeAt = 0, 0
	for index = 1, count do
		local list = source[index].locals
		local listCount = #list
		local target = targets[index] --[[@as lye.skeleton.Function]]
		target.summaryStart = at
		target.summaryCount = listCount
		for summaryIndex = 1, listCount do
			local summary = list[summaryIndex] --[[@as lye.skeleton.LocalSummary]]
			local slot = at + summaryIndex - 1
			names[at + summaryIndex] = summary.name
			types[at + summaryIndex] = summary.annotationType or false
			writes[slot] = summary.writes
			init[slot] = summary.init or 0
			tableIndex[slot] = summary.tableIndex or 0
			summaryResultPosition[slot] = summary.resultPosition or 0
			carried[slot] = summary.carried and 1 or 0
			local exprs = summary.writeExprs
			local exprCount = #exprs
			writeStart[slot] = writeAt
			writeCount[slot] = exprCount
			for writeIndex = 1, exprCount do writeExpr[writeAt + writeIndex - 1] = exprs[writeIndex] end
			writeAt = writeAt + exprCount
		end
		at = at + listCount
	end
	store.summaryStart = allocate(count, "uint32_t")
	store.summaryCount = allocate(count, "uint32_t")
	for index = 1, count do
		local target = targets[index] --[[@as lye.skeleton.Function]]
		store.summaryStart[index - 1] = target.summaryStart
		store.summaryCount[index - 1] = target.summaryCount
	end
	store.summaryName, store.summaryType = names, types
	store.summaryWrites, store.summaryInit, store.summaryTable = writes, init, tableIndex
	store.summaryResultPosition = summaryResultPosition
	store.summaryCarried = carried
	store.summaryWriteStart, store.summaryWriteCount = writeStart, writeCount
	store.summaryWriteExpr = writeExpr
	store.summaryTotal, store.summaryWriteTotal = at, writeAt
end

--- Replace one function's local summaries in place, compacting the summary and write-root arrays
--- for every function. The dirty function's list is the only one that changes on an update; the
--- other functions' slices are copied.
---@param store lye.skeleton.Columns
---@param record lye.skeleton.Function
---@param index integer
---@param summaries lye.skeleton.LocalSummary[]
---@return nil
function columns.setLocals(store, record, index, summaries)
	local newCount = #summaries
	local newWrites = 0
	for summaryIndex = 1, newCount do newWrites = newWrites + #summaries[summaryIndex].writeExprs end
	local oldSlot = index - 1
	local oldCount = store.summaryCount[oldSlot]
	local oldStart = store.summaryStart[oldSlot]
	local oldWrites = 0
	for summaryIndex = oldStart, oldStart + oldCount - 1 do
		oldWrites = oldWrites + store.summaryWriteCount[summaryIndex]
	end
	local total = store.summaryTotal - oldCount + newCount
	local writeTotal = store.summaryWriteTotal - oldWrites + newWrites
	-- The dirty function's list can grow, which pushes every later function's slice to a higher
	-- index. Compacting in place would then write ahead of entries it still has to read, and the
	-- first summary read from an overwritten slot sends the cursor past the end of the columns.
	-- Pack into fresh arrays and leave the old ones as the only source.
	local oldStarts, oldCounts = store.summaryStart, store.summaryCount
	local oldWritesColumn, oldInit, oldTable = store.summaryWrites, store.summaryInit, store.summaryTable
	local oldPosition = store.summaryResultPosition
	local oldCarried, oldWriteStarts, oldWriteCounts =
		store.summaryCarried, store.summaryWriteStart, store.summaryWriteCount
	local oldWriteExprs, oldNames, oldTypes = store.summaryWriteExpr, store.summaryName, store.summaryType
	local starts = allocate(store.count, "uint32_t")
	local counts = allocate(store.count, "uint32_t")
	local writes = allocate(total, "uint32_t")
	local init = allocate(total, "uint32_t")
	local tableIndex = allocate(total, "uint32_t")
	local resultPosition = allocate(total, "uint32_t")
	local carried = allocate(total, "uint8_t")
	local writeStarts = allocate(total, "uint32_t")
	local writeCounts = allocate(total, "uint32_t")
	local writeExprs = allocate(writeTotal, "uint32_t")
	---@type string[]
	local names = {}
	---@type (string|false)[]
	local types = {}
	local at, writeAt = 0, 0
	for functionIndex = 1, store.count do
		local slot = functionIndex - 1
		local start = oldStarts[slot]
		local count = oldCounts[slot]
		starts[slot] = at
		if functionIndex == index then
			for summaryIndex = 1, newCount do
				local summary = summaries[summaryIndex]
				names[at + 1] = summary.name
				types[at + 1] = summary.annotationType or false
				writes[at] = summary.writes
				init[at] = summary.init or 0
				tableIndex[at] = summary.tableIndex or 0
				resultPosition[at] = summary.resultPosition or 0
				carried[at] = summary.carried and 1 or 0
				local exprs = summary.writeExprs
				local exprCount = #exprs
				writeStarts[at] = writeAt
				writeCounts[at] = exprCount
				for writeIndex = 1, exprCount do
					writeExprs[writeAt + writeIndex - 1] = exprs[writeIndex]
				end
				writeAt = writeAt + exprCount
				at = at + 1
			end
			counts[slot] = newCount
		else
			for summaryIndex = start, start + count - 1 do
				local exprCount = oldWriteCounts[summaryIndex]
				local exprStart = oldWriteStarts[summaryIndex]
				names[at + 1] = oldNames[summaryIndex + 1]
				types[at + 1] = oldTypes[summaryIndex + 1]
				writes[at] = oldWritesColumn[summaryIndex]
				init[at] = oldInit[summaryIndex]
				tableIndex[at] = oldTable[summaryIndex]
				resultPosition[at] = oldPosition[summaryIndex]
				carried[at] = oldCarried[summaryIndex]
				writeStarts[at] = writeAt
				writeCounts[at] = exprCount
				for writeIndex = 1, exprCount do
					writeExprs[writeAt + writeIndex - 1] = oldWriteExprs[exprStart + writeIndex - 1]
				end
				writeAt = writeAt + exprCount
				at = at + 1
			end
			counts[slot] = count
		end
	end
	store.summaryStart, store.summaryCount = starts, counts
	store.summaryWrites, store.summaryInit, store.summaryTable = writes, init, tableIndex
	store.summaryResultPosition = resultPosition
	store.summaryCarried = carried
	store.summaryWriteStart, store.summaryWriteCount = writeStarts, writeCounts
	store.summaryWriteExpr = writeExprs
	store.summaryName, store.summaryType = names, types
	-- The fresh arrays are exact; a later update must grow from what they really hold.
	store.summaryStartCapacity, store.summaryCountCapacity = store.count, store.count
	store.summaryWritesCapacity, store.summaryInitCapacity = total, total
	store.summaryTableCapacity, store.summaryCarriedCapacity = total, total
	store.summaryWriteStartCapacity = total
	store.summaryWriteCountCapacity = total
	store.summaryWriteExprCapacity = writeTotal
	store.summaryTotal, store.summaryWriteTotal = at, writeAt
	record.summaryStart = starts[oldSlot]
	record.summaryCount = counts[oldSlot]
end

---@param record lye.skeleton.Function
---@return integer
function columns.localCount(record)
	return record.summaryCount
end

---@param record lye.skeleton.Function
---@param index integer
---@return string
function columns.localName(record, index)
	return record.skeleton.columns.summaryName[record.summaryStart + index] --[[@as string ]]
end

---@param record lye.skeleton.Function
---@param index integer
---@return string?
function columns.localAnnotation(record, index)
	return record.skeleton.columns.summaryType[record.summaryStart + index] or nil
end

---@param record lye.skeleton.Function
---@param index integer
---@return integer
function columns.localWrites(record, index)
	return record.skeleton.columns.summaryWrites[record.summaryStart + index - 1]
end

---@param record lye.skeleton.Function
---@param index integer
---@return integer?
function columns.localInit(record, index)
	local root = record.skeleton.columns.summaryInit[record.summaryStart + index - 1]
	if root == 0 then return nil end
	return root
end

---@param record lye.skeleton.Function
---@param index integer
---@return integer?
function columns.localTableIndex(record, index)
	local tableIndex = record.skeleton.columns.summaryTable[record.summaryStart + index - 1]
	if tableIndex == 0 then return nil end
	return tableIndex
end

---@param record lye.skeleton.Function
---@param index integer
---@return integer
function columns.localWriteCount(record, index)
	return record.skeleton.columns.summaryWriteCount[record.summaryStart + index - 1]
end

---@param record lye.skeleton.Function
---@param index integer
---@return integer
function columns.localResultPosition(record, index)
	return record.skeleton.columns.summaryResultPosition[record.summaryStart + index - 1]
end

---@param record lye.skeleton.Function
---@param index integer
---@param writeIndex integer
---@return integer
function columns.localWriteExpr(record, index, writeIndex)
	local store = record.skeleton.columns
	local at = record.summaryStart + index - 1
	return store.summaryWriteExpr[store.summaryWriteStart[at] + writeIndex - 1]
end

--- Pack every function's candidate field writes (`base.name = value` through a function-local
--- base) into one column store and give each target record its slice bounds. A source record
--- without writes has a nil list.
---@param store lye.skeleton.Columns
---@param source lye.skeleton.FunctionBuild[]
---@param targets lye.skeleton.Function[]
---@return nil
function columns.packFieldWrites(store, source, targets)
	local count = #source
	local total = 0
	for index = 1, count do
		local list = source[index].fieldWrites
		if list then total = total + #list end
	end
	local name = allocate(total, "uint32_t")
	local base = allocate(total, "uint32_t")
	local value = allocate(total, "uint32_t")
	---@type (string|false)[]
	local typeText = {}
	local starts = allocate(count, "uint32_t")
	local counts = allocate(count, "uint32_t")
	local at = 0
	for index = 1, count do
		local list = source[index].fieldWrites
		local listCount = list and #list or 0
		local target = targets[index] --[[@as lye.skeleton.Function]]
		target.fieldWriteStart = at
		target.fieldWriteCount = listCount
		starts[index - 1] = at
		counts[index - 1] = listCount
		if list then
			for writeIndex = 1, listCount do
				local write = list[writeIndex] --[[@as lye.skeleton.FieldWrite]]
			local slot = at + writeIndex - 1
				name[slot] = write.name
				base[slot] = write.base
				value[slot] = write.value
				typeText[slot + 1] = write.typeText or false
			end
		end
		at = at + listCount
	end
	store.fieldWriteStart, store.fieldWriteCount = starts, counts
	store.fieldWriteName, store.fieldWriteBase, store.fieldWriteValue = name, base, value
	store.fieldWriteType = typeText
	store.fieldWriteTotal = at
end

--- Replace one function's candidate field writes, compacting the columns for every function. The
--- dirty function's list is rebuilt from the current text; every other slice is copied.
---@param store lye.skeleton.Columns
---@param record lye.skeleton.Function
---@param index integer
---@param writes lye.skeleton.FieldWrite[]? nil when the function has none
---@return nil
function columns.setFieldWrites(store, record, index, writes)
	local newCount = writes and #writes or 0
	local oldSlot = index - 1
	local oldStarts, oldCounts = store.fieldWriteStart, store.fieldWriteCount
	local total = store.fieldWriteTotal - oldCounts[oldSlot] + newCount
	local oldName, oldBase, oldValue = store.fieldWriteName, store.fieldWriteBase, store.fieldWriteValue
	local oldType = store.fieldWriteType
	local starts = allocate(store.count, "uint32_t")
	local counts = allocate(store.count, "uint32_t")
	local name = allocate(total, "uint32_t")
	local base = allocate(total, "uint32_t")
	local value = allocate(total, "uint32_t")
	---@type (string|false)[]
	local typeText = {}
	local at = 0
	for functionIndex = 1, store.count do
		local slot = functionIndex - 1
		starts[slot] = at
		if functionIndex == index then
			if writes then
				for writeIndex = 1, newCount do
					local write = writes[writeIndex] --[[@as lye.skeleton.FieldWrite]]
					name[at] = write.name
					base[at] = write.base
					value[at] = write.value
					typeText[at + 1] = write.typeText or false
					at = at + 1
				end
			end
			counts[slot] = newCount
		else
			local start, count = oldStarts[slot], oldCounts[slot]
			for from = start, start + count - 1 do
				name[at] = oldName[from]
				base[at] = oldBase[from]
				value[at] = oldValue[from]
				typeText[at + 1] = oldType[from + 1]
				at = at + 1
			end
			counts[slot] = count
		end
	end
	store.fieldWriteStart, store.fieldWriteCount = starts, counts
	store.fieldWriteName, store.fieldWriteBase, store.fieldWriteValue = name, base, value
	store.fieldWriteType = typeText
	store.fieldWriteTotal = at
	record.fieldWriteStart = starts[oldSlot]
	record.fieldWriteCount = newCount
end

---@param record lye.skeleton.Function
---@return integer
function columns.fieldWriteCount(record)
	return record.fieldWriteCount
end

--- The written field's name, an id in the skeleton's string table.
---@param record lye.skeleton.Function
---@param index integer
---@return integer
function columns.fieldWriteName(record, index)
	return record.skeleton.columns.fieldWriteName[record.fieldWriteStart + index - 1]
end

--- The base expression root of a write (`made` in `made.n = n`).
---@param record lye.skeleton.Function
---@param index integer
---@return integer
function columns.fieldWriteBase(record, index)
	return record.skeleton.columns.fieldWriteBase[record.fieldWriteStart + index - 1]
end

--- Pack each function's owner declaration identity. A body patch keeps the same owner; a
--- structural edit rebuilds the skeleton.
---@param store lye.skeleton.Columns
---@param source lye.skeleton.Function[]
---@return nil
function columns.packOwners(store, source)
	local count = #source
	local execution = allocate(count, "uint32_t")
	local localIndex = allocate(count, "uint32_t")
	---@type (string|false)[]
	local global = {}
	for index = 1, count do
		local record = source[index]
		execution[index - 1] = record.ownerExecution or 0
		localIndex[index - 1] = record.ownerLocal or 0
		global[index] = record.ownerGlobal or false
	end
	store.functionOwnerExecution = execution
	store.functionOwnerLocal = localIndex
	store.functionOwnerGlobal = global
end

---@param record lye.skeleton.Function
---@return integer
function columns.ownerExecution(record)
	return record.skeleton.columns.functionOwnerExecution[record.index - 1]
end

---@param record lye.skeleton.Function
---@return integer
function columns.ownerLocal(record)
	return record.skeleton.columns.functionOwnerLocal[record.index - 1]
end

---@param record lye.skeleton.Function
---@return string?
function columns.ownerGlobal(record)
	return record.skeleton.columns.functionOwnerGlobal[record.index] or nil
end

---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@return integer?
function columns.fileLocalTable(skeleton, index)
	return skeleton.columns.fileLocalTable[index - 1]
end

--- The value expression root of a write.
---@param record lye.skeleton.Function
---@param index integer
---@return integer
function columns.fieldWriteValue(record, index)
	return record.skeleton.columns.fieldWriteValue[record.fieldWriteStart + index - 1]
end

--- The `---@type` text written on the assignment, nil when none.
---@param record lye.skeleton.Function
---@param index integer
---@return string?
function columns.fieldWriteType(record, index)
	return record.skeleton.columns.fieldWriteType[record.fieldWriteStart + index] or nil
end

--- Pack every function's written annotations into one column store. Every function record has an
--- annotation table after a build or a decode; the empty one contributes no slot.
---@param store lye.skeleton.Columns
---@param source lye.skeleton.FunctionBuild[]
---@param targets lye.skeleton.Function[]
---@return nil
function columns.packAnnotations(store, source, targets)
	local count = #source
	local paramTotal, returnTotal, genericTotal, overloadTotal, operatorTotal = 0, 0, 0, 0, 0
	for index = 1, count do
		local annotations = source[index].annotations
		paramTotal = paramTotal + #annotations.params
		returnTotal = returnTotal + #annotations.returns
		genericTotal = genericTotal + #annotations.generics
		overloadTotal = overloadTotal + #annotations.overloads
		operatorTotal = operatorTotal + #annotations.operators
	end
	local annParamStart = allocate(count, "uint32_t")
	local annParamCount = allocate(count, "uint32_t")
	---@type string[]
	local annParamName = {}
	---@type (string|false)[]
	local annParamType = {}
	local annParamOptional = allocate(paramTotal, "uint8_t")
	---@type (integer?)[]
	local annParamTypeStart, annParamTypeStop = {}, {}
	local annReturnStart = allocate(count, "uint32_t")
	local annReturnCount = allocate(count, "uint32_t")
	---@type string[]
	local annReturn = {}
	---@type integer[]
	local annReturnSpanStart, annReturnSpanStop = {}, {}
	local annGenericStart = allocate(count, "uint32_t")
	local annGenericCount = allocate(count, "uint32_t")
	---@type string[]
	local annGenericName = {}
	---@type (string|false)[]
	local annGenericConstraint = {}
	---@type (string|false)[]
	local annGenericDefault = {}
	---@type table<integer, true>
	local annGenericPack = {}
	---@type table<integer, true>
	local annGenericConst = {}
	local annOverloadStart = allocate(count, "uint32_t")
	local annOverloadCount = allocate(count, "uint32_t")
	---@type string[]
	local annOverload = {}
	---@type integer[]
	local annOverloadSpanStart, annOverloadSpanStop = {}, {}
	local annOperatorStart = allocate(count, "uint32_t")
	local annOperatorCount = allocate(count, "uint32_t")
	---@type string[]
	local annOperatorOp, annOperatorParam, annOperatorType = {}, {}, {}
	---@type (string|false)[]
	local annVararg, annType = {}, {}
	local annFlags = allocate(count, "uint8_t")
	---@type string[]
	local annPredicateName = {}
	---@type (string|false)[]
	local annPredicateType = {}
	local annPredicateFlags = allocate(count, "uint8_t")
	---@type (string|false)[]
	local annGuardName = {}
	local annGuardTruth = allocate(count, "uint8_t")
	---@type (string|false)[]
	local annForward, annModuleLoad, annNonnil = {}, {}, {}
	local paramAt, returnAt, genericAt, overloadAt, operatorAt = 0, 0, 0, 0, 0
	for index = 1, count do
		local annotations = source[index].annotations
		local slot = index - 1
		local params = annotations.params
		local paramCount = #params
		annParamStart[slot] = paramAt
		annParamCount[slot] = paramCount
		for item = 1, paramCount do
			local param = params[item] --[[@as lye.skeleton.Param]]
			annParamName[paramAt + item] = param.name
			annParamType[paramAt + item] = param.typeText or false
			annParamOptional[paramAt + item - 1] = (param.optional and 1 or 0) + (param.noescape and 2 or 0)
			annParamTypeStart[paramAt + item] = param.typeStart
			annParamTypeStop[paramAt + item] = param.typeStop
		end
		paramAt = paramAt + paramCount
		local returns = annotations.returns
		local returnCount = #returns
		annReturnStart[slot] = returnAt
		annReturnCount[slot] = returnCount
		for item = 1, returnCount do
			annReturn[returnAt + item] = returns[item]
			local span = annotations.returnSpans and annotations.returnSpans[item]
			annReturnSpanStart[returnAt + item] = span and span.start or nil
			annReturnSpanStop[returnAt + item] = span and span.stop or nil
		end
		returnAt = returnAt + returnCount
		local generics = annotations.generics
		local genericCount = #generics
		annGenericStart[slot] = genericAt
		annGenericCount[slot] = genericCount
		for item = 1, genericCount do
			local generic = generics[item] --[[@as lye.skeleton.Generic]]
			annGenericName[genericAt + item] = generic.name
			annGenericConstraint[genericAt + item] = generic.constraintText or false
			annGenericDefault[genericAt + item] = generic.defaultText or false
			if generic.pack then annGenericPack[genericAt + item] = true end
			if generic.const then annGenericConst[genericAt + item] = true end
		end
		genericAt = genericAt + genericCount
		local overloads = annotations.overloads
		local overloadCount = #overloads
		annOverloadStart[slot] = overloadAt
		annOverloadCount[slot] = overloadCount
		for item = 1, overloadCount do
			annOverload[overloadAt + item] = overloads[item]
			local span = annotations.overloadSpans and annotations.overloadSpans[item]
			annOverloadSpanStart[overloadAt + item] = span and span.start or nil
			annOverloadSpanStop[overloadAt + item] = span and span.stop or nil
		end
		overloadAt = overloadAt + overloadCount
		local operators = annotations.operators
		local operatorCount = #operators
		annOperatorStart[slot] = operatorAt
		annOperatorCount[slot] = operatorCount
		for item = 1, operatorCount do
			local operator = operators[item] --[[@as lye.skeleton.Operator]]
			annOperatorOp[operatorAt + item] = operator.op
			annOperatorParam[operatorAt + item] = operator.paramText
			annOperatorType[operatorAt + item] = operator.typeText
		end
		operatorAt = operatorAt + operatorCount
		annVararg[index] = annotations.varargTypeText or false
		annType[index] = annotations.typeText or false
		local flags = 0
		if annotations.deprecated then flags = flags + 1 end
		if annotations.nodiscard then flags = flags + 2 end
		if annotations.async then flags = flags + 4 end
		local predicate = annotations.predicate
		if predicate then
			flags = flags + 8
			local predicateFlags = 0
			if predicate.negated then predicateFlags = predicateFlags + 1 end
			if predicate.asserts then predicateFlags = predicateFlags + 2 end
			annPredicateFlags[slot] = predicateFlags
			annPredicateName[index] = predicate.name
			annPredicateType[index] = predicate.typeText or false
		end
		local guardParam = annotations.guardParam
		if guardParam and annotations.guardTruth ~= nil then
			annGuardName[index] = guardParam
			annGuardTruth[slot] = annotations.guardTruth and 1 or 0
		else
			annGuardName[index] = false
		end
		annForward[index] = annotations.forward or false
		annModuleLoad[index] = annotations.moduleLoad or false
		annNonnil[index] = annotations.nonnil or false
		annFlags[slot] = flags
	end
	store.annParamStart, store.annParamCount = annParamStart, annParamCount
	store.annParamName, store.annParamType =
		next(annParamName) and annParamName or EMPTY_COLUMN,
		next(annParamType) and annParamType or EMPTY_COLUMN
	store.annParamOptional = annParamOptional
	store.annParamTypeStart, store.annParamTypeStop = annParamTypeStart, annParamTypeStop
	store.annReturnStart, store.annReturnCount = annReturnStart, annReturnCount
	store.annReturn = next(annReturn) and annReturn or EMPTY_COLUMN
	store.annReturnSpanStart, store.annReturnSpanStop = annReturnSpanStart, annReturnSpanStop
	store.annGenericStart, store.annGenericCount = annGenericStart, annGenericCount
	store.annGenericName, store.annGenericConstraint =
		next(annGenericName) and annGenericName or EMPTY_COLUMN,
		next(annGenericConstraint) and annGenericConstraint or EMPTY_COLUMN
	store.annGenericDefault = next(annGenericDefault) and annGenericDefault or EMPTY_COLUMN
	store.annGenericPack = annGenericPack
	store.annGenericConst = annGenericConst
	store.annOverloadStart, store.annOverloadCount = annOverloadStart, annOverloadCount
	store.annOverload = next(annOverload) and annOverload or EMPTY_COLUMN
	store.annOverloadSpanStart, store.annOverloadSpanStop =
		annOverloadSpanStart, annOverloadSpanStop
	store.annOperatorStart, store.annOperatorCount = annOperatorStart, annOperatorCount
	store.annOperatorOp, store.annOperatorParam, store.annOperatorType =
		next(annOperatorOp) and annOperatorOp or EMPTY_COLUMN,
		next(annOperatorParam) and annOperatorParam or EMPTY_COLUMN,
		next(annOperatorType) and annOperatorType or EMPTY_COLUMN
	store.annVararg, store.annType =
		next(annVararg) and annVararg or EMPTY_COLUMN,
		next(annType) and annType or EMPTY_COLUMN
	store.annFlags = annFlags
	store.annPredicateName, store.annPredicateType =
		next(annPredicateName) and annPredicateName or EMPTY_COLUMN,
		next(annPredicateType) and annPredicateType or EMPTY_COLUMN
	store.annPredicateFlags = annPredicateFlags
	store.annGuardName, store.annGuardTruth =
		next(annGuardName) and annGuardName or EMPTY_COLUMN, annGuardTruth
	store.annForward, store.annModuleLoad, store.annNonnil =
		next(annForward) and annForward or EMPTY_COLUMN,
		next(annModuleLoad) and annModuleLoad or EMPTY_COLUMN,
		next(annNonnil) and annNonnil or EMPTY_COLUMN
end

---@param record lye.skeleton.Function
---@return integer
function columns.annotationParamCount(record)
	return record.skeleton.columns.annParamCount[record.index - 1]
end

---@param record lye.skeleton.Function
---@param index integer
---@return string name
---@return string? typeText
---@return boolean optional
function columns.annotationParam(record, index)
	local store = record.skeleton.columns
	local at = store.annParamStart[record.index - 1] + index - 1
	return store.annParamName[at + 1] --[[@as string ]], store.annParamType[at + 1] or nil,
		store.annParamOptional[at] % 2 == 1, store.annParamOptional[at] >= 2
end

---@param record lye.skeleton.Function
---@param index integer
---@return integer? start
---@return integer? stop
function columns.annotationParamTypeSpan(record, index)
	local store = record.skeleton.columns
	local at = store.annParamStart[record.index - 1] + index
	return store.annParamTypeStart[at], store.annParamTypeStop[at]
end

---@param record lye.skeleton.Function
---@return integer
function columns.annotationReturnCount(record)
	return record.skeleton.columns.annReturnCount[record.index - 1]
end

---@param record lye.skeleton.Function
---@param index integer
---@return string
function columns.annotationReturn(record, index)
	local store = record.skeleton.columns
	return store.annReturn[store.annReturnStart[record.index - 1] + index] --[[@as string ]]
end

---@param record lye.skeleton.Function
---@param index integer
---@return integer? start
---@return integer? stop
function columns.annotationReturnSpan(record, index)
	local store = record.skeleton.columns
	local at = store.annReturnStart[record.index - 1] + index
	return store.annReturnSpanStart[at], store.annReturnSpanStop[at]
end

---@param record lye.skeleton.Function
---@return integer
function columns.annotationGenericCount(record)
	return record.skeleton.columns.annGenericCount[record.index - 1]
end

---@param record lye.skeleton.Function
---@param index integer
---@param record lye.skeleton.Function
---@param index integer
---@return string name
---@return string? constraintText
---@return string? defaultText
---@return boolean pack
---@return boolean isConst whether a call keeps the literal it binds (`const T`)
function columns.annotationGeneric(record, index)
	local store = record.skeleton.columns
	local at = store.annGenericStart[record.index - 1] + index
	return store.annGenericName[at] --[[@as string ]], store.annGenericConstraint[at] or nil,
		store.annGenericDefault[at] or nil, store.annGenericPack[at] == true,
		store.annGenericConst[at] == true
end

---@param record lye.skeleton.Function
---@return integer
function columns.annotationOverloadCount(record)
	return record.skeleton.columns.annOverloadCount[record.index - 1]
end

---@param record lye.skeleton.Function
---@param index integer
---@return string
 function columns.annotationOverload(record, index)
 	local store = record.skeleton.columns
 	return store.annOverload[store.annOverloadStart[record.index - 1] + index] --[[@as string ]]
 end

---@param record lye.skeleton.Function
---@param index integer
---@return integer? start
---@return integer? stop
function columns.annotationOverloadSpan(record, index)
 	local store = record.skeleton.columns
 	local at = store.annOverloadStart[record.index - 1] + index
 	return store.annOverloadSpanStart[at], store.annOverloadSpanStop[at]
 end

---@param record lye.skeleton.Function
---@return integer
function columns.annotationOperatorCount(record)
	return record.skeleton.columns.annOperatorCount[record.index - 1]
end

---@param record lye.skeleton.Function
---@param index integer
---@return string op
---@return string paramText
---@return string typeText
function columns.annotationOperator(record, index)
	local store = record.skeleton.columns
	local at = store.annOperatorStart[record.index - 1] + index
	return store.annOperatorOp[at] --[[@as string ]], store.annOperatorParam[at] --[[@as string ]], store.annOperatorType[at] --[[@as string ]]
end

---@param record lye.skeleton.Function
---@return string?
function columns.annotationVararg(record)
	return record.skeleton.columns.annVararg[record.index] or nil
end

---@param record lye.skeleton.Function
---@return string?
function columns.annotationTypeText(record)
	return record.skeleton.columns.annType[record.index] or nil
end

---@param record lye.skeleton.Function
---@return boolean
function columns.annotationDeprecated(record)
	return record.skeleton.columns.annFlags[record.index - 1] % 2 == 1
end

---@param record lye.skeleton.Function
---@return boolean
function columns.annotationNodiscard(record)
	return record.skeleton.columns.annFlags[record.index - 1] % 4 >= 2
end

---@param record lye.skeleton.Function
---@return boolean
function columns.annotationAsync(record)
	-- Bit 3 (value 4) is the async marker; bit 4 (value 8) starts the predicate fields. Reading
	-- `>= 4` made every predicate function (`---@return v is T`) async as well.
	return record.skeleton.columns.annFlags[record.index - 1] % 8 >= 4
end

---@param record lye.skeleton.Function
---@return string? name
---@return string? typeText
---@return boolean negated
---@return boolean asserts
function columns.annotationPredicate(record)
	local store = record.skeleton.columns
	local slot = record.index - 1
	if store.annFlags[slot] < 8 then return nil end
	local flags = store.annPredicateFlags[slot]
	local name = store.annPredicateName[record.index]
	if name == false or name == nil then return nil end
	return name, store.annPredicateType[record.index] or nil,
		flags % 2 == 1, flags >= 2
end

---@param record lye.skeleton.Function
---@return string? name
---@return boolean truth
function columns.annotationGuard(record)
	local store = record.skeleton.columns
	local name = store.annGuardName[record.index]
	if name == false or name == nil then return nil, false end
	return name, store.annGuardTruth[record.index - 1] ~= 0
end

---@param record lye.skeleton.Function
---@return string?
function columns.annotationForward(record)
	local value = record.skeleton.columns.annForward[record.index]
	if value == false or value == nil then return nil end
	return value
end

---@param record lye.skeleton.Function
---@return string?
function columns.annotationModuleLoad(record)
	local value = record.skeleton.columns.annModuleLoad[record.index]
	if value == false or value == nil then return nil end
	return value
end

---@param record lye.skeleton.Function
---@return string?
function columns.annotationNonnil(record)
	local value = record.skeleton.columns.annNonnil[record.index]
	if value == false or value == nil then return nil end
	return value
end

---@param record lye.skeleton.Function
---@param name string
---@return integer? position 1-based call argument position
function columns.parameterPosition(record, name)
	local count = columns.paramCount(record)
	for index = 1, count do
		if columns.paramName(record, index) == name then
			return record.isMethod and index + 1 or index
		end
	end
	return nil
end

---@param record lye.skeleton.Function
---@param text string?
---@return lye.skeleton.Forward?
function columns.resolveForward(record, text)
	if not text then return nil end
	local calleeName, rest = text:match("^([%w_%.]+)%s*(.*)$")
	if not calleeName then return nil end
	local callee = columns.parameterPosition(record, calleeName)
	if not callee then return nil end
	local tokens = {}
	for token in (rest or ""):gmatch("%S+") do tokens[#tokens + 1] = token end
	local status = false
	if tokens[#tokens] == "..." then status = true; tokens[#tokens] = nil end
	if not status and #tokens > 0 then return nil end
	if not status then return { callee = callee, status = false } end
	local last = callee
	for index = 1, #tokens do
		local position = columns.parameterPosition(record, tokens[index])
		if not position then return nil end
		last = position
	end
	return { callee = callee, first = last + 1, status = true }
end

---@param record lye.skeleton.Function
---@return integer
function columns.returnCount(record)
	return record.returnCount
end

---@param record lye.skeleton.Function
---@param statementIndex integer
---@return integer
function columns.returnValueCount(record, statementIndex)
	local store = record.skeleton.columns
	return store.valueCount[record.returnStart + statementIndex - 1]
end

--- Encoder/test use only: the soft and strata layers read the expression roots, never the kind
--- text.
---@param record lye.skeleton.Function
---@param statementIndex integer
---@param valueIndex integer
---@return string kind
---@return integer expr
function columns.returnValue(record, statementIndex, valueIndex)
	local store = record.skeleton.columns
	local at = store.valueStart[record.returnStart + statementIndex - 1] + valueIndex - 1
	return RETURN_KINDS[store.valueKind[at]] --[[@as string ]], store.valueExpr[at]
end

---@param record lye.skeleton.Function
---@param statementIndex integer
---@param valueIndex integer
---@return integer expr
function columns.returnValueExpr(record, statementIndex, valueIndex)
	local store = record.skeleton.columns
	local at = store.valueStart[record.returnStart + statementIndex - 1] + valueIndex - 1
	return store.valueExpr[at]
end

---@param record lye.skeleton.Function
---@param statementIndex integer
---@return integer
function columns.returnGuardCount(record, statementIndex)
	local store = record.skeleton.columns
	return store.guardCount[record.returnStart + statementIndex - 1]
end

---@param record lye.skeleton.Function
---@param statementIndex integer
---@return integer start
function columns.returnGuardStart(record, statementIndex)
	local store = record.skeleton.columns
	return store.guardStart[record.returnStart + statementIndex - 1]
end

---@param record lye.skeleton.Function
---@param statementIndex integer
---@param guardIndex integer
---@return boolean positive
---@return integer expr
function columns.returnGuard(record, statementIndex, guardIndex)
	local store = record.skeleton.columns
	local at = store.guardStart[record.returnStart + statementIndex - 1] + guardIndex - 1
	return store.guardPositive[at] == 1, store.guardExpr[at]
end

---@param record lye.skeleton.Function
---@param slot integer 0-based guard slot
---@return boolean positive
function columns.guardPositiveAt(record, slot)
	return record.skeleton.columns.guardPositive[slot] == 1
end

---@param record lye.skeleton.Function
---@param slot integer 0-based guard slot
---@return integer expr
function columns.guardExprAt(record, slot)
	return record.skeleton.columns.guardExpr[slot]
end

--- Pack the module-local records into one column store. The skeleton keeps the array length in
--- `fileLocalTotal`; no Lua record survives the build.
---@param store lye.skeleton.Columns
---@param source lye.skeleton.Local[]
---@return nil
function columns.packFileLocals(store, source)
	local count = #source
	local writeTotal = 0
	for index = 1, count do writeTotal = writeTotal + #source[index].writeExprs end
	---@type string[]
	local names = {}
	---@type (string|false)[]
	local requires, annotations = {}, {}
	local kind = allocate(count, "uint8_t")
	local start = allocate(count, "uint32_t")
	local flags = allocate(count, "uint8_t")
	local writes = allocate(count, "uint32_t")
	local init = allocate(count, "uint32_t")
	local functionIndex = allocate(count, "uint32_t")
	local tableIndex = allocate(count, "uint32_t")
	local result = allocate(count, "uint32_t")
	local writeStart = allocate(count, "uint32_t")
	local writeCount = allocate(count, "uint32_t")
	local writeExpr = allocate(writeTotal, "uint32_t")
	local writeOwner = allocate(writeTotal, "uint32_t")
	local writeAt = 0
	for index = 1, count do
		local slot = index - 1
		local record = source[index]
		names[index] = record.name
		requires[index] = record.requireName or false
		annotations[index] = record.annotationType or false
		kind[slot] = localKindCode(record.valueKind)
		start[slot] = record.start
		flags[slot] = record.oneAssignment and 1 or 0
		writes[slot] = record.writes
		init[slot] = record.init or 0
		functionIndex[slot] = record.functionIndex or 0
		tableIndex[slot] = record.tableIndex or 0
		result[slot] = record.resultPosition or 0
		local exprs, owners = record.writeExprs, record.writeOwners
		local exprCount = #exprs
		writeStart[slot] = writeAt
		writeCount[slot] = exprCount
		for writeIndex = 1, exprCount do
			writeExpr[writeAt + writeIndex - 1] = exprs[writeIndex]
			writeOwner[writeAt + writeIndex - 1] = owners[writeIndex] or 0
		end
		writeAt = writeAt + exprCount
	end
	store.fileLocalTotal = count
	store.fileLocalName, store.fileLocalRequire = names, requires
	store.fileLocalAnnotation = annotations
	store.fileLocalKind, store.fileLocalStart = kind, start
	store.fileLocalFlags, store.fileLocalWrites = flags, writes
	store.fileLocalInit, store.fileLocalFunction = init, functionIndex
	store.fileLocalTable = tableIndex
	store.fileLocalResult = result
	store.fileLocalWriteStart, store.fileLocalWriteCount = writeStart, writeCount
	store.fileLocalWriteExpr, store.fileLocalWriteOwner = writeExpr, writeOwner
	store.fileLocalWriteTotal = writeAt
end

--- Replace the write slices of the module locals a body patch touched, compacting the whole
--- write-root pool into fresh arrays. `updates` maps a 1-based local index to the list the patch
--- built; every other slice is copied unchanged.
---@param skeleton lye.skeleton.Skeleton
---@param updates table<integer, {writes: integer, owners: integer[], exprs: integer[]}>
---@return nil
function columns.setFileLocalWrites(skeleton, updates)
	local store = skeleton.columns
	local count = store.fileLocalTotal
	local total = store.fileLocalWriteTotal
	for index, update in pairs(updates) do
		total = total - store.fileLocalWriteCount[index - 1] + #update.exprs
	end
	local writeExpr = allocate(total, "uint32_t")
	local writeOwner = allocate(total, "uint32_t")
	local writeStart = store.fileLocalWriteStart
	local writeCount = store.fileLocalWriteCount
	local at = 0
	for slot = 0, count - 1 do
		local update = updates[slot + 1]
		local start = writeStart[slot]
		if update ~= nil then
			local exprs, owners = update.exprs, update.owners
			local exprCount = #exprs
			writeStart[slot] = at
			writeCount[slot] = exprCount
			store.fileLocalWrites[slot] = update.writes
			store.fileLocalFlags[slot] = update.writes == 1 and 1 or 0
			for writeIndex = 1, exprCount do
				writeExpr[at + writeIndex - 1] = exprs[writeIndex]
				writeOwner[at + writeIndex - 1] = owners[writeIndex] or 0
			end
			at = at + exprCount
		else
			local exprCount = writeCount[slot]
			writeStart[slot] = at
			for writeIndex = 0, exprCount - 1 do
				writeExpr[at + writeIndex] = store.fileLocalWriteExpr[start + writeIndex]
				writeOwner[at + writeIndex] = store.fileLocalWriteOwner[start + writeIndex]
			end
			at = at + exprCount
		end
	end
	store.fileLocalWriteExpr, store.fileLocalWriteOwner = writeExpr, writeOwner
	store.fileLocalWriteTotal = at
end

---@param skeleton lye.skeleton.Skeleton
---@return integer
function columns.fileLocalCount(skeleton)
	return skeleton.columns.fileLocalTotal
end

---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@return string
function columns.fileLocalName(skeleton, index)
	return skeleton.columns.fileLocalName[index] --[[@as string ]]
end

---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@return string
function columns.fileLocalValueKind(skeleton, index)
	return LOCAL_KINDS[skeleton.columns.fileLocalKind[index - 1]] --[[@as string ]]
end

---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@return integer
function columns.fileLocalStart(skeleton, index)
	return offset.of(skeleton, skeleton.columns.fileLocalStart[index - 1])
end

---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@return string?
function columns.fileLocalRequireName(skeleton, index)
	return skeleton.columns.fileLocalRequire[index] or nil
end

---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@return string?
function columns.fileLocalAnnotation(skeleton, index)
	return skeleton.columns.fileLocalAnnotation[index] or nil
end

--- The class a `---@class` block directly above the local binds to it, or nil. The binding is
--- class state (the class row's `annotatedLocal`), so it is read from the classes rather than
--- duplicated into a local column.
---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@return string?
function columns.fileLocalClass(skeleton, index)
	local classes = skeleton.classes
	for classIndex = 1, #classes do
		if classes[classIndex].annotatedLocal == index then return classes[classIndex].name end
	end
	return nil
end

---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@return boolean
function columns.fileLocalOneAssignment(skeleton, index)
	return skeleton.columns.fileLocalFlags[index - 1] == 1
end

---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@return integer
function columns.fileLocalWrites(skeleton, index)
	return skeleton.columns.fileLocalWrites[index - 1]
end

---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@return integer?
function columns.fileLocalInit(skeleton, index)
	local root = skeleton.columns.fileLocalInit[index - 1]
	if root == 0 then return nil end
	return root
end

---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@return integer?
function columns.fileLocalFunction(skeleton, index)
	local functionIndex = skeleton.columns.fileLocalFunction[index - 1]
	if functionIndex == 0 then return nil end
	return functionIndex
end

--- Point a file local at the function literal an assignment gives it. The skeleton keeps the
--- same link `local function f` has, so a body check reads the declared callable from the local's
--- annotation without walking the tree again.
---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@param functionIndex integer?
---@return nil
function columns.setFileLocalFunction(skeleton, index, functionIndex)
	skeleton.columns.fileLocalFunction[index - 1] = functionIndex or 0
end

---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@return integer
function columns.fileLocalResultPosition(skeleton, index)
	return skeleton.columns.fileLocalResult[index - 1]
end

---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@return integer
function columns.fileLocalWriteCount(skeleton, index)
	return skeleton.columns.fileLocalWriteCount[index - 1]
end

---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@param writeIndex integer 1-based position inside the local's write slice
---@return integer
function columns.fileLocalWriteExpr(skeleton, index, writeIndex)
	local store = skeleton.columns
	return store.fileLocalWriteExpr[store.fileLocalWriteStart[index - 1] + writeIndex - 1]
end

---@param skeleton lye.skeleton.Skeleton
---@param index integer
---@param writeIndex integer 1-based position inside the local's write slice
---@return integer
function columns.fileLocalWriteOwner(skeleton, index, writeIndex)
	local store = skeleton.columns
	return store.fileLocalWriteOwner[store.fileLocalWriteStart[index - 1] + writeIndex - 1]
end

return columns
