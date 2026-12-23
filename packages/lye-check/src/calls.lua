--[[
	Call typing: overload selection, generic binding, arity, argument checks, contextual
	function literals and the call's fused diagnostics.

	`typeCall` is the pipeline: it resolves the callee, runs the ffi/early hooks, chooses the
	overload, checks the arguments, resolves protected/forward calls, and writes the result
	rows. Each stage is a local function over the call's values. Nothing here walks the callee's
	body: signatures and returns come from lye-signature.
]]

local bit = require("bit")
local ffi = require("ffi")
local ops = require("lye-lower.ops")
local ast = require("lye-parser.ast")
local sig = require("lye-signature")
local sigFfi = require("lye-signature.ffi")
local sigFields = require("lye-signature.fields")
local sigModule = require("lye-signature.module")
local columns = require("lye-skeleton.columns")
local diag = require("lye-check.diag")
local facts = require("lye-check.facts")
local pattern = require("lye-check.pattern")
local resolve = require("lye-resolve")
local clearTable = require("table.clear")

---@class lye.check.ClassRecord: lye.skeleton.Class
---@field tableIndex integer?

local calls = {}

local types = require("lye-types")
local substitute = require("lye-types.substitute")
local FLAG = types.FLAG
--- The prelude functions whose calls the checker hooks, by index in `ids`.
local BI_IPAIRS, BI_PAIRS, BI_SELECT, BI_SETMETATABLE = 1, 2, 3, 4
local BUILTIN_COUNT = 4
local ARITH_METAMETHODS = {
	__add = true,
	__sub = true,
	__mul = true,
	__div = true,
	__mod = true,
	__pow = true,
	__unm = true,
	__concat = true,
	__eq = true,
	__lt = true,
	__le = true,
	__call = true
}
--- The metamethods an operator reads. `setmetatable` keeps these on the returned shape; other
--- metatable fields such as `__mode` describe the table's storage and are not data fields.
local OPERATOR_METAMETHODS = {
	__add = true,
	__sub = true,
	__mul = true,
	__div = true,
	__mod = true,
	__pow = true,
	__unm = true,
	__idiv = true,
	__band = true,
	__bor = true,
	__bxor = true,
	__bnot = true,
	__shl = true,
	__shr = true,
	__concat = true,
	__len = true,
	__eq = true,
	__lt = true,
	__le = true
}
local KIND = types.KIND

-- `run` requires this module while loading, so it installs its positive-length helper here
-- once (`setPositiveLength`) instead of this module requiring `run` back. Exposing the wrapper
-- on the module keeps `typeCall` under LuaJIT's upvalue limit.
local runLengthIsPositive
---@param check fun(ctx: lye.check.Context, baseSlot: integer, baseType: integer): boolean
---@return nil
function calls.setPositiveLength(check)
	runLengthIsPositive = check
end

---@param ctx lye.check.Context
---@param baseSlot integer
---@param baseType integer
---@return boolean
local function positiveLength(ctx, baseSlot, baseType)
	local check = runLengthIsPositive
	assert(check, "lye-check: positive-length callback is not installed")
	return check(ctx, baseSlot, baseType)
end
calls.positiveLength = positiveLength

--- The Lua `type()` name of a value whose kind is statically one primitive. Unions, aliases and
--- open kinds have no single answer here and fall back to the declared `type` alias.
local TYPE_CALL_NAMES = {
	[KIND["nil"]] = "nil",
	[KIND.boolean] = "boolean",
	[KIND.booleanLiteral] = "boolean",
	[KIND.bool] = "boolean",
	[KIND.number] = "number",
	[KIND.integer] = "number",
	[KIND.numberLiteral] = "number",
	[KIND.string] = "string",
	[KIND.stringLiteral] = "string",
	[KIND.table] = "table",
	[KIND.object] = "table",
	[KIND.array] = "table",
	[KIND.fn] = "function",
	[KIND.thread] = "thread",
	[KIND.userdata] = "userdata",
	[KIND.lightuserdata] = "userdata",
	[KIND.cdata] = "cdata",
}

