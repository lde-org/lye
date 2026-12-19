--[[
	Diagnostics: the code table, the severity policy, the pool, and every message builder.

	The hot path only writes a row (`emit`). A string is formatted only when the result is
	published (`message`), so the checker never builds text while typing. A free-form argument
	(the callee's source path, a parameter name) is interned into `res.strings` and addressed by
	the high bit; every other argument is either a kernel type id or a tree string id.
]]

local bit = require("bit")
local ffi = require("ffi")
local types = require("lye-types")
local fmt = require("lye-types.format")
local ast = require("lye-parser.ast")
local columns = require("lye-skeleton.columns")
local ops = require("lye-lower.ops")
local sigFields = require("lye-signature.fields")
local sigSoft = require("lye-signature.soft")
local scanTrim = require("lye-types.scan").trim


local KIND = types.KIND

local diag = {}

local CODES = {
	type = 1,
	call = 2,
	index = 3,
	["missing-field"] = 4,
	["unknown-param"] = 5,
	["unused-local"] = 6,
	["undefined-global"] = 7,
	["nil-read"] = 8,
	operator = 9,
	["missing-argument"] = 10,
	["too-many-arguments"] = 11,
	["missing-return"] = 12,
	unknown = 13,
	["unsafe-any"] = 14,
	visibility = 15,
	["const"] = 16,
	["dead-code"] = 17,
	deprecated = 18,
	discard = 19,
	metamethod = 20,
	["index-out-of-bounds"] = 21,
	["untyped-param"] = 22,
	["const-field"] = 23,
	["total-write"] = 24,
}

---@type table<integer, string>
local NAMES = {}
local MAX_CODE = 0
for name, code in pairs(CODES) do
	NAMES[code] = name
	if code > MAX_CODE then MAX_CODE = code end
end

local DEFAULT = {
	[CODES.type] = 1,
	[CODES.call] = 1,
	[CODES.index] = 1,
	[CODES["missing-field"]] = 1,
	[CODES["unknown-param"]] = 1,
	[CODES["unused-local"]] = 2,
	[CODES["undefined-global"]] = 2,
	[CODES["nil-read"]] = 1,
	[CODES.operator] = 1,
	[CODES["missing-argument"]] = 2,
	[CODES["too-many-arguments"]] = 2,
	[CODES["missing-return"]] = 1,
	[CODES.unknown] = 1,
	[CODES["unsafe-any"]] = 3,
	[CODES.visibility] = 1,
	[CODES["const"]] = 1,
	[CODES["dead-code"]] = 1,
	[CODES.deprecated] = 3,
	[CODES.discard] = 2,
	[CODES.metamethod] = 1,
	[CODES["index-out-of-bounds"]] = 2,
	[CODES["untyped-param"]] = 1,
	[CODES["const-field"]] = 1,
	[CODES["total-write"]] = 1,
}

local STRING_TAG = 2147483648

diag.CODE = CODES
diag.NAME = NAMES
diag.STRING_TAG = STRING_TAG

--- Every literal a message builder prints, in one place.
local MSG = {
	argumentTo = "argument to %s: %s",
	mismatchedTypesFor = "mismatched types for %s",
	field = "field %s: %s",
	global = "global %s: %s",
	tableKey = "table key: %s",
	tableValue = "table value: %s",
	typeNever = "`type()` never returns %s",
	otherOperandNever = "the other operand can never be %s",
	missingField = "missing field ",
	missingFields = "missing fields ",
	fromType = " from %s",
	noFieldOn = "no field %s on %s",
	cannotCallValue = "cannot call value of type %s",
	cannotCallNil = "cannot call `nil`",
	cannotIndexValue = "cannot index value of type %s",
	cannotIndexNil = "cannot index `nil`",
	cannotIndexWithNumber = "cannot index %s with a number",
	cannotIndexWithString = "cannot index %s with a string",
	cannotIndexVoid = "cannot index %s: pointee type is `void`",
	indexOutOfBounds = "index %d is out of bounds for %s",
	unknownParam = "no parameter named %s",
	unhandledCases = "unhandled cases: %s",
	noOverload = "no overload of %s matches the arguments: expected one of %s",
	untypedParam = "parameter %s has no type",
	unusedLocal = "unused local %s",
	undefinedGlobal = "undefined global %s",
	nilPossibly = "%s is possibly nil",
	nilIs = "%s is nil",
	valuePossiblyNil = "value is possibly nil",
	valueNil = "value is nil",
	operatorCannot = "operator %s cannot be applied to %s",
	operatorCannotBoth = "operator %s cannot be applied to %s and %s",
	operand = "%s operand of %s: %s",
	missingArgument = "missing argument %s in call to %s",
	tooManyArguments = "too many arguments to %s: expected %d, found %d",
	missingReturnValue = "missing return value of type %s",
	notAllPaths = "not all paths return a value of type %s",
	wrongReturnCount = "wrong number of return values: expected %s, found %d",
	unknownIndex = "cannot index value of type `unknown`",
	unknownCall = "cannot call value of type `unknown`",
	unknownOperator = "operator %s cannot be applied to `unknown`",
	unsafeAny = "unsafe use of value of type `any`",
	visibility = "field %s is %s to %s",
	constAssign = "cannot assign to const %s",
	constField = "cannot assign to const field %s",
	totalWrite = "cannot write nil into a total index signature",
	deadCode = "unreachable code: %s never returns",
	deprecated = "use of deprecated %s",
	discard = "unused result of %s",
	unknownMetamethod = "unknown metamethod %s",
	receiverExpected = "receiver of %s: expected %s",
	receiverMismatch = "receiver of %s: expected %s, found %s",
	helpNilArgument = "the argument may be nil; narrow it before the call",
	helpNilHold = "%s cannot hold nil; narrow the value first",
	helpTypeReturns = "expected one of `nil`, `boolean`, `number`, `string`, `table`, `function`, "
		.. "`thread`, `userdata`, `cdata`",
	helpUnused = "prefix it with `_` if it is intentional",
	helpUntypedParam = "annotate it with ---@param %s T",
	helpUnknown = "narrow it with a type check first",
	helpMetamethod = "did you mean %s?",
	noteUnionMissing = "%s has no field %s",
	noteWritten = "the %s type as written: `%s`",
	returnValue = "return value",
	returnValueN = "return value %d",
}

--- The metamethods a misspelling is checked against.
local METAMETHODS = {
	"__add", "__sub", "__mul", "__div", "__mod", "__pow", "__unm", "__idiv", "__band", "__bor",
	"__bxor", "__bnot", "__shl", "__shr", "__concat", "__len", "__eq", "__lt", "__le", "__index",
	"__newindex", "__call", "__tostring", "__metatable", "__name", "__pairs", "__ipairs", "__gc",
	"__close", "__mode",
}


---@type table<lye.check.Options, table<integer, integer>>
local severityCache = setmetatable({}, { __mode = "k" })

---@param ctx lye.check.Context
---@return nil
local function buildSeverity(ctx)
	local options = ctx.options
	local cached = severityCache[options]
	if cached then ctx.severity = cached; return end
	local table_severity = options.severities or {}
	---@type table<integer, integer>
	local severity = {}
	for code = 1, MAX_CODE do
		local value = table_severity[NAMES[code]]
		if value == nil then value = DEFAULT[code] or 1 end
		severity[code] = value
	end
	severityCache[options] = severity
	ctx.severity = severity
end
diag.buildSeverity = buildSeverity

---@param ctx lye.check.Context
---@param id integer
---@return string
local function nameText(ctx, id)
	if id == 0 then return "" end
	return ctx.ir.text[id] or ""
end

--- The dotted name of a slot, built from its IR name ids (cold).
---@param ctx lye.check.Context
---@param slot integer
---@return string
local function slotName(ctx, slot)
	if slot == 0 then return "" end
	local parts = {}
	local at = slot
	local steps = 0
	while at ~= 0 and ctx.nameOwner[at] ~= 0 do
		local field = ctx.nameField[at]
		if field == 0 then break end
		local owner = ctx.nameOwner[at]
		if owner == at then break end
		parts[#parts + 1] = nameText(ctx, field)
		at = owner
		steps = steps + 1
		if steps > ctx.ir.slotCount then break end
	end
	local root = ctx.nameSlot[at] or 0
	local pieces = {}
	local rootText = nameText(ctx, root)
	if rootText ~= "" then pieces[#pieces + 1] = rootText end
	for index = #parts, 1, -1 do
		local part = parts[index]
		if part ~= "" then pieces[#pieces + 1] = part end
	end
	return table.concat(pieces, ".")
end
diag.slotName = slotName

---@param ctx lye.check.Context
---@param instruction integer
---@return string
function diag.calleeText(ctx, instruction)
	local text = slotName(ctx, ctx.callSlot and ctx.callSlot[instruction] or 0)
	if text ~= "" then
		local last = text:match("([%a_][%w_]*)%s*$")
		return last or text
	end
	return ""
end

--- The declaration a call's callee value came from, when it came from one at all. A function
--- type interns to a single id, so the annotation of a parameter (`fun(x): T`) and a
--- `local function` with the same declared shape share it; the id alone does not name a
--- declaration. A closure names its own skeleton function, and a function read from a class
--- member is resolved to the function statement that defines that member — both declaration
--- identities. A parameter, a written function type, or a copied value with neither is
--- attributed to nothing.
---@param ctx lye.check.Context
---@param instruction integer
---@return integer? file
---@return integer? fn
function diag.calleeSource(ctx, instruction)
	local slot = ctx.callSlot and ctx.callSlot[instruction] or 0
	if slot == 0 then return nil end
	local at = slot
	for _ = 1, 8 do
		local held = ctx.ir.slots[at]
		if held == nil then return nil end
		local fn = ctx.fnSlot[at]
		if fn ~= 0 then return ctx.file, fn end
		local up = ctx.localUp and ctx.localUp[at] or 0
		if up ~= 0 and ctx.upFn and ctx.upFn[up] ~= 0 then return ctx.file, ctx.upFn[up] end
		-- A parameter holds whatever the caller passed; its type is a written annotation.
		if held.flags & ops.SLOT_PARAM ~= 0 then return nil end
		local owner = ctx.nameOwner[at]
		local field = ctx.nameField[at]
		if owner ~= 0 and field ~= 0 then
			local base = ctx.cur[owner]
			local name = ctx.ir.text[field]
			if base == 0 or name == nil then return nil end
			local sourceFile, sourceFn = sigFields.fieldFunctionOfId(ctx.ws, base, name, ctx.store)
			if sourceFile ~= nil then return sourceFile, sourceFn end
			-- A dotted function statement (`function M.get`) is a table member. Follow the
			-- owner temporary through its origin to the declaration that binds the table, then
			-- reach the member through the owner's recorded identity.
			local fileRecord = ctx.ws.files[ctx.file]
			local ownerAt = owner
			local declStart = 0
			for _ = 1, 8 do
				local up = ctx.localUp[ownerAt]
				if up ~= 0 then declStart = ctx.ir.upvalues[up].declStart; break end
				local ownerSlot = ctx.ir.slots[ownerAt]
				local declaration = ownerSlot and ownerSlot.decl or 0
				if declaration ~= 0 and ctx.tree ~= nil then
					local row = ctx.tree.declarations[declaration]
					declStart = row and row.start or 0
					break
				end
				local origin = ctx.localOrigin[ownerAt]
				if origin == 0 or origin == ownerAt then break end
				ownerAt = origin
			end
			local localIndex = declStart ~= 0 and fileRecord.startToLocal[declStart] or 0
			if localIndex ~= 0 then
				local methods = fileRecord.methodsByOwnerLocal and fileRecord.methodsByOwnerLocal[localIndex]
				local methodFn = methods and methods[name] or 0
				if methodFn ~= 0 then return ctx.file, methodFn end
				local tableIndex = columns.fileLocalTable(fileRecord.skeleton, localIndex)
				local tableRecord = tableIndex ~= 0 and fileRecord.skeleton.tables[tableIndex] or nil
				local expr = 0
				if tableRecord then
					for index = 1, #tableRecord.fields do
						if tableRecord.fields[index] == name then
							expr = tableRecord.fieldExprs and tableRecord.fieldExprs[index] or 0
							break
						end
					end
					if expr == 0 then
						for index = 1, #tableRecord.writes do
							if tableRecord.writes[index] == name then
								expr = tableRecord.writeExprs and tableRecord.writeExprs[index] or 0
								break
							end
						end
					end
				end
				if expr ~= 0 then
					local fn = sigSoft.functionIndexOf(ctx.ws, ctx.file, expr)
					if fn ~= 0 then return ctx.file, fn end
				end
			end
		end
		-- A local or temporary copied from another value carries that value's identity.
		local origin = ctx.localOrigin[at]
		if origin == 0 or origin == at then return nil end
		at = origin
	end
	return nil
end

---@class lye.check.CallRecord: lye.skeleton.Function
---@field declaration integer

---@type table<table, { revision: integer, decl: table<integer, integer>, start: table<integer, integer> }>
local calleeIndexes = setmetatable({}, { __mode = "k" })

---@param file lye.sig.File?
---@return { revision: integer, decl: table<integer, integer>, start: table<integer, integer> }?
local function calleeIndex(file)
	local skeleton = file and file.skeleton
	if skeleton == nil then return nil end
	local revision = skeleton.revision or 1
	local held = calleeIndexes[skeleton]
	if held ~= nil and held.revision == revision then return held end
	local byDecl, byStart = {}, {}
	local functions = skeleton.functions
	if functions ~= nil then
		for index = 1, #functions do
			local record = functions[index]
			local declaration = record.declaration
			if declaration and declaration ~= 0 and byDecl[declaration] == nil then
				byDecl[declaration] = index
			end
			local start = record.start
			if start and start ~= 0 and byStart[start] == nil then
				byStart[start] = index
			end
		end
	end
	held = { revision = revision, decl = byDecl, start = byStart }
	calleeIndexes[skeleton] = held
	return held
end

---@param ctx lye.check.Context
---@param instruction integer
---@return lye.skeleton.Function?
function diag.calleeRecord(ctx, instruction)
	-- The call's own callee, not the name it was written with: a local named like a function
	-- elsewhere, an alias, or a field would otherwise answer another declaration's annotations.
	local sourceFile, sourceFn = diag.calleeSource(ctx, instruction)
	if sourceFile ~= nil then
		local file = ctx.ws.files[sourceFile]
		local record = file and file.skeleton.functions[sourceFn]
		if record ~= nil then return record end
	end
	local slot = ctx.callSlot and ctx.callSlot[instruction] or 0
	if slot == 0 then return nil end
	local held = ctx.ir.slots[slot]
	local decl = held ~= nil and held.decl or 0
	local start = held ~= nil and held.start or 0
	local file = ctx.ws.files[ctx.file]
	local functions = file and file.skeleton.functions
	if functions ~= nil and (decl ~= 0 or start ~= 0) then
		local index = calleeIndex(file)
		if index ~= nil then
			local at = decl ~= 0 and index.decl[decl] or 0
			local byStart = start ~= 0 and index.start[start] or 0
			if at == 0 or (byStart ~= 0 and byStart < at) then at = byStart end
			if at ~= 0 then return functions[at] end
		end
	end
	return nil
end

---@param ctx lye.check.Context
---@param text string
---@return integer
function diag.pushString(ctx, text)
	local res = ctx.res
	local list = res.strings
	if list == nil then list = {}; res.strings = list end
	list[#list + 1] = text
	return STRING_TAG + #list
end

--- The source text of a node when it is short enough for a message, or 0.
---@param ctx lye.check.Context
---@param node integer
---@return integer
function diag.nodeText(ctx, node)
	local tree = ctx.tree
	if tree == nil or node == 0 or tree.source == nil then return 0 end
	local start = tree:start(node)
	local stop = tree:stop(node)
	if start == 0 or stop < start then return 0 end
	local text = tree.source:sub(start, stop)
	if text == "" or #text > 40 or text:find("\n", 1, true) then return 0 end
	return diag.pushString(ctx, text)
end

--- The written expression text of a call's callee, when the tree and source carry it.
---@param ctx lye.check.Context
---@param instruction integer
---@return string
local function calleeExpressionText(ctx, instruction)
	local tree = ctx.tree
	if tree == nil or tree.source == nil or ctx.ir == nil then return "" end
	local node = ctx.ir.node and ctx.ir.node[instruction] or 0
	if node == 0 or tree:kind(node) ~= ast.KIND.call then return "" end
	local target = tree:target(node)
	if target == nil or target == 0 then return "" end
	local start, stop = tree:start(target), tree:stop(target)
	if start == 0 or stop < start then return "" end
	local text = tree.source:sub(start, stop):gsub("%s+", " ")
	if #text == 0 or #text > 60 then return "" end
	if tree:is(node, ast.FLAG.METHOD) then
		local method = tree:field(node)
		if method and method ~= "" then text = text .. ":" .. method end
	end
	return text
end

--- The callee's written name, from the call's callee slot.
---@param ctx lye.check.Context
---@param instruction integer
---@return integer
function diag.calleeName(ctx, instruction)
	local text = slotName(ctx, ctx.callSlot and ctx.callSlot[instruction] or 0)
	if text ~= "" then
		-- A method call is written `x:call`, and its read is a field of the receiver: the last
		-- separator says which form the caller used.
		local ir = ctx.ir
		if ir ~= nil and bit.band(ir.c[instruction], 1) ~= 0 then
			local head, last = text:match("^(.*)%.([^%.]+)$")
			if head then text = head .. ":" .. last end
		end
	else
		text = calleeExpressionText(ctx, instruction)
	end
	if text == "" then
		local callee = ctx.callCallee and ctx.callCallee[instruction] or 0
		if callee ~= 0 then
			-- `display` formats the callee's whole type (a string build) and a loop re-run asks
			-- for the same callee again; the text is stable for one body.
			local cache = ctx.calleeTexts
			if cache == nil then cache = {}; ctx.calleeTexts = cache end
			local held = cache[callee]
			if held == nil then
				held = ctx.store:display(callee) or ""
				cache[callee] = held
			end
			text = held
		end
	end
	local strings = ctx.res.strings
	if strings == nil then strings = {}; ctx.res.strings = strings end
	strings[#strings + 1] = text
	return STRING_TAG + #strings
end

--- The name a written `fun(self: T, descriptor: U)` gives parameter `position`, or nil.
---@param text string
---@param position integer
---@return string?
local function writtenParameterName(text, position)
	local openAt = text:match("^%s*fu?n") and text:find("(", 1, true) or nil
	if openAt == nil then return nil end
	local depth, closeAt = 0, nil
	for index = openAt, #text do
		local byte = text:byte(index)
		if byte == 40 then depth = depth + 1
		elseif byte == 41 then
			depth = depth - 1
			if depth == 0 then closeAt = index break end
		end
	end
	if closeAt == nil then return nil end
	local scan = require("lye-types.scan")
	local parts = scan.splitTopLevel(text:sub(openAt + 1, closeAt - 1), 44)
	local part = parts[position]
	if part == nil then return nil end
	part = scan.trim(part)
	if part:sub(1, 3) == "..." then return "..." end
	return part:match("^([%w_]+)%s*:")
end

--- The parameter name a written annotation text gives `position`, whether it is a bare type or
--- carries a `---@type`/`---@param` tag.
---@param text string
---@param position integer
---@return string?
local function annotatedParameterName(text, position)
	local body = text:match("^%s*%-%-%-@type%s+(.+)$")
		or text:match("^%s*%-%-%-@param%s+%S+%s+(.+)$")
		or text
	body = scanTrim(body)
	local name = writtenParameterName(body, position)
	if name then return name end
	local function_ = body:find("fun", 1, true)
	local long = body:find("function", 1, true)
	if long and (not function_ or long < function_) then function_ = long end
	if function_ then return writtenParameterName(body:sub(function_), position) end
	return nil
end

--- The annotation text attached to the callee's declaration, when it is a module/local binding or
--- an annotated parameter rather than a function statement or class field.
---@param ctx lye.check.Context
---@param instruction integer
---@return string?
local function calleeAnnotation(ctx, instruction)
	local tree = ctx.tree
	local ir = ctx.ir
	if tree == nil or ir == nil or ctx.ws == nil then return nil end
	local slot = ctx.callSlot and ctx.callSlot[instruction] or 0
	if slot == 0 then return nil end
	local at = slot
	for _ = 1, 8 do
		local origin = ctx.localOrigin and ctx.localOrigin[at] or 0
		if origin == 0 or origin == at then break end
		at = origin
	end
	local file = ctx.ws.files[ctx.file]
	local skeletonTable = file and file.skeleton
	if skeletonTable == nil then return nil end
	local record = ir.slots[at]
	local declaration = record and record.decl or 0
	if declaration ~= 0 then
		local row = tree.declarations[declaration]
		if row == nil then return nil end
		for index = 1, columns.fileLocalCount(skeletonTable) do
			if columns.fileLocalStart(skeletonTable, index) == row.start then
				local annotation = columns.fileLocalAnnotation(skeletonTable, index)
				if annotation and annotation ~= "" then return annotation end
				break
			end
		end
		if row.functionNode ~= nil and row.functionNode ~= 0 then
			local fnStart = tree:start(row.functionNode)
			local fnIndex = 0
			for index = 1, #skeletonTable.functions do
				if skeletonTable.functions[index].start == fnStart then fnIndex = index break end
			end
			local fnRecord = fnIndex ~= 0 and skeletonTable.functions[fnIndex] or nil
			if fnRecord ~= nil then
				local declarName = tree.strings and tree.strings[row.name] or nil
				local count = columns.annotationParamCount(fnRecord)
				for index = 1, count do
					local name, typeText = columns.annotationParam(fnRecord, index)
					if typeText and typeText ~= "" and name == declarName then return typeText end
				end
			end
		end
	end
	local up = ctx.localUp and ctx.localUp[at] or 0
	if up ~= 0 and ir.upvalues and ir.upvalues[up] then
		local declStart = ir.upvalues[up].declStart
		for index = 1, columns.fileLocalCount(skeletonTable) do
			if declStart ~= 0 and columns.fileLocalStart(skeletonTable, index) == declStart then
				local annotation = columns.fileLocalAnnotation(skeletonTable, index)
				if annotation and annotation ~= "" then return annotation end
				break
			end
		end
	end
	return nil
end

--- A parameter name from a declared `---@return` callable type text.
---@param ctx lye.check.Context
---@param sourceFile integer?
---@param sourceFn integer?
---@param position integer
---@return string?
local function returnAnnotationParameterName(ctx, sourceFile, sourceFn, position)
	if sourceFile == nil or sourceFn == nil or ctx.ws == nil then return nil end
	local file = ctx.ws.files[sourceFile]
	local skeletonTable = file and file.skeleton
	local record = skeletonTable and skeletonTable.functions[sourceFn]
	if record == nil then return nil end
	local returnCount = columns.annotationReturnCount(record)
	for index = 1, returnCount do
		local returnType = columns.annotationReturn(record, index)
		if returnType and returnType ~= "" then
			local found = annotatedParameterName(returnType, position)
			if found ~= nil then return found end
		end
	end
	return nil
end

--- The written name of parameter `position` of the callee at `instruction` (cold).
---@param ctx lye.check.Context
---@param instruction integer
---@param position integer
---@return integer
function diag.parameterName(ctx, instruction, position)
	local record = diag.calleeRecord(ctx, instruction)
	local name
	if record and position >= 1 and position <= columns.paramCount(record) then
		name = columns.paramName(record, position)
	end
	if name == nil and ctx.ir ~= nil and ctx.store ~= nil then
		-- A callable read from a class field has no skeleton function record: its parameter names
		-- are written in the field's `fun(...)` type. `texture:createView()` names the descriptor,
		-- not an opaque `argument 2`.
		local slot = ctx.callSlot and ctx.callSlot[instruction] or 0
		local owner = slot ~= 0 and ctx.nameOwner[slot] or 0
		local field = slot ~= 0 and ctx.nameField[slot] or 0
		if owner ~= 0 and field ~= 0 then
			local base = ctx.cur[owner]
			local fieldName = ctx.ir.text[field]
			if base ~= 0 and fieldName ~= nil and ctx.store:kindOf(base) == KIND.class then
				local sourceFile, classIndex = sigFields.sourceOf(ctx.ws, base, ctx.store)
				local file = sourceFile ~= nil and ctx.ws.files[sourceFile] or nil
				local class = file and file.skeleton and file.skeleton.classes[classIndex] or nil
				if class ~= nil then
					for index = 1, #class.fields do
						local declared = class.fields[index]
						if declared.name == fieldName and declared.type then
							name = writtenParameterName(declared.type, position)
							break
						end
					end
				end
			end
		end
	end
	if name == nil then
		local annotation = calleeAnnotation(ctx, instruction)
		if annotation ~= nil then name = annotatedParameterName(annotation, position) end
	end
	if name == nil and ctx.ir ~= nil then
		-- The callee may be the value a call returned (`make()(...)`): its declared `---@return`
		-- type text names the parameters of the callable it hands back.
		local slot = ctx.callSlot and ctx.callSlot[instruction] or 0
		local producer = slot ~= 0 and ctx.producer ~= nil and ctx.producer[slot] or 0
		if producer ~= 0 and ctx.ir.op ~= nil
			and (ctx.ir.op[producer] == ops.OP_CALL or ctx.ir.op[producer] == ops.OP_CALLM) then
			local sourceFile, sourceFn = diag.calleeSource(ctx, producer)
			name = returnAnnotationParameterName(ctx, sourceFile, sourceFn, position)
		end
		if name == nil and ctx.tree ~= nil and ctx.ir.node ~= nil then
			local node = ctx.ir.node[instruction] or 0
			if node ~= 0 and ctx.tree:kind(node) == ast.KIND.call then
				local target = ctx.tree:target(node)
				if target ~= nil and target ~= 0 and ctx.tree:kind(target) == ast.KIND.call then
					for at = 1, ctx.ir.instrCount or 0 do
						local op = ctx.ir.op and ctx.ir.op[at] or 0
						if ctx.ir.node[at] == target and (op == ops.OP_CALL or op == ops.OP_CALLM) then
							local sourceFile, sourceFn = diag.calleeSource(ctx, at)
							name = returnAnnotationParameterName(ctx, sourceFile, sourceFn, position)
							break
						end
					end
				end
			end
		end
	end
	name = name or ("argument " .. position)
	local strings = ctx.res.strings
	if strings == nil then strings = {}; ctx.res.strings = strings end
	strings[#strings + 1] = name
	return STRING_TAG + #strings
end

---@param res lye.check.Result
---@return nil
local function grow(res)
	local capacity = 8
	if res.dCapacity > 0 then capacity = res.dCapacity * 2 end
	-- The columns are 1-based: row `count` lives at index `count`, and index 0 is unused, the way
	-- every arena in the tree is allocated. Without the spare slot the row at index `capacity` —
	-- the one `push` writes before it grows — lands one element past the array; a body that
	-- raises `capacity` diagnostics then corrupts the heap instead of growing. The original
	-- preallocation of `instrCount + 8` rows hid that.
	local code = ffi.new("uint8_t[?]", capacity + 1)
	local severity = ffi.new("uint8_t[?]", capacity + 1)
	local start = ffi.new("uint32_t[?]", capacity + 1)
	local stop = ffi.new("uint32_t[?]", capacity + 1)
	local tag = ffi.new("uint8_t[?]", capacity + 1)
	local args = ffi.new("uint32_t[?]", capacity * 3 + 1)
	if res.dCapacity > 0 then
		-- Every row up to `dCapacity` can be live when a new one forces this growth.
		ffi.copy(code, res.dCode, res.dCapacity + 1)
		ffi.copy(severity, res.dSeverity, res.dCapacity + 1)
		ffi.copy(start, res.dStart, (res.dCapacity + 1) * 4)
		ffi.copy(stop, res.dStop, (res.dCapacity + 1) * 4)
		ffi.copy(tag, res.dTag, res.dCapacity + 1)
		ffi.copy(args, res.dArgs, (res.dCapacity * 3 + 1) * 4)
	end
	res.dCode, res.dSeverity, res.dStart, res.dStop, res.dTag, res.dArgs = code, severity,
		start, stop, tag, args
	res.dCapacity = capacity
	res.dArgsLength = capacity * 3 + 1
end

--- Size the diagnostic columns to hold a checkpoint's prefix rows before restoring them. The
--- columns start empty because most bodies raise no diagnostic, so a resumed body that had
--- already published rows needs the capacity back before the bytes are copied.
---@param res lye.check.Result
---@param rows integer
---@return nil
function diag.reserve(res, rows)
	while res.dCapacity < rows do grow(res) end
end

---@param ctx lye.check.Context
---@param code integer
---@param severity integer
---@param start integer
---@param stop integer
---@param tag integer?
---@param first integer?
---@param second integer?
---@param third integer?
---@return nil
--- Whether this body already wrote the same finding at this span. A replay after a restart, or
--- a second path into a header, re-executes instructions; the published set keeps one row.
---@param ctx lye.check.Context
---@param code integer
---@param start integer
---@param stop integer
---@param tag integer
---@param first integer
---@param second integer
---@param third integer
---@return boolean
local function alreadyPushed(ctx, code, start, stop, tag, first, second, third)
	local seen = ctx.diagSeen
	local cap = ctx.diagSeenCap
	if seen == nil or cap == nil then return false end
	local res = ctx.res
	local hash = bit.bxor(
		start * 2654435761, stop * 2246822519, code * 3266489917, tag * 668265263,
		first * 2246822519, second * 3266489917, third * 668265263)
	local mask = cap - 1
	local slot = bit.band(hash, mask)
	local stored = seen[slot]
	if stored == 0 then
		local count = res.diagCount + 1
		seen[slot] = count
		-- Slot 0 is a valid table index, so the row records slot + 1: a restart tells "no
		-- recorded slot" from "the home slot" and can clear the row it truncated.
		ctx.diagSeenSlot[count] = slot + 1
		return false
	end
	if res.dStart[stored] == start and res.dStop[stored] == stop
		and res.dCode[stored] == code and res.dTag[stored] == tag then
		local at = (stored - 1) * 3
		if res.dArgs[at + 1] == first and res.dArgs[at + 2] == second
			and res.dArgs[at + 3] == third then
			return true
		end
	end
	while true do
		slot = bit.band(slot + 1, mask)
		stored = seen[slot]
		if stored == 0 then
			local count = res.diagCount + 1
			seen[slot] = count
			ctx.diagSeenSlot[count] = slot + 1
			return false
		end
		if res.dStart[stored] == start and res.dStop[stored] == stop
			and res.dCode[stored] == code and res.dTag[stored] == tag then
			local at = (stored - 1) * 3
			if res.dArgs[at + 1] == first and res.dArgs[at + 2] == second
				and res.dArgs[at + 3] == third then
				return true
			end
		end
	end
end

---@param ctx lye.check.Context
---@param code integer
---@param severity integer
---@param start integer
---@param stop integer
---@param tag integer?
---@param first integer?
---@param second integer?
---@param third integer?
---@return integer index the row written, 0 when nothing was written
local function push(ctx, code, severity, start, stop, tag, first, second, third)
	if ctx.silent then return 0 end
	-- A definition file's own body and declarations are not checked, but the arguments of the
	-- calls written in it are: only those carry `ctx.inCallArg`.
	if ctx.definitionQuiet and not (code == CODES.type and ctx.inCallArg) then return 0 end
	local res = ctx.res
	-- Test the row about to be written, not the one already stored: `count == dCapacity` is the
	-- last row the columns hold, and the next one forces the growth.
	first, second, third = first or 0, second or 0, third or 0
	if alreadyPushed(ctx, code, start, stop, tag or 0, first, second, third) then return 0 end
	local count = res.diagCount + 1
	if count > res.dCapacity then grow(res) end
	res.diagCount = count
	res.dCode[count] = code
	res.dSeverity[count] = severity
	res.dStart[count] = start
	res.dStop[count] = stop
	res.dTag[count] = tag
	local at = (count - 1) * 3 + 1
	res.dArgs[at] = first
	res.dArgs[at + 1] = second
	res.dArgs[at + 2] = third
	return count
end

---@param ctx lye.check.Context
---@param code integer
---@param start integer
---@param stop integer
---@param tag integer?
---@param first integer?
---@param second integer?
---@param third integer?
---@return integer
function diag.emitSpan(ctx, code, start, stop, tag, first, second, third)
	return push(ctx, code, ctx.severity[code] --[[@as integer]], start, stop, tag, first, second, third)
end

---@param ctx lye.check.Context
---@param code integer
---@param severity integer
---@param node integer
---@param tag integer?
---@param first integer?
---@param second integer?
---@param third integer?
---@return nil
function diag.emitAs(ctx, code, severity, node, tag, first, second, third)
	local tree = ctx.tree
	local start, stop = 0, 0
	if tree and node ~= 0 then
		start = tree:start(node)
		stop = tree:stop(node)
	end
	push(ctx, code, severity, start, stop, tag, first, second, third)
end

--- The span of a value in a register: the AST node that produced it. Findings about an indexed
--- or called base name that value, not the whole use: `raw:find(...)` points at `raw`, `a.b.c`
--- at `a.b`, and `f()(...)` at `f()`.
---@param ctx lye.check.Context
---@param slot integer
---@param fallback integer the use instruction's own node
---@return integer
function diag.valueNode(ctx, slot, fallback)
	local node = slot ~= 0 and ctx.resultNode ~= nil and ctx.resultNode[slot] or 0
	if node ~= 0 then return node end
	return fallback
end

--- The callee side of a call: a method's receiver (`a:b()` names `a`), otherwise the expression
--- that produced the function value.
---@param ctx lye.check.Context
---@param instruction integer
---@return integer
function diag.callBaseNode(ctx, instruction)
	local ir = ctx.ir
	local callNode = ir.node[instruction]
	local tree = ctx.tree
	-- The call's callee/receiver expression is its `a` column. For `a:b()` that is `a`; for
	-- `f()()` it is the inner call expression, not the outer call node the lowering uses.
	if tree ~= nil and callNode ~= 0 and tree:kind(callNode) == ast.KIND.call then
		local callee = tree:slot(callNode, ast.COLUMN.a)
		if callee ~= 0 then return callee end
	end
	local slot = ir.a[instruction]
	local producer = ctx.producer ~= nil and ctx.producer[slot] or 0
	if producer ~= 0 and ir.op[producer] == ops.OP_SELF then
		local node = ctx.resultNode ~= nil and ctx.resultNode[ir.a[producer]] or 0
		if node ~= 0 then return node end
	end
	return diag.valueNode(ctx, slot, callNode)
end

---@param ctx lye.check.Context
---@param code integer
---@param node integer
---@param tag integer?
---@param first integer?
---@param second integer?
---@param third integer?
---@return integer
function diag.emit(ctx, code, node, tag, first, second, third)
	local tree = ctx.tree
	local start, stop = 0, 0
	if tree and node ~= 0 then
		start = tree:start(node)
		stop = tree:stop(node)
		-- A missing field names the member, not the expression it was read from. The two lowering
		-- paths can hand this row a prefix node (`jit.android`) or a field-name node; trimming the
		-- node's span to the member at its end makes the published range independent of which
		-- definition source loaded the base type.
		if code == CODES["missing-field"] and first ~= nil then
			local name = ctx.ir ~= nil and ctx.ir.text[first] or nil
			if name ~= nil and name ~= "" and tree.source ~= nil and stop >= start + #name - 1
				and tree.source:sub(stop - #name + 1, stop) == name then
				start = stop - #name + 1
			end
		end
	end
	return diag.emitSpan(ctx, code, start, stop, tag, first, second, third)
end

--- The value node of the field `name` in a table constructor, 0 when the literal does not spell
--- it as a name.
---@param ctx lye.check.Context
---@param node integer
---@param name string
---@return integer
local function fieldValueNode(ctx, node, name)
	local tree = ctx.tree
	if tree == nil or node == 0 or tree:kind(node) ~= ast.KIND.table then return 0 end
	local count = tree:fieldCount(node)
	for index = 1, count do
		if tree:fieldKind(node, index) == "name" and tree:fieldName(node, index) == name then
			return tree:fieldValue(node, index) --[[@as integer]]
		end
	end
	return 0
end

--- The span a structural reason points at: the constructor itself for missing fields, and the
--- offending field's value for a field type or excess report. A nested reason descends the
--- literal's own fields first.
---@param ctx lye.check.Context
---@param node integer
---@param reason lye.types.Reason
---@return integer
---@return integer
local function reasonSpan(ctx, node, reason)
	local tree = ctx.tree
	if tree == nil or node == 0 then return 0, 0 end
	local current = node
	if reason.path ~= nil then
		for index = 1, #reason.path do
			local value = fieldValueNode(ctx, current, ctx.store:nameTextOf(reason.path[index]))
			if value == 0 then return tree:start(node), tree:stop(node) end
			current = value
		end
	end
	if reason.kind == types.REASON.missing then return tree:start(current), tree:stop(current) end
	local field = reason.field
	if field == nil then return tree:start(current), tree:stop(current) end
	local value = fieldValueNode(ctx, current, ctx.store:nameTextOf(field))
	if value == 0 then return tree:start(current), tree:stop(current) end
	return tree:start(value), tree:stop(value)
end

--- Emit a type row whose message is built from a structural reason. The reason is attached to the
--- row, not formatted here: a diagnostic that is never published costs no text.
---@param ctx lye.check.Context
---@param code integer
---@param node integer
---@param tag integer
---@param reason lye.types.Reason
---@param first integer?
---@param second integer?
---@param third integer?
---@return nil
function diag.emitReason(ctx, code, node, tag, reason, first, second, third)
	local start, stop = reasonSpan(ctx, node, reason)
	local index = push(ctx, code, ctx.severity[code] --[[@as integer]], start, stop, tag, first, second, third)
	if index == 0 then return end
	local res = ctx.res
	local reasons = res.reasons
	if reasons == nil then
		reasons = {}
		res.reasons = reasons
	end
	reasons[index] = reason
end

---@param res lye.check.Result
---@param value integer
---@return string
local function textArg(res, value)
	if value == 0 then return "" end
	if bit.band(value, STRING_TAG) ~= 0 then
		local strings = res.strings
		return strings ~= nil and strings[value - STRING_TAG] or ""
	end
	local texts = res.text
	return texts ~= nil and texts[value] or tostring(value)
end

---@param res lye.check.Result
---@param value integer
---@return string
local function typeArg(res, value)
	if value == 0 then return "" end
	return res.store:display(value)
end

--- The family name a message uses for a value ("a number", "a string"), where a literal is
--- reported as its base kind rather than its written spelling.
---@param res lye.check.Result
---@param value integer
---@return string
local function kindArg(res, value)
	if value == 0 then return "" end
	local kind = res.store:kindOf(value)
	if kind == KIND.number or kind == KIND.integer or kind == KIND.numberLiteral then
		return "number"
	end
	if kind == KIND.string or kind == KIND.stringLiteral then return "string" end
	if kind == KIND.boolean or kind == KIND.booleanLiteral or kind == KIND.bool then
		return "boolean"
	end
	if kind == KIND["nil"] or kind == KIND.void then return "nil" end
	if kind == KIND.fn then return "function" end
	if kind == KIND.array or kind == KIND.object or kind == KIND.class or kind == KIND.table then
		return "table"
	end
	if kind == KIND.thread then return "thread" end
	if kind == KIND.userdata then return "userdata" end
	if kind == KIND.lightuserdata or kind == KIND.cdata then return "cdata" end
	return typeArg(res, value)
end



--- A written value named by its family: `"45"` is a string a field of `number` refused, not the
--- literal spelling a declaration's display would print.
---@param res lye.check.Result
---@param value integer
---@return string
local function writtenText(res, value)
	local kind = res.store:kindOf(value)
	if kind == KIND.numberLiteral then return "number" end
	if kind == KIND.stringLiteral then return "string" end
	if kind == KIND.booleanLiteral then return "boolean" end
	return typeArg(res, value)
end

--- The text of a structural reason: which required fields a constructor omits, which field holds
--- the wrong value, or which field the declared type does not have.
---@param res lye.check.Result
---@param reason lye.types.Reason
---@return string
local function reasonText(res, reason)
	local store = res.store
	if reason.kind == types.REASON.missing then
		local names = reason.names or {}
		local list = {}
		for index = 1, #names do list[index] = store:nameTextOf(names[index]) end
		local prefix = #list == 1 and MSG.missingField or MSG.missingFields
		return prefix .. fmt.names(list) .. string.format(MSG.fromType, fmt.type(store, reason.type))
	end
	if reason.kind == types.REASON.mismatch then
		return string.format(MSG.field, fmt.code(store:nameTextOf(reason.field or 0)),
			fmt.mismatch(fmt.type(store, reason.want or 0),
				fmt.code(fmt.typeText(writtenText(res, reason.got or 0)))))
	end
	return string.format(MSG.noFieldOn, fmt.code(store:nameTextOf(reason.field or 0)),
		fmt.type(store, reason.type))
end

---@param res lye.check.Result
---@param tag integer
---@param first integer
---@param second integer
---@param third integer
---@param index integer
---@return string
local function typeMessage(res, tag, first, second, third, index)
	if tag == 9 then return string.format(MSG.unhandledCases, textArg(res, first)) end
	if tag == 10 then
		return string.format(MSG.noOverload, fmt.code(textArg(res, first)), textArg(res, second))
	end
	local store = res.store
	local reason = res.reasons and res.reasons[index]
	if tag == 0 then
		local label = textArg(res, first)
		if reason ~= nil then
			if label ~= "" then return string.format(MSG.argumentTo, fmt.code(label), reasonText(res, reason)) end
			return reasonText(res, reason)
		end
		local mismatch = fmt.mismatch(fmt.type(store, second), fmt.type(store, third))
		if label ~= "" then return string.format(MSG.argumentTo, fmt.code(label), mismatch) end
		return mismatch
	end
	if tag == 1 then
		if reason ~= nil then return reasonText(res, reason) end
		return fmt.mismatch(fmt.type(store, second), fmt.type(store, third))
	end
	if tag == 2 then return string.format(MSG.typeNever, fmt.type(store, first)) end
	if tag == 3 then return string.format(MSG.otherOperandNever, fmt.type(store, first)) end
	local name = fmt.code(textArg(res, first))
	local mismatch = fmt.mismatch(fmt.type(store, second), fmt.type(store, third))
	if tag == 4 then return string.format(MSG.field, name, mismatch) end
	if tag == 5 then return string.format(MSG.global, name, mismatch) end
	if tag == 6 then return string.format(MSG.tableKey, mismatch) end
	return string.format(MSG.tableValue, mismatch)
end

---@param res lye.check.Result
---@param tag integer
---@param first integer
---@return string
local function callMessage(res, tag, first)
	if tag == 1 then return MSG.cannotCallNil end
	local kind = kindArg(res, first)
	if kind == "nil" then return MSG.cannotCallNil end
	return string.format(MSG.cannotCallValue, fmt.code(kind))
end

---@param res lye.check.Result
---@param tag integer
---@param first integer
---@return string
local function indexMessage(res, tag, first)
	if tag == 1 then return string.format(MSG.cannotIndexWithNumber, fmt.code(kindArg(res, first))) end
	if tag == 2 then return string.format(MSG.cannotIndexWithString, fmt.type(res.store, first)) end
	if tag == 3 then return string.format(MSG.cannotIndexVoid, fmt.type(res.store, first)) end
	local kind = kindArg(res, first)
	if kind == "nil" then return MSG.cannotIndexNil end
	return string.format(MSG.cannotIndexValue, fmt.code(kind))
end

---@param res lye.check.Result
---@param tag integer
---@param first integer
---@param second integer
---@return string
local function indexOutOfBoundsMessage(res, tag, first, second)
	if tag == 1 then
		return string.format(MSG.indexOutOfBounds, -first, fmt.type(res.store, second))
	end
	return string.format(MSG.indexOutOfBounds, first, fmt.type(res.store, second))
end

---@param res lye.check.Result
---@param tag integer
---@param first integer
---@param second integer
---@return string
local function missingFieldMessage(res, tag, first, second)
	local name = fmt.code(textArg(res, first))
	if tag == 1 then
		return string.format(MSG.noFieldOn, name, fmt.type(res.store, second))
	end
	local baseKind = res.store:kindOf(second)
	local base
	if baseKind == KIND.stringLiteral or baseKind == KIND.numberLiteral
		or baseKind == KIND.booleanLiteral then
		base = fmt.code(kindArg(res, second))
	else
		base = fmt.type(res.store, second)
	end
	return string.format(MSG.noFieldOn, name, base)
end

---@param res lye.check.Result
---@param first integer
---@param tag integer
---@return string
local function unknownParamMessage(res, tag, first)
	return string.format(MSG.unknownParam, fmt.code(textArg(res, first)))
end

---@param res lye.check.Result
---@param first integer
---@param tag integer
---@return string
local function untypedParamMessage(res, tag, first)
	return string.format(MSG.untypedParam, fmt.code(textArg(res, first)))
end

---@param res lye.check.Result
---@param first integer
---@param tag integer
---@return string
local function unusedLocalMessage(res, tag, first)
	return string.format(MSG.unusedLocal, fmt.code(textArg(res, first)))
end

---@param res lye.check.Result
---@param first integer
---@param tag integer
---@return string
local function undefinedGlobalMessage(res, tag, first)
	return string.format(MSG.undefinedGlobal, fmt.code(textArg(res, first)))
end

---@param res lye.check.Result
---@param tag integer
---@param first integer
---@return string
local function nilReadMessage(res, tag, first)
	local name = textArg(res, first)
	if tag == 1 then
		if name ~= "" then return string.format(MSG.nilIs, fmt.code(name)) end
		return MSG.valueNil
	end
	if name ~= "" then return string.format(MSG.nilPossibly, fmt.code(name)) end
	return MSG.valuePossiblyNil
end

---@param res lye.check.Result
---@param tag integer
---@param first integer
---@param second integer
---@param third integer
---@return string
local function operatorMessage(res, tag, first, second, third)
	local op = fmt.code(textArg(res, first))
	if tag == 0 then
		return string.format(MSG.operatorCannot, op, fmt.code(kindArg(res, second)))
	end
	if tag == 3 then
		return string.format(MSG.operatorCannotBoth, op, fmt.code(kindArg(res, second)),
			fmt.code(kindArg(res, third)))
	end
	if tag == 7 or tag == 4 or tag == 5 then
		return string.format(MSG.operatorCannot, op, fmt.code(kindArg(res, second)))
	end
	if tag == 8 or tag == 9 then
		return string.format(MSG.operand, tag == 8 and "right" or "left", op,
			fmt.mismatch(fmt.type(res.store, third), fmt.type(res.store, second)))
	end
	return ""
end

---@param res lye.check.Result
---@param first integer
---@param second integer
---@param tag integer
---@return string
local function missingArgumentMessage(res, tag, first, second)
	return string.format(MSG.missingArgument, fmt.code(textArg(res, second)),
		fmt.code(textArg(res, first)))
end

---@param res lye.check.Result
---@param first integer
---@param second integer
---@param third integer
---@param tag integer
---@return string
local function tooManyArgumentsMessage(res, tag, first, second, third)
	return string.format(MSG.tooManyArguments, fmt.code(textArg(res, first)), second, third)
end

---@param res lye.check.Result
---@param tag integer
---@param first integer
---@param second integer
---@return string
local function missingReturnMessage(res, tag, first, second)
	if tag == 8 then
		return string.format(MSG.wrongReturnCount,
			fmt.code(fmt.typeText(textArg(res, first))), second)
	end
	local declared = fmt.type(res.store, first)
	if tag == 0 then return string.format(MSG.missingReturnValue, declared) end
	if tag == 1 then return string.format(MSG.notAllPaths, declared) end
	if tag == 2 then
		return string.format(MSG.wrongReturnCount,
			fmt.code(fmt.typeText(res.store:display(first))), second)
	end
	return string.format(MSG.missingReturnValue, declared)
end

---@param res lye.check.Result
---@param tag integer
---@param first integer
---@return string
local function unknownMessage(res, tag, first)
	if tag == 0 then return MSG.unknownIndex end
	if tag == 1 then return MSG.unknownCall end
	return string.format(MSG.unknownOperator, fmt.code(textArg(res, first)))
end

---@param res lye.check.Result
---@param tag integer
---@return string
local function unsafeAnyMessage(res, tag)
	return MSG.unsafeAny
end

---@param res lye.check.Result
---@param first integer
---@param second integer
---@param third integer
---@return string
local function visibilityMessage(res, first, second, third)
	return string.format(MSG.visibility, fmt.code(textArg(res, first)), textArg(res, second),
		fmt.code(textArg(res, third)))
end

---@param res lye.check.Result
---@param first integer
---@param tag integer
---@return string
local function constMessage(res, tag, first)
	return string.format(MSG.constAssign, fmt.code(textArg(res, first)))
end

---@param res lye.check.Result
---@param first integer
---@param tag integer
---@return string
local function constFieldMessage(res, tag, first)
	return string.format(MSG.constField, fmt.code(textArg(res, first)))
end

---@param res lye.check.Result
---@param tag integer
---@return string
local function totalWriteMessage(res, tag)
	return MSG.totalWrite
end

---@param res lye.check.Result
---@param first integer
---@param tag integer
---@return string
local function deadCodeMessage(res, tag, first)
	return string.format(MSG.deadCode, fmt.code(textArg(res, first)))
end

---@param res lye.check.Result
---@param tag integer
---@param first integer
---@return string
local function deprecatedMessage(res, tag, first)
	if tag == 1 then return string.format(MSG.deprecated, fmt.type(res.store, first)) end
	return string.format(MSG.deprecated, fmt.code(textArg(res, first)))
end

---@param res lye.check.Result
---@param first integer
---@param tag integer
---@return string
local function discardMessage(res, tag, first)
	return string.format(MSG.discard, fmt.code(textArg(res, first)))
end

---@param res lye.check.Result
---@param tag integer
---@param first integer
---@param second integer
---@param third integer
---@return string
local function metamethodMessage(res, tag, first, second, third)
	if tag == 0 then
		return string.format(MSG.unknownMetamethod, fmt.code(textArg(res, first)))
	end
	if tag == 2 then
		return string.format(MSG.receiverExpected, fmt.code(textArg(res, first)),
			fmt.type(res.store, second))
	end
	return string.format(MSG.receiverMismatch, fmt.type(res.store, first),
		fmt.type(res.store, second), fmt.type(res.store, third))
end

---@type table<integer, fun(res: lye.check.Result, tag: integer, first: integer, second: integer, third: integer, index: integer): string>
local MESSAGE = {
	[CODES.type] = typeMessage,
	[CODES.call] = callMessage,
	[CODES.index] = indexMessage,
	[CODES["index-out-of-bounds"]] = indexOutOfBoundsMessage,
	[CODES["missing-field"]] = missingFieldMessage,
	[CODES["unknown-param"]] = unknownParamMessage,
	[CODES["untyped-param"]] = untypedParamMessage,
	[CODES["unused-local"]] = unusedLocalMessage,
	[CODES["undefined-global"]] = undefinedGlobalMessage,
	[CODES["nil-read"]] = nilReadMessage,
	[CODES.operator] = operatorMessage,
	[CODES["missing-argument"]] = missingArgumentMessage,
	[CODES["too-many-arguments"]] = tooManyArgumentsMessage,
	[CODES["missing-return"]] = missingReturnMessage,
	[CODES.unknown] = unknownMessage,
	[CODES["unsafe-any"]] = unsafeAnyMessage,
	[CODES.visibility] = visibilityMessage,
	[CODES["const"]] = constMessage,
	[CODES["const-field"]] = constFieldMessage,
	[CODES["total-write"]] = totalWriteMessage,
	[CODES["dead-code"]] = deadCodeMessage,
	[CODES.deprecated] = deprecatedMessage,
	[CODES.discard] = discardMessage,
	[CODES.metamethod] = metamethodMessage,
}

---@param res lye.check.Result
---@param index integer
---@return string
function diag.message(res, index)
	local formatter = MESSAGE[res.dCode[index]]
	if not formatter then return "" end
	local at = (index - 1) * 3 + 1
	local args = res.dArgs
	return formatter(res, res.dTag[index], args[at], args[at + 1], args[at + 2], index)
end

--- Structured values an editor action reads for one diagnostic row, kept apart from the
--- message so wording changes cannot break a code action.
---@param res lye.check.Result
---@param index integer
---@return { name: string }?
function diag.data(res, index)
	if res.dCode[index] == CODES["unused-local"] then
		local first = res.dArgs[(index - 1) * 3 + 1]
		return { name = textArg(res, first) }
	end
	return nil
end

--- Whether a value differs from what it should be only by possibly being nil.
---@param res lye.check.Result
---@param expected integer
---@param found integer
---@return boolean
local function nilOnly(res, expected, found)
	local store = res.store
	if not store:containsNil(found) or store:containsNil(expected) then return false end
	local stripped = store:nonNil(found)
	return stripped ~= nil and stripped ~= found and store:isAssignable(stripped, expected)
end

--- Append one note to a lazily built list. Module-level so publishing a diagnostic with notes does
--- not allocate a closure.
---@param notes { kind: string, text: string }[]?
---@param kind string
---@param text string
---@return { kind: string, text: string }[]
local function appendNote(notes, kind, text)
	if notes == nil then notes = {} end
	notes[#notes + 1] = { kind = kind, text = text }
	return notes
end

-- The longest written type a note carries. A type-level program's application can run to pages;
-- past this the note is a pointer, not the type.
local MAX_WRITTEN_NOTE = 2000

--- A note with the type as written, when the message showed what a computed alias evaluates to:
--- the answer is what a reader compares, the application is how it was reached.
---@param notes { kind: string, text: string }[]?
---@param store lye.types.Store
---@param id integer
---@param role string
---@return { kind: string, text: string }[]?
local function appendWritten(notes, store, id, role)
	if id == 0 then return notes end
	local written = store:display(id)
	if written == store:displayEvaluated(id) then return notes end
	if #written > MAX_WRITTEN_NOTE then written = written:sub(1, MAX_WRITTEN_NOTE - 1) .. "…" end
	return appendNote(notes, "note", string.format(MSG.noteWritten, role, written))
end

--- The help and note lines a diagnostic carries, or nil when it has none. Computed lazily the
--- same way the message is.
---@param res lye.check.Result
---@param index integer
---@return { kind: string, text: string }[]?
function diag.notes(res, index)
	local code = res.dCode[index]
	local tag = res.dTag[index]
	local at = (index - 1) * 3 + 1
	local first = res.dArgs[at]
	local second = res.dArgs[at + 1]
	local third = res.dArgs[at + 2]
	local store = res.store
	local notes
	if code == CODES.type then
		local reason = res.reasons and res.reasons[index]
		if tag == 0 or tag == 1 then
			notes = appendWritten(notes, store, second, "expected")
			notes = appendWritten(notes, store, third, "found")
		end
		if tag == 0 then
			if reason ~= nil then
				notes = appendNote(notes, "note", fmt.mismatch(fmt.type(store, second), fmt.type(store, third)))
			elseif nilOnly(res, second, third) then
				notes = appendNote(notes, "help", MSG.helpNilArgument)
			end
		elseif tag == 1 then
			local label = textArg(res, first)
			if reason ~= nil then
				notes = appendNote(notes, "note", fmt.mismatch(fmt.type(store, second), fmt.type(store, third)))
			elseif label:sub(1, 12) ~= MSG.returnValue and label ~= ""
				and nilOnly(res, second, third) then
				notes = appendNote(notes, "help", string.format(MSG.helpNilHold, fmt.code(label)))
			end
		elseif tag == 2 then
			notes = appendNote(notes, "help", MSG.helpTypeReturns)
		end
	elseif code == CODES["unused-local"] then
		notes = appendNote(notes, "help", MSG.helpUnused)
	elseif code == CODES["untyped-param"] then
		notes = appendNote(notes, "help", string.format(MSG.helpUntypedParam, textArg(res, first)))
	elseif code == CODES["missing-field"] and tag == 1 and third ~= 0 then
		notes = appendNote(notes, "note", string.format(MSG.noteUnionMissing, fmt.type(store, third),
			fmt.code(textArg(res, first))))
	elseif code == CODES.unknown then
		notes = appendNote(notes, "help", MSG.helpUnknown)
	elseif code == CODES.metamethod and tag == 0 then
		local name = textArg(res, first)
		local candidate = fmt.didYouMean(name, METAMETHODS)
		if candidate ~= nil then
			notes = appendNote(notes, "help", string.format(MSG.helpMetamethod, fmt.code(candidate)))
		end
	end
	return notes
end

return diag