---@param store lye.types.Store
---@param id integer
---@param depth integer
---@param out string[]
---@param seen table<string, boolean>
---@return boolean
local function finiteKeyNames(store, id, depth, out, seen)
	if id == 0 or depth > 12 then return false end
	local kind = store:kindOf(id)
	if kind == KIND.alias then
		local body = store:aliasBody(id)
		return body ~= nil and body ~= 0 and finiteKeyNames(store, body, depth + 1, out, seen)
	end
	local name
	if kind == KIND.stringLiteral then
		name = store:textOf(id)
	elseif kind == KIND.numberLiteral then
		name = tostring(store:valueOf(id))
	elseif kind == KIND.booleanLiteral then
		name = tostring(store:valueOf(id))
	elseif kind == KIND.boolean then
		if not seen["true"] then seen["true"] = true; out[#out + 1] = "true" end
		if not seen["false"] then seen["false"] = true; out[#out + 1] = "false" end
		return true
	elseif kind == KIND.union then
		local count = store:vecCount(1, id)
		if count == 0 then return false end
		for index = 1, count do
			if not finiteKeyNames(store, store:vecAt(1, id, index), depth + 1, out, seen) then
				return false
			end
		end
		return true
	end
	if name == nil or seen[name] then return name ~= nil end
	seen[name] = true
	out[#out + 1] = name
	return true
end

--- Keys a finite literal-union record target requires but a constructor shape does not write.
--- Returns nil when the target is not a finite-key record.
---@param store lye.types.Store
---@param target integer
---@param literal integer
---@return string[]?
function calls.missingFiniteKeys(store, target, literal)
	if target == 0 or literal == 0 then return nil end
	for _ = 1, 12 do
		if store:kindOf(target) ~= KIND.alias then break end
		local body = store:aliasBody(target)
		if body == nil or body == 0 then break end
		target = body
	end
	local index = store:indexOf(target)
	if index == nil then return nil end
	local keyType = store:indexKeyTypeOf(target, index) or 0
	local names, seen = {}, {}
	if not finiteKeyNames(store, keyType, 0, names, seen) or #names == 0 then return nil end
	local present = {}
	if store:kindOf(literal) == KIND.object then
		for field = 1, store:fieldCount(literal) do
			present[store:fieldNameAt(literal, field)] = true
		end
	end
	local missing = {}
	for at = 1, #names do
		if not present[names[at]] then missing[#missing + 1] = names[at] end
	end
	return missing
end

--- Report each key a total finite-key record requires that a constructor literal omitted.
---@param ctx lye.check.Context
---@param target integer
---@param literal integer
---@param node integer
---@return nil
function calls.checkFiniteRecordLiteral(ctx, target, literal, node)
	local store = ctx.store
	if target ~= 0 and store:containsNil(target) then target = store:nonNil(target) or target end
	local missing = calls.missingFiniteKeys(store, target, literal)
	if missing == nil then return end
	for at = 1, #missing do
		diag.emit(ctx, diag.CODE["missing-field"], node, 0, diag.pushString(ctx, missing[at]), target)
	end
end

local MAX_INLINE_DEPTH = 16

-- One open-addressing table per top-level body check, reused across executions: keys are the
-- literal's node and the interned tuple of its contextual parameter types, values index the
-- checked children array. It never allocates a table per literal and resetting it is a generation
-- bump, not a clear.
local INLINE_MEMO_INITIAL = 64
-- The key also carries the parameter type ids, so a hash collision is a miss rather than a wrong
-- answer. Ids live in a flat pool, one run per entry; a growing table copies the runs by index, so
-- the starts it already holds stay valid.
local INLINE_PARAM_INITIAL = 256

---@param root lye.check.Context
---@return nil
local function growInlineParams(root)
	local oldCap = assert(root.inlineParamCap)
	local oldIds = assert(root.inlineParamIds)
	local used = assert(root.inlineParamUsed)
	local cap = oldCap * 2
	local ids = ffi.new("uint32_t[?]", cap)
	for index = 0, used - 1 do ids[index] = oldIds[index] end
	root.inlineParamIds = ids
	root.inlineParamCap = cap
end

---@param root lye.check.Context
---@return nil
local function growInlineMemo(root)
	local oldCap = assert(root.inlineCap)
	local oldNodes, oldTuples, oldGens, oldValues =
		assert(root.inlineNodes), assert(root.inlineTuples), assert(root.inlineGens), assert(root.inlineValues)
	local oldStarts, oldCounts = assert(root.inlineParamStart), assert(root.inlineParamCount)
	local cap = oldCap * 2
	root.inlineCap = cap
	root.inlineNodes = ffi.new("uint32_t[?]", cap)
	root.inlineTuples = ffi.new("uint32_t[?]", cap)
	root.inlineGens = ffi.new("uint32_t[?]", cap)
	root.inlineValues = ffi.new("int32_t[?]", cap)
	root.inlineParamStart = ffi.new("uint32_t[?]", cap)
	root.inlineParamCount = ffi.new("uint32_t[?]", cap)
	root.inlineUsed = 0
	local stamp = root.inlineStamp
	for index = 0, oldCap - 1 do
		if oldGens[index] == stamp then
			local node, tuple = oldNodes[index], oldTuples[index]
			local at = bit.band(node * 31 + tuple * 17, cap - 1)
			while root.inlineGens[at] == stamp do at = bit.band(at + 1, cap - 1) end
			root.inlineGens[at] = stamp
			root.inlineNodes[at] = node
			root.inlineTuples[at] = tuple
			root.inlineValues[at] = oldValues[index]
			root.inlineParamStart[at] = oldStarts[index]
			root.inlineParamCount[at] = oldCounts[index]
			root.inlineUsed = root.inlineUsed + 1
		end
	end
end

---@param root lye.check.Context
---@param node integer
---@param tuple integer
---@param params integer[]
---@param create boolean
---@return integer? slot
local function inlineMemoSlot(root, node, tuple, params, create)
	local cap = root.inlineCap
	if cap == nil then
		if not create then return nil end
		cap = INLINE_MEMO_INITIAL
		root.inlineCap = cap
		root.inlineNodes = ffi.new("uint32_t[?]", cap)
		root.inlineTuples = ffi.new("uint32_t[?]", cap)
		root.inlineGens = ffi.new("uint32_t[?]", cap)
		root.inlineValues = ffi.new("int32_t[?]", cap)
		root.inlineParamStart = ffi.new("uint32_t[?]", cap)
		root.inlineParamCount = ffi.new("uint32_t[?]", cap)
		root.inlineParamIds = ffi.new("uint32_t[?]", INLINE_PARAM_INITIAL)
		root.inlineParamCap = INLINE_PARAM_INITIAL
		root.inlineParamUsed = 0
		root.inlineUsed = 0
	elseif create and root.inlineUsed * 2 >= cap then
		growInlineMemo(root)
		cap = root.inlineCap
	end
	local stamp = root.inlineStamp
	if stamp == nil or stamp == 0 then
		stamp = 1
		root.inlineStamp = stamp
	end
	local count = #params
	local mask = cap - 1
	local at = bit.band(node * 31 + tuple * 17, mask)
	while true do
		local gen = root.inlineGens[at]
		if gen ~= stamp then
			if not create then return nil end
			-- One doubling per insertion is not enough when the run itself is longer than the
			-- pool: grow until the run fits, or the write below lands past the array.
			local needed = root.inlineParamUsed + count
			while needed > root.inlineParamCap do growInlineParams(root) end
			local start = root.inlineParamUsed
			for index = 1, count do root.inlineParamIds[start + index - 1] = params[index] end
			root.inlineParamUsed = start + count
			root.inlineGens[at] = stamp
			root.inlineNodes[at] = node
			root.inlineTuples[at] = tuple
			root.inlineParamStart[at] = start
			root.inlineParamCount[at] = count
			root.inlineValues[at] = 0
			root.inlineUsed = root.inlineUsed + 1
			return at
		end
		if root.inlineNodes[at] == node and root.inlineTuples[at] == tuple then
			local start = root.inlineParamStart[at]
			if root.inlineParamCount[at] == count then
				local same = true
				for index = 1, count do
					if root.inlineParamIds[start + index - 1] ~= params[index] then
						same = false
						break
					end
				end
				if same then return at end
			end
		end
		at = bit.band(at + 1, mask)
	end
end

--- Reset the inline memo for one execution of a body. The generation makes the old slots cold
--- without walking them; the checked children of the previous execution are released.
---@param ctx lye.check.Context
---@return nil
function calls.resetInlineMemo(ctx)
	local stamp = (ctx.inlineStamp or 0) + 1
	if stamp >= 0xFFFFFF00 then
		if ctx.inlineGens ~= nil then
			ffi.fill(ctx.inlineGens, (ctx.inlineCap or 0) * 4, 0)
		end
		stamp = 1
	end
	ctx.inlineStamp = stamp
	ctx.inlineUsed = 0
	ctx.inlineParamUsed = 0
	local children = ctx.inlineChildren
	if children ~= nil then
		for index = #children, 1, -1 do children[index] = nil end
	end
end

---@param ctx lye.check.Context
---@param word integer
---@return integer start
---@return integer length
function calls.listOf(ctx, word)
	if word == 0 then return 0, 0 end
	if word & ops.LIST_OVERFLOW ~= 0 then
		local index = word & 0x7FFFFFFF
		return ctx.ir.overflowStart[index], ctx.ir.overflowLen[index]
	end
	return math.floor(word / 256), word % 256
end

---@param ctx lye.check.Context
---@param id integer
---@return boolean
function calls.isAny(ctx, id)
	return ctx.store:kindOf(id) == KIND.any
end

---@param ctx lye.check.Context
---@param id integer
---@return boolean
function calls.isImplicitAny(ctx, id)
	return ctx.store:kindOf(id) == KIND.any and ctx.store:hasFlag(id, FLAG.IMPLICIT)
end

--- Whether a value is `any` or a union one of whose members is. An unannotated parameter's
--- implicit `any` is a placeholder the writer did not write, so it is not a use to report.
---@param store lye.types.Store
---@param id integer
---@param depth integer
---@return boolean
local function holdsAny(store, id, depth)
	if id == 0 or depth > 8 then return false end
	local kind = store:kindOf(id)
	if kind == KIND.any then return not store:hasFlag(id, FLAG.IMPLICIT) end
	if kind == KIND.union then
		for index = 1, store:vecCount(1, id) do
			if holdsAny(store, store:vecAt(1, id, index), depth + 1) then return true end
		end
	end
	return false
end

--- Report one use of an `any` value (a read, call, operator or write) under `unsafe-any`.
---@param ctx lye.check.Context
---@param value integer
---@param node integer
---@return nil
function calls.noteAnyUse(ctx, value, node)
	if value == 0 or ctx.severity[diag.CODE["unsafe-any"]] == 0 then return end
	if holdsAny(ctx.store, value, 0) then
		diag.emit(ctx, diag.CODE["unsafe-any"], node, 0)
	end
end

--- Report an `any` value stored in, or handed to, a place that named a type (v2's rule).
---@param ctx lye.check.Context
---@param declared integer
---@param value integer
---@param node integer
---@return nil
function calls.noteUnsafeAny(ctx, declared, value, node)
	if declared == 0 or value == 0 or ctx.severity[diag.CODE["unsafe-any"]] == 0 then return end
	local store = ctx.store
	if holdsAny(store, value, 0) and not holdsAny(store, declared, 0) then
		diag.emit(ctx, diag.CODE["unsafe-any"], node, 0)
	end
end

---@param store lye.types.Store
---@param id integer
---@param depth integer
---@return boolean


--- Whether an id is one builtin, directly or as a member of the union duplicate definitions form.
---@param store lye.types.Store
---@param id integer
---@param depth integer
---@return boolean
local function hasGeneric(store, id, depth)
	if depth > 6 or id == 0 then return false end
	local kind = store:kindOf(id)
	if kind == KIND.generic or kind == KIND.infer then return true end
	if kind == KIND.array then return hasGeneric(store, store:aOf(id), depth + 1) end
	if kind == KIND.union or kind == KIND.intersection or kind == KIND.class then
		for index = 1, store:vecCount(1, id) do
			if hasGeneric(store, store:vecAt(1, id, index), depth + 1) then return true end
		end
	elseif kind == KIND.object then
		for index = 1, store:fieldCount(id) do
			if hasGeneric(store, store:fieldTypeAt(id, index), depth + 1) then return true end
		end
		local signature = store:indexOf(id)
		if signature then
			if signature.keyType and hasGeneric(store, signature.keyType, depth + 1) then return true end
			if hasGeneric(store, signature.type, depth + 1) then return true end
		end
	end
	return false
end

---@param store lye.types.Store
---@param have integer
---@param wanted integer
---@param depth integer
---@return boolean
local function unionFits(store, have, wanted, depth)
	if depth > 8 then return false end
	if store:isAssignable(have, wanted) then return true end
	if store:kindOf(have) == KIND.union then
		for index = 1, store:vecCount(1, have) do
			if not unionFits(store, store:vecAt(1, have, index), wanted, depth + 1) then
				return false
			end
		end
		return true
	end
	return false
end

--- True when a table value's key kinds cannot fit the target's index signature.
---@param store lye.types.Store
---@param have integer
---@param wanted integer
---@return boolean
function calls.tableKeyMismatch(store, have, wanted)
	-- A C pointer/array target indexed by a number says nothing about the fields a struct value
	-- carries: that value converts to its address, it is not a table keyed by numbers.
	local wantedName = store:textOf(wanted)
	if wantedName == "ffi.ptr" or wantedName == "ffi.array" then
		if require("lye-types.compare").isCData(store, have) then return false end
	end
	local index = store:indexOf(wanted)
	if not index then return false end
	local wantKey = index.keyType
	if not wantKey and index.key then
		local word = index.key
		if word == "string" then
			wantKey = store:stringType()
		elseif word == "number" or word == "integer" then
			wantKey = store:numberType()
		else
			return false
		end
	end
	if wantKey == 0 then return false end
	local wantKind = store:kindOf(wantKey)
	-- An `unknown`/`any` key family is the absence of a promise: it accepts every key kind, so
	-- it cannot contradict the value's own index family.
	if wantKind == KIND.any or wantKind == KIND.unknown then return false end
	local haveKind = store:kindOf(have)
	if haveKind == KIND.array then
		return wantKind == KIND.string or wantKind == KIND.stringLiteral
	end
	if haveKind ~= KIND.object and haveKind ~= KIND.class then return false end
	local haveIndex = store:indexOf(have)
	if haveIndex then
		local haveKey = haveIndex.keyType
		if not haveKey and haveIndex.key then
			local word = haveIndex.key
			if word == "string" then
				haveKey = store:stringType()
			elseif word == "number" or word == "integer" then
				haveKey = store:numberType()
			else
				return false
			end
		end
		if haveKey == 0 then return false end
		local haveKeyKind = store:kindOf(haveKey)
		local wantText = wantKind == KIND.string or wantKind == KIND.stringLiteral
		local haveText = haveKeyKind == KIND.string or haveKeyKind == KIND.stringLiteral
		return wantText ~= haveText
	end
	if store:fieldCount(have) == 0 then return false end
	return wantKind == KIND.number or wantKind == KIND.integer or wantKind == KIND.numberLiteral
end

---@param ctx lye.check.Context
---@param id integer
---@return boolean
function calls.isOptionalParam(ctx, id)
	if id == 0 then return true end
	local kind = ctx.store:kindOf(id)
	-- An `error` parameter (a cycle cut, an unparsable annotation) says nothing about the
	-- argument, presence included; requiring it reports the cut instead of the call.
	if kind == KIND.any or kind == KIND.unknown or kind == KIND.error then return true end
	return ctx.store:containsNil(id)
end

---@param ctx lye.check.Context
---@param id integer
---@return boolean
function calls.isUnknown(ctx, id)
	return ctx.store:kindOf(id) == KIND.unknown
end

--- The tree node of argument `index` from the call's argMap, or 0.
---@param ctx lye.check.Context
---@param instruction integer
---@param index integer
---@return integer
function calls.argumentNode(ctx, instruction, index)
	local ir = ctx.ir
	local start, length = calls.listOf(ctx, ir.argMap[instruction])
	if length < 2 then return 0 end
	local pairs = math.floor(length / 2)
	local found = 0
	for at = 0, pairs - 1 do
		local node = ir.operands[start + at * 2]
		local held = ir.operands[start + at * 2 + 1]
		if held > index then break end
		found = node
		if held == index then break end
	end
	return found
end

--- Build `ctx.argTypes` / `ctx.argSlots` for an operand list. Returns the argument count.
---@param ctx lye.check.Context
---@param word integer
---@return integer
function calls.collectArguments(ctx, word)
	local start, length = calls.listOf(ctx, word)
	local count = 0
	local ir = ctx.ir
	local operands = ir.operands
	local argTypes, argSlots = ctx.argTypes, ctx.argSlots
	for offset = 0, length - 1 do
		local entry = operands[start + offset]
		if entry == ops.ENTRY_VARARG then
			count = count + 1
			argTypes[count] = ctx.varargType or ctx.store:anyType()
			argSlots[count] = 0
		elseif entry >= ops.ENTRY_MULTI then
			local slot = entry - ops.ENTRY_MULTI
			local requested = ctx.multiCount[slot]
			local many = requested
			local vector = assert(ctx.callVector)[slot]
			if vector ~= nil and #vector > many then many = #vector end
			if many == 0 then many = 1 end
			for index = 0, many - 1 do
				count = count + 1
				local fromVector = vector ~= nil and index < #vector
				argTypes[count] = fromVector and vector[index + 1] or ctx.cur[slot + index]
				-- A forwarded result past the requested slots has no IR register; 0 means
				-- "no slot" to consumers instead of indexing past the context columns.
				argSlots[count] = (vector == nil or index < requested) and (slot + index) or 0
			end
		else
			count = count + 1
			argTypes[count] = ctx.cur[entry]
			argSlots[count] = entry
		end
	end
	return count
end

---@param ctx lye.check.Context
---@param fn integer
---@param argc integer
---@param argTypes ffi.array<ffi.uint32_t>
---@return boolean
local function accepts(ctx, fn, argc, argTypes)
	local store = ctx.store
	local params = store:vecCount(1, fn)
	local isVariadic = store:hasFlag(fn, FLAG.VARIADIC)
	local variadicType = isVariadic and store:kindOf(fn) == KIND.fn and store:wordAt(fn, 3) or 0
	local required = 0
	for index = 1, params do
		if not calls.isOptionalParam(ctx, store:vecAt(1, fn, index)) then required = index end
	end
	if argc < required then return false end
	local isGeneric = store:genericNamesOf(fn) ~= nil
	local genericNames, bindings
	if isGeneric then
		local nameIds = store:genericNamesOf(fn) --[[@as integer[] ]]
		genericNames = {}
		for index = 1, #nameIds do
			local text = store:nameTextOf(nameIds[index] )
			if text then genericNames[text] = true end
		end
		-- Bind from the written arguments so a parameter that mentions a generic can still be
		-- judged: `insert<T>(T[], T)` promises an array for the list, and only binding says
		-- whether the list argument is one.
		local fit
		bindings, fit = store:bind(fn, argTypes, argc)
		-- Two container arguments that claim different types for one generic name do not make a
		-- call this signature can take: `ffi.copy(int[], double[], n)` is a mismatch, not a
		-- widening.
		if fit == false then return false end
		-- A generic no argument bound stands for `any` in the fit test: `T[]` still promises an
		-- array, while the element type is open.
		for name in pairs(genericNames) do
			if bindings[name] == nil then bindings[name] = store:anyType() end
		end
	end
	for index = 1, argc do
		local wanted
		if index <= params then
			wanted = store:vecAt(1, fn, index)
		elseif isVariadic then
			wanted = variadicType
			if wanted == 0 then wanted = store:anyType() end
		else
			return false
		end
		if isGeneric then wanted = store:substitute(wanted, bindings) end
		if wanted ~= 0 and not calls.isImplicitAny(ctx, wanted) and not store:hasInfer(wanted) then
			local have = argTypes[index]
			if have == 0 then have = store:anyType() end
			if not store:isAssignable(have, wanted) then return false end
		end
	end
	return true
end

--- How specifically a signature's written arguments fit it: literal parameters that the call
--- satisfies are what tell `os.date("*t")` from `os.date("%Y")`. Kept apart from `accepts`,
--- which answers only whether the call can be made at all.
---@param ctx lye.check.Context
---@param fn integer
---@param argc integer
---@param argTypes ffi.array<ffi.uint32_t>
---@return integer score
---@return boolean strict true when no parameter is an untyped fallback
local function fitScore(ctx, fn, argc, argTypes)
	local store = ctx.store
	local params = store:vecCount(1, fn)
	local limit = params < argc and params or argc
	local score = 0
	local strict = true
	for index = 1, params do
		local pattern = store:vecAt(1, fn, index)
		local kind = store:kindOf(pattern)
		if kind == KIND.any or kind == KIND.infer then strict = false end
		if index <= limit and (kind == KIND.stringLiteral or kind == KIND.numberLiteral or kind == KIND.booleanLiteral) then
			local have = argTypes[index]
			if have == 0 then have = store:anyType() end
			if store:isAssignable(have, pattern) then score = score + 1 end
		end
	end
	return score, strict
end

-- How much a parameter type says: `any` says nothing, `table` little, a shape or class more, a
-- literal exactly. Used only to keep a more specific main signature over an overload.
local SPECIFICITY = {
	[KIND.any] = 0,
	[KIND.unknown] = 0,
	[KIND.infer] = 1,
	[KIND.generic] = 1,
	[KIND.table] = 2,
	[KIND.extern] = 2
}
---@param store lye.types.Store
---@param id integer
---@return integer
local function paramSpecificity(store, id)
	local rank = SPECIFICITY[store:kindOf(id)]
	return rank or 3
end

--- Static specificity with a tie-break for the argument actually passed: two numeric forms both
--- accept through C conversions (`integer` and `ffi.cnum*`), but a Lua number literal belongs to
--- the integer form and a C-number value to the cnum form.
---@param store lye.types.Store
---@param pattern integer
---@param arg integer
---@return integer
local function argumentSpecificity(store, pattern, arg)
	local base = paramSpecificity(store, pattern) * 4
	if arg == 0 then return base end
	if store:equal(arg, pattern) then return base + 3 end
	local patternKind, argKind = store:kindOf(pattern), store:kindOf(arg)
	if patternKind == argKind then return base + 2 end
	local patternNumber = patternKind == KIND.number or patternKind == KIND.integer or patternKind == KIND.numberLiteral
	local argNumber = argKind == KIND.number or argKind == KIND.integer or argKind == KIND.numberLiteral
	if patternNumber and argNumber then return base + 2 end
	if store:isAssignable(arg, pattern) then return base + 1 end
	return base
end

--- Whether a callable's generics are all bound by the call to a type worth keeping. A candidate
--- that leaves a name unbound or settles it on `unknown`/`any` is a worse fit than one that
--- binds every name, even if its parameter shape looks more specific.
---@param ctx lye.check.Context
---@param fn integer
---@param argc integer
---@param argTypes ffi.array<ffi.uint32_t>
---@return boolean complete
---@return integer bound
local function genericCompleteness(ctx, fn, argc, argTypes)
	local store = ctx.store
	local nameIds = store:genericNamesOf(fn)
	if not nameIds or #nameIds == 0 then return true, 0 end
	local bindings, fit = store:bind(fn, argTypes, argc)
	if fit == false then return false, 0 end
	local constraints = store:constraintsOf(fn)
	local names = {}
	local bound = 0
	for index = 1, #nameIds do
		local name = store:nameTextOf(nameIds[index])
		names[name] = true
		local value = bindings[name]
		if value ~= nil and value ~= 0 then
			local kind = store:kindOf(value)
			if kind ~= KIND.unknown and kind ~= KIND.any then
				-- A binding outside the generic's constraint is not a reading of the call: the
				-- `K: keyof Types` overload does not take the `ffi.ctype<item>` another one does.
				local constraint = constraints and constraints[name] or 0
				if constraint ~= 0 and not store:isAssignable(value, constraint) then return false, bound end
				bound = bound + 1
			end
		end
	end
	-- Every passed parameter that names a generic must contribute a binding for it. A candidate
	-- whose `ffi.ptr<T>` parameter was handed an array, so that only the other parameter filled
	-- T, is not a candidate that understands the call.
	if bound == #nameIds then
		local params = store:vecCount(1, fn)
		local limit = params < argc and params or argc
		for index = 1, limit do
			local pattern = store:vecAt(1, fn, index)
			local actual = argTypes[index]
			local actualKind = store:kindOf(actual)
			-- An empty constructor and an unconstrained value say nothing about a generic yet:
			-- `table.insert({}, v)` binds the element from the value, not from the empty list.
			local open = actualKind == KIND.any or actualKind == KIND.unknown or actualKind == KIND.table or (actualKind == KIND.object and store:fieldCount(
				actual
			) == 0 and store:indexOf(actual) == nil)
			if not open and hasGeneric(store, pattern, 0) then
				local one = store:inferBindings(pattern, actual, names)
				if next(one) == nil then return false, bound end
			end
		end
	end
	return bound == #nameIds, bound
end

--- How many of a candidate's generic-mentioning parameters the arguments actually bind. A
--- candidate that binds more of them understands more of the call, which is the tie-break when
--- no candidate is complete: `ffi.copy(int*, double*, n)` is judged against the pointer form,
--- not against the array form neither argument can bind.
---@param ctx lye.check.Context
---@param fn integer
---@param argc integer
---@param argTypes ffi.array<ffi.uint32_t>
---@return integer bound
---@return integer mentioned
local function genericCoverage(ctx, fn, argc, argTypes)
	local store = ctx.store
	local nameIds = store:genericNamesOf(fn)
	if not nameIds or #nameIds == 0 then return 0, 0 end
	local names = {}
	for index = 1, #nameIds do names[store:nameTextOf(nameIds[index])] = true end
	local params = store:vecCount(1, fn)
	local limit = params < argc and params or argc
	local bound, mentioned = 0, 0
	for index = 1, limit do
		local pattern = store:vecAt(1, fn, index)
		if hasGeneric(store, pattern, 0) then
			mentioned = mentioned + 1
			local one = store:inferBindings(pattern, argTypes[index], names)
			if next(one) ~= nil then bound = bound + 1 end
		end
	end
	return bound, mentioned
end

--- Whether a parameter generic constrained by `keyof` is bound to a literal argument, and no
--- parameter of the competing overload is itself that literal. A `K: keyof Map` signature is
--- the exact one for `app:overlay("queue")`: the string overload is the fallback for a name not
--- known at compile time, not a more specific answer to a literal.
---@param ctx lye.check.Context
---@param fn integer
---@param argc integer
---@param argTypes ffi.array<ffi.uint32_t>
---@param other integer
---@return boolean
local function keyofLiteralWins(ctx, fn, argc, argTypes, other)
	local store = ctx.store
	local constraints = store:constraintsOf(fn)
	if constraints == nil then return false end
	local params = store:vecCount(1, fn)
	local limit = params < argc and params or argc
	local found = false
	for index = 1, limit do
		local pattern = store:vecAt(1, fn, index)
		if store:kindOf(pattern) == KIND.generic then
			local name = store:textOf(pattern)
			local constraint = name and constraints[name] or 0
			local constraintKind = constraint ~= 0 and store:kindOf(constraint) or 0
			local literalConstraint = constraintKind == KIND.keyof or constraintKind == KIND.stringLiteral or constraintKind == KIND.numberLiteral or constraintKind == KIND.booleanLiteral
			if constraintKind == KIND.union then
				literalConstraint = true
				for member = 1, store:vecCount(1, constraint) do
					local memberKind = store:kindOf(store:vecAt(1, constraint, member))
					if memberKind ~= KIND.stringLiteral and memberKind ~= KIND.numberLiteral and memberKind ~= KIND.booleanLiteral then
						literalConstraint = false
						break
					end
				end
			end
			if literalConstraint and store:kindOf(argTypes[index]) == KIND.stringLiteral and (constraintKind == KIND.keyof or store:isAssignable(
				argTypes[index],
				constraint
			)) then
				local otherPattern = store:vecAt(1, other, index)
				local otherKind = otherPattern ~= 0 and store:kindOf(otherPattern) or 0
				if otherKind == KIND.stringLiteral or otherKind == KIND.numberLiteral or otherKind == KIND.booleanLiteral then
					return false
				end
				found = true
			end
		end
	end
	return found
end

--- Pick the signature a call is made through. An overload whose parameters say what the
--- arguments are wins over the untyped main signature and over a looser overload; a main
--- signature that needs no overload is otherwise kept. A candidate whose generics stay unbound
--- or conflicting is only kept when no better-binding candidate exists.
---@param ctx lye.check.Context
---@param fn integer
---@param argc integer
---@param argTypes ffi.array<ffi.uint32_t>
---@param depth integer? nesting of unions of callables
---@param probing boolean? a partition probe: wildcard arguments do not decide the overload
---@return integer
local function choose(ctx, fn, argc, argTypes, depth, probing)
	local store = ctx.store
	depth = depth or 0
	-- A value of unknown type does not decide which overload a call takes: every candidate
	-- accepts it, so an overload that happens to be listed first must not become the promise
	-- the argument is checked against (nor the return the caller reads). Keep the main
	-- signature; its own parameter check is where the settled unknown is reported.
	local anyArgument = false
	for index = 1, argc do
		local held = argTypes[index]
		if held ~= 0 then
			local heldKind = store:kindOf(held)
			if heldKind == KIND.unknown or heldKind == KIND.error then
				if store:kindOf(fn) ~= KIND.union then
					-- A probe must not read this wildcard fallback as selecting the main signature.
					if probing then return 0 end
					return fn
				end
			elseif heldKind == KIND.any and not probing then
				anyArgument = true
			end
		end
	end
	if depth < 3 and store:kindOf(fn) == KIND.union then
		-- Two declarations of one field (a definition file and the prelude) intern as a union
		-- of callables: pick the alternative the arguments fit, not a member's parameter row.
		local chosen, chosenScore, chosenStrict = 0, -1, false
		local chosenComplete = false
		for index = 1, store:vecCount(1, fn) do
			local member = store:vecAt(1, fn, index)
			local memberKind = store:kindOf(member)
				local candidate = member
				if memberKind == KIND.union then
					candidate = choose(ctx, member, argc, argTypes, depth + 1, probing or false)
			elseif memberKind ~= KIND.fn then
				candidate = 0
			end
			if candidate ~= 0 and anyArgument and store:vecCount(2, candidate) > 0
				and store:kindOf(store:vecAt(2, candidate, 1)) == KIND.never then
				candidate = 0
			end
			if candidate ~= 0 and candidate ~= fn and accepts(ctx, candidate, argc, argTypes) then
				local score, strict = fitScore(ctx, candidate, argc, argTypes)
				local complete = genericCompleteness(ctx, candidate, argc, argTypes)
				if chosen == 0 or (complete and not chosenComplete) or (complete == chosenComplete and (strict and not chosenStrict or (strict == chosenStrict and score > chosenScore))) then
					chosen, chosenScore, chosenStrict, chosenComplete = candidate, score, strict, complete
				end
			end
		end
		if chosen ~= 0 then return chosen end
		if probing then return 0 end
		for index = 1, store:vecCount(1, fn) do
			local member = store:vecAt(1, fn, index)
			if store:kindOf(member) == KIND.fn then return member end
		end
		return fn
	end
	local chosen = 0
	local chosenScore, chosenStrict = -1, false
	local chosenComplete = false
	local overloadCount = store:vecCount(3, fn)
	for index = 1, overloadCount do
		local candidate = store:vecAt(3, fn, index)
		if candidate ~= 0 and anyArgument and store:vecCount(2, candidate) > 0
			and store:kindOf(store:vecAt(2, candidate, 1)) == KIND.never then
			candidate = 0
		end
		if candidate ~= 0 and accepts(ctx, candidate, argc, argTypes) then
			local score, strict = fitScore(ctx, candidate, argc, argTypes)
			local complete = genericCompleteness(ctx, candidate, argc, argTypes)
			-- A generic overload the arguments do not fully bind is not a better answer than
			-- the main signature, whose own check reports the mismatch.
			if complete and (chosen == 0 or not chosenComplete or (strict and not chosenStrict or (strict == chosenStrict and score > chosenScore))) then
				chosen, chosenScore, chosenStrict, chosenComplete = candidate, score, strict, complete
			end
		end
	end
	if chosen ~= 0 and chosen ~= fn and accepts(ctx, fn, argc, argTypes) then
		-- An overload only replaces the main signature when it is at least as specific. The main
		-- `table.sort(list: T[], …)` keeps the array element type for a comparator instead of
		-- losing it to an overload whose list is the wider `table`. A generic the arguments
		-- only fill with `unknown`/`any` is not a type worth keeping: the comparator would then
		-- be checked against an unknown element.
		local concrete, bound = genericCompleteness(ctx, fn, argc, argTypes)
		local nameIds = store:genericNamesOf(fn)
		if nameIds and bound < #nameIds then concrete = false end
		local better, worse = false, false
		local limit = store:vecCount(1, fn)
		local other = store:vecCount(1, chosen)
		if other < limit then limit = other end
		for index = 1, limit do
			local arg = index <= argc and argTypes[index] or 0
			local mine = argumentSpecificity(store, store:vecAt(1, fn, index), arg)
			local theirs = argumentSpecificity(store, store:vecAt(1, chosen, index), arg)
			if mine > theirs then
				better = true
			elseif mine < theirs then
				worse = true
			end
		end
		if keyofLiteralWins(ctx, fn, argc, argTypes, chosen) then
			chosen = fn
		elseif (concrete and not chosenComplete) or (concrete and better and not worse) then
			chosen = fn
		end
	end
	if chosen ~= 0 then return chosen end
	-- No overload fits. The main signature is still the call's signature when it accepts the
	-- arguments: an overload the arguments cannot bind is not evidence the main form is wrong.
	if accepts(ctx, fn, argc, argTypes) then return fn end
	-- The main signature cannot take this many arguments and no overload fits: answer with a
	-- same-arity overload when there is one, so the report names the call that was written
	-- rather than an arity the caller never used.
	local primaryParams = store:vecCount(1, fn)
	local primaryRequired = 0
	for index = 1, primaryParams do
		if not calls.isOptionalParam(ctx, store:vecAt(1, fn, index)) then primaryRequired = index end
	end
	if argc < primaryRequired or (argc > primaryParams and not store:hasFlag(fn, FLAG.VARIADIC)) then
		for index = 1, overloadCount do
			local candidate = store:vecAt(3, fn, index)
			if store:vecCount(1, candidate) == argc then return candidate end
		end
	end
	-- No overload fits and the main signature cannot read the arguments' shapes. Answer with
	-- the signature that binds the most of them, so a generic conflict is reported against the
	-- parameters the call actually has (`ffi.copy(int*, double*, n)` against the pointer form).
	local best, bestBound, bestMentioned = fn, 0, 0
	bestBound, bestMentioned = genericCoverage(ctx, fn, argc, argTypes)
	for index = 1, overloadCount do
		local candidate = store:vecAt(3, fn, index)
		if candidate ~= 0 then
			local bound, mentioned = genericCoverage(ctx, candidate, argc, argTypes)
			if bound > bestBound or (bound == bestBound and mentioned > bestMentioned) then
				best, bestBound, bestMentioned = candidate, bound, mentioned
			end
		end
	end
	return best
end

--- Whether a generic's constraint is a literal list, where a bound literal has to stay one.
---@param ctx lye.check.Context
---@param id integer
---@return boolean
local function literalConstraint(ctx, id)
	local store = ctx.store
	local kind = store:kindOf(id)
	if kind == KIND.stringLiteral or kind == KIND.numberLiteral or kind == KIND.booleanLiteral then
		return true
	end
	if kind ~= KIND.union then return false end
	for index = 1, store:vecCount(1, id) do
		local member = store:vecAt(1, id, index)
		local memberKind = store:kindOf(member)
		if memberKind ~= KIND.stringLiteral and memberKind ~= KIND.numberLiteral and memberKind ~= KIND.booleanLiteral and memberKind ~= KIND["nil"] then
			return false
		end
	end
	return true
end

--- Widen the literals a call bound, so an unconstrained generic stands for the base type of
--- the argument that filled it (as TypeScript widens `f("a")`'s `T` to `string`). A literal
--- constraint or a `const`-like parameter keeps the literal; the written argument stays as it
--- was for the constraint diagnostic, which is why this runs after that check.
---@param ctx lye.check.Context
---@param fn integer
---@param bindings table<string, integer>
---@param preserve table<string, boolean>?
---@return nil
local function widenBindings(ctx, fn, bindings, preserve)
	local store = ctx.store
	local nameIds = store:genericNamesOf(fn)
	if not nameIds then return end
	local constraints = store:constraintsOf(fn)
	local consts = store:constsOf(fn)
	for index = 1, #nameIds do
		local name = store:nameTextOf(nameIds[index])
		local value = bindings[name]
		if value and value ~= 0 and not (preserve ~= nil and preserve[name]) then
			local constraint = constraints and constraints[name] or 0
			local keepLiteral = (consts ~= nil and consts[name] == true) or (constraint ~= 0 and literalConstraint(
				ctx,
				constraint
			))
			if not keepLiteral then bindings[name] = store:widenLiterals(value) end
		end
	end
end

--- Whether every position of a tuple fits the element of a `T[]` or `table<integer, T>` constraint.
--- A tuple type names its positions only, so it is not assignable to a list; what a constraint asks
--- is what is in it.
---@param store lye.types.Store
---@param bound integer
---@param constraint integer
---@return boolean
function calls.positionsFit(store, bound, constraint)
	if store:kindOf(bound) ~= KIND.object then return false end
	local element
	if store:kindOf(constraint) == KIND.array then
		element = store:aOf(constraint)
	else
		local signature = store:fieldCount(constraint) == 0 and store:indexOf(constraint) or nil
		local keyType = signature and store:indexKeyTypeOf(constraint, signature) or nil
		if signature == nil or keyType == nil or not store:isAssignable(types.INTEGER, keyType) then return false end
		element = signature.type
	end
	for index = 1, store:fieldCount(bound) do
		if not store:fieldNameAt(bound, index):match("^%-?%d+$")
			or not store:isAssignable(store:fieldTypeAt(bound, index), element) then return false end
	end
	return true
end

--- A table's type with the integer keys its constructor wrote: `{ [0] = "a", [4] = 1 }` is held as
--- a map of numbers, which is what a table in general is, and a `const` generic keeps the keys. The
--- held type answers alone when the constructor also wrote keys no literal names.
---@param store lye.types.Store
---@param held integer
---@param literal integer the shape the constructor wrote
---@return integer
local function withWrittenKeys(store, held, literal)
	local heldKind = store:kindOf(held)
	if (heldKind ~= KIND.object and heldKind ~= KIND.array) or store:kindOf(literal) ~= KIND.object
		or store:indexOf(literal) ~= nil then return held end
	local named = {}
	for index = 1, heldKind == KIND.object and store:fieldCount(held) or 0 do
		named[store:fieldNameAt(held, index)] = store:fieldTypeAt(held, index)
	end
	local fields, isChanged = {}, false
	for index = 1, store:fieldCount(literal) do
		local name = store:fieldNameAt(literal, index)
		local written = store:fieldTypeAt(literal, index)
		if name:match("^%-?%d+$") then
			fields[name] = written
			if named[name] ~= written then isChanged = true end
		elseif named[name] ~= nil then
			fields[name] = withWrittenKeys(store, named[name], written)
			if fields[name] ~= named[name] then isChanged = true end
		else
			return held
		end
	end
	if not isChanged then return held end
	for name in pairs(named) do
		if fields[name] == nil then return held end
	end
	return store:object(fields, nil, 0)
end

--- An argument's type with the written keys kept wherever the parameter names a `const` generic,
--- at the top (`value: T`) or inside a shape (`spec: { inputs: T }`).
---@param store lye.types.Store
---@param pattern integer
---@param held integer
---@param literal integer
---@param consts table<string, boolean>
---@return integer
local function constArgument(store, pattern, held, literal, consts)
	if held == 0 or literal == 0 then return held end
	local kind = store:kindOf(pattern)
	if kind == KIND.generic then
		return consts[store:textOf(pattern) or ""] and withWrittenKeys(store, held, literal) or held
	end
	if kind == KIND.union then
		for index = 1, store:vecCount(1, pattern) do
			local kept = constArgument(store, store:vecAt(1, pattern, index), held, literal, consts)
			if kept ~= held then return kept end
		end
		return held
	end
	if kind ~= KIND.object or store:kindOf(held) ~= KIND.object or store:kindOf(literal) ~= KIND.object then
		return held
	end
	local kept = held
	for index = 1, store:fieldCount(pattern) do
		local name = store:fieldNameAt(pattern, index)
		local field, written = store:fieldOf(held, name), store:fieldOf(literal, name)
		if field ~= nil and written ~= nil then
			local one = constArgument(store, store:fieldTypeAt(pattern, index), field, written, consts)
			if one ~= field then kept = store:withField(kept, store:nameId(name), one) end
		end
	end
	return kept
end

--- A table written where a `const` generic takes it keeps what was written. A list is the tuple of
--- its elements: `f({ "a", "b" })` binds `{ "a", "b" }`, as `f("a")` binds `"a"`, rather than
--- `string[]`; a table with integer keys keeps the keys.
---@param ctx lye.check.Context
---@param instruction integer
---@param fn integer
---@param argc integer
---@param argSlots table<integer, integer>
---@param finalTypes table<integer, integer>
---@return nil
function calls.keepConstShapes(ctx, instruction, fn, argc, argSlots, finalTypes)
	local store = ctx.store
	local consts = store:constsOf(fn)
	if consts == nil then return end
	for index = 1, math.min(argc, store:vecCount(1, fn)) do
		local pattern = store:vecAt(1, fn, index)
		local slot = argSlots[index] or 0
		local node = slot ~= 0 and calls.argumentNode(ctx, instruction, index) or 0
		-- Only a constructor written in the call: a name may be written to again.
		if ctx.tree ~= nil and node ~= 0 and ctx.tree:kind(node) == ast.KIND.table then
			local root = ctx.localOrigin[slot]
			if root == 0 then root = slot end
			local count = ctx.arrayCount[root]
			-- One with keys beside its positions, or more positions than are kept, is no tuple.
			local held, literal = finalTypes[index] or 0, ctx.literalShape[root]
			local isList = held ~= 0 and literal ~= 0 and (store:kindOf(literal) == KIND.array
				or (store:kindOf(literal) == KIND.object and store:fieldCount(literal) == count
					and store:kindOf(held) ~= KIND.array))
			if store:kindOf(pattern) == KIND.generic and consts[store:textOf(pattern) or ""] and isList and count > 0
				and ctx.tuplePosCount[root] == count then
				local start = ctx.tuplePosStart[root]
				local fields = {}
				for position = 1, count do
					local written = ctx.tuplePosPool[start + position - 1]
					if written == 0 then return end
					fields[tostring(position)] = written
				end
				finalTypes[index] = store:object(fields, nil, 0)
			else
				finalTypes[index] = constArgument(store, pattern, held, literal, consts)
			end
		end
	end
end

--- Whether a written parameter is a container (or a union carrying one). A container's element
--- claim is what fixes a generic for the rest of the call; a scalar argument that also mentions
--- the name must not widen it afterwards.
---@param store lye.types.Store
---@param pattern integer
---@param depth integer
---@return boolean
local function structuredPattern(store, pattern, depth)
	if depth > 8 then return false end
	local kind = store:kindOf(pattern)
	if kind == KIND.array or kind == KIND.class then return true end
	if kind == KIND.union or kind == KIND.intersection then
		for index = 1, store:vecCount(1, pattern) do
			if structuredPattern(store, store:vecAt(1, pattern, index), depth + 1) then return true end
		end
	end
	return false
end

--- Whether a class/extern `from` names the same generic family as `wantedName` through its
--- parent chain. Module-level so `sameClaim` does not allocate a closure on its hot path.
---@param store lye.types.Store
---@param from integer
---@param wantedName string?
---@return boolean
local function reachesClass(store, from, wantedName)
	if wantedName == nil then return false end
	local pending, visited = { from }, 0
	while #pending > 0 and visited < 64 do
		local nextPending = {}
		for index = 1, #pending do
			local id = pending[index]
			visited = visited + 1
			if store:textOf(id) == wantedName then return true end
			local def = store:classDef(id)
			if def ~= nil then
				for parent = 1, #def.parentIds do
					nextPending[#nextPending + 1] = def.parentIds[parent]
				end
			end
		end
		pending = nextPending
	end
	return false
end

--- Two container claims on one name agree when they name the same type after literal widening.
--- Open types (`any`, a generic) do not decide a conflict.
---@param store lye.types.Store
---@param left integer
---@param right integer
---@return boolean
local function sameClaim(store, left, right)
	if store:equal(left, right) then return true end
	for _ = 1, 16 do
		if store:kindOf(left) ~= KIND.alias then break end
		local body = store:aliasBody(left)
		if not body or body == 0 or body == left then break end
		left = body
	end
	for _ = 1, 16 do
		if store:kindOf(right) ~= KIND.alias then break end
		local body = store:aliasBody(right)
		if not body or body == 0 or body == right then break end
		right = body
	end
	if store:equal(left, right) then return true end
	local leftKind, rightKind = store:kindOf(left), store:kindOf(right)
	if leftKind == KIND.any or rightKind == KIND.any or leftKind == KIND.unknown or rightKind == KIND.unknown or leftKind == KIND.generic or rightKind == KIND.generic or leftKind == KIND.infer or rightKind == KIND.infer or leftKind == KIND.extern or rightKind == KIND.extern then
		return true
	end
	-- Two containers that name the same generic family differently (`ptr<Node>` read from one
	-- argument, its `wl_node` base from another) agree when one is nominally the other's base:
	-- the shared base is the claim both make. Plain assignability is not enough — `int` and
	-- `double` are mutually assignable C numbers but different element types.
	if (leftKind == KIND.class or leftKind == KIND.extern) and (rightKind == KIND.class or rightKind == KIND.extern) then
		if reachesClass(store, left, store:textOf(right))
			or reachesClass(store, right, store:textOf(left)) then
			return true
		end
	end
	return store:equal(store:widenLiterals(left), store:widenLiterals(right))
end

local DISCRIMINANT_FIELDS = { "type", "kind", "name", "tag" }

--- Format the union members that remain when a value is handed to a `never` parameter.
--- Tagged shapes list their common literal discriminant (`type = "keyPress"`) rather than the
--- whole object spelling; a literal union lists the literals themselves.
---@param ctx lye.check.Context
---@param have integer
---@return string
local function unhandledCases(ctx, have)
	local store = ctx.store
	local base, depth = have, 0
	while base ~= 0 and store:kindOf(base) == KIND.alias and depth < 16 do
		local body = store:aliasBody(base)
		if body == nil or body == 0 then break end
		base, depth = body, depth + 1
	end
	local members = {}
	if store:kindOf(base) == KIND.union then
		for index = 1, store:vecCount(1, base) do
			local member = store:vecAt(1, base, index)
			if store:kindOf(member) ~= KIND.never then members[#members + 1] = member end
		end
	elseif base ~= 0 then
		members[1] = base
	end
	local fieldName
	if ctx.fieldOfName ~= nil and #members > 0 then
		for _, candidate in ipairs(DISCRIMINANT_FIELDS) do
			local common = true
			for index = 1, #members do
				local field = ctx.fieldOfName(ctx, members[index], candidate)
				local kind = field ~= 0 and store:kindOf(field) or nil
				if kind ~= KIND.stringLiteral and kind ~= KIND.numberLiteral and kind ~= KIND.booleanLiteral then
					common = false
					break
				end
			end
			if common then
				fieldName = candidate
				break
			end
		end
	end
	local parts = {}
	for index = 1, #members do
		local value = members[index]
		if fieldName ~= nil then
			local field = ctx.fieldOfName(ctx, value, fieldName)
			if field ~= 0 then value = field end
		end
		parts[index] = "`" .. store:display(value) .. "`"
	end
	return table.concat(parts, ", ")
end

---@param ctx lye.check.Context
---@param fn integer
---@param argTypes ffi.array<ffi.uint32_t>
---@param argCount integer
---@param skipMask integer
---@param evolvingMask integer?
---@return table<string, integer>
---@return table<integer, boolean>?
---@return table<string, boolean>?
---@return table<string, boolean>? omitted names bound to nil by an omitted optional argument
local function bindGenerics(ctx, fn, argTypes, argCount, skipMask, evolvingMask)
	local store = ctx.store
	-- Binding a call is on the hot path: the three tables a binding pass needs are kept per
	-- nesting depth so a call allocates nothing after its depth first binds.
	local pools = ctx.bindPools
	if pools == nil then
		pools = {}
		ctx.bindPools = pools
	end
	local pool = pools[ctx.depth]
	if pool == nil then
		pool = { result = {}, names = {}, preferred = {}, conflicts = {}, exact = {}, omitted = {}, members = {} }
		pools[ctx.depth] = pool
	end
	---@type table<string, integer>
	local result = pool.result
	---@type table<string, boolean>
	local names = pool.names
	---@type table<string, boolean>
	local preferred = pool.preferred
	---@type table<integer, boolean>
	local conflicts = pool.conflicts
	---@type table<string, boolean>
	local exact = pool.exact
	---@type table<string, boolean>
	local omitted = pool.omitted
	-- Clear in C rather than walking pairs-delete loops that abort trace recording.
	clearTable(result)
	clearTable(names)
	clearTable(preferred)
	clearTable(conflicts)
	clearTable(exact)
	clearTable(omitted)
	local nameIds = store:genericNamesOf(fn)
	if not nameIds then return result, nil end
	for index = 1, #nameIds do names[store:nameTextOf(nameIds[index])] = true end
	local params = store:vecCount(1, fn)
	-- `...: A...` binds A to the arguments past the fixed parameters. It binds first: the values
	-- a call passes are what a callback written beside them is handed, so they decide the pack
	-- and the callback is checked against it.
	local variadic = store:variadicOf(fn)
	if variadic ~= 0 and store:isPackVariable(variadic) then
		local packName = store:textOf(variadic)
		if packName ~= nil and names[packName] then
			local members = pool.members
			local count, skipped = 0, false
			for index = params + 1, argCount do
				if index <= 32 and bit.band(skipMask, bit.lshift(1, index - 1)) ~= 0 then skipped = true end
				count = count + 1
				members[count] = argTypes[index]
			end
			if not skipped then
				-- A forwarded `...` of a pack-typed vararg is that whole pack, spliced in.
				local last = members[count]
				local open = count > 0 and last ~= nil and store:isPackVariable(last)
				result[packName] = store:pack(members, count, open)
				preferred[packName] = true
			end
		end
	end
	local limit = params < argCount and params or argCount
	for index = 1, limit do
		if bit.band(skipMask, bit.lshift(1, index - 1)) == 0 then
			local pattern = store:vecAt(1, fn, index)
			local structured = structuredPattern(store, pattern, 0)
			local one, _, paramExact = store:inferBindings(pattern, argTypes[index], names)
			if paramExact then
				for name in pairs(paramExact) do exact[name] = true end
			end
			local evolving = evolvingMask ~= nil and bit.band(evolvingMask, bit.lshift(1, index - 1)) ~= 0
			for name, value in pairs(one) do
				local claimed = result[name]
				if claimed ~= nil and (store:isPack(claimed) or store:isPackVariable(claimed)) then
					-- A pack's first claim stands; the call checks this argument against it.
				elseif preferred[name] then
					-- The first structured occurrence fixes the name: a later argument that claims
					-- a different container element is a conflict, not a widening.
					if structured and not evolving and not sameClaim(store, result[name] --[[@as integer]], value) then
						conflicts[index] = true
					end
				else
					local held = result[name]
					if structured and held ~= nil and not evolving and not sameClaim(store, held, value) then
						conflicts[index] = true
					end
					result[name] = held and store:combine(held, value) or value
					-- An evolving local is not a promise about its element, so it does not fix
					-- the binding; the other arguments (and a write through the call) decide it.
					if structured and not evolving then preferred[name] = true end
				end
			end
		end
	end
	-- An omitted optional parameter (`opts?: O`) passes nil: a generic only it names is bound
	-- to nil, not left open to match every branch of a conditional return.
	for index = argCount + 1, params do
		local pattern = store:vecAt(1, fn, index)
		if store:kindOf(pattern) == KIND.union then
			for memberIndex = 1, store:vecCount(1, pattern) do
				local member = store:vecAt(1, pattern, memberIndex)
				local name = store:kindOf(member) == KIND.generic and store:textOf(member) or nil
				if name ~= nil and names[name] and result[name] == nil then
					-- A name a passed parameter also mentions is that argument's to bind, even
					-- when its argument did not (`next(t)` with an unreadable `t` keeps `K` open).
					local passed = false
					local only = { [name] = true }
					for argIndex = 1, limit do
						local passedPattern = store:vecAt(1, fn, argIndex)
						-- `mentions` does not read an index signature's key (`table<K, V>`).
						local signature = store:indexOf(passedPattern)
						local keyType = signature ~= nil and signature.keyType or 0
						if store:mentions(passedPattern, only) or (keyType ~= 0 and store:mentions(keyType, only)) then
							passed = true
							break
						end
					end
					if not passed then
						result[name] = store:nilType()
						omitted[name] = true
					end
				end
			end
		end
	end
	return result, next(conflicts) ~= nil and conflicts or nil, next(exact) ~= nil and exact or nil,
		next(omitted) ~= nil and omitted or nil
end

--- Contextual parameter types of a function type, or nil. A union carrying exactly one callable
--- (`gsub`'s replacement parameter is `string|table|fun(...)`) still says what a literal written
--- there is handed. A variadic parameter type is returned beside the fixed list so a callback's
--- parameters past the declared ones are typed too.
---@param ctx lye.check.Context
---@param paramType integer
---@return integer[]? list
---@return integer? count
---@return integer? variadic
--- The callable a contextual parameter type describes, or 0. A union carrying exactly one
--- callable still describes its literal; more than one is ambiguous.
---@param ctx lye.check.Context
---@param paramType integer
---@param depth integer?
---@return integer
local function callableOf(ctx, paramType, depth)
	if paramType == 0 or (depth or 0) > 16 then return 0 end
	local store = ctx.store
	-- A written function type may be named by an alias, possibly declared in another file, and
	-- may be nullable through either the alias body or its use. Follow both to the callable the
	-- position promises; the context iterator needs the `fn` row itself.
	depth = depth or 0
	while paramType ~= 0 and depth < 16 do
		local kind = store:kindOf(paramType)
		if kind == KIND.alias then
			local body = store:aliasBody(paramType)
			if body == nil or body == 0 or body == paramType then return 0 end
			paramType = body
			depth = depth + 1
		elseif store:containsNil(paramType) then
			local nonNil = store:nonNil(paramType)
			if nonNil == nil or nonNil == 0 or nonNil == paramType then return 0 end
			paramType = nonNil
			depth = depth + 1
		else
			break
		end
	end
	local kind = store:kindOf(paramType)
	if kind == KIND.fn then return paramType end
	if kind == KIND.union then
		local found = 0
		for index = 1, store:vecCount(1, paramType) do
			local member = callableOf(ctx, store:vecAt(1, paramType, index), depth + 1)
			if member ~= 0 then
				if found ~= 0 then return 0 end
				found = member
			end
		end
		return found
	end
	return 0
end
calls.callableType = callableOf

---@param ctx lye.check.Context
---@param paramType integer
local function contextParams(ctx, paramType)
	local callable = callableOf(ctx, paramType)
	if callable == 0 then return nil end
	local store = ctx.store
	local list = ctx.contextParamScratch
	local count = store:vecCount(1, callable)
	for index = 1, count do list[index] = store:vecAt(1, callable, index) end
	local variadic = store:wordAt(callable, 3)
	return list, count, variadic
end

--- Collect the generic name ids a type mentions. Generic identity is the name id, so a generic
--- declared on the callee and the same name in its callback parameter compare directly.
---@param store lye.types.Store
---@param id integer
---@param names table<integer, boolean>
---@param depth integer
local function collectGenericNames(store, id, names, depth)
	if id == 0 or depth > 8 then return end
	local kind = store:kindOf(id)
	if kind == KIND.generic then
		names[store:wordAt(id, 1)] = true
		return
	elseif kind == KIND.infer then
		names[store:wordAt(id, 0)] = true
		return
	elseif kind == KIND.array then
		collectGenericNames(store, store:aOf(id), names, depth + 1)
		return
	elseif kind == KIND.union or kind == KIND.intersection or kind == KIND.class then
		for index = 1, store:vecCount(1, id) do
			collectGenericNames(store, store:vecAt(1, id, index), names, depth + 1)
		end
		return
	elseif kind == KIND.object then
		for index = 1, store:fieldCount(id) do
			collectGenericNames(store, store:fieldTypeAt(id, index), names, depth + 1)
		end
		local signature = store:indexOf(id)
		if signature then
			collectGenericNames(store, signature.keyType or 0, names, depth + 1)
			collectGenericNames(store, signature.type or 0, names, depth + 1)
		end
		return
	elseif kind == KIND.fn then
		for index = 1, store:vecCount(1, id) do
			collectGenericNames(store, store:vecAt(1, id, index), names, depth + 1)
		end
		for index = 1, store:vecCount(2, id) do
			collectGenericNames(store, store:vecAt(2, id, index), names, depth + 1)
		end
		collectGenericNames(store, store:wordAt(id, 3), names, depth + 1)
	end
end

--- Whether the call's result can read the closure's inferred return. Only then is the child
--- check part of typing the parent; a `@forward` wrapper calls its callee with the closure.
---@param ctx lye.check.Context
---@param chosen integer
---@param paramType integer
---@param forward boolean
---@return boolean
local function closureResultMatters(ctx, chosen, paramType, forward)
	if forward then return true end
	local store = ctx.store
	if store:genericNamesOf(chosen) == nil then return false end
	local calleeNames = {}
	for index = 1, store:vecCount(2, chosen) do
		collectGenericNames(store, store:vecAt(2, chosen, index), calleeNames, 0)
	end
	local any = false
	for _ in pairs(calleeNames) do
		any = true
		break
	end
	if not any then return false end
	local callback = callableOf(ctx, paramType)
	if callback == 0 then return true end
	local callbackNames = {}
	for index = 1, store:vecCount(2, callback) do
		collectGenericNames(store, store:vecAt(2, callback, index), callbackNames, 0)
	end
	for name in pairs(callbackNames) do
		if calleeNames[name] then return true end
	end
	return false
end

--- Record the contextual parameter types a deferred literal would have given its child. This is
--- the same block `run.checkChild` writes before checking; the child's own check reads it.
---@param ctx lye.check.Context
---@param childFn integer
---@param params integer[]
---@param signatureOverride integer?
local function recordChildContext(ctx, childFn, params, signatureOverride)
	local count = #params
	if count > 0 then
		local map = ctx.res.overrideParams
		if map == nil then
			map = {}
			ctx.res.overrideParams = map
		end
		local copy = map[childFn]
		if copy == nil then
			copy = {}
			map[childFn] = copy
		end
		for index = 1, count do copy[index] = params[index] end
		for index = count + 1, #copy do copy[index] = nil end
		ctx.res.overrideRevision = ctx.ws.revision
	end
	local signatures = ctx.res.overrideSignature
	if signatureOverride ~= nil and signatureOverride ~= 0 then
		if signatures == nil then
			signatures = {}
			ctx.res.overrideSignature = signatures
		end
		signatures[childFn] = { signatureOverride }
	elseif signatures ~= nil then
		signatures[childFn] = nil
	end
end

--- Whether a type names a generic of the callee where binding an argument can fix it. A return
--- such as `T` or `{ value: T }` is what the call learns from the callback; one the call only
--- computes from its generics (`Values<T>`, `T["value"]`) is a promise like a written type.
---@param store lye.types.Store
---@param id integer
---@param names table<string, boolean>
---@param depth integer
---@return boolean
local function bindsGeneric(store, id, names, depth)
	if id == 0 or depth > 8 then return false end
	local kind = store:kindOf(id)
	if kind == KIND.generic or kind == KIND.extern then return names[store:textOf(id) or ""] == true end
	if kind == KIND.array then return bindsGeneric(store, store:aOf(id), names, depth + 1) end
	if kind == KIND.union or kind == KIND.intersection or kind == KIND.class then
		for index = 1, store:vecCount(1, id) do
			if bindsGeneric(store, store:vecAt(1, id, index), names, depth + 1) then return true end
		end
	elseif kind == KIND.object then
		for index = 1, store:fieldCount(id) do
			if bindsGeneric(store, store:fieldTypeAt(id, index), names, depth + 1) then return true end
		end
		local signature = store:indexOf(id)
		return signature ~= nil and bindsGeneric(store, signature.type, names, depth + 1)
	elseif kind == KIND.fn then
		for index = 1, store:vecCount(2, id) do
			if bindsGeneric(store, store:vecAt(2, id, index), names, depth + 1) then return true end
		end
	end
	return false
end

--- The generics a call binds, by name, or nil when the callee declares none.
---@param store lye.types.Store
---@param chosen integer
---@return table<string, boolean>?
local function genericNameSet(store, chosen)
	local nameIds = store:genericNamesOf(chosen)
	if nameIds == nil then return nil end
	local names = {}
	for index = 1, #nameIds do names[store:nameTextOf(nameIds[index])] = true end
	return names
end

--- The type a callee writes for an argument, before the call's generics are replaced.
---@param store lye.types.Store
---@param chosen integer
---@param position integer
---@return integer
local function parameterPattern(store, chosen, position)
	if position <= store:vecCount(1, chosen) then return store:vecAt(1, chosen, position) end
	return store:wordAt(chosen, 3)
end

--- Whether the call binds one of its generics from what the callback written for `pattern` returns.
---@param ctx lye.check.Context
---@param pattern integer
---@param names table<string, boolean>?
---@return boolean
local function learnsReturn(ctx, pattern, names)
	if names == nil or pattern == 0 then return false end
	local callback = callableOf(ctx, pattern)
	return callback ~= 0 and bindsGeneric(ctx.store, callback, names, 0)
end

--- Whether a parameter's type promises its callee invokes the callable before returning.
---@param store lye.types.Store
---@param id integer
---@param depth integer?
---@return boolean
local function noescapeParam(store, id, depth)
	if id == 0 then return false end
	depth = depth or 0
	if depth > 8 then return false end
	local kind = store:kindOf(id)
	if kind == KIND.fn then return store:hasFlag(id, FLAG.NOESCAPE) end
	if kind == KIND.alias then
		return noescapeParam(store, store:aliasBody(id) or 0, depth + 1)
	end
	if kind == KIND.union or kind == KIND.intersection then
		for index = 1, store:vecCount(1, id) do
			if noescapeParam(store, store:vecAt(1, id, index), depth + 1) then return true end
		end
	end
	return false
end

--- Mark a literal closure as invoked before its creating callee returns. The child body's
--- capture snapshot then reads the call-point flow (`captureCall`), not the closure point.
---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function markNoescape(ctx, instruction)
	if instruction == 0 then return end
	local marks = ctx.res.noescapeClosures
	if marks == nil then
		marks = {}
		ctx.res.noescapeClosures = marks
	end
	marks[instruction] = true
end

--- Type one inline literal argument. Returns its function type.
---@param ctx lye.check.Context
---@param closureInstr integer
---@param position integer
---@param paramType integer
---@param override integer[]? exact contextual parameters, a pattern's captures
---@param signatureOverride integer?
---@param deferChild boolean|"unlessGiven"|nil leave the body to its own check; `"unlessGiven"` does when the context gives no parameter type
---@param pattern integer? the type the callee writes for the literal, before its generics are replaced
---@param names table<string, boolean>? the generics the call binds
---@return integer
local function typeInline(ctx, closureInstr, position, paramType, override, signatureOverride, deferChild, pattern, names)
	local store = ctx.store
	local ir = ctx.ir
	local childFn = ctx.childFnOf(ctx, closureInstr)
	local noescape = noescapeParam(store, paramType)
	if noescape then markNoescape(ctx, closureInstr) end
	local childSig = sig.signatureOf(ctx.ws, ctx.file, childFn)
	local contextual, contextualCount, contextualVariadic = contextParams(ctx, paramType)
	---@type integer[]
	local params = {}
	local paramCount = store:vecCount(1, childSig)
	local childRecord = (ctx.ws.files[ctx.file]).skeleton.functions[childFn]
	-- What the call learned from its arguments may be a table the program is still building, unlike
	-- a type the callee writes: a field added to such a parameter is not a mistake.
	local patternCallable = names ~= nil and callableOf(ctx, pattern or 0) or 0
	local open = 0
	for index = 1, patternCallable ~= 0 and names ~= nil and math.min(paramCount, 31) or 0 do
		local written = index <= store:vecCount(1, patternCallable) and store:vecAt(1, patternCallable, index)
			or store:wordAt(patternCallable, 3)
		if bindsGeneric(store, written, names --[[@as table<string, boolean>]], 0) then
			open = open | bit.lshift(1, index - 1)
		end
	end
	if open ~= 0 or ctx.res.openParams ~= nil then
		ctx.res.openParams = ctx.res.openParams or {}
		ctx.res.openParams[childFn] = open
	end
	-- Whether the context gives the literal a parameter type its own signature lacks. When it does
	-- not, the literal's body under this context is the body its own check already reads.
	local paramsGiven = false
	for index = 1, paramCount do
		local written = store:vecAt(1, childSig, index)
		local given
		if override ~= nil then
			given = override[index]
		elseif contextual ~= nil then
			given = index <= contextualCount and contextual[index] or contextualVariadic
		end
		if calls.isImplicitAny(ctx, written) and given ~= nil and given ~= 0 then
			params[index] = given
			paramsGiven = true
		else
			params[index] = written
		end
	end
	-- A literal in a contextually typed position answers the callable the position promises.
	-- That includes the return type: a union of message classes is what the writer sees the
	-- closure returning, so the inferred shape's widened string discriminant must not be the
	-- answer compared at the call. A written `---@return` is the literal's own contract and wins.
	---@type integer[]?
	local contextualReturns
	local contextualCallable = callableOf(ctx, paramType)
	-- A return the context leaves to an unbound pack (`fun(): R...`) is the body's to decide: the
	-- call binds the pack from what the literal returns, so every value counts and a body that
	-- returns nothing answers an empty pack rather than a nil.
	local packReturn = false
	if contextualCallable ~= 0 and store:hasFlag(contextualCallable, FLAG.SPREAD) then
		local contextualCount = store:vecCount(2, contextualCallable)
		packReturn = contextualCount > 0 and store:isPackVariable(store:vecAt(2, contextualCallable, contextualCount))
	end
	if contextualCallable ~= 0 and not packReturn and childRecord ~= nil and columns.annotationReturnCount(childRecord) == 0 then
		local contextualCount = store:vecCount(2, contextualCallable)
		if contextualCount > 0 then
			local first = store:vecAt(2, contextualCallable, 1)
			local firstKind = store:kindOf(first)
			if firstKind ~= KIND.any and firstKind ~= KIND.unknown and firstKind ~= KIND.error then
				contextualReturns = {}
				for index = 1, contextualCount do
					contextualReturns[index] = store:vecAt(2, contextualCallable, index)
				end
			end
		end
	end
	-- The body answers for the promised return the way it does for a written `---@return`: each
	-- `return` is checked with the parameters the context gives, where it is written.
	-- A function statement (`function C.f()`) declares its member: what the member holds was read
	-- from this very body unless it is annotated, so the two types are compared as a whole.
	local isStatement = ctx.tree ~= nil and ctx.tree:is(ir.c[closureInstr], ast.FLAG.FUNCTION_STATEMENT)
	local isChecked = signatureOverride == nil and contextualReturns ~= nil and not isStatement
		and not hasGeneric(store, contextualReturns[1], 0)
		and not learnsReturn(ctx, pattern or 0, names)
		and store:kindOf(contextualReturns[1]) ~= KIND.void
	if isChecked then
		signatureOverride = store:fn(params, contextualReturns, {
			isVariadic = store:hasFlag(childSig, FLAG.VARIADIC),
			isSpread = store:hasFlag(contextualCallable, FLAG.SPREAD),
			variadic = store:wordAt(childSig, 3),
		})
	end
	if deferChild == "unlessGiven" then
		-- Nothing to learn from the body under this context: no parameter the context types, and
		-- no promised return the body's inferred one has to be held to.
		deferChild = not paramsGiven and signatureOverride == nil and contextualReturns == nil
	end
	if deferChild then
		recordChildContext(ctx, childFn, params, signatureOverride)
		-- The argument still carries the literal's written signature, but with the contextual
		-- parameters the callee promised; the body's inferred return is left to the child's own
		-- check. Callers that can read a result from it are the ones that did not take this path.
		if childSig == 0 then return store:anyType() end
		---@type integer[]
		local returns = {}
		-- The context answers the literal's return only when the literal's own inferred return
		-- fits it. A literal body that returns the wrong shape keeps its own return so the
		-- argument check reports the same mismatch the eager path reports.
		local promisedReturns = contextualReturns
		local useContextual = promisedReturns ~= nil
		if promisedReturns ~= nil and not isChecked then
			local writtenCount = store:vecCount(2, childSig)
			for index = 1, #promisedReturns do
				local want = promisedReturns[index]
				local have = index <= writtenCount and store:vecAt(2, childSig, index) or 0
				if have ~= 0 and not store:isAssignable(have, want) then
					-- A freshly built table shape is what contextual typing is for: its inferred
					-- object (or union of objects) narrows to the promised message class, so the
					-- context answers it. A scalar promise that the body contradicts keeps the
					-- body's return so the call reports the mismatch the eager path reports.
					local haveKind = store:kindOf(have)
					local structured = haveKind == KIND.object or haveKind == KIND.class or haveKind == KIND.array
					if not structured and haveKind == KIND.union then
						for memberIndex = 1, store:vecCount(1, have) do
							local memberKind = store:kindOf(store:vecAt(1, have, memberIndex))
							if memberKind == KIND.object or memberKind == KIND.class or memberKind == KIND.array then
								structured = true
								break
							end
						end
					end
					if not structured then
						useContextual = false
						break
					end
				end
			end
		end
		if useContextual and promisedReturns ~= nil then
			for index = 1, #promisedReturns do returns[index] = promisedReturns[index] end
		else
			local returnCount = store:vecCount(2, childSig)
			for index = 1, returnCount do returns[index] = store:vecAt(2, childSig, index) end
		end
		local options = {
			isVariadic = store:hasFlag(childSig, FLAG.VARIADIC),
			isSpread = store:hasFlag(childSig, FLAG.SPREAD),
			method = store:hasFlag(childSig, FLAG.METHOD),
			receiver = store:hasFlag(childSig, FLAG.RECEIVER),
			implicitSelf = store:hasFlag(childSig, FLAG.IMPLICIT_SELF),
			async = store:hasFlag(childSig, FLAG.ASYNC),
			deprecated = store:hasFlag(childSig, FLAG.DEPRECATED),
			nodiscard = store:hasFlag(childSig, FLAG.NODISCARD),
			variadic = store:wordAt(childSig, 3)
		}
		return store:fn(params, returns, options)
	end
	local depth = ctx.depth + 1
	-- Recursion guard: past the context chain depth the declared signature answers. Memoisation
	-- below is what keeps repeated visits to the same literal cheap; this only stops a mapping
	-- cycle from nesting without bound.
	if depth > MAX_INLINE_DEPTH then
		return childSig ~= 0 and childSig or store:anyType()
	end
	-- An inline literal's answer is a function of its node and the contextual parameter types.
	-- Memoise it on that key for this body check: a loop that transfers the same call again, or
	-- the same closure reached through another query, reuses the child instead of re-executing
	-- its body. The tuple id is interned in the store, so equal parameter lists share a key.
	local node = ir.c[closureInstr]
	-- The memo lives on the top-level body check: a literal reached again from another child
	-- context of the same check is the same answer, so it is not executed again. Contexts are
	-- pooled per depth, so a hit across siblings is what makes repeated contexts linear.
	local root = ctx
	while root.parent ~= nil do root = root.parent end
	local tuple = 0
	if node ~= 0 then
		for index = 1, #params do
			tuple = bit.bxor(bit.lshift(tuple, 5) + params[index], params[index])
		end
		if signatureOverride ~= nil and signatureOverride ~= 0 then
			tuple = bit.bxor(bit.lshift(tuple, 5) + signatureOverride, signatureOverride)
		end
		if noescape then tuple = bit.bxor(bit.lshift(tuple, 5) + 1, 1) end
		tuple = bit.band(tuple, 0x7FFFFFFF)
	end
	local child
	---@type integer?
	local slot
	if node ~= 0 then
		slot = inlineMemoSlot(root, node, tuple, params, false)
		if slot ~= nil then
			local index = assert(root.inlineValues)[slot]
			local children = root.inlineChildren
			if index ~= 0 and children ~= nil then child = children[index] end
		end
	end
	if child == nil then
		local children = ctx.res.children --[[@as lye.check.Result[] ]]
		local before = #children
		child = ctx.checkChild(ctx, closureInstr, childFn, params, signatureOverride, noescape)
		if node ~= 0 then
			slot = inlineMemoSlot(root, node, tuple, params, true)
			local checked = root.inlineChildren
			if checked == nil then
				checked = {}
				root.inlineChildren = checked
			end
			local index = #checked + 1
			checked[index] = child
			local inlineValues = root.inlineValues --[[@as ffi.array<ffi.int32_t>]]
			inlineValues[slot --[[@as integer]] ] = index
			-- One result per literal in this parent: a re-check replaces the child the earlier
			-- visit left instead of appending a second copy of the same body's findings.
			local childAt = ctx.inlineChildAt
			if childAt == nil then
				childAt = {}
				ctx.inlineChildAt = childAt
			end
			local at = childAt[node]
			if at ~= nil and children[at] ~= nil then
				if #children > before then children[#children] = nil end
				children[at] = child
			elseif #children > before then
				childAt[node] = #children
			end
		end
	end
	---@type integer[]
	local returns = {}
	local count = child.returnCount
	local childReturns = child.returnTypes --[[@as integer[] ]]
	if isChecked and contextualReturns ~= nil then
		return store:fn(params, contextualReturns, {
			isVariadic = childRecord ~= nil and childRecord.isVararg,
			isSpread = store:hasFlag(contextualCallable, FLAG.SPREAD),
			variadic = store:wordAt(childSig, 3),
		})
	elseif contextualReturns ~= nil then
		count = #contextualReturns
	elseif count == -1 then
		local fixed = #childReturns
		for index = 1, fixed do returns[index] = childReturns[index] end
		return store:fn(params, returns, { isSpread = true, isVariadic = true, variadic = returns[fixed] or store:anyType() })
	end
	for index = 1, count do returns[index] = childReturns[index] end
	if #returns == 0 then
		-- A body with no reachable return and no reachable fall-off leaves only by raising or
		-- looping forever: the result is `never`, not the nil a bare body hands back. The
		-- skeleton's written-return count cannot see a return made unreachable by a guard the
		-- flow proved dead inside an unconditional loop, so the body's own reachability wins.
		local raiseOnly
		if child.implicitReturn ~= nil then
			raiseOnly = child.returnCount == 0 and child.implicitReturn == false
		else
			raiseOnly = childRecord ~= nil and columns.returnCount(childRecord) == 0 and childRecord.fallsOffEnd == false
		end
		if raiseOnly then
			returns[1] = store:neverType()
		elseif not packReturn then
			returns[1] = store:nilType()
		end
	end
	if childRecord and childRecord.isVararg then
		return store:fn(params, returns, { isVariadic = true, isSpread = true, variadic = returns[#returns] })
	end
	return store:fn(params, returns)
end

--- Type a function literal against a declared callable and answer the contextual function type.
--- Used where a literal is assigned to a field or local, or returned from a function whose
--- `---@return` names a callable: its parameters and return list come from the declaration.
---@param ctx lye.check.Context
---@param closureInstr integer
---@param wanted integer
---@param pattern integer? the type the callee writes for the literal, when it is part of an argument
---@param names table<string, boolean>? the generics the call binds
---@return integer
function calls.contextualInline(ctx, closureInstr, wanted, pattern, names)
	if closureInstr == 0 or wanted == 0 then return 0 end
	if callableOf(ctx, wanted) == 0 then return 0 end
	-- A literal whose parameters the declaration does not change (`function Parser:get()` assigned
	-- to the class's own method field) is the body its own check reads: checking it again inside
	-- the enclosing body cost every module-level edit a second check of every method.
	return typeInline(ctx, closureInstr, 0, wanted, nil, nil, "unlessGiven", pattern, names)
end

---@type fun(ctx: lye.check.Context, node: integer, held: integer, wanted: integer, pattern: integer, names: table<string, boolean>?): integer
local contextualShape

--- The slot a table or function literal was built in, or 0. A statement's temporaries stay live
--- until it ends, so the slot still holds the literal when the call around it is typed.
---@param ctx lye.check.Context
---@param node integer
---@return integer slot
---@return integer instruction
local function literalSlot(ctx, node)
	local ir = ctx.ir
	local index = node - ir.nodeFirst
	local instruction = index >= 0 and index < ir.nodeCount and ir.instrOfNode[index] or 0
	if instruction == 0 or (ir.op[instruction] ~= ops.OP_NEWTABLE and ir.op[instruction] ~= ops.OP_CLOSURE) then
		return 0, 0
	end
	return ir.dst[instruction], instruction
end

--- The type one written value takes where `wanted` is expected: a function literal the callable
--- it is written for, a table literal its shape with every literal inside it contextualized.
---@param ctx lye.check.Context
---@param node integer
---@param held integer
---@param wanted integer
---@param pattern integer the type the callee writes there, 0 outside of a call
---@param names table<string, boolean>? the generics the call binds
---@return integer type `held` when the context says nothing about the value
local function contextualValue(ctx, node, held, wanted, pattern, names)
	local store = ctx.store
	if wanted == 0 then return held end
	if (ctx.tree --[[@as lye.Tree]]):kind(node) == ast.KIND["function"] then
		local _, closure = literalSlot(ctx, node)
		local contextual = calls.contextualInline(ctx, closure, wanted, pattern, names)
		return contextual ~= 0 and contextual or held
	end
	if (ctx.tree --[[@as lye.Tree]]):fieldCount(node) > 0 then
		return contextualShape(ctx, node, held, wanted, pattern, names)
	end
	-- An empty literal written into a declared map/array/table field takes that field's type
	-- instead of keeping an empty shape that would union with it.
	local present = store:containsNil(wanted) and store:nonNil(wanted) or wanted
	local kind = store:kindOf(store:unalias(present))
	if kind == KIND.object or kind == KIND.array or kind == KIND.class or kind == KIND.table then return present end
	return held
end

--- What a target expects at a position of a list: its tuple's field, or its element.
---@param ctx lye.check.Context
---@param target integer
---@param position integer
---@return integer
local function wantedPosition(ctx, target, position)
	local store = ctx.store
	if store:kindOf(target) == KIND.array then return store:aOf(target) end
	local field = store:fieldOf(target, tostring(position))
	if field ~= nil and field ~= 0 then return field end
	local signature = store:indexOf(target)
	local keyType = signature and store:indexKeyTypeOf(target, signature) or nil
	if signature and keyType and store:isAssignable(types.INTEGER, keyType) then return signature.type end
	return 0
end

--- The type of a table literal written where `wanted` is expected, with the function and table
--- literals inside it, at any depth, typed by the fields they are written for.
---@param ctx lye.check.Context
---@param node integer
---@param held integer
---@param wanted integer
---@param pattern integer
---@param names table<string, boolean>?
---@return integer type `held` when nothing in the literal took a type from the context
contextualShape = function(ctx, node, held, wanted, pattern, names)
	local store = ctx.store
	local target = store:containsNil(wanted) and (store:nonNil(wanted) or 0) or wanted
	target = target ~= 0 and store:unalias(target) or 0
	if target == 0 or held == 0 then return held end
	local targetKind = store:kindOf(target)
	if targetKind ~= KIND.class and targetKind ~= KIND.object and targetKind ~= KIND.array
		and targetKind ~= KIND.intersection then return held end
	-- A literal written with a cast (`{ ... } --[[@as T]]`) is a `T` whatever it was written for.
	local heldKind = store:kindOf(held)
	if heldKind ~= KIND.object and heldKind ~= KIND.array and heldKind ~= KIND.table then return held end
	pattern = names ~= nil and pattern ~= 0 and store:unalias(store:nonNil(pattern) or pattern) or 0
	local tree = ctx.tree --[[@as lye.Tree]]
	local shape, position = held, 0
	-- The elements of a list, as long as each is a literal whose own type is known.
	---@type integer[]?
	local elements = heldKind == KIND.array and {} or nil
	local isListChanged = false
	for index = 1, tree:fieldCount(node) do
		local valueNode = tree:fieldValue(node, index) --[[@as integer]]
		local valueKind = tree:kind(valueNode)
		local name = tree:fieldName(node, index)
		local isLiteral = valueKind == ast.KIND["function"] or valueKind == ast.KIND.table
		local isPosition = name == nil and tree:fieldKey(node, index) == nil
		if isPosition then position = position + 1 end
		if not isLiteral then
			if isPosition then elements = nil end
		elseif name ~= nil then
			local fieldType = ctx.fieldOfName(ctx, target, name)
			local before = store:fieldOf(shape, name) or 0
			local after = contextualValue(ctx, valueNode, before, fieldType,
				pattern ~= 0 and store:fieldOf(pattern, name) or 0, names)
			if after ~= 0 and after ~= before then shape = store:withField(shape, store:nameId(name), after) end
		elseif isPosition then
			local slot = literalSlot(ctx, valueNode)
			local before = slot ~= 0 and ctx.cur[slot] or 0
			local after = contextualValue(ctx, valueNode, before, wantedPosition(ctx, target, position),
				pattern ~= 0 and wantedPosition(ctx, pattern, position) or 0, names)
			if after ~= before then
				isListChanged = true
				if store:kindOf(shape) == KIND.object and store:fieldOf(shape, tostring(position)) ~= nil then
					shape = store:withField(shape, store:nameId(tostring(position)), after)
				end
			end
			if after == 0 then elements = nil end
			if elements ~= nil then elements[position] = store:widenLiterals(after) end
		end
	end
	if isListChanged and elements ~= nil and position > 0 then return store:array(store:union(elements)) end
	return shape
end

--- Contextualize the function literals a table constructor writes, at any depth, where the table
--- is expected to be a declared class or shape. A callback field (`onClick = function() ... end`)
--- otherwise keeps its widened inferred return and fails the field's callable declaration.
---@param ctx lye.check.Context
---@param slot integer
---@param node integer
---@param wanted integer?
---@param pattern integer? the type the callee writes for the argument
---@param names table<string, boolean>? the generics the call binds
---@return integer tableType 0 when no field was contextualized
function calls.contextualizeTable(ctx, slot, node, wanted, pattern, names)
	if node == 0 or ctx.tree == nil or ctx.tree:kind(node) ~= ast.KIND.table then return 0 end
	if wanted == nil or wanted == 0 or ctx.fieldOfName == nil then return 0 end
	local held = ctx.cur[slot]
	local shape = contextualShape(ctx, node, held, wanted, pattern or 0, names)
	if shape == held then return 0 end
	ctx.cur[slot] = shape
	return shape
end

--- Clear any result-row correlation attached to one destination register before it is written.
---@param ctx lye.check.Context
---@param slot integer
local function clearResultCorrelation(ctx, slot)
	local group = ctx.corrGroup and ctx.corrGroup[slot]
	if group ~= nil then
		for member in pairs(group.position) do ctx.corrGroup[member] = nil end
	end
end

--- The protected call's answers: the success value and, on the failure edge, whatever the
--- program raised. Cached per success type, which is the row source's identity.
---@param ctx lye.check.Context
---@param success integer
---@return integer[][]
---@return integer[]
local function protectedRows(ctx, success)
	local ws = ctx.ws
	local cache = ws.protectedRows
	if cache == nil then
		cache = {}
		ws.protectedRows = cache
	end
	local held = cache[success]
	if held ~= nil then return held.rows, held.scoped end
	local store = ctx.store
	local rows = { { store:booleanLiteral(true), success }, { store:booleanLiteral(false), store:anyType() } }
	-- Only the failure answer is the region's: the success value is the position-wise base.
	local scoped = { 0, 1 }
	cache[success] = { rows = rows, scoped = scoped }
	return rows, scoped
end

--- Attach a call's answer rows to the registers it wrote. A group is flow-insensitive (side
--- tables keyed by slot); only the env values a fact writes are per-edge.
---@param ctx lye.check.Context
---@param dst integer first result register
---@param count integer results written
---@param rows integer[][]? answers, position-wise
---@param scoped integer[]? 1 per row visible only in its edge's region
---@param declared integer? positions in `rows` a written `---@return` governs
---@return nil
local function attachResultGroup(ctx, dst, count, rows, scoped, declared)
	if rows == nil or #rows < 2 then return end
	local used = (ctx.corrGroupUsed or 0) + 1
	ctx.corrGroupUsed = used
	local list = ctx.corrGroupList
	if list == nil then list = {}; ctx.corrGroupList = list end
	local group = list[used]
	if group == nil then
		group = { slots = {}, position = {}, rows = {}, base = {}, scoped = {}, declared = {} }
		list[used] = group
	else
		for member in pairs(group.position) do group.position[member] = nil end
		for index = 1, #group.slots do group.slots[index] = nil end
		for index = 1, #group.rows do group.rows[index] = nil end
		for index = 1, #group.base do group.base[index] = nil end
		for index = 1, #group.scoped do group.scoped[index] = nil end
		for index = 1, #group.declared do group.declared[index] = nil end
	end
	local store = ctx.store
	for position = 1, count do
		local slot = dst + position - 1
		group.slots[position] = slot
		group.position[slot] = position
		group.base[position] = ctx.cur[slot]
		group.declared[position] = declared ~= nil and position <= declared and 1 or 0
		ctx.corrGroup[slot] = group
	end
	for rowIndex = 1, #rows do
		local row = rows[rowIndex]
		-- A source that names its answers positionally may stop before the call's last result
		-- (`pcall` names two): a further position is the unconstrained value it hands back.
		for position = #row + 1, count do row[position] = store:anyType() end
		group.rows[rowIndex] = row
		group.scoped[rowIndex] = scoped ~= nil and scoped[rowIndex] or 0
	end
end

--- Clear the per-slot facts a call's destination register may still carry. A result is a new
--- value: the origin or field of the temporary the allocator reused for it is not evidence
--- about what the call returned.
---@param ctx lye.check.Context
---@param slot integer
---@return nil
local function clearResultSlot(ctx, slot)
	clearResultCorrelation(ctx, slot)
	if ctx.pairFlow ~= nil then ctx.pairFlow[slot] = nil end
	ctx.nameSlot[slot] = 0
	ctx.nameOwner[slot] = 0
	ctx.nameField[slot] = 0
	ctx.implicit[slot] = 0
	ctx.localObject[slot] = 0
	ctx.localOrigin[slot] = 0
	ctx.metatable[slot] = 0
	ctx.isTypeCall[slot] = 0
	ctx.optionalSlot[slot] = 0
	ctx.initialized[slot] = 0
	ctx.explicitUnknown[slot] = 0
end

---@param ctx lye.check.Context
---@param dst integer
---@param count integer
---@param value integer? one result, written to every position when `values` is absent
---@param values integer[]? one result type per position
---@return nil
local function writeResults(ctx, dst, count, value, values)
	local cur = ctx.cur
	for index = 0, count - 1 do
		clearResultSlot(ctx, dst + index)
		cur[dst + index] = values and values[index + 1] or value
	end
end
calls.writeResults = writeResults

--- The `ffi` functions whose calls the checker hooks, in probe order.
local FFI_PROBE_NAMES = sigFfi.callOrder
local FFI_PROBE_COUNT = #FFI_PROBE_NAMES

--- The dialect call a written callee (`ffi.typeof`) names, or nil. The set lives in the FFI
--- plugin, so the checker and soft evaluation recognise exactly the same calls.
---@param written string?
---@return string?
local function ffiCallName(written)
	if written == nil then return nil end
	local field = written:match("^ffi%.([%a_][%w_]*)$")
	if not field or not sig.ffiCallName(field) then return nil end
	return written
end

---@class lye.check.FfiProbe
---@field ids integer[] kernel id of each `FFI_PROBE_NAMES` field, 0 when absent
---@field generation integer signature workspace revision the ids were resolved from
---@field holder lye.types.Holder the global-store rewrite holder, dropped before a new one

--- The ffi probe resolved once per signature workspace. The ids are compaction holders: the
--- kernel rewrites them in place when it renumbers the global store.
---@type table<lye.sig.Workspace, lye.check.FfiProbe>
local ffiProbes = setmetatable({}, { __mode = "k" })

---@param ctx lye.check.Context
---@return lye.check.FfiProbe?
local function ffiProbe(ctx)
	local ws = ctx.ws
	local probe = ffiProbes[ws]
	if probe ~= nil and probe.generation == ws.revision then return probe end
	local module = sigModule.moduleType(ws, ctx.file, "ffi")
	if module == 0 then return nil end
	local store = ctx.store
	---@type integer[]
	local ids = {}
	for index = 1, FFI_PROBE_COUNT do
		ids[index] = store:fieldOf(module, FFI_PROBE_NAMES[index] --[[@as string]]) or 0
	end
	-- The holder is a GC root in the global store. Replacing the probe without releasing it
	-- left one holder (and its array) behind per re-resolution, i.e. per body and per edit.
	if probe ~= nil and probe.holder ~= nil then types.unregisterHolder(probe.holder) end
	probe = { ids = ids, generation = ws.revision }
	probe.holder = types.registerHolder(ids, FFI_PROBE_COUNT)
	ffiProbes[ws] = probe
	return probe
end

--- The dialect call a callee *value* names, by the same probe the direct call uses. A protected
--- call forwards `ffi.load` itself, not a written `ffi.*(...)` noun, so its callee is matched by
--- the resolved function identity rather than by source text.
---@param ctx lye.check.Context
---@param calleeType integer
---@return string?
local function ffiCallNameOfValue(ctx, calleeType)
	if calleeType == 0 then return nil end
	local probe = ffiProbe(ctx)
	if probe == nil then return nil end
	local ids = probe.ids
		for index = 1, FFI_PROBE_COUNT do
			if ids[index] ~= 0 and ids[index] == calleeType then
				return "ffi." .. (FFI_PROBE_NAMES[index] --[[@as string]])
			end
		end
	return nil
end

---@param ctx lye.check.Context
---@param declaration integer
---@return integer slot
local function localSlotOf(ctx, declaration)
	local ir = ctx.ir
	if declaration == 0 then return 0 end
	for slot = 1, ir.slotCount do
		if ir.slots[slot].decl == declaration then return slot end
	end
	return 0
end

--- The upvalue index a declaration is captured as, or 0.
---@param ctx lye.check.Context
---@param declaration integer
---@return integer
local function upvalueOf(ctx, declaration)
	local ir = ctx.ir
	for up = 1, ir.upvalueCount do
		if ir.upvalues[up].decl == declaration then return up end
	end
	return 0
end

--- The field a literal key names, for an index node.
---@param ctx lye.check.Context
---@param node integer
---@return integer
local function fieldOfNode(ctx, node)
	local tree = ctx.tree --[[@as lye.Tree]]
	local field = tree:fieldId(node)
	-- Tree ids are cold-equal but edit-dependent; the field-ref slots this is compared with carry
	-- the process-global id.
			if field ~= 0 then return require("lye-lower.names").id(tree:string(field) --[[@as string]]) end
	local key = tree:slot(node, ast.COLUMN.c)
	if key == 0 or tree:kind(key) ~= ast.KIND.string then return 0 end
	local text = tree:value(key)
	if type(text) ~= "string" then return 0 end
	return require("lye-lower.names").id(text)
end

--- The local a name or one-field path is read from, and the field-ref slot a field path owns.
--- Only the first field of a deeper path is named: that is what makes the path readable, and
--- the field-ref table carries the narrowing to later reads of it.
---@param ctx lye.check.Context
---@param node integer
---@return integer slot the local slot, or the upvalue index when `up` is true
---@return integer field the field-ref slot, 0 for a bare name
---@return integer fieldId the field name id, 0 for a bare name
---@return boolean up whether `slot` is an upvalue index
local function subjectOf(ctx, node)
	local tree = ctx.tree
	if not tree then return 0, 0, 0, false end
	local nodeKind = tree:kind(node)
	local root, fieldId = node, 0
	if nodeKind == ast.KIND.index then
		fieldId = fieldOfNode(ctx, node)
		if fieldId == 0 then return 0, 0, 0, false end
		root = tree:slot(node, ast.COLUMN.a)
		while root ~= 0 and tree:kind(root) == ast.KIND.index do
			root = tree:slot(root, ast.COLUMN.a)
		end
		if root == 0 or tree:kind(root) ~= ast.KIND.prefix then return 0, 0, 0, false end
	elseif nodeKind ~= ast.KIND.prefix then
		return 0, 0, 0, false
	end
	local declaration = tree:bindingOf(root)
	if declaration == 0 then return 0, 0, 0, false end
	local slot = localSlotOf(ctx, declaration)
	local up = false
	if slot == 0 then
		slot = upvalueOf(ctx, declaration)
		if slot == 0 then return 0, 0, 0, false end
		up = true
	end
	if fieldId == 0 then return slot, 0, 0, up end
	-- A field path is narrowed through its field-ref pseudo slot. A body path chains from the
	-- local's slot; an upvalue path is one chain for every capture, so the record must also name
	-- this upvalue and carry the capture flag or a same-named field of another capture answers.
	local pseudo = up and ctx.upFieldHead or ctx.fieldRefStart[slot]
	while pseudo ~= 0 do
		local record = ctx.ir.slots[pseudo]
		local owned = up and record.fieldBase == slot and record.flags & ops.SLOT_FIELDUP ~= 0 or not up and record.flags & ops.SLOT_FIELDUP == 0
		if record.fieldName == fieldId and owned then return slot, pseudo, fieldId, up end
		pseudo = ctx.fieldRefNext[pseudo]
	end
	return slot, 0, fieldId, up
end

--- The type a subject currently holds.
---@param ctx lye.check.Context
---@param slot integer
---@param field integer
---@param fieldId integer
---@param up boolean
---@return integer
local function subjectType(ctx, slot, field, fieldId, up)
	if field ~= 0 then
		local held = ctx.cur[field]
		if held ~= 0 then return held end
	end
	local current
	if up then
		current = ctx.upCur[slot]
		if current == 0 then current = ctx.upTypes[slot] end
	else
		current = ctx.cur[slot]
	end
	if current == 0 then return 0 end
	if fieldId ~= 0 then
		local held = facts.fieldType(ctx, current, fieldId)
		if held ~= 0 then return held end
	end
	return current
end

--- Write a narrowed type back to the subject's home slot, and to the field-ref slot when it has one.
---@param ctx lye.check.Context
---@param slot integer
---@param field integer
---@param up boolean
---@param narrowed integer
---@return nil
local function storeSubject(ctx, slot, field, up, narrowed)
	-- A field path proves something about the field, not about the table that holds it.
	if field ~= 0 then
		ctx.cur[field] = narrowed
		return
	end
	if up then
		ctx.upCur[slot] = narrowed
	else
		ctx.cur[slot] = narrowed
	end
end

--- Narrow a name or one-field path by a truth value, or by the nil split.
---@param ctx lye.check.Context
---@param node integer
---@param kind integer 1 truthy, 2 falsy, 3 nonnil, 4 nil, 5 excludes the type
---@param typeId integer used by kind 5
---@return nil
local function narrowSubject(ctx, node, kind, typeId)
	local slot, field, fieldId, up = subjectOf(ctx, node)
	if slot == 0 then return end
	-- A field path with no field-ref slot has nowhere to record the narrowing. Writing the
	-- field's type over the base slot would make every later read of the table its field
	-- (`test.truthy(plan.clone)` turned `plan` into the clone shape).
	if fieldId ~= 0 and field == 0 then return end
	local store = ctx.store
	local current = subjectType(ctx, slot, field, fieldId, up)
	if current == 0 then return end
	local narrowed
	if kind == 1 then
		narrowed = store:narrowTruthy(current)
	elseif kind == 2 then
		narrowed = store:narrowFalsy(current)
	elseif kind == 3 then
		narrowed = store:nonNil(current)
	elseif kind == 4 then
		narrowed = store:onlyNil(current)
	elseif kind == 5 then
		if store:kindOf(typeId) == KIND.stringLiteral then
			narrowed = store:removeByTypeName(current, store:nameId(store:textOf(typeId) or "")) or current
		else
			narrowed = store:excludeType(current, typeId) or current
		end
	elseif kind == 6 then
		narrowed = store:intersect(current, typeId)
	else
		narrowed = store:excludeType(current, typeId) or current
	end
	if narrowed == nil then return end
	storeSubject(ctx, slot, field, up, narrowed)
end

--- LuaJIT passes a C struct value where a pointer to it is expected: `t[0]` of a
--- `struct termios[1]` is accepted by `clock_gettime(..., struct termios *)`. A cdef struct class
--- value is therefore assignable to `ffi.ptr<T>` for its own T, and any C data value is a
--- pointer its own storage when the pointee is the generic `ffi.cdata*`.
---@param store lye.types.Store
---@param have integer
---@param wanted integer
---@return boolean
local function ffiPointerAccepts(store, have, wanted)
	if have == 0 or wanted == 0 then return false end
	if store:kindOf(wanted) ~= KIND.class or store:textOf(wanted) ~= "ffi.ptr" then return false end
	if store:vecCount(1, wanted) < 1 then return false end
	local target = store:vecAt(1, wanted, 1)
	if target == 0 then return false end
	if store:kindOf(have) ~= KIND.class then return false end
	if have == target then return true end
	local targetName = store:textOf(target)
	if targetName == "ffi.cdata" or targetName == "ffi.cdata*" then
		return store:isAssignable(have, target)
	end
	return false
end

--- The slot a predicate's argument names, and the argument position it sits at. A `:` call puts
--- its receiver at position 1, so a predicate written against the declared parameters shifts up;
--- the register it reads is a temporary, whose local origin is the name the predicate proves.
--- Whether a constructor's written positions fit a tuple-shaped target (`{ 1: T, 2: U }`).
--- The positions are recorded by `transferTableElem` in the body's flat pool, keyed by the
--- constructor's root slot; a temporary that copies one root reads that root's positions.
---@param ctx lye.check.Context
---@param valueSlot integer
---@param target integer
---@return boolean
function calls.tupleFits(ctx, valueSlot, target)
	if valueSlot == 0 then return false end
	local store = ctx.store
	if store:kindOf(target) ~= KIND.object or store:indexOf(target) ~= nil then return false end
	local arity = store:fieldCount(target)
	if arity == 0 then return false end
	local root = ctx.localOrigin[valueSlot]
	if root == 0 then root = valueSlot end
	local count = ctx.tuplePosCount[root]
	if count == 0 or count ~= arity then return false end
	local start = ctx.tuplePosStart[root]
	local pool = ctx.tuplePosPool
	-- A tuple's fields are named `1`..`n`; insertion order is not numeric order, so the field a
	-- position compares against is looked up by the name the position would write.
	for index = 1, arity do
		local field = store:fieldOf(target, tostring(index))
		if field == nil or field == 0 then return false end
		if not store:isAssignable(pool[start + index - 1], field) then return false end
	end
	return true
end

--- The constraint a function row's generic parameter declares, or 0.
---@param store lye.types.Store the store that minted `fn`
---@param fn integer
---@param name string
---@return integer
local function constraintOf(store, fn, name)
	local constraints = store:constraintsOf(fn)
	return constraints and constraints[name] or 0
end

--- A generic fixed by a container's type argument is invariant: it must name the constraint or
--- one of the constraint's declared parents, or satisfy a constraint that actually declares
--- members. The structural fallback is not enough for a memberless brand class like `ffi.byte`:
--- every C scalar would fit its empty shape.
---@param store lye.types.Store
---@param source integer
---@param target integer
---@param depth integer
---@return boolean
local function exactConstraintFits(store, source, target, depth)
	if store:equal(source, target) then return true end
	if store:kindOf(target) == KIND.union then
		for index = 1, store:vecCount(1, target) do
			if exactConstraintFits(store, source, store:vecAt(1, target, index), depth + 1) then return true end
		end
		return false
	end
	if depth <= 32 and store:kindOf(source) == KIND.class and store:kindOf(target) == KIND.class then
		if store:textOf(source) == store:textOf(target) then return true end
		local def = store:classDef(source)
		if def ~= nil then
			for index = 1, #def.parentIds do
				if exactConstraintFits(store, def.parentIds[index], target, depth + 1) then return true end
			end
		end
		if store:fieldCount(target) == 0 and store:indexOf(target) == nil then return false end
	end
	return unionFits(store, source, target, 0)
end

--- The constraint a generic variable in this body's signature declares, or 0.
---@param ctx lye.check.Context
---@param id integer
---@return integer
local function genericConstraint(ctx, id)
	local store = ctx.store
	if store:kindOf(id) ~= KIND.generic or ctx.signature == 0 then return 0 end
	local name = store:textOf(id)
	if not name then return 0 end
	return constraintOf(store, ctx.signature, name)
end

--- The first result of a callable, or `any` when the callee is not one the checker could type.
---@param store lye.types.Store
---@param held integer
---@return integer
local function firstResult(store, held)
	if held == 0 then return store:anyType() end
	local kind = store:kindOf(held)
	-- A callable that returns nothing hands back `nil` first; its result vector has no row 1.
	if kind == KIND.fn then
		return store:vecCount(2, held) > 0 and store:vecAt(2, held, 1) or store:nilType()
	end
	if kind == KIND.union then
		local members, count = {}, 0
		for index = 1, store:vecCount(1, held) do
			local member = store:vecAt(1, held, index)
			if store:kindOf(member) == KIND.fn then
				count = count + 1
				members[count] = store:vecCount(2, member) > 0 and store:vecAt(2, member, 1) or store:nilType()
			end
		end
		if count > 0 then return store:union(members, #(members)) end
	end
	return store:anyType()
end

--- The call signature a class's own `__call` method gives, with its receiver removed. The
--- kernel only reads the class binding's declared shape, while a method is a lazily inferred
--- field; a class you can call in Lua (`function C:__call(...)`) must be callable here too.
---@param ctx lye.check.Context
---@param callee integer
---@return integer
local function classCallMethod(ctx, callee)
	local store = ctx.store
	if store:kindOf(callee) ~= KIND.class then return 0 end
	local sourceFile, classIndex = sigFields.sourceOf(ctx.ws, callee, store)
	if sourceFile == 0 then return 0 end
	local method = sigFields.fieldOf(ctx.ws, sourceFile, classIndex, "__call")
	if method == 0 or store:kindOf(method) ~= KIND.fn then return 0 end
	local ws = ctx.ws
	local cache = ws.checkCallMethods
	if cache == nil then
		cache = {}
		ws.checkCallMethods = cache
	end
	local held = cache[callee]
	if held ~= nil and held.revision == ws.revision and held.method == method then
		return held.signature
	end
	local signature = store:stripReceiver(method, callee)
	cache[callee] = { revision = ws.revision, method = method, signature = signature }
	return signature
end

---@class lye.check.BuiltinProbe
---@field ids integer[] kernel id of each builtin, 0 when absent
---@field generation integer global store row count when the ids were resolved
---@field holder lye.types.Holder the global-store rewrite holder, dropped before a new one

--- Resolved once per signature workspace: a call is one of the builtins by the type it resolved
--- to, not by the text it was written under, so a local named `table`, `ipairs` or `pairs`
--- shadows the builtin instead of being mistaken for it.
---@type table<lye.sig.Workspace, table<lye.types.Store, lye.check.BuiltinProbe>>
local builtinProbes = setmetatable({}, { __mode = "k" })

--- Release the probe holders this workspace registered. The probes are weak-keyed, so dropping
--- the workspace alone lets their tables go, but a registered holder is a GC root in the global
--- store: it must be unregistered while the workspace still names it.
---@param ws lye.sig.Workspace
---@return nil
function calls.releaseWorkspace(ws)
	local probe = ffiProbes[ws]
	if probe ~= nil then
		if probe.holder ~= nil then types.unregisterHolder(probe.holder) end
		ffiProbes[ws] = nil
	end
	local perStore = builtinProbes[ws]
	if perStore ~= nil then
		for _, held in pairs(perStore) do
			if held.holder ~= nil then types.unregisterHolder(held.holder) end
		end
		builtinProbes[ws] = nil
	end
	pattern.releaseWorkspace(ws)
end

---@param ctx lye.check.Context
---@return lye.check.BuiltinProbe?
local function builtinProbe(ctx)
	local ws = ctx.ws
	local store = ctx.store
	local perStore = builtinProbes[ws]
	if perStore == nil then
		perStore = {}
		builtinProbes[ws] = perStore
	end
	local probe = perStore[store]
	if probe ~= nil and probe.generation == ws.revision then return probe end
	local globals = ws.prelude.globals
	---@type integer[]
	local ids = {
		globals ~= 0 and store:fieldOf(globals, "ipairs") or 0,
		globals ~= 0 and store:fieldOf(globals, "pairs") or 0,
		globals ~= 0 and store:fieldOf(globals, "select") or 0,
		globals ~= 0 and store:fieldOf(globals, "setmetatable") or 0
	}
	if probe ~= nil and probe.holder ~= nil then types.unregisterHolder(probe.holder) end
	probe = { ids = ids, generation = ws.revision }
	probe.holder = types.registerHolder(ids, BUILTIN_COUNT)
	perStore[store] = probe
	return probe
end

---@param ctx lye.check.Context
---@param slot integer
---@return lye.skeleton.Function?
local function slotFunctionRecord(ctx, slot)
	if slot == 0 then return nil end
	local file = ctx.ws.files[ctx.file]
	local functions = file and file.skeleton.functions
	if functions == nil then return nil end
	local at = slot
	for _ = 1, 8 do
		local fn = ctx.fnSlot[at]
		if fn ~= 0 then return functions[fn] end
		local up = ctx.localUp[at] or 0
		if up ~= 0 then
			local upFn = ctx.upFn[up] or 0
			if upFn ~= 0 then return functions[upFn] end
		end
		local origin = ctx.localOrigin[at]
		if origin == 0 or origin == at then break end
		at = origin
	end
	return nil
end

---@type table<table, lye.sig.FunctionAnnotation|false>
local recordAnnotationCache = setmetatable({}, { __mode = "k" })

---@param record lye.skeleton.Function?
---@return lye.sig.FunctionAnnotation?
local function recordFunctionAnnotations(record)
	if record == nil then return nil end
	local cached = recordAnnotationCache[record]
	if cached ~= nil then return cached or nil end
	local forwardText = columns.annotationForward(record)
	local moduleLoadName = columns.annotationModuleLoad(record)
	local nonnilName = columns.annotationNonnil(record)
	if forwardText == nil and moduleLoadName == nil and nonnilName == nil then
		recordAnnotationCache[record] = false
		return nil
	end
	local annotations = {
		forward = columns.resolveForward(record, forwardText),
		moduleLoad = moduleLoadName and columns.parameterPosition(record, moduleLoadName) or nil,
		nonnil = nonnilName and columns.parameterPosition(record, nonnilName) or nil,
	} --[[@as lye.sig.FunctionAnnotation]]
	recordAnnotationCache[record] = annotations
	return annotations
end

---@param ws lye.sig.Workspace
---@param callee integer
---@return lye.sig.FunctionAnnotation?
local function preludeAnnotation(ws, callee)
	local prelude = ws.prelude
	local annotations = prelude and prelude.annotations
	return annotations and annotations[callee] or nil
end

---@param ctx lye.check.Context
---@param slot integer
---@param typeId integer?
---@return integer?
local function moduleLoadOfSlot(ctx, slot, typeId)
	if slot ~= 0 then
		local record = slotFunctionRecord(ctx, slot)
		if record ~= nil then
			local name = columns.annotationModuleLoad(record)
			return name and columns.parameterPosition(record, name) or nil
		end
	end
	local id = typeId
	if id == 0 or id == nil then id = slot ~= 0 and ctx.cur[slot] or 0 end
	if id == nil or id == 0 then return nil end
	local annotation = preludeAnnotation(ctx.ws, id)
	return annotation and annotation.moduleLoad or nil
end

--- Type one CALL or CALLM.
---@param ctx lye.check.Context
---@param instruction integer
---@return integer
--- The type a spread call's extra result position gives, when the callee is a local function
--- whose signature can answer past its single held row. Zero otherwise.
---@param ctx lye.check.Context
---@param instruction integer
---@param position integer
---@return integer
local function forwardedResult(ctx, instruction, position)
	local sourceFile, sourceFn = diag.calleeSource(ctx, instruction)
		if sourceFile ~= nil and sourceFn ~= nil then
			local fileIndex = sourceFile
			local fnIndex = sourceFn
			local signature = sig.signatureOf(ctx.ws, fileIndex, fnIndex)
			local record = ctx.ws.files[fileIndex] and (ctx.ws.files[fileIndex] --[[@as lye.sig.File]]).skeleton.functions[fnIndex]
		if record ~= nil and columns.annotationReturnCount(record) > 0 and signature ~= 0 and position > ctx.store:vecCount(
			2,
			signature
		) and ctx.store:hasFlag(signature, FLAG.SPREAD) then
			-- A written spread return (`T...`, `any...`) has one held row. Positions past it are
			-- that row's type, which the call's spread fallback already takes; the structural
			-- answer for such a position is `any` and would shadow the type the spread promised.
			-- A body-inferred value list (`select`, a forwarded tail) has a real structural row
			-- at the position, so it is not short-circuited here.
			return 0
		end
			local held = sig.returnOf(ctx.ws, fileIndex, fnIndex, position)
		-- A body-inferred value list answers each position structurally: a forwarded tail whose
		-- callee returns fewer values ends in nil there, not in the last row repeated.
		if held ~= 0 then return held end
	end
	-- Without a signature source there is no structural answer: the positions past the held row
	-- stay unknown rather than being guessed from the name the call was written with.
	return 0
end

--- Resolve a declared indexed-access return's pattern against the written arguments: a generic
--- is the written argument that filled it, anything else is itself. Module level so `typeCall`
--- creates no closure (UCLO is not traced).
---@param store lye.types.Store
---@param chosen integer
---@param params integer
---@param argc integer
---@param finalTypes integer[]
---@param argTypes integer[]
---@param pattern integer?
---@return integer
local function actualFor(store, chosen, params, argc, finalTypes, argTypes, pattern)
	if pattern == 0 or pattern == nil then return 0 end
	if store:kindOf(pattern) ~= KIND.generic then return pattern end
	local name = store:textOf(pattern)
	if name == nil then return 0 end
	local limit = params < argc and params or argc
	for position = 1, limit do
		local param = store:vecAt(1, chosen, position)
		if store:kindOf(param) == KIND.generic and store:textOf(param) == name then
			return (finalTypes[position] --[[@as integer]]) ~= 0 and (finalTypes[position] --[[@as integer]]) or (argTypes[position] --[[@as integer]])
		end
	end
	return 0
end

--- The type a call's result is assigned into, when its syntactic parent names one. Assignment
--- to a typed local/parameter or declared field and a `return` under a declared result all
--- provide the expected type a return-only generic can be inferred from.
---@param ctx lye.check.Context
---@param instruction integer
---@return integer
local function expectedTypeAtCall(ctx, instruction)
	local tree, ir = ctx.tree, ctx.ir
	if tree == nil or ir == nil then return 0 end
	local node = ir.node[instruction]
	if node == 0 or tree:kind(node) ~= ast.KIND.call then return 0 end
	local parent = tree:parent(node)
	if parent == nil or parent == 0 then return 0 end
	local kind = tree:kind(parent)
	if kind == ast.KIND.localName then
		local nextAt = instruction + 1
		if nextAt <= ir.instrCount and ir.op[nextAt] == ops.OP_SETLOCAL then
			return ctx.declared[ir.a[nextAt]] or 0
		end
	elseif kind == ast.KIND.assignment then
		local nextAt = instruction + 1
		if nextAt <= ir.instrCount then
			local op = ir.op[nextAt]
			if op == ops.OP_SETLOCAL then
				return ctx.declared[ir.a[nextAt]] or 0
			elseif op == ops.OP_SETFIELD then
				local base = ctx.cur[ir.a[nextAt]]
				local name = ir.text[ir.b[nextAt]]
				if base ~= 0 and name ~= nil and ctx.fieldOfName ~= nil then
					local held = ctx.fieldOfName(ctx, base, name)
					if held ~= nil and held ~= 0 then return held end
				end
			end
		end
	elseif kind == ast.KIND.returnStmt then
		if ctx.signature ~= 0 then
			local position = 0
			local count = tree:childCount(parent)
			for index = 1, count do
				if tree:childAt(parent, index) == node then
					position = index
					break
				end
			end
			if position > 0 then
				local returns = ctx.store:vecCount(2, ctx.signature)
				if position <= returns then return ctx.store:vecAt(2, ctx.signature, position) end
			end
		end
	end
	return 0
end

--- Add one expected-type candidate, splitting a nullable union into nil and its non-nil part.
---@param store lye.types.Store
---@param candidates integer[]
---@param count integer
---@param id integer
---@return integer
local function addGenericCandidate(store, candidates, count, id)
	if id == 0 then return count end
	count = count + 1
	candidates[count] = id
	if store:containsNil(id) then
		local nonNil = store:nonNil(id)
		if nonNil ~= nil and nonNil ~= 0 and nonNil ~= id then
			count = count + 1
			candidates[count] = nonNil
		end
	end
	return count
end

--- Merge type-variable bindings inferred from the call's expected result type, keeping any
--- binding the arguments already fixed.
---@param ctx lye.check.Context
---@param chosen integer
---@param expected integer
---@param bindings table<string, integer>
---@param preserve table<string, boolean>
---@return nil
local function bindExpectedGenerics(ctx, chosen, expected, bindings, preserve)
	if expected == 0 then return end
	local store = ctx.store
	local nameIds = store:genericNamesOf(chosen)
	if nameIds == nil or store:vecCount(2, chosen) == 0 then return end
	local names = {}
	for index = 1, #nameIds do
		local text = store:nameTextOf(nameIds[index])
		if text then names[text] = true end
	end
	local pattern = store:vecAt(2, chosen, 1)
	if pattern == 0 then return end
	local candidates, count = {}, 0
	if store:kindOf(expected) == KIND.union then
		for index = 1, store:vecCount(1, expected) do
			count = addGenericCandidate(store, candidates, count, store:vecAt(1, expected, index))
		end
	else
		count = addGenericCandidate(store, candidates, count, expected)
	end
	for index = 1, count do
		local one = store:inferBindings(pattern, candidates[index] --[[@as integer]], names)
		local bound = false
		for name, value in pairs(one) do
			if (bindings[name] == nil or bindings[name] == 0) and value ~= nil and value ~= 0 then
				bindings[name] = value
				preserve[name] = true
				bound = true
			end
		end
		if bound then return end
	end
end

--- Fill generics the arguments and context did not bind from the callee's declared defaults,
--- falling back to `unknown`, so an unbound return-only variable never escapes the call.
---@param ctx lye.check.Context
---@param instruction integer
---@param chosen integer
---@param bindings table<string, integer>
---@param preserve table<string, boolean>
---@return nil
local function fillGenericDefaults(ctx, instruction, chosen, bindings, preserve)
	local store = ctx.store
	local nameIds = store:genericNamesOf(chosen)
	if nameIds == nil then return end
	local defaults
	local sourceFile, sourceFn = diag.calleeSource(ctx, instruction)
	if sourceFile ~= nil and sourceFn ~= nil then
		defaults = sig.genericDefaults(ctx.ws, sourceFile, sourceFn)
	end
	local ordered = {}
	for index = 1, #nameIds do
		local name = store:nameTextOf(nameIds[index])
		if name then ordered[#ordered + 1] = name end
	end
	for index = 1, #ordered do
		local name = ordered[index]
		if bindings[name] == nil or bindings[name] == 0 then
			local value = defaults and defaults[name] or nil
			if value ~= nil and value ~= 0 then
				if next(bindings) ~= nil then value = store:substitute(value, bindings) end
			else
				value = store:unknownType()
			end
			bindings[name] = value
			preserve[name] = true
		end
	end
	for index = 1, #ordered do
		local name = ordered[index]
		if preserve[name] and defaults and defaults[name] then
			bindings[name] = store:substitute(bindings[name], bindings)
		end
	end
end

--- Whether a signature is the implementation its overloads narrow: every overload has its
--- arity and each parameter of the signature is exactly the union of the overloads' parameters
--- there. Such a signature is the widened union of the call forms, so it is never itself one of
--- them. A main form wider than that (`assert(v: any)` beside `fun(v: nil): never`) is a call
--- form of its own.
---@param ctx lye.check.Context
---@param fn integer
---@param overloadCount integer
---@return boolean
local function widensOverloads(ctx, fn, overloadCount)
	local store = ctx.store
	if store:genericNamesOf(fn) ~= nil then return false end
	local params = store:vecCount(1, fn)
	for overIndex = 1, overloadCount do
		local candidate = store:vecAt(3, fn, overIndex)
		if candidate == 0 or store:vecCount(1, candidate) ~= params or store:genericNamesOf(candidate) ~= nil then
			return false
		end
	end
	local members = {}
	for index = 1, params do
		for overIndex = 1, overloadCount do
			members[overIndex] = store:vecAt(1, store:vecAt(3, fn, overIndex), index)
		end
		if not store:equal(store:union(members, overloadCount), store:vecAt(1, fn, index)) then return false end
	end
	return true
end

--- Whether a signature can take `argc` arguments.
---@param ctx lye.check.Context
---@param candidate integer
---@param argc integer
---@return boolean
local function acceptsArgCount(ctx, candidate, argc)
	local store = ctx.store
	local params = store:vecCount(1, candidate)
	local required = 0
	for paramIndex = 1, params do
		if not calls.isOptionalParam(ctx, store:vecAt(1, candidate, paramIndex)) then
			required = paramIndex
		end
	end
	return argc >= required and (argc <= params or store:hasFlag(candidate, FLAG.VARIADIC))
end

--- Whether an argument mismatch is a choice between signatures ("no overload matches") rather
--- than the one signature the call can be read through. With the written signature chosen, the
--- choice is among the overloads that take this many arguments; with an overload chosen, the
--- written signature is an alternative too when it takes this many. Module-level so the hot call
--- path creates no closure.
---@param ctx lye.check.Context
---@param signature integer
---@param chosen integer
---@param overloadCount integer
---@param argc integer
---@return boolean
function calls.overloadChoice(ctx, signature, chosen, overloadCount, argc)
	local store = ctx.store
	local plausible = 0
	for overIndex = 1, overloadCount do
		local candidate = store:vecAt(3, signature, overIndex)
		if candidate ~= 0 and acceptsArgCount(ctx, candidate, argc) then plausible = plausible + 1 end
	end
	if plausible > 1 then return true end
	return chosen ~= signature and acceptsArgCount(ctx, signature, argc)
end

--- Report that none of an overloaded callee's cases accepted the call. Returns true when a
--- finding was emitted.
---@param ctx lye.check.Context
---@param instruction integer
---@param signature integer
---@param overloadCount integer
---@return boolean
function calls.reportNoOverload(ctx, instruction, signature, overloadCount)
	local store = ctx.store
	local ir = ctx.ir
	local cases = {}
	local record = diag.calleeRecord(ctx, instruction)
	local recordCount = record ~= nil and columns.annotationOverloadCount(record) or 0
	if recordCount > 0 then
		for overIndex = 1, recordCount do
			cases[#cases + 1] = "`" .. columns.annotationOverload(record --[[@as lye.skeleton.Function]], overIndex) .. "`"
		end
	else
		for overIndex = 1, overloadCount do
			local candidate = store:vecAt(3, signature, overIndex)
			if candidate ~= 0 then cases[#cases + 1] = "`" .. store:display(candidate) .. "`" end
		end
	end
	if #cases == 0 then return false end
	local label = diag.calleeName(ctx, instruction)
	diag.emit(ctx, diag.CODE.type, ir.node[instruction], 10, label, diag.pushString(ctx, table.concat(cases, ", ")))
	return true
end

---@param store lye.types.Store
---@param fn integer
---@return boolean
local function firstReturnNever(store, fn)
	local count = store:vecCount(2, fn)
	return count > 0 and store:kindOf(store:vecAt(2, fn, 1)) == KIND.never
end

---@param store lye.types.Store
---@param id integer
---@return integer?
local function primitiveFamily(store, id)
	local kind = store:kindOf(id)
	if kind == KIND["nil"] or kind == KIND.void then return KIND["nil"] end
	if kind == KIND.boolean or kind == KIND.booleanLiteral or kind == KIND.bool then return KIND.boolean end
	if kind == KIND.number or kind == KIND.integer or kind == KIND.numberLiteral then return KIND.number end
	if kind == KIND.string or kind == KIND.stringLiteral then return KIND.string end
	if kind == KIND.thread then return kind end
	return nil
end

---@param store lye.types.Store
---@param left integer
---@param right integer
---@param depth integer
---@return boolean
local function disjointTypes(store, left, right, depth)
	if depth > 8 or left == 0 or right == 0 then return false end
	local leftKind, rightKind = store:kindOf(left), store:kindOf(right)
	if leftKind == KIND.never or rightKind == KIND.never then return true end
	if leftKind == KIND.union then
		for index = 1, store:vecCount(1, left) do
			if not disjointTypes(store, store:vecAt(1, left, index), right, depth + 1) then return false end
		end
		return true
	end
	if rightKind == KIND.union then
		for index = 1, store:vecCount(1, right) do
			if not disjointTypes(store, left, store:vecAt(1, right, index), depth + 1) then return false end
		end
		return true
	end
	local leftFamily, rightFamily = primitiveFamily(store, left), primitiveFamily(store, right)
	if leftFamily ~= nil and rightFamily ~= nil then return leftFamily ~= rightFamily end
	return false
end

---@param ctx lye.check.Context
---@param signature integer
---@param argc integer
---@param argTypes ffi.array<ffi.uint32_t>
---@param index integer
---@param candidate integer
---@param trial integer
---@return boolean
local function choosesCandidate(ctx, signature, argc, argTypes, index, candidate, trial)
	local saved = argTypes[index]
	argTypes[index] = trial
	local picked = choose(ctx, signature, argc, argTypes, 0, true)
	argTypes[index] = saved
	return picked == candidate
end

--- Subtract every never-candidate parameter whose type actually selects that candidate when
--- passed to the existing overload resolver. Returns whether any argument narrowed and whether
--- a partitioned argument has no remaining value.
---@param ctx lye.check.Context
---@param instruction integer
---@param argumentIndex integer
---@return integer
---@return integer
local function argumentFactsAt(ctx, instruction, argumentIndex)
	local ir = ctx.ir
	local word = ir.argFacts[instruction]
	if word == 0 then return 0, 0 end
	local start, length = calls.listOf(ctx, word)
	for offset = 0, length - 3, 3 do
		if ir.operands[start + offset] == argumentIndex then
			return ir.operands[start + offset + 1], ir.operands[start + offset + 2]
		end
	end
	return 0, 0
end

---@param ctx lye.check.Context
---@param instruction integer
---@param signature integer
---@param chosen integer
---@param argc integer
---@param argTypes ffi.array<ffi.uint32_t>
---@return boolean changed
---@return boolean dead
local function partitionNever(ctx, instruction, signature, chosen, argc, argTypes)
	local store = ctx.store
	if not store:hasFlag(chosen, FLAG.NEVER_CANDIDATE) or store:kindOf(signature) ~= KIND.fn then
		return false, false
	end
	---@type integer[]
	local neverCandidates = {}
	---@type integer[]
	local nonNeverOverloads = {}
	local neverCount, nonNeverCount = 0, 0
	local overloadCount = store:vecCount(3, signature)
	for index = 0, overloadCount do
		local candidate = index == 0 and signature or store:vecAt(3, signature, index)
		if candidate ~= 0 and store:kindOf(candidate) == KIND.fn then
			if firstReturnNever(store, candidate) then
				if neverCount >= 4 then return false, false end
				neverCount = neverCount + 1
				neverCandidates[neverCount] = candidate
			elseif index > 0 then
				nonNeverCount = nonNeverCount + 1
				nonNeverOverloads[nonNeverCount] = candidate
			end
		end
	end
	if neverCount == 0 then return false, false end
	local mainNever = firstReturnNever(store, signature)
	local allConcrete = true
	for index = 1, argc do
		local current = argTypes[index]
		if current == nil or current == 0 then
			allConcrete = false
			break
		end
		local kind = store:kindOf(current)
		if kind == KIND.any or kind == KIND.unknown or kind == KIND.error then
			allConcrete = false
			break
		end
	end
	local changed, dead, partitionable = false, false, false
	---@type integer[]
	local removed = {}
	local limit = argc < 4 and argc or 4
	for index = 1, limit do
		local current = argTypes[index]
		if current ~= nil and current ~= 0 and store:kindOf(current) ~= KIND.error then
			local removedCount = 0
			for candidateIndex = 1, neverCount do
				local candidate = assert(neverCandidates[candidateIndex])
				local param = 0
				if index <= store:vecCount(1, candidate) then
					param = store:vecAt(1, candidate, index)
				elseif store:hasFlag(candidate, FLAG.VARIADIC) then
					param = store:variadicOf(candidate)
				end
				if param ~= 0 then
					local paramKind = store:kindOf(param)
					if paramKind ~= KIND.any and paramKind ~= KIND.unknown and paramKind ~= KIND.error
						and not hasGeneric(store, param, 0) then
						partitionable = true
						if paramKind == KIND.union then
							for memberIndex = 1, store:vecCount(1, param) do
								---@type integer
								local member = store:vecAt(1, param, memberIndex)
								if choosesCandidate(ctx, signature, argc, argTypes, index, candidate, member) then
									removedCount = removedCount + 1
									removed[removedCount] = member
								end
							end
						elseif choosesCandidate(ctx, signature, argc, argTypes, index, candidate, param) then
							removedCount = removedCount + 1
							removed[removedCount] = param
						end
					end
				end
			end
			local unwanted = 0
			local after = current
			local falsyCovered = false
			if removedCount > 0 then
				unwanted = removedCount == 1 and removed[1] or store:union(removed, removedCount)
				local excluded = store:excludeType(current, unwanted)
				after = excluded ~= nil and excluded or store:neverType()
				local coversNil, coversFalse = false, false
				for removedIndex = 1, removedCount do
					local removedType = assert(removed[removedIndex])
					local removedKind = store:kindOf(removedType)
					if removedKind == KIND["nil"] then
						coversNil = true
					elseif removedKind == KIND.booleanLiteral
						and bit.band(store:flagsOf(removedType), FLAG.VALUE_TRUE) == 0 then
						coversFalse = true
					end
				end
				falsyCovered = coversNil and coversFalse
			end
			local keptByR2 = false
			if mainNever and nonNeverCount > 0 then
				---@type integer[]
				local keepTypes = {}
				local keepCount = 0
				local concrete = true
				for nonNeverIndex = 1, nonNeverCount do
					---@type integer
					local candidate = assert(nonNeverOverloads[nonNeverIndex])
					local param = 0
					if index <= store:vecCount(1, candidate) then
						param = store:vecAt(1, candidate, index)
					elseif store:hasFlag(candidate, FLAG.VARIADIC) then
						param = store:variadicOf(candidate)
					end
					if param == 0 then
						concrete = false
						break
					end
					local paramKind = store:kindOf(param)
					if paramKind == KIND.any or paramKind == KIND.unknown or paramKind == KIND.error
						or hasGeneric(store, param, 0) then
						concrete = false
						break
					end
					keepCount = keepCount + 1
					keepTypes[keepCount] = param
				end
				if concrete and keepCount > 0 then
					partitionable = true
					local keptType = keepCount == 1 and keepTypes[1] or store:union(keepTypes, keepCount)
					local afterKind = store:kindOf(after)
					local nextType
					if afterKind == KIND.unknown or afterKind == KIND.any then
						nextType = keptType
					elseif disjointTypes(store, after, keptType, 0) then
						nextType = store:neverType()
					else
						nextType = store:intersect(after, keptType)
					end
					if nextType ~= after then
						after = nextType
						keptByR2 = true
					end
				end
			end
			if after ~= current then
				argTypes[index] = after
				changed = true
				if store:kindOf(after) == KIND.never then dead = true end
				local argument = calls.argumentNode(ctx, instruction, index)
				if argument ~= 0 then
					if store:kindOf(after) == KIND.never then
						local slot, field, fieldId, up = subjectOf(ctx, argument)
						if slot ~= 0 and not (fieldId ~= 0 and field == 0) then
							storeSubject(ctx, slot, field, up, store:neverType())
						end
					elseif keptByR2 then
						narrowSubject(ctx, argument, 6, after)
					elseif unwanted ~= 0 then
						narrowSubject(ctx, argument, 5, unwanted)
					end
				end
			end
			if falsyCovered then
				local factStart, factLength = argumentFactsAt(ctx, instruction, index)
				if factLength > 0 then
					facts.applyRange(ctx, ctx.cur, factStart, factLength, ops.EK_TRUE, ctx.currentBlock)
				end
			end
		end
	end
	if not dead and firstReturnNever(store, chosen) and not partitionable and allConcrete then
		dead = true
	end
	return changed, dead
end
calls.partitionNever = partitionNever

---@param ctx lye.check.Context
---@param instruction integer
---@param callee integer
---@param node integer
---@param argc integer
---@param resultCount integer
---@param argTypes ffi.array<ffi.uint32_t>
---@param argSlots ffi.array<ffi.uint32_t>
---@return integer merged
local function typeSetmetatableCall(ctx, instruction, callee, node, argc, resultCount, argTypes, argSlots)
	local store = ctx.store
	local dst = ctx.ir.dst[instruction]
	local firstKind = store:kindOf(argTypes[1])
	-- A table metatable is checked here, not only as a shape: a metamethod value that is not
	-- callable, and an operator whose first parameter is not the table it belongs to, are
	-- both mistakes the generic shape relation accepts.
	local metaKind = store:kindOf(argTypes[2])
	if metaKind == KIND.object or metaKind == KIND.table then
		local at = calls.argumentNode(ctx, instruction, 2)
		if at == 0 then at = node end
		local metatableParam = store:kindOf(callee) == KIND.fn and store:vecAt(1, callee, 2) or 0
		for index = 1, store:fieldCount(argTypes[2]) do
			local fieldName = store:fieldNameAt(argTypes[2], index)
			if fieldName:sub(1, 2) == "__" then
				local held = store:fieldTypeAt(argTypes[2], index)
				local heldKind = store:kindOf(held)
				if ARITH_METAMETHODS[fieldName] then
					if heldKind ~= KIND.fn and heldKind ~= KIND.any and heldKind ~= KIND.unknown then
						if metatableParam ~= 0 then
							ctx.inCallArg = true
							diag.emit(ctx, diag.CODE.type, at, 0, diag.pushString(ctx, "setmetatable"), metatableParam, argTypes[2])
							ctx.inCallArg = false
						end
					elseif heldKind == KIND.fn then
						-- A metamethod without parameters ignores its receiver; there is none to check.
						local first = store:vecCount(1, held) > 0 and store:vecAt(1, held, 1) or 0
						local firstKindArg = first ~= 0 and store:kindOf(first) or KIND.any
						if first ~= 0 and firstKindArg ~= KIND.any and firstKindArg ~= KIND.unknown and not store:isAssignable(
							argTypes[1],
							first
						) then
							ctx.inCallArg = true
							diag.emitAs(ctx, diag.CODE.metamethod, 1, at, 2, diag.pushString(ctx, fieldName), first)
							ctx.inCallArg = false
						end
					end
				end
			end
		end
	end
	local call = ctx.fieldOfName ~= nil and ctx.fieldOfName(ctx, argTypes[2], "__call") or store:fieldOf(
		argTypes[2],
		"__call"
	) or 0
	local inherited = ctx.fieldOfName ~= nil and ctx.fieldOfName(ctx, argTypes[2], "__index") or store:fieldOf(
		argTypes[2],
		"__index"
	) or 0
	-- `A.__index = A` is a field written after the table's literal, so it reads as `A?`; the
	-- instance still answers through `A`.
	if inherited ~= 0 and store:kindOf(inherited) == KIND.union then
		inherited = store:nonNil(inherited) or inherited
	end
	local explicitIndex = inherited ~= 0
	local metaFields = 0
	for index = 1, store:fieldCount(argTypes[2]) do
		local fieldName = store:fieldNameAt(argTypes[2], index)
		if OPERATOR_METAMETHODS[fieldName] then
			metaFields = metaFields + 1
		end
	end
	local metatableClass = store:kindOf(argTypes[2]) == KIND.class
	if inherited == 0 and metatableClass then inherited = argTypes[2] end
	-- A constructor's literal is typed against the declaration it is assigned or returned
	-- into, not against the metatable. The metatable only contributes what its `__index`
	-- answers; its class is never the instance's type.
	local expected = expectedTypeAtCall(ctx, instruction)
	local expectedKind = expected ~= 0 and store:kindOf(expected) or 0
	if expected ~= 0 and firstKind == KIND.object then
		local tableSlot = argSlots ~= nil and argSlots[1] or 0
		local tableNode = calls.argumentNode(ctx, instruction, 1)
		if tableSlot ~= 0 and tableNode ~= 0 then
			calls.contextualizeTable(ctx, tableSlot, tableNode, expected)
		end
	end
	-- The expected class types the instance, not the class the metatable names: a
	-- constructor returns `T`, and `T`'s method table is the metatable's `__index`.
	local expectedFile, expectedIndex, expectedRecord = 0, nil, nil
	if expectedKind == KIND.class then
		expectedFile, expectedIndex = sigFields.sourceOf(ctx.ws, expected, store)
		expectedRecord = expectedFile ~= 0 and ctx.ws.files[expectedFile] and ctx.ws.files[expectedFile].skeleton.classes[expectedIndex] or nil
	end
	local metaFile, metaIndex, metaRecord = 0, nil, nil
	if metatableClass then
		metaFile, metaIndex = sigFields.sourceOf(ctx.ws, argTypes[2], store)
		metaRecord = metaFile ~= 0 and ctx.ws.files[metaFile] and ctx.ws.files[metaFile].skeleton.classes[metaIndex] or nil
	end
	local expectedClass = 0
	if expectedKind == KIND.class and firstKind == KIND.object then
		if expected == argTypes[2] then
			expectedClass = expected
			elseif expectedRecord and metaRecord and expectedRecord.methodTable ~= nil and expectedFile == metaFile and expectedRecord.methodTable == (metaRecord --[[@as lye.check.ClassRecord]]).tableIndex then
			expectedClass = expected
		end
	end
	-- A literal key the instance class does not declare is one extra-field finding; the
	-- metatable's class is not the instance, so its own shape is not the value's type.
	local checkRecord = expectedClass ~= 0 and expectedRecord or metaRecord
	local checkFile = expectedClass ~= 0 and expectedFile or metaFile
	local checkIndex = expectedClass ~= 0 and expectedIndex or metaIndex
	local checkClass = expectedClass ~= 0 and expected or argTypes[2]
		if checkRecord ~= nil and firstKind == KIND.object and ctx.tree ~= nil then
			local tree = ctx.tree --[[@as lye.Tree]]
			local classSet = {}
			for index = 1, #(checkRecord.fields or {}) do
				classSet[checkRecord.fields[index].name] = true
			end
			local tableNode = calls.argumentNode(ctx, instruction, 1)
			if tableNode ~= 0 then
				for fieldIndex = 1, tree:fieldCount(tableNode) do
					local fieldKind = tree:fieldKind(tableNode, fieldIndex)
					local fieldName = fieldKind == "name" and tree:fieldName(tableNode, fieldIndex) or nil
					if fieldName ~= nil then
						local wanted = sigFields.fieldOf(ctx.ws, checkFile --[[@as integer]], checkIndex --[[@as integer]], fieldName --[[@as string]]) --[[@as integer]]
						if wanted == 0 and not classSet[fieldName --[[@as string]] ] then
							local from = tree:fieldNameStart(tableNode, fieldIndex) --[[@as integer]]
							local to = tree:fieldNameStop(tableNode, fieldIndex) --[[@as integer]]
							diag.emitSpan(ctx, diag.CODE["missing-field"], from, to, 0, diag.pushString(ctx, fieldName --[[@as string]]), checkClass)
							elseif wanted ~= 0 then
								local actual = store:fieldOf(argTypes[1], fieldName --[[@as string]]) --[[@as integer]]
							if actual ~= 0 then
								local wantedKind, actualKind = store:kindOf(wanted), store:kindOf(actual)
								local structured = (wantedKind == KIND.class or wantedKind == KIND.object or wantedKind == KIND.table or wantedKind == KIND.array) and (actualKind == KIND.class or actualKind == KIND.object or actualKind == KIND.table or actualKind == KIND.array)
								if not structured and not store:isAssignable(actual, wanted) then
									local valueNode = tree:fieldValue(tableNode, fieldIndex) --[[@as integer]]
								diag.emit(
									ctx,
									diag.CODE.type,
									valueNode ~= 0 and valueNode or tableNode,
									4,
									diag.pushString(ctx, fieldName),
									wanted,
									actual
								)
							end
						end
					end
				end
			end
		end
	end
	-- An annotated local (`---@type table<K, V>`) keeps its declared map when the metatable
	-- only adds weak keys; the empty constructor says nothing against it.
	local expectedMap = expectedKind == KIND.table and firstKind == KIND.object and inherited == 0 and metaFields == 0 and call == 0
	-- A metatable answers fields through its `__index` and calls through `__call`; a shape
	-- carrying only the first argument's fields is therefore open, never closed. The
	-- constructor pattern `setmetatable({}, { __index = self })` adds the methods at run
	-- time (`MiddleClass4:subclass()`), so `subclass` must not read as missing.
	local inheritedKind = inherited ~= 0 and store:kindOf(inherited) or 0
	-- A metatable whose explicit `__index` names a class builds an instance of that class,
	-- not an expanded field shape: the class row carries its declared members and methods.
	local classInstance = explicitIndex and inheritedKind == KIND.class and inherited or 0
	if (classInstance ~= 0 and expectedClass == 0 and not expectedMap) or (firstKind == KIND.object and (inherited ~= 0 or metaFields > 0 or (call ~= 0 and store:kindOf(
		call
	) == KIND.fn) or expectedClass ~= 0 or expectedMap)) or (firstKind == KIND.class and (metaFields > 0 or (call ~= 0 and store:kindOf(
		call
	) == KIND.fn))) then
		local fields = {}
		for index = 1, store:fieldCount(argTypes[1]) do
			fields[store:fieldNameAt(argTypes[1], index)] = store:fieldTypeAt(argTypes[1], index)
		end
		-- The members `mt.__index` reaches belong to the returned value: a methods table
		-- whose `__index` is itself makes its methods available on the instance. The table's
		-- own fields win when a name is written on both.
		if inheritedKind == KIND.class then
			-- A class binding has a lazy field set: its declared fields and learned methods
			-- are not all in its kernel row, so ask for the names the class presents.
			local sourceFile, classIndex = sigFields.sourceOf(ctx.ws, inherited, store)
			if sourceFile ~= 0 then
				for _, name in ipairs(sigFields.classFieldNames(ctx.ws, sourceFile, classIndex)) do
					if fields[name] == nil then
						local held = sigFields.fieldOf(ctx.ws, sourceFile, classIndex, name)
						if held ~= nil and held ~= 0 then fields[name] = held end
					end
				end
			else
				for index = 1, store:fieldCount(inherited) do
					local name = store:fieldNameAt(inherited, index)
					if fields[name] == nil then fields[name] = store:fieldTypeAt(inherited, index) end
				end
			end
		elseif inheritedKind == KIND.object then
			for index = 1, store:fieldCount(inherited) do
				local name = store:fieldNameAt(inherited, index)
				if fields[name] == nil then fields[name] = store:fieldTypeAt(inherited, index) end
			end
		end
		-- The metatable's metamethods are how the returned table behaves (`+`, `<`, `..`,
		-- `#`); keep them on the shape so operator checking can find them.
		for index = 1, store:fieldCount(argTypes[2]) do
			local fieldName = store:fieldNameAt(argTypes[2], index)
			if OPERATOR_METAMETHODS[fieldName] then
				fields[fieldName] = store:fieldTypeAt(argTypes[2], index)
			end
		end
		local merged = classInstance ~= 0 and classInstance or store:object(
			fields,
			store:indexOf(argTypes[1]),
			FLAG.INFERRED
		)
		if expectedClass ~= 0 then
			merged = expectedClass
		elseif expectedMap then
			merged = expected
		end
		if call ~= 0 and store:kindOf(call) == KIND.fn then
			-- `__call` makes the value callable; it is a metamethod, not a field of the table.
			-- Keep the table's own fields and intersect the call signature in, receiver
			-- removed, so the value is a function to a `fun` alias and has no `__call` field.
			local signature = store:stripReceiver(call, argTypes[1])
			merged = store:intersect(merged, signature ~= 0 and signature or call)
		end
		-- `setmetatable(t, mt)` changes `t` itself: a statement call that drops the result
		-- still makes the local callable and answers through `__index`.
		local tableSlot = argSlots ~= nil and argSlots[1] or 0
		if tableSlot ~= 0 and firstKind == KIND.object and ctx.cur[tableSlot] == argTypes[1] then
			local root = ctx.localOrigin[tableSlot]
			if root == 0 then root = tableSlot end
			if ctx.cur[root] == argTypes[1] then ctx.cur[root] = merged end
			ctx.cur[tableSlot] = merged
		end
		local count = resultCount > 0 and resultCount or 1
		writeResults(ctx, dst, count, merged)
		ctx.multiCount[dst] = count
		ctx.typeOf[instruction] = merged
		return merged
	end
	return 0
end

--- Resolve what one call instruction invokes: the callee value, whether it is a type call,
--- its function annotation, and whether the call is written in a safe-navigation chain.
---
---@param ctx lye.check.Context
---@param instruction integer
---@param calleeSlot integer
---@param calleeNode integer
---@param argc integer
---@param argSlots ffi.array<ffi.uint32_t>
---@return integer callee
---@return boolean calleeIsType
---@return lye.sig.FunctionAnnotation? annotation
---@return boolean safeChain
local function resolveCallCallee(ctx, instruction, calleeSlot, calleeNode, argc, argSlots)
	local ir = ctx.ir
	local store = ctx.store
	-- A literal invoked where it is written is a noescape call by construction: `(function() ... end)()`.
	-- The callee slot's producer is the `OP_CLOSURE`, which survives the parentheses; a local
	-- holding a closure has a `GETLOCAL` producer and is not.
	local producer = ctx.producer ~= nil and ctx.producer[calleeSlot] or 0
	if producer ~= 0 and ir.op[producer] == ops.OP_CLOSURE then
		markNoescape(ctx, producer)
	elseif ctx.tree ~= nil and calleeNode ~= 0 and ctx.tree:kind(calleeNode) == ast.KIND["function"] then
		markNoescape(ctx, ctx.closureLiteral[calleeSlot])
	end
	-- A table literal handed to a call can gain fields there; its slot is no longer sealed.
	for index = 1, argc do
		local slot = argSlots[index]
		if slot ~= 0 and ctx.localObject[slot] ~= 0 then
			local root = ctx.localOrigin[slot]
			if root == 0 then root = slot end
			ctx.escaped[root] = 1
			ctx.escaped[slot] = 1
		end
	end
	local callee = ctx.cur[calleeSlot]
	-- `T[K]` is a deferred read: a call through one calls what that key holds. Resolve it
	-- before dispatch so a generic `T[K]` return (`rawget<T, K>`) still yields a callable.
	if callee ~= 0 and store:kindOf(callee) == KIND.indexed then
		callee = store:indexedAccess(store:aOf(callee), store:bOf(callee))
	end
	local calleeIsType = calleeSlot ~= 0 and ctx.isTypeCall[calleeSlot] ~= 0
	local annotation
	local slotRecord = calleeSlot ~= 0 and slotFunctionRecord(ctx, calleeSlot) or nil
	if slotRecord ~= nil then
		annotation = recordFunctionAnnotations(slotRecord)
	else
		annotation = preludeAnnotation(ctx.ws, callee)
		if annotation == nil and calleeSlot ~= 0 and ctx.nameOwner[calleeSlot] == 0 and ctx.nameField[calleeSlot] == 0 then
			local nameId = ctx.nameSlot[calleeSlot]
			local name = nameId ~= 0 and ctx.ir.text[nameId] or nil
			local file = ctx.ws.files[ctx.file]
			local fnIndex = name and file and file.fnByName and file.fnByName[name] or nil
			if fnIndex ~= nil and sig.signatureOf(ctx.ws, ctx.file, fnIndex) == callee then
				annotation = recordFunctionAnnotations(file.skeleton.functions[fnIndex])
			end
		end
	end
	local node = ir.node[instruction]
	-- A call written in a safe-navigation chain gives nil when the guarded receiver was absent:
	-- its callee is not the nil it may produce, and its own value is the return made optional.
	local safeChain = ctx.tree ~= nil and node ~= 0 and ctx.tree:inSafeChain(node)
	return callee, calleeIsType, annotation, safeChain
end

--- The full typed answer of `earlyCallHooks` when the call is answered early; the later state
--- fields are unused on that path.
---
---@param result integer
---@param callee integer
---@param annotation lye.sig.FunctionAnnotation?
---@return integer? early
---@return integer callee
---@return lye.sig.FunctionAnnotation? annotation
---@return lye.skeleton.Function? calleeRecord
---@return lye.check.BuiltinProbe? builtins
---@return string? patternSubject
---@return lye.check.PatternInfo? patternInfo
---@return integer? patternArgIndex
---@return integer patternReplacement
---@return integer[]? patternParams
local function earlyCallAnswer(result, callee, annotation)
	return result, callee, annotation, nil, nil, nil, nil, nil, 0, nil
end

--- The dialect, type-call, builtin and early-error hooks a call runs before overload selection.
--- Returns an early result as the first value, or nil followed by the state later stages need.
---
---@param ctx lye.check.Context
---@param instruction integer
---@param callee integer
---@param calleeIsType boolean
---@param annotation lye.sig.FunctionAnnotation?
---@param safeChain boolean
---@param calleeNode integer
---@param resultCount integer
---@param argc integer
---@return integer? early when the call is answered before overload selection
---@return integer callee
---@return lye.sig.FunctionAnnotation? annotation
---@return lye.skeleton.Function? calleeRecord
---@return lye.check.BuiltinProbe? builtins
---@return string? patternSubject
---@return lye.check.PatternInfo? patternInfo
---@return integer? patternArgIndex
---@return integer patternReplacement
---@return integer[]? patternParams
local function earlyCallHooks(ctx, instruction, callee, calleeIsType, annotation, safeChain, calleeNode, resultCount, argc)
	local ir = ctx.ir
	local store = ctx.store
	local dst = ir.dst[instruction]
	local calleeSlot = ir.a[instruction]
	local flags = ir.c[instruction]
	local argTypes = ctx.argTypes
	local argSlots = ctx.argSlots
	local node = ir.node[instruction]
	local callName
	if ctx.tree then
		local probe = ffiProbe(ctx)
		if probe ~= nil then
			local ids = probe.ids
			for index = 1, FFI_PROBE_COUNT do
				if ids[index] == callee then
					callName = "ffi." .. (FFI_PROBE_NAMES[index] --[[@as string]])
					break
				end
			end
		end
	end
	if callName == nil and ctx.tree and ctx.callSlot ~= nil then
		-- A local table named `ffi` shadows the prelude module, so the probe ids do not match;
		-- the written callee is still the dialect the signature layer reads from the cdef.
		callName = ffiCallName(diag.slotName(ctx, ctx.callSlot[instruction] or 0))
	end
	if callName == nil and ctx.tree and node ~= nil and node ~= 0 then
		-- A local table named `ffi` shadows the prelude module, so the probe ids do not match;
		-- the written callee is still the dialect the signature layer reads from the cdef.
		local start = ctx.tree:start(node)
		local source = ctx.tree.source
		if start + 3 <= #source
			and source:byte(start) == 102 and source:byte(start + 1) == 102
			and source:byte(start + 2) == 105 and source:byte(start + 3) == 46 then
			callName = ffiCallName(source:match("^([%a_][%w_%.]*)%s*%(", start))
		end
	end
	if callName and ctx.tree then
		local hooked = sigFfi.callOf(ctx.ws, ctx.file, callName, ctx.tree, node)
		if hooked == 0 and argc >= 1 and callName ~= "ffi.metatype"
			and store:kindOf(argTypes[1]) == KIND.stringLiteral then
			-- The C type is the argument's literal type, so a name that holds one
			-- (`const ITEM = "Item*"`) types the call as the text written in place does.
			hooked = sigFfi.callOfLiteral(ctx.ws, ctx.file, callName, store:textOf(argTypes[1]) or "")
		end
		if hooked == 0 and (callName == "ffi.cast" or callName == "ffi.new") and argc >= 1 then
			-- `ffi.cast(ffi.typeof("float*"), …)`: a cached ctype is a zero-argument
			-- constructor whose return is the C type it was made from.
			local first = argTypes[1]
			if first ~= 0 and store:kindOf(first) == KIND.fn then
				local returned = store:returnsOf(first) or 0
				if returned ~= 0 and store:kindOf(returned) == KIND.class then hooked = returned end
			end
		end
		if hooked ~= 0 then
			if callName == "ffi.cast" and argc >= 2 and argSlots ~= nil then
				-- The second argument of `ffi.cast("cb", f)` is called by C: its parameters and
				-- its return are the header's function-pointer type, not the Lua closure's own.
				local literal = argTypes[1] ~= nil and store:kindOf(argTypes[1]) == KIND.stringLiteral and store:textOf(argTypes[1]) or nil
				local closureInstr = literal and argSlots[2] ~= nil and ctx.closureOfSlot[argSlots[2]] or 0
				-- A named typedef (`write_cb`) or a pointer written in place (`int (*)(int)`).
				local callbackType = literal and closureInstr ~= 0 and sigFfi.callbackOf(ctx.ws, ctx.file, literal) or 0
				if callbackType ~= 0 then
					-- Deferred: the cast's value is the callback class, never the closure's result,
					-- so the body is checked once, in its own place, with the header's parameters.
					typeInline(ctx, closureInstr, 2, callbackType, nil, callbackType, true)
				end
			end
			writeResults(ctx, dst, resultCount > 0 and resultCount or 1, hooked)
			ctx.multiCount[dst] = resultCount > 0 and resultCount or 1
			ctx.typeOf[instruction] = hooked
			return earlyCallAnswer(hooked, callee, annotation)
		end
	end
	if calleeIsType and argc == 1 then
		local kind = store:kindOf(argTypes[1])
		local name = TYPE_CALL_NAMES[kind]
		if name then
			local literal = store:stringLiteral(name)
			writeResults(ctx, dst, resultCount > 0 and resultCount or 1, literal)
			ctx.multiCount[dst] = resultCount > 0 and resultCount or 1
			ctx.isTypeCall[dst] = 1
			ctx.typeOf[instruction] = literal
			return earlyCallAnswer(literal, callee, annotation)
		end
	end
	local builtins = builtinProbe(ctx)
	-- A pattern written at the call types its captures: `find` positions and captures, `match`
	-- captures, `gmatch` an iterator of them, and `gsub` the function a replacement callback gets.
	-- The pattern library's scanner is the one the checker uses, not a second reading of it.
	local patternSubject, patternInfo, patternArgIndex = pattern.call(ctx, instruction, callee, argc, flags)
	-- A literal format's numeric conversions raise on an argument Lua cannot make a number.
	local formatPositions, formatNodes = pattern.formatMismatches(ctx, instruction, callee, argc, argTypes)
	if formatPositions ~= nil and formatNodes ~= nil then
		for index = 1, #formatPositions do
			local at = formatNodes[index]
			ctx.inCallArg = true
			diag.emit(ctx, diag.CODE.type, at ~= 0 and at or node, 0, diag.pushString(ctx, "string.format"), store:numberType(), argTypes[formatPositions[index]])
			ctx.inCallArg = false
		end
	end
	local patternReplacement = patternArgIndex ~= nil and patternArgIndex + 1 or 0
	local patternParams
	if patternSubject == "gsub" then
		-- A callback is handed the captures of a literal pattern; any other pattern text is
		-- still a string at every capture, so the callback's parameters are strings.
		patternParams = patternInfo ~= nil and pattern.params(ctx, patternInfo) or { store:stringType() }
	end
	-- `setmetatable(t, mt)` answers `t` plus the metatable's `__call`: the returned table is
	-- callable, which the generic `T` return of the declaration cannot say.
	local setmetatable = builtins ~= nil and builtins.ids[BI_SETMETATABLE] ~= 0 and callee == builtins.ids[BI_SETMETATABLE]
	if not setmetatable and argc >= 2 and ctx.tree and ctx.callSlot ~= nil then
		setmetatable = diag.slotName(ctx, ctx.callSlot[instruction] or 0) == "setmetatable"
	end
	if argc >= 2 and setmetatable then
		local merged = typeSetmetatableCall(ctx, instruction, callee, node, argc, resultCount, argTypes, argSlots)
		if merged ~= 0 then return earlyCallAnswer(merged, callee, annotation) end
	end
	if callee == 0 then callee = store:anyType() end
	if store:kindOf(callee) == KIND.error then
		writeResults(ctx, dst, resultCount > 0 and resultCount or 1, callee)
		ctx.typeOf[instruction] = callee
		return earlyCallAnswer(callee, callee, annotation)
	end
	if ctx.store:containsNil(callee) then
		local nilKind = store:kindOf(callee)
		-- The iterator call a generic `for` lowers is synthesized from the loop, not written:
		-- its nil is the loop's own runtime check (v2 reports nothing here). A written call of
		-- the same optional function still reports.
		local iteratorCall = ctx.tree ~= nil and ir.node[instruction] ~= 0 and ctx.tree:kind(ir.node[instruction]) == ast.KIND.forLoop
		if not safeChain and ir.instrFlags[instruction] & ops.INSTR_SAFE == 0 and not iteratorCall then
			diag.emit(ctx, diag.CODE["nil-read"], calleeNode, nilKind == KIND["nil"] and 1 or 0, diag.nodeText(ctx, calleeNode))
		end
		if nilKind == KIND["nil"] then
			diag.emit(ctx, diag.CODE.call, calleeNode, 0, callee)
			writeResults(ctx, dst, resultCount > 0 and resultCount or 1, store:errorType())
			ctx.typeOf[instruction] = store:errorType()
			return earlyCallAnswer(store:errorType(), callee, annotation)
		end
		callee = store:nonNil(callee) or store:anyType()
	end
	if calls.isUnknown(ctx, callee) then
		if not (store:hasFlag(callee, FLAG.IMPLICIT)) then
			diag.emit(ctx, diag.CODE.unknown, calleeNode, 1)
		end
		writeResults(ctx, dst, resultCount > 0 and resultCount or 1, store:errorType())
		ctx.typeOf[instruction] = store:errorType()
		return earlyCallAnswer(store:errorType(), callee, annotation)
	end
	if calls.isAny(ctx, callee) then
		calls.noteAnyUse(ctx, callee, calleeNode)
		local any = store:hasFlag(callee, FLAG.IMPLICIT) and store:implicitAny() or store:anyType()
		writeResults(ctx, dst, resultCount > 0 and resultCount or 1, any)
		ctx.typeOf[instruction] = any
		return earlyCallAnswer(any, callee, annotation)
	end
	-- A cycle bottom is not a written callee. Code that reads one is unreachable, so its call is
	-- dead code: the body says `never` and nothing about the source is wrong. A `never` that a
	-- cycle produced must answer, never become a user-visible "cannot call a never".
	if store:kindOf(callee) == KIND.never then
		writeResults(ctx, dst, resultCount > 0 and resultCount or 1, store:neverType())
		ctx.typeOf[instruction] = store:neverType()
		return earlyCallAnswer(store:neverType(), callee, annotation)
	end
	ctx.callCallee[instruction] = callee
	ctx.callSlot[instruction] = calleeSlot
	local calleeRecord = diag.calleeRecord(ctx, instruction)
	if annotation == nil and calleeRecord ~= nil and calleeSlot ~= 0
		and ctx.nameOwner[calleeSlot] ~= 0 and ctx.nameField[calleeSlot] ~= 0 then
		annotation = recordFunctionAnnotations(calleeRecord)
	end
	-- A module loader's name argument is the parameter its `@module-load` annotation names.
	-- A name computed at run time resolves to no file: its export is unconstrained (`any`).
	local moduleArg = annotation and annotation.moduleLoad or 0
	if moduleArg > 0 and argc >= moduleArg then
		local nameType = argTypes[moduleArg]
		if nameType == 0 or store:kindOf(nameType) ~= KIND.stringLiteral then
			local any = store:anyType()
			writeResults(ctx, dst, resultCount > 0 and resultCount or 1, any)
			ctx.multiCount[dst] = resultCount > 0 and resultCount or 1
			ctx.typeOf[instruction] = any
			return earlyCallAnswer(any, callee, annotation)
		end
		local moduleName = store:textOf(nameType) or ""
		local module = sigModule.moduleType(ctx.ws, ctx.file, moduleName)
		if module ~= 0 then
			writeResults(ctx, dst, resultCount > 0 and resultCount or 1, module)
			ctx.multiCount[dst] = resultCount > 0 and resultCount or 1
			ctx.typeOf[instruction] = module
			return earlyCallAnswer(module, callee, annotation)
		end
	end
	return nil, callee, annotation, calleeRecord, builtins, patternSubject, patternInfo, patternArgIndex, patternReplacement, patternParams
end

--- The early answer for a callee with no usable signature; the rest of the tuple is unused.
---@param result integer
---@return integer? early
---@return integer signature
---@return integer chosen
---@return table<string, integer> bindings
---@return table<integer, boolean>? conflicts
---@return integer params
---@return integer instantiated
---@return integer instParams
---@return boolean instVariadic
---@return integer instVariadicType
---@return integer evolvingMask
---@return integer expected
---@return boolean lastIsMulti
---@return integer writtenCount
local function earlyOverloadFailure(result)
	return result, 0, 0, {}, nil, 0, 0, 0, false, 0, 0, 0, false, 0
end

--- Pick the overload, bind its generics from the arguments, and write the instantiated
--- signature's parameter types (growing an empty table literal the call fills) before the
--- argument check reads them.
---
---@param ctx lye.check.Context
---@param instruction integer
---@param callee integer
---@param annotation lye.sig.FunctionAnnotation?
---@param argc integer
---@param argTypes ffi.array<ffi.uint32_t>
---@param argSlots ffi.array<ffi.uint32_t>
---@param isStatement boolean
---@param patternReplacement integer
---@param patternParams integer[]?
---@param patternSubject string?
---@param patternInfo lye.check.PatternInfo?
---@param patternArgIndex integer?
---@return integer? early
---@return integer signature
---@return integer chosen
---@return table<string, integer> bindings
---@return table<integer, boolean>? conflicts
---@return integer params
---@return integer instantiated
---@return integer instParams
---@return boolean instVariadic
---@return integer instVariadicType
---@return integer evolvingMask
---@return integer expected
---@return boolean lastIsMulti
---@return integer writtenCount
local function chooseCallOverload(ctx, instruction, callee, annotation, argc, argTypes, argSlots, isStatement, patternReplacement, patternParams, patternSubject, patternInfo, patternArgIndex)
	local ir = ctx.ir
	local store = ctx.store
	local finalTypes = ctx.finalTypes
	local signature = store:callSignatureOf(callee)
	if signature == 0 then signature = classCallMethod(ctx, callee) end
	if signature == 0 then
		local flags = ir.c[instruction]
		local resultCount = flags >> ops.CALL_COUNT_SHIFT
		diag.emit(ctx, diag.CODE.call, diag.callBaseNode(ctx, instruction), 0, callee)
		writeResults(ctx, ir.dst[instruction], resultCount > 0 and resultCount or 1, store:errorType())
		ctx.typeOf[instruction] = store:errorType()
		return earlyOverloadFailure(store:errorType())
	end
	local chosen = choose(ctx, signature, argc, argTypes)
	local params = store:vecCount(1, chosen)
	local isVariadic = store:hasFlag(chosen, FLAG.VARIADIC)
	local variadicType = store:wordAt(chosen, 3)
	local lastEntry = 0
	local writtenCount = 0
	if argc > 0 then
		local start, length = calls.listOf(ctx, ir.b[instruction])
		writtenCount = length
		if length > 0 then lastEntry = ctx.ir.operands[start + length - 1] end
	end
	local lastIsMulti = lastEntry == ops.ENTRY_VARARG or lastEntry >= ops.ENTRY_MULTI
	local required = 0
	if argc < params then
		for index = 1, params do
			local wanted = store:vecAt(1, chosen, index)
			if not calls.isOptionalParam(ctx, wanted) then required = index end
		end
	end
	-- A trailing multi-valued argument (a call, `...`, or a spread) writes one operand but may
	-- supply any number of positions. Its own position is not a written argument for arity, so
	-- it counts neither as an excess (the call may fill exactly the parameters) nor as a known
	-- count for the missing check below.
	local writtenForArity = writtenCount
	if lastIsMulti and writtenForArity > 0 then writtenForArity = writtenForArity - 1 end
	-- A position lowering filled without a written expression (the iterator/state slots a generic
	-- `for` synthesizes) is not an argument the writer gave.
	while writtenForArity > 0 and calls.argumentNode(ctx, instruction, writtenForArity) == 0 do
		writtenForArity = writtenForArity - 1
	end
	if writtenForArity > params and not isVariadic and params > 0 then
		local callName = diag.calleeName(ctx, instruction)
		diag.emit(ctx, diag.CODE["too-many-arguments"], ir.node[instruction], 0, callName, params, writtenForArity)
	elseif argc < required and not lastIsMulti then
		-- A method signature carries its receiver as parameter 1, and a `:` call carries the
		-- receiver as argument 1, so the lists align: a missing written argument is reported
		-- like any other.
		local missing = argc + 1
		local callName = diag.calleeName(ctx, instruction)
		local paramName = diag.parameterName(ctx, instruction, missing)
		diag.emit(ctx, diag.CODE["missing-argument"], ir.node[instruction], 0, callName, paramName)
	end
	-- Contextual literals: first bind from the non-literal arguments, then use the partially
	-- instantiated parameter type for each literal, then bind again with the literal's function.
	local skipMask = 0
	for index = 1, argc do
		finalTypes[index] = argTypes[index]
		local slot = argSlots[index]
		local closure = slot ~= 0 and ctx.closureOfSlot[slot] or 0
		if closure ~= 0 then skipMask = skipMask | bit.lshift(1, index - 1) end
	end
	-- An argument that is an evolving local (an inferred array or an empty table) is not a
	-- promise about its type: the call may write into it, so it must not fix a generic.
	local evolvingMask = 0
	for index = 1, argc do
		local slot = argSlots[index] or 0
		if slot ~= 0 then
			local root = ctx.localOrigin[slot]
			if root == 0 then root = slot end
			local held = ctx.cur[root]
			if held ~= 0 and ctx.declared[root] == 0 then
				local kind = store:kindOf(held)
				if kind == KIND.array or (kind == KIND.object and store:fieldCount(held) == 0 and store:indexOf(held) == nil) then
					evolvingMask = evolvingMask | bit.lshift(1, index - 1)
				end
			end
		end
	end
	-- With no literal argument there is nothing to type against a partially instantiated
	-- parameter: the second bind repeats the first with the same arguments.
	if skipMask ~= 0 then
		local partialBindings = bindGenerics(ctx, chosen, argTypes, argc, skipMask, evolvingMask)
		-- The callback is typed against the parameters the call will settle on, and the final
		-- bindings widen literals: `f(3, function(v) end)` hands `v` a number, not the `3`.
		widenBindings(ctx, chosen, partialBindings, nil)
		local partial = store:instantiate(chosen, partialBindings)
		local partialParams = store:vecCount(1, partial)
		local partialVariadic = store:wordAt(partial, 3)
		local genericNames = genericNameSet(store, chosen)
		for index = 1, argc do
			local slot = argSlots[index]
			local closure = slot ~= 0 and ctx.closureOfSlot[slot] or 0
			local paramType
			if index <= partialParams then
				paramType = store:vecAt(1, partial, index)
			else
				paramType = partialVariadic
			end
			if closure ~= 0 then
				local override = index == patternReplacement and patternParams or nil
				-- A statement call discards every result, so its return cannot matter even when
				-- the callee is generic in the callback's return. Tests compare the eager path
				-- with the deferred one through `options.deferClosures = false`.
				local deferChild = (ctx.options == nil or ctx.options.deferClosures ~= false) and (isStatement or not closureResultMatters(
					ctx,
					chosen,
					paramType,
					annotation ~= nil and annotation.forward ~= nil
				))
				finalTypes[index] = typeInline(ctx, closure, index, paramType, override, nil, deferChild,
					parameterPattern(store, chosen, index), genericNames)
				ctx.cur[slot] = finalTypes[index]
			elseif slot ~= nil and slot ~= 0 then
				local argument = calls.argumentNode(ctx, instruction, index)
				local contextualTable = calls.contextualizeTable(ctx, slot, argument, paramType,
					parameterPattern(store, chosen, index), genericNames)
				if contextualTable ~= 0 then finalTypes[index] = contextualTable end
			end
		end
	end
	calls.keepConstShapes(ctx, instruction, chosen, argc, argSlots, finalTypes)
	local bindings, conflicts, exactNames, omittedNames = bindGenerics(ctx, chosen, finalTypes, argc, 0, evolvingMask)
	-- A method's built-in Self may not appear in its written parameters when `---@param self T`
	-- names the receiver's contract instead. The receiver argument still fixes the actual type,
	-- so bind Self from argument 1 before defaults and the constraint check.
	if bindings.Self == nil and argc >= 1 and store:hasFlag(chosen, FLAG.METHOD) then
		local names = store:genericNamesOf(chosen)
		if names ~= nil then
			for index = 1, #names do
				if store:nameTextOf(names[index]) == "Self" then
					local receiver = finalTypes[1]
					if receiver == 0 then receiver = argTypes[1] end
					local nonNil = receiver ~= 0 and store:nonNil(receiver) or nil
					if nonNil ~= nil and nonNil ~= 0 then bindings.Self = nonNil end
					break
				end
			end
		end
	end
	local preserveBindings = {}
	local expected = expectedTypeAtCall(ctx, instruction)
	bindExpectedGenerics(ctx, chosen, expected, bindings, preserveBindings)
	fillGenericDefaults(ctx, instruction, chosen, bindings, preserveBindings)
	if store:predicatesOf(chosen) ~= nil then
		local predicateNames = store:genericNamesOf(chosen)
		if predicateNames ~= nil then
			for index = 1, #predicateNames do
				local name = store:nameTextOf(predicateNames[index])
				if name then preserveBindings[name] = true end
			end
		end
	end
	local genericNames = store:genericNamesOf(chosen)
	if genericNames then
		for nameIndex = 1, #genericNames do
			local name = store:nameTextOf(genericNames[nameIndex])
			local bound = bindings[name]
			local constraint = constraintOf(store, chosen, name)
			-- An omitted optional argument passes nothing the constraint could reject.
			local omittedName = omittedNames ~= nil and omittedNames[name]
			if bound and bound ~= 0 and constraint and constraint ~= 0 and not omittedName then
				-- A generic bound to another generic is only as specific as that variable's own
				-- promise; a class constraint is a real constraint, not an escape from checking.
				local compare = bound
				if store:kindOf(bound) == KIND.generic then
					compare = genericConstraint(ctx, bound)
				end
				-- A generic with no constraint of its own (`C` in `Box<C>`, read inside a method)
				-- promises nothing to compare; there is no type to test against the constraint.
				local fitsConstraint = true
				if compare ~= 0 then
					if exactNames and exactNames[name] then
						fitsConstraint = exactConstraintFits(store, compare, constraint, 0)
					else
						fitsConstraint = unionFits(store, compare, constraint, 0) or calls.positionsFit(store, compare, constraint)
					end
				end
				if not fitsConstraint then
					local label = diag.calleeName(ctx, instruction)
					ctx.inCallArg = true
					diag.emit(ctx, diag.CODE.type, ir.node[instruction], 0, label, constraint, bound)
					ctx.inCallArg = false
				end
			end
		end
	end
	widenBindings(ctx, chosen, bindings, preserveBindings)
	local instantiated = store:instantiate(chosen, bindings)
	local instParams = store:vecCount(1, instantiated)
	local instVariadic = store:hasFlag(instantiated, FLAG.VARIADIC)
	local instVariadicType = store:wordAt(instantiated, 3)
	-- A `T[]` parameter may grow the list it is handed: an empty table passed there becomes the
	-- array the call bound, so a later read of the name is the list the callee built.
	for index = 1, argc do
		local slot = argSlots[index]
		local origin = slot ~= 0 and ctx.localOrigin[slot] or 0
		local target = origin ~= 0 and origin or slot
		local current = target ~= 0 and ctx.cur[target] or 0
		local grew = index <= instParams and store:vecAt(1, instantiated, index) or 0
		if current ~= 0 and grew ~= 0 then
			local currentKind, grewKind = store:kindOf(current), store:kindOf(grew)
			local empty = (currentKind == KIND.object or currentKind == KIND.table) and store:fieldCount(current) == 0 and store:indexOf(
				current
			) == nil
			local container = grewKind == KIND.array or grewKind == KIND.object or grewKind == KIND.class or grewKind == KIND.table
			-- `{}` passed where a list, map or class is declared takes that shape: the callee's
			-- parameter is what the empty table is for.
			if empty and container then
				ctx.cur[target] = grew
				if slot ~= 0 then ctx.cur[slot] = grew end
			elseif currentKind == KIND.array and grewKind == KIND.array and ctx.declared[target] == 0 then
				-- A call that takes `T[]` may write into the list it is handed, exactly as
				-- `t[#t + 1] = v` does: the evolving local's element joins the parameter's —
				-- but only when the call's arguments bound that element. A concrete parameter
				-- element (`list: U[]`) is the promise the list was checked against, not a value
				-- the call writes, so the constructor keeps its own shape.
				local pattern = index <= params and store:vecAt(1, chosen, index) or 0
				local substituted = pattern ~= 0 and store:kindOf(pattern) == KIND.array and store:aOf(pattern) ~= store:aOf(grew)
				local element = store:aOf(grew)
				local elementKind = store:kindOf(element)
				if not substituted or elementKind == KIND.unknown or elementKind == KIND.any or elementKind == KIND.generic then
					element = store:aOf(current)
				end
				-- Keep the list's own type when the element already accepts what the call
				-- carries; rebuilding it makes a fresh local array for an unchanged element,
				-- which a loop join then unions with the declared array type and never settles.
				local currentElement = store:aOf(current)
				local combined = store:combine(currentElement, element)
				local evolved = combined == currentElement and current or store:array(combined)
				ctx.cur[target] = evolved
				if slot ~= 0 then ctx.cur[slot] = evolved end
			end
		end
	end
	-- A table replacement is indexed by the pattern's first capture (or the whole match): an empty
	-- table handed there is a table keyed by that kind, not an untyped `{}`.
	if patternSubject == "gsub" and patternInfo ~= nil and patternArgIndex ~= nil then
		local slot = argSlots[patternArgIndex + 1] or 0
		if slot ~= 0 then
			local origin = ctx.localOrigin[slot]
			if origin == 0 then origin = slot end
			local held = ctx.cur[origin]
			local heldKind = held ~= 0 and store:kindOf(held) or 0
			if (heldKind == KIND.object or heldKind == KIND.table) and store:fieldCount(held) == 0 and store:indexOf(held) == nil then
				local key = pattern.tableKey(ctx, patternInfo)
				local shaped = store:object({}, { key = "string", keyType = key, type = store:anyType() })
				ctx.cur[origin] = shaped
				if slot ~= origin then ctx.cur[slot] = shaped end
			end
		end
	end
	-- A table literal argument's callback fields take the parameter's callable types even when
	-- the table itself is the only literal: the call has no closure argument to make the
	-- contextual pass above run, so the instantiated parameter is the context here.
	local genericNames = genericNameSet(store, chosen)
	for index = 1, argc do
		local slot = argSlots[index]
		if slot ~= nil and slot ~= 0 then
			local argument = calls.argumentNode(ctx, instruction, index)
			local wanted = index <= instParams and store:vecAt(1, instantiated, index) or instVariadicType
			local contextualTable = calls.contextualizeTable(ctx, slot, argument, wanted,
				parameterPattern(store, chosen, index), genericNames)
			if contextualTable ~= 0 then
				finalTypes[index] = contextualTable
				ctx.cur[slot] = contextualTable
			end
		end
	end
	return nil, signature, chosen, bindings, conflicts, params, instantiated, instParams, instVariadic, instVariadicType, evolvingMask, expected, lastIsMulti, writtenCount
end

--- Check every written argument against the instantiated parameters, widen the objects a local
--- callee writes, apply predicate assertions, and re-choose when an argument was never.
---
---@param ctx lye.check.Context
---@param instruction integer
---@param calleeRecord lye.skeleton.Function?
---@param signature integer
---@param chosen integer
---@param bindings table<string, integer>
---@param conflicts table<integer, boolean>?
---@param params integer
---@param instantiated integer
---@param isStatement boolean
---@param instParams integer
---@param instVariadic boolean
---@param instVariadicType integer
---@param lastIsMulti boolean
---@param writtenCount integer
---@param evolvingMask integer
---@param expected integer
---@param argc integer
---@return integer chosen
---@return table<string, integer> bindings
---@return integer instantiated
---@return { index: integer, type: integer, negated: boolean, asserts: boolean }[]? predicates
---@return boolean partitionDead
local function checkCallArguments(ctx, instruction, calleeRecord, signature, chosen, bindings, conflicts, params, instantiated, instParams, instVariadic, instVariadicType, lastIsMulti, writtenCount, evolvingMask, expected, isStatement, argc)
	local ir = ctx.ir
	local store = ctx.store
	local flags = ir.c[instruction]
	local argSlots = ctx.argSlots
	local finalTypes = ctx.finalTypes
	local overloadCount = store:kindOf(signature) == KIND.fn and store:vecCount(3, signature) or 0
	local overloadReported = false
	local argFailed = false
	local argReported = 0
	-- A body whose signature only widens its overloads is the implementation, not a call form
	-- (TypeScript's rule): a call it accepts but no overload does matches nothing written.
	if chosen == signature and overloadCount > 0 and widensOverloads(ctx, signature, overloadCount) then
		local matched = false
		for overIndex = 1, overloadCount do
			local candidate = store:vecAt(3, signature, overIndex)
			if candidate ~= 0 and accepts(ctx, candidate, argc, finalTypes) then
				matched = true
				break
			end
		end
		if not matched and calls.reportNoOverload(ctx, instruction, signature, overloadCount) then
			overloadReported = true
			argFailed = true
		end
	end
	for index = 1, argc do
		if overloadReported then break end
		local wanted
		if index <= instParams then
			wanted = store:vecAt(1, instantiated, index)
		elseif instVariadic then
			wanted = instVariadicType
		else
			wanted = nil
		end
		-- A generic instantiated to a settled `unknown` still promises its constraint: `ipairs`
		-- takes a `table`, and an unknown value is not one.
		if wanted and wanted ~= 0 and store:kindOf(wanted) == KIND.unknown and index <= params then
			local pattern = store:vecAt(1, chosen, index)
			if store:kindOf(pattern) == KIND.generic then
				local name = store:textOf(pattern)
				local constraint = name and constraintOf(store, chosen, name) or 0
				if constraint ~= 0 then wanted = constraint end
			end
		end
		if wanted and wanted ~= 0 and not calls.isImplicitAny(ctx, wanted) and store:kindOf(wanted) ~= KIND.any and store:kindOf(
			wanted
		) ~= KIND.unknown and not hasGeneric(store, wanted, 0) and (not lastIsMulti or index <= writtenCount) then
			local have = finalTypes[index]
			if have == 0 then have = store:anyType() end
			-- The implicit receiver's nil is reported as a nil read at the receiver; it is not
			-- also a type mismatch against the method's declared self (decision 5).
			if index == 1 and (flags & ops.CALL_METHOD) ~= 0 and store:containsNil(have) then
				have = store:nonNil(have) or have
			end
			-- A `:` call's receiver is read through the same temporary that reads the method,
			-- which the field read may have made non-nil for its own lookup. The receiver the
			-- call passes is the name's own type, nil and all.
			if index == 1 and bit.band(flags, ops.CALL_METHOD) ~= 0 then
				local origin = (argSlots[1] or 0) ~= 0 and ctx.localOrigin[argSlots[1]] or 0
				if origin ~= 0 and ctx.cur[origin] ~= 0 then
					have = ctx.cur[origin]
					-- When the receiver parameter is the receiver's own class, the optionality is
					-- already the nil-read; repeating it as a type mismatch is noise. A wider
					-- parameter (`s: string|number` for a `string?` receiver) is still the written
					-- argument's check, which selfcheck-fixes:48 wants reported.
					local nonNil = store:nonNil(have)
					if nonNil ~= nil and nonNil == wanted then have = nonNil end
				end
			end
			-- Decision 5: an optional receiver is a nil read at the receiver, never also a
			-- mismatch against the method's declared self.
			if index == 1 and bit.band(flags, ops.CALL_METHOD) ~= 0 and store:containsNil(have) then
				have = store:nonNil(have) or have
			end
			ctx.ensureAliases(ctx, have)
			ctx.ensureAliases(ctx, wanted)
			local compared, haveGeneric = have, hasGeneric(store, have, 0)
			if store:kindOf(have) == KIND.generic then
				local constraint = genericConstraint(ctx, have)
				if constraint ~= 0 then compared, haveGeneric = constraint, hasGeneric(store, constraint, 0) end
			end
			-- A settled `unknown` is what the analyzer knows it does not know; it does not fit a
			-- typed place (Decision 14). One a guard made truthy or non-nil is a different
			-- promise: the guard proved presence, not a family, so it flows.
			local argSlot = argSlots[index]
			local explicit = argSlot ~= 0 and ctx.explicitUnknown[argSlot] ~= 0
			local settledUnknown = explicit and store:kindOf(have) == KIND.unknown and not store:hasFlag(have, FLAG.TRUTHY) and not store:hasFlag(
				have,
				FLAG.NONNIL
			)
			local pointerAccepted = ffiPointerAccepts(store, have, wanted)
			-- A constructor argument is checked as the literals it was written with, before the
			-- mutable shape widens them: `{ kind = "package" }` fits a field union even though
			-- the widened field reads `string`.
			local literalFits = false
			local reason = nil
			local at = calls.argumentNode(ctx, instruction, index)
			if at == 0 then at = ir.node[instruction] end
			local constructor = ctx.tree ~= nil and at ~= 0 and ctx.tree:kind(at) == ast.KIND.table
			if not pointerAccepted and argSlot ~= 0 then
				local root = ctx.localOrigin[argSlot]
				if root == 0 then root = argSlot end
				local literal = ctx.literalShape[root]
				-- An empty constructor has no field to record, so its own shape is the literal:
				-- `f({})` is still a constructor the target's fields are checked against.
				if literal == 0 and constructor and have == ctx.emptyObject then
					literal = have
				end
				if literal ~= 0 then
					ctx.ensureAliases(ctx, literal)
					if constructor then calls.checkFiniteRecordLiteral(ctx, wanted, literal, at) end
					if store:isAssignable(literal, wanted) then
						literalFits = true
						-- Assignability ignores fields the target does not declare. A fresh
						-- literal is not allowed them, so ask for the excess reason.
						if constructor then reason = store:explainAssignability(literal, wanted, true) end
					elseif constructor then
						reason = store:explainAssignability(literal, wanted, true)
					end
				end
			end
			if not pointerAccepted and not literalFits and have ~= wanted and not calls.tupleFits(ctx, argSlot, wanted) and (not unionFits(
				store,
				compared,
				wanted,
				0
			) and not haveGeneric and store:kindOf(compared) ~= KIND.extern or calls.tableKeyMismatch(store, have, wanted) or settledUnknown) then
				local label = diag.calleeName(ctx, instruction)
				ctx.inCallArg = true
				if store:kindOf(wanted) == KIND.never then
					local cases = unhandledCases(ctx, have)
					diag.emit(ctx, diag.CODE.type, at, 9, diag.pushString(ctx, cases))
				elseif overloadCount > 0 and not overloadReported and not (chosen == signature and store:genericNamesOf(chosen) ~= nil)
					and calls.overloadChoice(ctx, signature, chosen, overloadCount, argc) then
					if calls.reportNoOverload(ctx, instruction, signature, overloadCount) then overloadReported = true end
				elseif reason ~= nil then
					diag.emitReason(ctx, diag.CODE.type, at, 0, reason, label, wanted, have)
				else
					diag.emit(ctx, diag.CODE.type, at, 0, label, wanted, have)
				end
				ctx.inCallArg = false
				argFailed = true
				argReported = argReported | bit.lshift(1, index - 1)
			elseif reason ~= nil and (reason.kind == types.REASON.excess or reason.kind == types.REASON.missing) then
				local label = diag.calleeName(ctx, instruction)
				ctx.inCallArg = true
				diag.emitReason(ctx, diag.CODE.type, at, 0, reason, label, wanted, have)
				ctx.inCallArg = false
				argFailed = true
				argReported = argReported | bit.lshift(1, index - 1)
			end
			calls.noteUnsafeAny(ctx, wanted, have, at)
		end
	end
	-- A generic name a container fixed earlier in the call is not widened by a later container
	-- that claims another element: the second argument is the mismatched one.
	if conflicts and not overloadReported then
		for index in pairs(conflicts) do
			local flag = bit.lshift(1, index - 1)
			if index <= argc and bit.band(argReported, flag) == 0 then
				local wanted
				if index <= instParams then
					wanted = store:vecAt(1, instantiated, index)
				elseif instVariadic then
					wanted = instVariadicType
				end
				local have = finalTypes[index]
				if wanted ~= nil and wanted ~= 0 and have ~= nil and have ~= 0 then
					local at = calls.argumentNode(ctx, instruction, index)
					if at == 0 then at = ir.node[instruction] end
					local label = diag.calleeName(ctx, instruction)
					ctx.inCallArg = true
					diag.emit(ctx, diag.CODE.type, at, 0, label, wanted, have)
					ctx.inCallArg = false
					argFailed = true
					argReported = argReported | flag
				end
			end
		end
	end
	-- A table handed to a local function can be written through the parameter; after the
	-- argument check has used its field literals, the caller's shape is the widened one.
	local writesParams = calleeRecord ~= nil
	for index = 1, argc do
		if not writesParams then break end
		local slot = argSlots[index]
		if slot ~= 0 then
			local origin = ctx.localOrigin[slot]
			if origin == 0 then origin = slot end
			local held = ctx.cur[origin]
			if held ~= 0 and store:kindOf(held) == KIND.object then
				local widened = store:widenObjectFields(held)
				ctx.cur[origin] = widened
				if slot ~= origin then ctx.cur[slot] = widened end
			end
		end
	end
	local predicates = store:predicatesOf(instantiated)
	local rebound = false
	if predicates then
		for predicateIndex = 1, #predicates do
			local predicate = predicates[predicateIndex]
			if predicate.asserts then
				local argument = calls.argumentNode(ctx, instruction, predicate.index)
				if argument ~= 0 then
					local target = predicate.type
					local targetKind = store:kindOf(target)
					local integerTarget = targetKind == KIND.integer
					if targetKind == KIND.numberLiteral then
						local value = store:valueOf(target)
						if type(value) == "number" and value % 1 == 0 then integerTarget = true end
					end
					if integerTarget then
						local current = 0
						if predicate.index >= 1 and predicate.index <= argc then
							current = finalTypes[predicate.index]
						end
						local containsNumber = false
						if current ~= nil and current ~= 0 then
							local currentKind = store:kindOf(current)
							if currentKind == KIND.number then
								containsNumber = true
							elseif currentKind == KIND.union then
								for memberIndex = 1, store:vecCount(1, current) do
									if store:kindOf(store:vecAt(1, current, memberIndex)) == KIND.number then
										containsNumber = true
										break
									end
								end
							end
						end
						if containsNumber then target = store:numberType() end
					end
					narrowSubject(ctx, argument, 6, target)
				end
			end
		end
	end
	local flaggedCall = store:hasFlag(chosen, FLAG.NEVER_CANDIDATE)
	local partitionChanged, partitionDead = false, false
	if flaggedCall then
		partitionChanged, partitionDead = calls.partitionNever(ctx, instruction, signature, chosen, argc, finalTypes)
	end
	if partitionChanged then rebound = true end
	if partitionDead then
		ctx.dead = true
		ctx.deadName = diag.calleeName(ctx, instruction)
		ctx.deadReport = true
		ctx.deadStart = ir.node[instruction] ~= 0 and ctx.tree ~= nil and ctx.tree:start(ir.node[instruction]) or 0
	end
	if rebound then
		chosen = choose(ctx, signature, argc, finalTypes, 0)
		bindings = bindGenerics(ctx, chosen, finalTypes, argc, 0, evolvingMask)
		local reboundPreserve = {}
		bindExpectedGenerics(ctx, chosen, expected, bindings, reboundPreserve)
		if partitionChanged then
			local nameIds = store:genericNamesOf(chosen)
			if nameIds ~= nil then
				for index = 1, #nameIds do
					local name = store:nameTextOf(nameIds[index])
					if name then reboundPreserve[name] = true end
				end
			end
		end
		fillGenericDefaults(ctx, instruction, chosen, bindings, reboundPreserve)
		widenBindings(ctx, chosen, bindings, reboundPreserve)
		instantiated = store:instantiate(chosen, bindings)
	end
	if isStatement and not argFailed then
		local nodiscard = store:hasFlag(chosen, FLAG.NODISCARD)
		if not nodiscard then
			nodiscard = calleeRecord ~= nil and columns.annotationNodiscard(calleeRecord) or false
		end
		if nodiscard then
			local callName = diag.calleeName(ctx, instruction)
			diag.emit(ctx, diag.CODE.discard, ir.node[instruction], 0, callName)
		end
	end
	if store:hasFlag(chosen, FLAG.DEPRECATED) then
		local callName = diag.calleeName(ctx, instruction)
		diag.emit(ctx, diag.CODE.deprecated, ir.node[instruction], 2, callName)
	end
	-- A predicate on a generic callee (`ffi.istype(ct, v)`) narrows to the instantiated
	-- parameter type, so the branch facts read the instantiated signature.
	if predicates then ctx.callCallee[instruction] = instantiated end
	return chosen, bindings, instantiated, predicates, partitionDead
end

--- Resolve the protected-call and status-row shape of a call whose callee is `@forward`ed or
--- returns a `boolean, T` status pair.
---
---@param ctx lye.check.Context
---@param annotation lye.sig.FunctionAnnotation?
---@param argc integer
---@param argTypes ffi.array<ffi.uint32_t>
---@param argSlots ffi.array<ffi.uint32_t>
---@param resultCount integer
---@param chosen integer
---@param instantiated integer
---@return boolean protected
---@return integer protectedSuccess
---@return integer protectedCallee
---@return boolean unresolvedRequire
---@return integer[][]? statusRows
---@return integer[]? statusScoped
local function resolveProtectedCall(ctx, annotation, argc, argTypes, argSlots, resultCount, chosen, instantiated)
	local store = ctx.store
	local finalTypes = ctx.finalTypes
	-- A `@forward f ...` wrapper gives a boolean status and its callee's own results; the failure
	-- value is whatever the program raised. The annotation names the callee parameter and the
	-- first forwarded argument, so `pcall` and `xpcall` differ only in their annotations.
	local forward = annotation and annotation.forward
	local protected = forward ~= nil and forward.status == true and argc >= forward.callee
	local protectedSuccess = 0
	local protectedCallee = 0
	local unresolvedRequire = false
	if protected then
		local calleeArgPos = forward.callee
		-- The protected call forwards its remaining arguments to the callee, so a generic callee
		-- is instantiated from those arguments before its first result is read: `pcall(id, 1)`
		-- gives `1`, not the callee's open `T`. `xpcall` takes its handler before the forwarded
		-- arguments, so its value arguments start one position later.
		-- An inline function literal is typed into `finalTypes` (its contextual parameters
		-- included); the argument list still holds the untyped closure slot.
		local forwardedStart = forward.first or (calleeArgPos + 1)
		local forwardedCount = argc >= forwardedStart and argc - forwardedStart + 1 or 0
		local forwarded = {}
		for index = forwardedStart, argc do
			forwarded[index - forwardedStart + 1] = finalTypes[index] ~= 0 and finalTypes[index] or argTypes[index]
		end
		local calleeArgType = finalTypes[calleeArgPos] ~= 0 and finalTypes[calleeArgPos] or argTypes[calleeArgPos]
		local calleeType = calleeArgType
		protectedCallee = calleeType
		if forwardedCount > 0 then
			-- Pick the overload the forwarded arguments fit, exactly as the direct call does.
			calleeType = choose(ctx, calleeType, forwardedCount, forwarded, 0)
		end
		if store:kindOf(calleeType) == KIND.fn and store:genericNamesOf(calleeType) ~= nil and forwardedCount > 0 then
			local bindings = bindGenerics(ctx, calleeType, forwarded, forwardedCount, 0)
			calleeType = store:instantiate(calleeType, bindings)
		end
		protectedSuccess = firstResult(store, calleeType)
		-- The forwarded call goes through the same ffi rule a written `ffi.<call>(...)` does.
		-- Its callee is the function value `ffi.load`, not a source spelling, so identify it by
		-- the probe identity and hand its first forwarded literal to the one dialect rule.
		local ffiName = ffiCallNameOfValue(ctx, calleeType)
		if ffiName ~= nil then
			local written = ""
			if forwardedCount > 0 then
				local firstForwarded = finalTypes[forwardedStart] ~= 0 and finalTypes[forwardedStart] or argTypes[forwardedStart]
				if store:kindOf(firstForwarded) == KIND.stringLiteral then
					written = store:textOf(firstForwarded) or ""
				end
			end
			local hooked = sigFfi.callOfLiteral(ctx.ws, ctx.file, ffiName, written)
			if hooked ~= 0 then protectedSuccess = hooked end
		end
		-- An inline closure whose body forwards an untracked value (a missing require) has no
		-- written return; its open `any` is the unknown the guarded continuation should use.
		local firstSlot = argSlots[calleeArgPos] or 0
		if protectedSuccess ~= 0 and store:kindOf(protectedSuccess) == KIND.any and firstSlot ~= 0 and ctx.closureOfSlot[firstSlot] ~= 0 then
			protectedSuccess = store:unknownType()
		end
		-- `pcall(require, "name")` protects a module load: its second result is the module's
		-- export, not the first result of the `require` function value. The loader is named by
		-- its `@module-load` annotation, so any wrapper or loader takes the same path.
		local loader = moduleLoadOfSlot(ctx, argSlots[calleeArgPos] or 0, calleeArgType)
		if loader ~= nil and forwardedCount > 0 then
			local namePosition = forwardedStart + loader - 1
			local nameType = namePosition <= argc and argTypes[namePosition] or 0
			if nameType ~= 0 and store:kindOf(nameType) == KIND.stringLiteral then
				local moduleName = store:textOf(nameType) or ""
				local known = ctx.ws.prelude ~= nil and ctx.ws.prelude.modules ~= nil and ctx.ws.prelude.modules[moduleName] ~= nil
				if not known then
					local record = ctx.ws.files[ctx.file]
					known = record ~= nil -- A file-existence answer must not run the host module loader: the load is the
						 -- side effect the guard is tested for. Only a real file is read.
						and resolve.moduleFile(ctx.ws.config, moduleName, record.path) ~= nil
				end
				if known then
					local module = sigModule.moduleType(ctx.ws, ctx.file, moduleName)
					if module ~= 0 then protectedSuccess = module end
				else
					protectedSuccess = store:unknownType()
					unresolvedRequire = true
				end
			end
		end
	end
	-- A signature shaped `boolean, T` is a status/protected pair: a truthiness fact on the
	-- status selects the success value, and the failure edge is the error object. The rows are
	-- the same shape `pcall` answers, keyed by the instantiated signature.
	---@type integer[][]
	local statusRows
	---@type integer[]
	local statusScoped
	if resultCount >= 2 and not protected and store:genericNamesOf(chosen) ~= nil then
		local chosenReturns = store:vecCount(2, chosen)
		if chosenReturns >= 2 and store:kindOf(store:vecAt(2, chosen, 1)) == KIND.boolean and hasGeneric(
			store,
			store:vecAt(2, chosen, 2),
			0
		) then
			local cache = ctx.ws.statusRows
			if cache == nil then
				cache = {}
				ctx.ws.statusRows = cache
			end
			local held = cache[instantiated]
			if held ~= nil then
				statusRows, statusScoped = held.rows, held.scoped
			else
				statusRows = {
					{ store:booleanLiteral(true), store:vecAt(2, instantiated, 2) },
					{ store:booleanLiteral(false), store:anyType() }
				}
				statusScoped = { 0, 1 }
				cache[instantiated] = { rows = statusRows, scoped = statusScoped }
			end
		end
	end
	return protected, protectedSuccess, protectedCallee, unresolvedRequire, statusRows, statusScoped
end

--- Publish a call's first result and its result rows: the predicate, indexed-return and
--- non-nil overrides, never-return dead code, spread and protected rows, the call's result
--- group, and the `ipairs`/`pairs`/`select` builtin answers.
---
---@param ctx lye.check.Context
---@param instruction integer
---@param callee integer
---@param calleeIsType boolean
---@param calleeRecord lye.skeleton.Function?
---@param annotation lye.sig.FunctionAnnotation?
---@param safeChain boolean
---@param resultCount integer
---@param argc integer
---@param argTypes ffi.array<ffi.uint32_t>
---@param argSlots ffi.array<ffi.uint32_t>
---@param builtins lye.check.BuiltinProbe?
---@param patternSubject string?
---@param patternInfo lye.check.PatternInfo?
---@param params integer
---@param chosen integer
---@param bindings table<string, integer>
---@param instantiated integer
---@param predicates { index: integer, type: integer, negated: boolean, asserts: boolean }[]?
---@param partitionDead boolean
---@param protected boolean
---@param protectedSuccess integer
---@param protectedCallee integer
---@param unresolvedRequire boolean
---@param statusRows integer[][]?
---@param statusScoped integer[]?
---@return integer
local function finishCallResult(ctx, instruction, callee, calleeIsType, calleeRecord, annotation, safeChain, resultCount, argc, argTypes, argSlots, builtins, patternSubject, patternInfo, params, chosen, bindings, instantiated, predicates, partitionDead, protected, protectedSuccess, protectedCallee, unresolvedRequire, statusRows, statusScoped)
	local ir = ctx.ir
	local store = ctx.store
	local dst = ir.dst[instruction]
	local calleeSlot = ir.a[instruction]
	local finalTypes = ctx.finalTypes
	local returns = store:vecCount(2, instantiated)
	local selfRecursive = ctx.fn ~= 0 and calleeSlot ~= 0 and ctx.fnSlot[calleeSlot] == ctx.fn
	local flaggedCall = store:hasFlag(chosen, FLAG.NEVER_CANDIDATE)
	local selfFirst = 0
	if selfRecursive then
		if ctx.retMax > 0 then
			selfFirst = ctx.retTypes[1] or store:neverType()
		else
			-- The body has returned nothing yet: the recursive call's value is not known, not
			-- `never`. Answering `never` marked the path dead and made the function never return.
			selfFirst = store:unknownType()
		end
	end
	-- A `---@return value is T` line says what the call proves, not what it gives back: a
	-- predicate callee with no other return answers whether the test held, so its value is a
	-- boolean. Without that, a condition on it read `nil` and its true edge was unreachable.
	local predicateOnly = predicates ~= nil and returns == 0 and selfFirst == 0
	local first = selfFirst ~= 0 and selfFirst or (predicateOnly and types.BOOLEAN or (returns > 0 and store:vecAt(
		2,
		instantiated,
		1
	) or store:nilType()))
	local resultOverride = 0
	local nonnilArg = annotation and annotation.nonnil or 0
	if nonnilArg > 0 and nonnilArg <= argc and argSlots[nonnilArg] ~= nil and argSlots[nonnilArg] ~= 0 and first ~= 0 then
		local baseType = finalTypes[nonnilArg] ~= 0 and finalTypes[nonnilArg] or argTypes[nonnilArg]
		if baseType ~= 0 and calls.positiveLength(ctx, argSlots[nonnilArg], baseType) then
			local nonNil = store:nonNil(first)
			if nonNil ~= nil and nonNil ~= 0 then
				resultOverride = nonNil
				first = nonNil
			end
		end
	end
	-- `rawget(t, "field")` is a read at a key the call preserves: the definitions type it as a
	-- map lookup, which a class with declared fields is not. Indexing the first argument by the
	-- literal key is what the call means, so the answer is that field's type.
	-- A declared indexed-access result (`---@return T[K]`, as `rawget` writes it) is read
	-- through the field the key names: the store's own indexed access cannot see a class's
	-- signature-declared fields, and the checker's field read can. This is the return's shape,
	-- not the callee's name, so any function written that way resolves the same.
	local firstOverride = 0
	if selfFirst == 0 and returns > 0 then
		local declaredFirst = store:vecAt(2, chosen, 1)
		if declaredFirst ~= 0 and store:kindOf(declaredFirst) == KIND.indexed then
			-- A generic in the return is resolved from the written argument that filled it,
			-- not from the binding: a binding is widened (`"x"` becomes `string`), and the
			-- key's literal is exactly what names the field.
			local objectType = actualFor(store, chosen, params, argc, finalTypes, argTypes, store:aOf(declaredFirst))
			local keyType = actualFor(store, chosen, params, argc, finalTypes, argTypes, store:bOf(declaredFirst))
			if objectType ~= 0 and keyType ~= 0 and store:kindOf(keyType) == KIND.stringLiteral then
				local keyText = store:textOf(keyType) or ""
				local held = ctx.fieldOfName ~= nil and ctx.fieldOfName(ctx, objectType, keyText) or 0
				if held ~= 0 then firstOverride = held end
			end
		end
	end
	if store:kindOf(first) == KIND.fn then first = store:instantiate(first, bindings) end
	-- Only a declaration that promises it never returns kills the continuation. An inferred
	-- return can be `never` because a value it read sat at the bottom of a cycle; a body with
	-- `return` statements and no written returns is not a promise.
	if store:kindOf(first) == KIND.never then
		local sourceFile, sourceFn = diag.calleeSource(ctx, instruction)
		if sourceFile == nil then
			-- A local function read inside a child body is an upvalue: the captured
			-- declaration names the body, like the forwarded-result path reads it.
			local slot = ctx.callSlot and ctx.callSlot[instruction] or 0
			local up = slot ~= 0 and ctx.localUp[slot] or 0
			if up ~= 0 and ctx.upFn[up] ~= 0 then sourceFile, sourceFn = ctx.file, ctx.upFn[up] end
		end
		local fileRecord = sourceFile ~= nil and ctx.ws.files[sourceFile] or nil
		local record = fileRecord ~= nil and fileRecord.skeleton ~= nil and fileRecord.skeleton.functions[sourceFn] or nil
		if record ~= nil and record.skeleton ~= nil and columns.annotationReturnCount(record) == 0 and not (columns.returnCount(
			record
		) == 0 and record.fallsOffEnd == false) then
			first = store:unknownType()
		end
	end
	if store:kindOf(first) == KIND.never and (not flaggedCall or partitionDead) then
		ctx.dead = true
		ctx.deadName = diag.calleeName(ctx, instruction)
		ctx.deadReport = true
		-- Where the never-returning call is written: a continuation statement before it in the
		-- source cannot be the dead code it makes (a closure body laid out after its parent).
		ctx.deadStart = ir.node[instruction] ~= 0 and ctx.tree ~= nil and ctx.tree:start(ir.node[instruction]) or 0
	end
	local count = resultCount
	if count <= 0 then count = 1 end
	local spread = store:hasFlag(instantiated, FLAG.SPREAD)
	if protected and resultCount <= 0 and protectedCallee ~= 0 and store:kindOf(protectedCallee) == KIND.fn then
		-- `pcall(f)` used where every result is wanted forwards the callee's returns after the
		-- status; the count must name them, or a caller's argument expansion sees only the status.
		local forwardedReturns = store:vecCount(2, protectedCallee)
		if forwardedReturns > 0 then count = math.max(count, 2 + forwardedReturns) end
		if store:hasFlag(protectedCallee, FLAG.SPREAD) then count = math.max(count, 3) end
	end
	local patternValues
	if not protected then
		if patternInfo ~= nil and patternSubject ~= nil then
			patternValues = pattern.values(ctx, patternSubject, patternInfo)
		elseif patternSubject == "gmatch" then
			patternValues = { pattern.gmatchFallback(ctx) }
		end
	end
	if protected then
		local values = { store:booleanType(), protectedSuccess }
		local calleeFn = protectedCallee ~= 0 and store:kindOf(protectedCallee) == KIND.fn
		local calleeReturns = calleeFn and store:vecCount(2, protectedCallee) or 0
		for index = 3, count do
			local position = index - 1
			local forwarded = 0
			if calleeFn then
				if position <= calleeReturns then
					forwarded = store:vecAt(2, protectedCallee, position)
				elseif store:hasFlag(protectedCallee, FLAG.SPREAD) and calleeReturns > 0 then
					forwarded = store:vecAt(2, protectedCallee, calleeReturns)
				end
			end
			values[index] = forwarded ~= 0 and forwarded or store:anyType()
		end
		writeResults(ctx, dst, count, nil, values)
		-- A caller expanding this call's results (an argument list, a `select`) reads the
		-- forwarded list itself, not just the instruction's result count.
		ctx.callVector[dst] = values
		if unresolvedRequire or (protectedSuccess ~= 0 and store:kindOf(protectedSuccess) == KIND.unknown and argSlots[1] ~= nil and ctx.closureOfSlot[argSlots[1]] ~= 0) then
			-- The checked call resolved no module (or a guarded closure forwards one): the value
			-- it handed back is the unknown the caller tested away or failed to test.
			ctx.explicitUnknown[dst + 1] = 1
		end
	else
		for index = 1, count do
			local slot = dst + index - 1
			clearResultSlot(ctx, slot)
			if patternValues ~= nil then
				ctx.cur[slot] = patternValues[index] or store:nilType()
			elseif predicateOnly then
				ctx.cur[slot] = types.BOOLEAN
			elseif index <= returns then
				local result = store:vecAt(2, instantiated, index)
				if index == 1 and firstOverride ~= 0 then result = firstOverride end
				if index == 1 and resultOverride ~= 0 then result = resultOverride end
				if store:kindOf(result) == KIND.fn then result = store:instantiate(result, bindings) end
				local resultKind = store:kindOf(result)
				if index == 1 and safeChain and resultKind ~= KIND.error and resultKind ~= KIND["nil"] and not store:containsNil(
					result
				) then
					result = store:union2(result, store:nilType())
				end
				ctx.cur[slot] = result
			elseif spread and returns > 0 then
				local forwarded = forwardedResult(ctx, instruction, index)
				if forwarded == 0 then
					-- A variadic annotation (`---@return T...`) has one held row: every position
					-- past it is that row's element type. A body-spread row that names a real
					-- value list is answered by `forwardedResult`; repeating the last declared
					-- return there mixed one return statement's value into another's position.
					forwarded = store:vecAt(2, instantiated, returns)
					if forwarded ~= 0 and store:kindOf(forwarded) == KIND.fn then
						forwarded = store:instantiate(forwarded, bindings)
					end
				end
				ctx.cur[slot] = forwarded ~= 0 and forwarded or store:anyType()
			else
				ctx.cur[slot] = store:nilType()
			end
		end
	end
	if not predicateOnly and not protected then
		if patternValues ~= nil then
			-- The pattern decides every result, including the ones past the requested count that
			-- a `return s:match(p)` forwards: they are its captures, not the definitions' `any ...`.
			ctx.callVector[dst] = patternValues
		else
			local written = calleeRecord ~= nil and columns.annotationReturnCount(calleeRecord) or 0
			if written > 0 then
				for index = 1, math.min(count, returns, written) do
					-- The declared return, not the instantiated one: `---@return T` bound to an
					-- unknown argument is inference, `---@return unknown` is the writer's promise.
					local declared = store:vecAt(2, chosen, index)
					if declared ~= 0 and store:kindOf(declared) == KIND.unknown then
						ctx.explicitUnknown[dst + index - 1] = 1
					end
				end
			end
			local vector = assert(ctx.callVector)[dst] or {}
			for index = 1, returns do
				local value = store:vecAt(2, instantiated, index)
				if index == 1 and resultOverride ~= 0 then value = resultOverride end
				if store:kindOf(value) == KIND.fn then value = store:instantiate(value, bindings) end
				vector[index] = value
			end
			for index = returns + 1, #vector do vector[index] = nil end
			ctx.callVector[dst] = vector
		end
	end
	if count >= 2 and not predicateOnly then
		local rows, rowScoped, rowDeclared
		if protected then
			-- A protected call protects an unresolved require too: its success answer is the
			-- unknown the caller tested away.
			rows, rowScoped = protectedRows(ctx, unresolvedRequire and store:unknownType() or protectedSuccess)
		elseif patternValues ~= nil and patternInfo ~= nil and patternSubject ~= nil and patternSubject ~= "gmatch" then
			rows = pattern.rows(ctx, patternSubject, patternInfo)
		else
			local sourceFile, sourceFn = diag.calleeSource(ctx, instruction)
			if sourceFile == nil then
				-- A module-local function read inside a child body is an upvalue. Its captured
				-- declaration names the body whose return rows the call forwards; the callable's
				-- type does not carry that identity.
				local slot = ctx.callSlot and ctx.callSlot[instruction] or 0
				local up = slot ~= 0 and ctx.localUp[slot] or 0
				if up ~= 0 and ctx.upFn[up] ~= 0 then
					sourceFile, sourceFn = ctx.file, ctx.upFn[up]
				end
			end
			if sourceFile ~= nil and sourceFn ~= nil then
				rows = sig.returnRowsFor(ctx.ws, sourceFile, sourceFn)
				-- A written `---@return` is the caller's contract: a body answer may narrow it
				-- inside a region, never replace it (`---@return string?` keeps the family even
				-- when one return statement writes a literal).
				local fileRecord = ctx.ws.files[sourceFile]
				local record = fileRecord ~= nil and fileRecord.skeleton.functions[sourceFn] or nil
				rowDeclared = record ~= nil and columns.annotationReturnCount(record) or 0
			end
			if rows ~= nil and #rows > 1 then
				local noBindings = bindings == nil or next(bindings) == nil
				local rowTypes = ctx.ws.returnRowTypes
				local cached = noBindings and rowTypes and rowTypes[chosen] or nil
				if cached == nil or #cached ~= #rows then
					for rowIndex = 1, #rows do
						local source = rows[rowIndex]
						local row = {}
						for position = 1, count do
							local value = source[position] or store:nilType()
							if not noBindings then
								value = substitute.substitute(store, value, bindings)
							end
							row[position] = value
						end
						rows[rowIndex] = row
					end
					if noBindings then
						if rowTypes == nil then rowTypes = {}; ctx.ws.returnRowTypes = rowTypes end
						rowTypes[chosen] = rows
					end
				else
					rows = cached
				end
			elseif rows == nil or #rows <= 1 then
				-- Same-shaped overloads are alternatives too: the primary return row plus each
				-- overload's return row.
				local base = callee
				local overloadCount = store:vecCount(3, base)
				if overloadCount == 0 and base ~= chosen then
					base = chosen
					overloadCount = store:vecCount(3, base)
				end
				if overloadCount > 0 then
					local alternatives = { base }
					for overIndex = 1, overloadCount do
						alternatives[#alternatives + 1] = store:vecAt(3, base, overIndex)
					end
					local built = {}
					local scoped = {}
					for overIndex = 1, #alternatives do
						local one = alternatives[overIndex]
						local row = {}
						local returned = store:vecCount(2, one)
						for position = 1, count do
							local value
							if position <= returned then
								value = store:vecAt(2, one, position)
								if value == 0 then value = store:nilType() end
							else
								value = store:nilType()
							end
							row[position] = value
						end
						built[#built + 1] = row
						-- An overload's answers are alternatives of the *signature*: the chosen
						-- overload's position-wise value is the base, and a fact on the status
						-- only proves another alternative inside the edge's region.
						scoped[#scoped + 1] = 1
					end
					rows, rowScoped = built, scoped
				end
			end
			if (rows == nil or #rows <= 1) and statusRows ~= nil then
				rows, rowScoped = statusRows, statusScoped
			end
		end
		attachResultGroup(ctx, dst, count, rows, rowScoped, rowDeclared)
	end
	local isIpairs = builtins ~= nil and builtins.ids[BI_IPAIRS] ~= 0 and callee == builtins.ids[BI_IPAIRS]
	local isPairs = builtins ~= nil and builtins.ids[BI_PAIRS] ~= 0 and callee == builtins.ids[BI_PAIRS]
	if (isIpairs or isPairs) and argc >= 1 and resultCount >= 2 then
		local tableType = argTypes[1]
		local element = store:anyType()
		local keyType = store:anyType()
		local kind = tableType ~= 0 and store:kindOf(tableType) or KIND.any
		---@param member integer
		---@return integer element 0 when the member contributes no entries
		---@return integer keyType 0 when the member contributes no entries
		local function partsOf(member)
			local memberKind = store:kindOf(member)
			if memberKind == KIND.never then return 0, 0 end
			local memberIndex = store:indexOf(member)
			local arrayParent = memberKind == KIND.class and store:classArrayAncestor(member) or 0
			local memberElement, memberKey = store:anyType(), store:anyType()
			if memberKind == KIND.array then
				memberElement = store:aOf(member)
				memberKey = store:numberType()
			elseif memberKind == KIND.class and arrayParent ~= 0 then
				memberElement = store:aOf(arrayParent)
				memberKey = store:numberType()
			elseif not memberIndex and memberKind == KIND.class and store:fieldCount(member) == 0 then
				local sourceFile, sourceClass = sig.classSourceOf(ctx.ws, member)
				if sourceFile ~= 0 then
					local names = sigFields.classFieldNames(ctx.ws, sourceFile, sourceClass)
					local members, count = {}, 0
					for field = 1, #names do
						local held = sigFields.fieldOf(ctx.ws, sourceFile, sourceClass, names[field])
						if held ~= 0 then
							count = count + 1
							members[count] = held
						end
					end
					if count > 0 then
						memberElement = store:widenLiterals(store:union(members, #(members)))
						memberKey = store:stringType()
					end
				end
			elseif not memberIndex and (memberKind == KIND.object or memberKind == KIND.class)
				and store:fieldCount(member) > 0 then
				local members = {}
				for field = 1, store:fieldCount(member) do
					members[field] = store:fieldTypeAt(member, field)
				end
				memberElement = store:widenLiterals(store:union(members, #(members)))
				memberKey = store:stringType()
			elseif memberIndex then
				memberElement = memberIndex.type or memberElement
				memberKey = memberIndex.keyType or store:anyType()
				if memberIndex.key and memberIndex.keyType == nil then
					-- `table<string, V>` keeps its key as a written name rather than a row.
					if memberIndex.key == "string" then
						memberKey = store:stringType()
					elseif memberIndex.key == "number" or memberIndex.key == "integer" then
						memberKey = store:numberType()
					end
				end
			elseif memberKind == KIND.object and store:fieldCount(member) == 0 then
				-- An inferred empty table yields no entries; alongside an array branch it must
				-- not poison the loop element with `any`.
				return 0, 0
			end
			return memberElement, memberKey
		end
		if kind == KIND.union then
			local elements, elementCount = {}, 0
			local keys, keyCount = {}, 0
			for memberIndex = 1, store:vecCount(1, tableType) do
				local member = store:vecAt(1, tableType, memberIndex)
				local memberElement, memberKey = partsOf(member)
				if memberElement ~= 0 then
					elementCount = elementCount + 1
					elements[elementCount] = memberElement
				end
				if memberKey ~= 0 then
					keyCount = keyCount + 1
					keys[keyCount] = memberKey
				end
			end
			if elementCount > 0 then element = store:union(elements, elementCount) end
			if keyCount > 0 then keyType = store:union(keys, keyCount) end
		else
			local memberElement, memberKey = partsOf(tableType)
			if memberElement ~= 0 then element = memberElement end
			if memberKey ~= 0 then keyType = memberKey end
			if kind == KIND.array then
				-- A list literal keeps the literals it was written with for the loop that walks it.
				local tableSlot = argSlots[1]
				local root = tableSlot ~= 0 and ctx.localOrigin[tableSlot] or 0
				if root ~= 0 then
					local literal = ctx.literalShape[root]
					if literal ~= 0 and store:kindOf(literal) == KIND.array then
						element = store:aOf(literal)
					end
				end
			end
		end
		local params = { tableType }
		local returns
		if isIpairs then
			returns = { types.NUMBER, element }
		else
			returns = { keyType, element }
		end
		local iterator = store:fn(params, returns)
		local sourceType = tableType
		for _ = 1, 16 do
			if store:kindOf(sourceType) ~= KIND.alias then break end
			local body = store:aliasBody(sourceType)
			if body == nil or body == 0 then break end
			sourceType = body
		end
		local sourceKind = sourceType ~= 0 and store:kindOf(sourceType) or 0
		if isPairs and (sourceKind == KIND.class
			or (sourceKind == KIND.object and store:fieldCount(sourceType) > 0)) then
			local flow = ctx.pairFlow
			if flow == nil then flow = {}; ctx.pairFlow = flow end
			flow[-iterator] = sourceType
		end
		ctx.cur[dst] = iterator
		if resultCount >= 2 then ctx.cur[dst + 1] = tableType end
		if resultCount >= 3 then
			ctx.cur[dst + 2] = isIpairs and types.NUMBER or store:nilType()
		end
		if returns[2] == 0 then ctx.cur[dst] = iterator end
		first = iterator
		ctx.typeOf[instruction] = iterator
	end
	-- `select` answers from the value list it indexes: a count for `"#"`, and the arguments
	-- from a written index on, so `select(2, f())` keeps the types `f` gave each position.
	local isSelect = builtins ~= nil and builtins.ids[BI_SELECT] ~= 0 and callee == builtins.ids[BI_SELECT]
	if isSelect and argc >= 1 then
		local selector = argTypes[1]
		local selectorKind = selector ~= 0 and store:kindOf(selector) or 0
		local position
		if selectorKind == KIND.numberLiteral then
			position = store:valueOf(selector)
		elseif selectorKind == KIND.number and ctx.tree then
			-- `-1` is a unary minus over a constant, so its slot is just a number; the written
			-- literal is what names the position from the end.
			local tree = ctx.tree --[[@as lye.Tree]]
			local argument = calls.argumentNode(ctx, instruction, 1)
			if argument ~= 0 and tree:kind(argument) == ast.KIND.unary and tree:op(argument) == "-" then
				local operand = tree:operand(argument) --[[@as integer]]
				if operand ~= 0 then
					local operandKind = tree:kind(operand)
					if operandKind == ast.KIND.number or operandKind == ast.KIND.literal then
						local text = tree:text(operand)
						local value = text and tonumber(text)
						if value then position = -value end
					end
				end
			end
		end
		-- A vararg argument has no fixed length: any position past the arguments so far answers
		-- its element type, and a position from the end is its element as well.
		local varargTail = argc >= 1 and argSlots[argc] == 0 and argTypes[argc] == (ctx.varargType or 0)
		if position ~= nil then
			local from = position >= 0 and position + 1 or argc + position + 1
			for index = 1, count do
				local at = from + index - 1
				local value
				if at >= 2 and at <= argc then
					value = argTypes[at]
				elseif at > argc and varargTail then
					-- A position past the arguments is the vararg element; a forwarded result
					-- list (pcall) is already part of `argc`, because its call vector expands
					-- there.
					value = ctx.varargType or store:anyType()
				end
				ctx.cur[dst + index - 1] = value or store:nilType()
			end
			first = ctx.cur[dst]
			ctx.typeOf[instruction] = first
		elseif selectorKind == KIND.stringLiteral and store:textOf(selector) == "#" then
			-- The count is one integer, whatever the pack holds; a later position of the list is
			-- the nil that follows it.
			first = store:integerType()
			for index = 1, count do ctx.cur[dst + index - 1] = index == 1 and first or store:nilType() end
			ctx.typeOf[instruction] = first
		else
			-- A non-constant selector can give any value of the pack: every position of the
			-- result list is their union.
			local values, valueCount = {}, 0
			for at = 2, argc do
				local held = argTypes[at]
				if held ~= nil and held ~= 0 then
					valueCount = valueCount + 1
					values[valueCount] = held
				end
			end
			if varargTail then
				valueCount = valueCount + 1
				values[valueCount] = ctx.varargType or store:anyType()
			end
			first = valueCount == 0 and store:nilType() or store:union(values, valueCount)
			for index = 1, count do ctx.cur[dst + index - 1] = first end
			ctx.typeOf[instruction] = first
		end
	end
	local flow = ctx.pairFlow
	if flow ~= nil and count >= 2 then
		---@type integer
		local pairSource = flow[-callee] or (callee ~= instantiated and flow[-instantiated]) or 0
		if pairSource ~= 0 then
			flow[dst] = pairSource * 4 + 1
			flow[dst + 1] = pairSource * 4 + 2
		end
	end
	-- A call can be typed more than once (a branch re-check, a tail). The wider result list is the
	-- one a caller expanding this call's results needs: a later single-result pass must not hide
	-- the forwarded positions a multret pass wrote.
	local heldMulti = ctx.multiCount[dst] or 0
	ctx.multiCount[dst] = heldMulti > count and heldMulti or count
	ctx.isTypeCall[dst] = calleeIsType and 1 or 0
	ctx.typeOf[instruction] = first
	return first
end

---@param ctx lye.check.Context
---@param instruction integer
---@return integer
function calls.typeCall(ctx, instruction)
	local ir = ctx.ir
	local calleeSlot = ir.a[instruction]
	local calleeNode = diag.callBaseNode(ctx, instruction)
	local flags = ir.c[instruction]
	local resultCount = flags >> ops.CALL_COUNT_SHIFT
	local isStatement = flags & ops.CALL_STATEMENT ~= 0
	local argc = calls.collectArguments(ctx, ir.b[instruction])
	local argTypes = ctx.argTypes
	local argSlots = ctx.argSlots

	local callee, calleeIsType, annotation, safeChain =
		resolveCallCallee(ctx, instruction, calleeSlot, calleeNode, argc, argSlots)

	local early
	local calleeRecord, builtins, patternSubject, patternInfo, patternArgIndex, patternReplacement, patternParams
	early, callee, annotation, calleeRecord, builtins, patternSubject, patternInfo, patternArgIndex, patternReplacement, patternParams =
		earlyCallHooks(ctx, instruction, callee, calleeIsType, annotation, safeChain, calleeNode, resultCount, argc)
	if early ~= nil then return early end

	local signature, chosen, bindings, conflicts, params, instantiated, instParams, instVariadic, instVariadicType, evolvingMask, expected, lastIsMulti, writtenCount
	early, signature, chosen, bindings, conflicts, params, instantiated, instParams, instVariadic, instVariadicType, evolvingMask, expected, lastIsMulti, writtenCount =
		chooseCallOverload(
			ctx,
			instruction,
			callee,
			annotation,
			argc,
			argTypes,
			argSlots,
			isStatement,
			patternReplacement,
			patternParams,
			patternSubject,
			patternInfo,
			patternArgIndex
		)
	if early ~= nil then return early end

	local predicates, partitionDead
	chosen, bindings, instantiated, predicates, partitionDead = checkCallArguments(
		ctx,
		instruction,
		calleeRecord,
		signature,
		chosen,
		bindings,
		conflicts,
		params,
		instantiated,
		instParams,
		instVariadic,
		instVariadicType,
		lastIsMulti,
		writtenCount,
		evolvingMask,
		expected,
		isStatement,
		argc
	)

	local protected, protectedSuccess, protectedCallee, unresolvedRequire, statusRows, statusScoped =
		resolveProtectedCall(ctx, annotation, argc, argTypes, argSlots, resultCount, chosen, instantiated)

	return finishCallResult(
		ctx,
		instruction,
		callee,
		calleeIsType,
		calleeRecord,
		annotation,
		safeChain,
		resultCount,
		argc,
		argTypes,
		argSlots,
		builtins,
		patternSubject,
		patternInfo,
		params,
		chosen,
		bindings,
		instantiated,
		predicates,
		partitionDead,
		protected,
		protectedSuccess,
		protectedCallee,
		unresolvedRequire,
		statusRows,
		statusScoped
	)
end

return calls
