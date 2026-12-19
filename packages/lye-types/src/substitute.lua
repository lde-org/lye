--[[
	Type variables: whether a type still names one, substitution, conditionals.

	A conditional whose branches are still text keeps them until the check and the pattern are
	known. The branch is parsed only when the condition selects it, which is what lets a recursive
	alias terminate instead of expanding both sides forever. Substitution rebuilds the structure
	through the constructors, so its answer is interned like any other type.
]]

local bit = require("bit")
local kind = require("lye-types.kind")
local store = require("lye-types.store")

local KIND = kind.KIND
local FLAG = kind.FLAG

local Methods = store.Methods
local kindOf = store.kindOf
local vecAt = store.vecAt
local vecCount = store.vecCount
local fieldCount = store.fieldCount
local fieldNameAt = store.fieldNameAt
local fieldTypeAt = store.fieldTypeAt
local indexOf = store.indexOf
local classDef = store.classDef
local flagsOf = store.flagsOf
local intern = store.intern
local classWords = {}

local substitute = {}
---@type table<integer, table<integer, integer>>
local seenPool = {}
---@type table<integer, integer[]>
local seenKeysPool = {}
---@type table<integer, integer>
local seenKeyCount = {}
local substituteDepth = 0

---@return table<integer, integer>
---@return integer[]
---@return integer
local function acquireSeen()
	substituteDepth = substituteDepth + 1
	local seen = seenPool[substituteDepth] --[[@as table<integer, integer>?]]
	if not seen then
		seen, seenKeysPool[substituteDepth], seenKeyCount[substituteDepth] = {}, {}, 0
		seenPool[substituteDepth] = seen
	end
	local keys = seenKeysPool[substituteDepth]
	---@cast keys integer[]
	return seen, keys, substituteDepth
end

---@param seen table<integer, integer>
---@param keys integer[]
---@param count integer
local function releaseSeen(seen, keys, count)
	for index = 1, count do seen[keys[index] --[[@as integer]]] = nil end
	substituteDepth = substituteDepth - 1
end

local conditionalWords = { 0, 0, 0, 0 }

local symbolicSeen = {}
local symbolicGeneration = 0

---@param st lye.types.Store
---@param id integer
---@return boolean
local function symbolicWalk(st, id)
	if symbolicSeen[id] == symbolicGeneration then return false end
	symbolicSeen[id] = symbolicGeneration
	local typeKind = kindOf(st, id)
	if typeKind == KIND.extern or typeKind == KIND.generic then return true end
	if typeKind == KIND.infer then return false end
	if typeKind == KIND.union or typeKind == KIND.intersection then
		for index = 1, vecCount(st, 1, id) do
			if symbolicWalk(st, vecAt(st, 1, id, index)) then return true end
		end
		return false
	end
	if typeKind == KIND.array or typeKind == KIND.length or typeKind == KIND.keyof then
		return symbolicWalk(st, store.aOf(st, id))
	end
	if typeKind == KIND.indexed then
		return symbolicWalk(st, store.aOf(st, id)) or symbolicWalk(st, store.bOf(st, id))
	end
	if typeKind == KIND.operation then
		local right = store.bOf(st, id)
		return symbolicWalk(st, store.aOf(st, id)) or (right ~= 0 and symbolicWalk(st, right))
	end
	-- A conditional row exists only while it waits for its operands (a type variable, or an
	-- enclosing conditional's `infer` capture), so it is open until substitution decides it.
	if typeKind == KIND.conditional then return true end
	if typeKind == KIND.mapped then return symbolicWalk(st, store.aOf(st, id)) end
	if typeKind == KIND.alias then
		-- A deferred application is as symbolic as its arguments: its body is not substituted
		-- until a reader asks for it, and an argument naming a parameter keeps it open.
		local argCount = Methods.aliasArgCount(st, id)
		for index = 1, argCount do
			if symbolicWalk(st, Methods.aliasArgAt(st, id, index)) then return true end
		end
		return false
	end
	if typeKind == KIND.class then
		for index = 1, vecCount(st, 1, id) do
			if symbolicWalk(st, vecAt(st, 1, id, index)) then return true end
		end
		return false
	end
	if typeKind == KIND.fn then
		for index = 1, vecCount(st, 1, id) do
			if symbolicWalk(st, vecAt(st, 1, id, index)) then return true end
		end
		for index = 1, vecCount(st, 2, id) do
			if symbolicWalk(st, vecAt(st, 2, id, index)) then return true end
		end
		return false
	end
	if typeKind == KIND.object then
		for index = 1, fieldCount(st, id) do
			if symbolicWalk(st, fieldTypeAt(st, id, index)) then return true end
		end
		local index = indexOf(st, id)
		if index then
			if index.keyType and symbolicWalk(st, index.keyType) then return true end
			if symbolicWalk(st, index.type) then return true end
		end
		return false
	end
	if typeKind == KIND.template then
		local parts = store.templatePartsOf(st, id)
		for index = 1, #parts do
			local part = parts[index]
			if type(part) == "number" and symbolicWalk(st, part) then return true end
		end
	end
	return false
end

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isSymbolic(st, id)
	symbolicGeneration = symbolicGeneration + 1
	if symbolicGeneration > 100000 then
		symbolicSeen, symbolicGeneration = {}, 1
	end
	return symbolicWalk(st, id)
end

local mentionSeen = {}
local mentionGeneration = 0
local mentionStack = {}

--- Whether a type names any of the given identifiers anywhere inside it.
---@param st lye.types.Store
---@param id integer
---@param names table<string, boolean>?
---@return boolean
local function mentions(st, id, names)
	if not names then return false end
	mentionGeneration = mentionGeneration + 1
	local generation = mentionGeneration
	local seen = mentionSeen
	local stack = mentionStack
	stack[1] = id
	local count = 1
	while count > 0 do
		local current = stack[count]
		stack[count] = nil
		count = count - 1
		if current and seen[current] ~= generation then
			seen[current] = generation
			local typeKind = kindOf(st, current)
			if typeKind == KIND.extern or typeKind == KIND.generic then
				local name = store.textOf(st, current)
				if name and names[name] then return true end
			elseif typeKind == KIND.array or typeKind == KIND.length or typeKind == KIND.keyof then
				count = count + 1
				stack[count] = store.aOf(st, current)
			elseif typeKind == KIND.union or typeKind == KIND.intersection then
				for index = 1, vecCount(st, 1, current) do
					count = count + 1
					stack[count] = vecAt(st, 1, current, index)
				end
			elseif typeKind == KIND.object or typeKind == KIND.class then
				for index = 1, fieldCount(st, current) do
					count = count + 1
					stack[count] = fieldTypeAt(st, current, index)
				end
				local index = indexOf(st, current)
				if index then
					count = count + 1
					stack[count] = index.type
				end
				if typeKind == KIND.class then
					for index = 1, vecCount(st, 1, current) do
						count = count + 1
						stack[count] = vecAt(st, 1, current, index)
					end
				end
			elseif typeKind == KIND.fn then
				-- A signature declares its own generics, and any occurrence of a declared name in
				-- its parameters or returns is that inner variable, not an outer one of the same
				-- spelling. A recursive class whose method fields each declare `Self` must not be
				-- read as mentioning an outer `Self: Class`.
				local hidden = false
				local declared = store.genericNamesOf(st, current)
				if declared ~= nil then
					for index = 1, #declared do
						local name = store.nameTextOf(st, declared[index])
						if name and names[name] then hidden = true; break end
					end
				end
				if not hidden then
					for index = 1, vecCount(st, 1, current) do
						count = count + 1
						stack[count] = vecAt(st, 1, current, index)
					end
					for index = 1, vecCount(st, 2, current) do
						count = count + 1
						stack[count] = vecAt(st, 2, current, index)
					end
				end
			end
		end
	end
	return false
end

local hasInferSeen = {}
local hasInferGeneration = 0
local hasInferStack = {}

---@param st lye.types.Store
---@param id integer
---@return boolean
local function hasInfer(st, id)
	hasInferGeneration = hasInferGeneration + 1
	local generation = hasInferGeneration
	local seen = hasInferSeen
	local stack = hasInferStack
	stack[1] = id
	local count = 1
	while count > 0 do
		local current = stack[count]
		stack[count] = nil
		count = count - 1
		if current and seen[current] ~= generation then
			seen[current] = generation
			local typeKind = kindOf(st, current)
			if typeKind == KIND.infer then return true end
			if typeKind == KIND.union or typeKind == KIND.intersection then
				for index = 1, vecCount(st, 1, current) do
					count = count + 1
					stack[count] = vecAt(st, 1, current, index)
				end
			elseif typeKind == KIND.array then
				count = count + 1
				stack[count] = store.aOf(st, current)
			elseif typeKind == KIND.class then
				for index = 1, vecCount(st, 1, current) do
					count = count + 1
					stack[count] = vecAt(st, 1, current, index)
				end
			elseif typeKind == KIND.fn then
				for index = 1, vecCount(st, 1, current) do
					count = count + 1
					stack[count] = vecAt(st, 1, current, index)
				end
				for index = 1, vecCount(st, 2, current) do
					count = count + 1
					stack[count] = vecAt(st, 2, current, index)
				end
			elseif typeKind == KIND.object then
				for index = 1, fieldCount(st, current) do
					count = count + 1
					stack[count] = fieldTypeAt(st, current, index)
				end
				-- `table<K, infer V>` and `{ [string]: infer V }` capture through the signature.
				local index = indexOf(st, current)
				if index then
					count = count + 1
					stack[count] = index.type
					if index.keyType then
						count = count + 1
						stack[count] = index.keyType
					end
				end
			elseif typeKind == KIND.template then
				local parts = store.templatePartsOf(st, current)
				for index = 1, #parts do
					local part = parts[index]
					if type(part) == "number" then
						count = count + 1
						stack[count] = part
					end
				end
			end
		end
	end
	return false
end

---@type fun(st: lye.types.Store, id: integer, bindings: table<string, integer>?): integer
local substituteType

---@param st lye.types.Store
---@param pattern integer
---@param actual integer
---@param bindings table<string, integer>
---@return boolean
local function matchPattern(st, pattern, actual, bindings)
	local patternKind = kindOf(st, pattern)
	if patternKind == KIND.infer then
		local name = assert(store.textOf(st, pattern))
		local held = bindings[name]
		if held then
			return held == actual or st:isAssignable(actual, held)
		end
		bindings[name] = actual
		return true
	end
	if patternKind == KIND.union then
		for index = 1, vecCount(st, 1, pattern) do
			local trial = {}
			for name, held in pairs(bindings) do trial[name] = held end
			if matchPattern(st, vecAt(st, 1, pattern, index), actual, trial) then
				for name, held in pairs(trial) do bindings[name] = held end
				return true
			end
		end
		return false
	end
	if patternKind == KIND.class then
		if kindOf(st, actual) ~= KIND.class or store.textOf(st, actual) ~= store.textOf(st, pattern) then
			return false
		end
		local count = vecCount(st, 1, pattern)
		if count ~= vecCount(st, 1, actual) then return false end
		for index = 1, count do
			if not matchPattern(st, vecAt(st, 1, pattern, index), vecAt(st, 1, actual, index), bindings) then
				return false
			end
		end
		return true
	end
	if patternKind == KIND.array then
		return kindOf(st, actual) == KIND.array
			and matchPattern(st, store.aOf(st, pattern), store.aOf(st, actual), bindings)
	end
	if patternKind == KIND.fn then
		if kindOf(st, actual) ~= KIND.fn then return false end
		local count = vecCount(st, 1, pattern)
		if count ~= vecCount(st, 1, actual) then return false end
		for index = 1, count do
			if not matchPattern(st, vecAt(st, 1, pattern, index), vecAt(st, 1, actual, index), bindings) then
				return false
			end
		end
		local patternReturns = vecCount(st, 2, pattern) > 0 and vecAt(st, 2, pattern, 1) or st:voidType()
		local actualReturns = vecCount(st, 2, actual) > 0 and vecAt(st, 2, actual, 1) or st:voidType()
		return matchPattern(st, patternReturns, actualReturns, bindings)
	end
	if patternKind == KIND.object then
		local actualKind = kindOf(st, actual)
		-- Captures bind from the actual's own fields and signature; the substituted pattern then
		-- decides the match, so non-capturing parts keep ordinary assignability.
		if actualKind == KIND.object or actualKind == KIND.class or actualKind == KIND.alias then
			for index = 1, fieldCount(st, pattern) do
				local fieldType = fieldTypeAt(st, pattern, index)
				if hasInfer(st, fieldType) then
					local found = st:fieldOf(actual, fieldNameAt(st, pattern, index))
					if not found or not matchPattern(st, fieldType, found, bindings) then return false end
				end
			end
		end
		local index = indexOf(st, pattern)
		if index and (hasInfer(st, index.type) or (index.keyType and hasInfer(st, index.keyType))) then
			local actualKey, actualValue
			if actualKind == KIND.array then
				actualKey, actualValue = st:integerType(), store.aOf(st, actual)
			else
				local actualIndex = indexOf(st, actual)
				if not actualIndex then return false end
				actualKey, actualValue = st:indexKeyTypeOf(actual, actualIndex), actualIndex.type
			end
			if index.keyType and actualKey and not matchPattern(st, index.keyType, actualKey, bindings) then
				return false
			end
			if not matchPattern(st, index.type, actualValue, bindings) then return false end
		end
		return st:isAssignable(actual, substituteType(st, pattern, bindings))
	end
	if patternKind == KIND.template then
		local stringValueOf = Methods.stringValueOf
		if stringValueOf == nil then return false end
		local text = stringValueOf(st, actual)
		if not text then return false end
		local parts = store.templatePartsOf(st, pattern)
		local at, index = 1, 1
		while index <= #parts do
			local part = parts[index]
			if type(part) == "string" then
				if part ~= "" then
					if text:sub(at, at + #part - 1) ~= part then return false end
					at = at + #part
				end
				index = index + 1
			elseif kindOf(st, part) == KIND.infer then
				local nextPart = parts[index + 1]
				local capture
				if type(nextPart) == "string" and nextPart ~= "" then
					local found = text:find(nextPart, at, true)
					if not found then return false end
					capture = text:sub(at, found - 1)
					at = found + #nextPart
					index = index + 2
				else
					if index == #parts then
						capture = text:sub(at)
						at = #text + 1
					else
						capture = text:sub(at, at)
						at = at + 1
					end
					index = index + 1
				end
				local name = store.textOf(st, part)
				local held = bindings[name]
				if held then
					if held ~= st:stringLiteral(capture) then return false end
				else
					bindings[name] = st:stringLiteral(capture)
				end
			else
				return false
			end
		end
		return at > #text
	end
	return st:isAssignable(actual, pattern)
end

---@param st lye.types.Store
---@param check integer
---@param extends integer
---@param thenType integer
---@param elseType integer
---@return integer
local function evaluateConditional(st, check, extends, thenType, elseType)
	-- A deferred application under test is the value it names: `Pick<P, F> extends `go ${…}``
	-- tests the string `Pick` answers, not the application row.
	check = st:resolveValue(check)
	if hasInfer(st, extends) and kindOf(st, check) == KIND.union then
		local members = {}
		for index = 1, vecCount(st, 1, check) do
			members[index] = st:conditional(vecAt(st, 1, check, index), extends, thenType, elseType)
		end
		return st:union(members, #(members))
	end
	local bindings = {}
	if hasInfer(st, extends) then
		if matchPattern(st, extends, check, bindings) then return substituteType(st, thenType, bindings) end
		return elseType
	end
	return st:isAssignable(check, extends) and thenType or elseType
end

---@param st lye.types.Store
---@param check integer
---@param extends integer
---@param thenType integer
---@param elseType integer
---@return integer
local function conditional(st, check, extends, thenType, elseType)
	-- A check naming an enclosing conditional's `infer` variable waits for its capture:
	-- `infer D` is not a type a test can decide.
	if not isSymbolic(st, check) and not isSymbolic(st, extends) and not hasInfer(st, check) then
		return evaluateConditional(st, check, extends, thenType, elseType)
	end
	conditionalWords[1] = check
	conditionalWords[2] = extends
	conditionalWords[3] = thenType
	conditionalWords[4] = elseType
	return intern(st, KIND.conditional, 0, conditionalWords, 4)
end

--- The pack a pack variable is bound to, or 0 when `id` is not a pack variable or its binding is
--- a single type (a homogeneous `T...`, which repeats that type).
---@param st lye.types.Store
---@param id integer
---@param bindings table<string, integer>
---@return integer
local function boundPack(st, id, bindings)
	if kindOf(st, id) ~= KIND.generic or not store.hasFlag(st, id, FLAG.VARIADIC) then return 0 end
	local name = store.textOf(st, id)
	local bound = name ~= nil and bindings[name] or nil
	if bound == nil or kindOf(st, bound) ~= KIND.fn or not store.hasFlag(st, bound, FLAG.PACK) then return 0 end
	return bound
end

---@param st lye.types.Store
---@param id integer
---@param bindings table<string, integer>
---@param seen table<integer, integer>
---@return integer
local function substituted(st, id, bindings, seen)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.extern or typeKind == KIND.generic then
		local name = assert(store.textOf(st, id))
		return bindings[name] or id
	end
	if typeKind == KIND.infer then
		-- A conditional's extends pattern binds `infer R` by its written name; the true branch may
		-- mention R, and that mention is the inferred type.
		local name = assert(store.textOf(st, id))
		return bindings[name] or id
	end
	local cached = seen[id]
	if cached then
		if cached == -1 then return id end
		return cached
	end
	seen[id] = -1
	local keys = seenKeysPool[substituteDepth]
	---@cast keys integer[]
	local count = (seenKeyCount[substituteDepth] --[[@as integer]]) + 1
	seenKeyCount[substituteDepth] = count
	keys[count] = id
	if typeKind == KIND.fn then
		local params = {}
		local paramCount = vecCount(st, 1, id)
		for index = 1, paramCount do params[index] = substituted(st, vecAt(st, 1, id, index), bindings, seen) end
		local flags = store.flagsOf(st, id)
		local isSpread = bit.band(flags, FLAG.SPREAD) ~= 0
		local valueCount = vecCount(st, 2, id)
		-- A spread return naming a bound pack variable (`fun(): R...`) is the pack's types.
		local spreadPack = isSpread and valueCount > 0 and boundPack(st, vecAt(st, 2, id, valueCount), bindings) or 0
		local fixedValues = spreadPack ~= 0 and valueCount - 1 or valueCount
		local values = {}
		for index = 1, fixedValues do values[index] = substituted(st, vecAt(st, 2, id, index), bindings, seen) end
		if spreadPack ~= 0 then
			local packCount = vecCount(st, 2, spreadPack)
			for index = 1, packCount do values[fixedValues + index] = vecAt(st, 2, spreadPack, index) end
			isSpread = packCount > 0 and store.hasFlag(st, spreadPack, FLAG.SPREAD)
		end
		local variadic = store.variadicOf(st, id)
		local isVariadic = bit.band(flags, FLAG.VARIADIC) ~= 0
		-- A vararg naming a bound pack variable (`fun(...: A...)`) takes the pack's types as
		-- parameters; an open pack's last type stays the vararg.
		local variadicPack = variadic ~= 0 and boundPack(st, variadic, bindings) or 0
		if variadicPack ~= 0 then
			local packCount = vecCount(st, 2, variadicPack)
			local open = packCount > 0 and store.hasFlag(st, variadicPack, FLAG.SPREAD)
			for index = 1, open and packCount - 1 or packCount do
				paramCount = paramCount + 1
				params[paramCount] = vecAt(st, 2, variadicPack, index)
			end
			variadic = open and vecAt(st, 2, variadicPack, packCount) or 0
			isVariadic = open
		elseif variadic ~= 0 then
			variadic = substituted(st, variadic, bindings, seen)
		end
		local generics = store.genericsOf(st, id)
		local constraints = store.constraintsOf(st, id)
		local overloads
		if vecCount(st, 3, id) > 0 then
			overloads = {}
			for index = 1, vecCount(st, 3, id) do
				overloads[index] = substituted(st, vecAt(st, 3, id, index), bindings, seen)
			end
		end
		local predicateList = store.predicatesOf(st, id)
		if predicateList then
			local mappedPredicates = {}
			for index = 1, #predicateList do
				local predicate = predicateList[index]
				mappedPredicates[index] = {
					index = predicate.index,
					type = substituted(st, predicate.type, bindings, seen),
					negated = predicate.negated,
					asserts = predicate.asserts,
				}
			end
			predicateList = mappedPredicates
		end
		local options = store.fnFlagOptions(flags)
		options.isSpread = isSpread
		options.isVariadic = isVariadic
		options.predicates = predicateList
		options.variadic = variadic ~= 0 and variadic or nil
		options.generics = generics
		options.constraints = constraints
		options.consts = store.constsOf(st, id)
		options.overloads = overloads
		local out = st:fn(params, values, options, #(params))
		seen[id] = out
		return out
	end
	if typeKind == KIND.length then
		local out = st:length(substituted(st, store.aOf(st, id), bindings, seen))
		seen[id] = out
		return out
	end
	if typeKind == KIND.array then
		local out = st:array(substituted(st, store.aOf(st, id), bindings, seen))
		seen[id] = out
		return out
	end
	if typeKind == KIND.union then
		local members = {}
		for index = 1, vecCount(st, 1, id) do
			members[index] = substituted(st, vecAt(st, 1, id, index), bindings, seen)
		end
		local out = st:union(members, #(members))
		seen[id] = out
		return out
	end
	if typeKind == KIND.intersection then
		local members = {}
		for index = 1, vecCount(st, 1, id) do
			members[index] = substituted(st, vecAt(st, 1, id, index), bindings, seen)
		end
		local out = st:intersection(members, #(members))
		seen[id] = out
		return out
	end
	if typeKind == KIND.object then
		local fields = {}
		for index = 1, fieldCount(st, id) do
			fields[fieldNameAt(st, id, index)] = substituted(st, fieldTypeAt(st, id, index), bindings, seen)
		end
		local indexSignature = indexOf(st, id)
		local mappedIndex
		if indexSignature then
			mappedIndex = {
				key = indexSignature.key,
				keyType = indexSignature.keyType and substituted(st, indexSignature.keyType, bindings, seen) or nil,
				type = substituted(st, indexSignature.type, bindings, seen),
				total = indexSignature.total or nil,
			}
		end
		local flags = store.flagsOf(st, id)
		local out = st:object(fields, mappedIndex, bit.band(flags, FLAG.INFERRED))
		seen[id] = out
		return out
	end
	-- Every branch records its answer: a row reached twice in one substitution (the same
	-- `M[At]` written in a branch and in the condition that selects it) must answer with the
	-- substituted row both times, not with the still-marked in-progress original.
	if typeKind == KIND.keyof then
		local out = st:keyof(substituted(st, store.aOf(st, id), bindings, seen))
		seen[id] = out
		return out
	end
	if typeKind == KIND.indexed then
		local out = st:indexedAccess(substituted(st, store.aOf(st, id), bindings, seen),
			substituted(st, store.bOf(st, id), bindings, seen))
		seen[id] = out
		return out
	end
	if typeKind == KIND.conditional then
		local out = st:conditional(
			substituted(st, store.aOf(st, id), bindings, seen),
			substituted(st, store.bOf(st, id), bindings, seen),
			substituted(st, store.cOf(st, id), bindings, seen),
			substituted(st, store.dOf(st, id), bindings, seen))
		seen[id] = out
		return out
	end
	if typeKind == KIND.mapped then
		local key = assert(store.textOf(st, id))
		local out = st:mapped(key,
			substituted(st, store.aOf(st, id), bindings, seen),
			substituted(st, store.bOf(st, id), bindings, seen))
		seen[id] = out
		return out
	end
	if typeKind == KIND.operation then
		local rightId = store.bOf(st, id)
		local left = substituted(st, store.aOf(st, id), bindings, seen)
		local right = rightId ~= 0 and substituted(st, rightId, bindings, seen) or 0
		local op = assert(store.textOf(st, id))
		local out = st:operation(op, left, right)
		seen[id] = out
		return out
	end
	if typeKind == KIND.template then
		local parts = store.templatePartsOf(st, id)
		local mapped = {}
		for index = 1, #parts do
			local part = parts[index]
			if type(part) == "number" then
				mapped[index] = substituted(st, part, bindings, seen)
			else
				mapped[index] = part
			end
		end
		local out = st:template(mapped)
		seen[id] = out
		return out
	end
	if typeKind == KIND.alias then
		-- The arguments of a deferred application are types like any other; the application
		-- itself is not resolved here. Expanding it while substituting a body would evaluate
		-- every branch a conditional did not select.
		local argCount = Methods.aliasArgCount(st, id)
		if argCount == 0 then return id end
		local args = {}
		local changed = false
		for index = 1, argCount do
			local held = Methods.aliasArgAt(st, id, index)
			local mapped = substituted(st, held, bindings, seen)
			args[index] = mapped
			if mapped ~= held then changed = true end
		end
		if not changed then return id end
		local out = Methods.aliasReapply(st, id, args)
		seen[id] = out
		return out
	end
	if typeKind == KIND.class then
		local args = {}
		local changedCount = 0
		local argCount = vecCount(st, 1, id)
		for index = 1, argCount do
			local held = vecAt(st, 1, id, index)
			local mapped = substituted(st, held, bindings, seen)
			args[index] = mapped
			if mapped ~= held then changedCount = changedCount + 1 end
		end
		if changedCount == 0 then return id end
		-- The new row shares the declaration; its fields and index read through `classDef` and
		-- `indexOf` with its own arguments. Rebinding the declaration here made every row of the
		-- class answer with whichever instantiation was substituted last.
		classWords[1] = store.declOf(st, id)
		classWords[2] = argCount
		for index = 1, argCount do classWords[index + 2] = args[index] --[[@as integer]] end
		local out = intern(st, KIND.class, flagsOf(st, id), classWords, argCount + 2)
		seen[id] = out
		return out
	end
	return id
end

---@param st lye.types.Store
---@param id integer
---@param bindings table<string, integer>?
---@return integer
substituteType = function(st, id, bindings)
	if bindings == nil or next(bindings) == nil then return id end
	local seen, keys, at = acquireSeen()
	local result = substituted(st, id, bindings, seen)
	releaseSeen(seen, keys, seenKeyCount[at] --[[@as integer]])
	seenKeyCount[at] = 0
	return result
end

---@param st lye.types.Store
---@param id integer
---@param bindings table<string, integer>?
---@param seen table<integer, integer>?
---@return integer
function substitute.settleConditional(st, id, bindings, seen)
	if kindOf(st, id) ~= KIND.conditional then return id end
	if seen == nil then seen = {} end
	local ownCheck, ownExtends = store.aOf(st, id), store.bOf(st, id)
	local check = bindings and substituted(st, ownCheck, bindings, seen) or ownCheck
	local extends = bindings and substituted(st, ownExtends, bindings, seen) or ownExtends
	local thenType = bindings and substituted(st, store.cOf(st, id), bindings, seen) or store.cOf(st, id)
	local elseType = bindings and substituted(st, store.dOf(st, id), bindings, seen) or store.dOf(st, id)
	if check == ownCheck and extends == ownExtends and thenType == store.cOf(st, id)
		and elseType == store.dOf(st, id) then
		if isSymbolic(st, check) or isSymbolic(st, extends) then return id end
	end
	return conditional(st, check, extends, thenType, elseType)
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function settle(st, id)
	if kindOf(st, id) == KIND.conditional then
		return substitute.settleConditional(st, id, nil, nil)
	end
	return id
end

substitute.isSymbolic = isSymbolic
substitute.mentions = mentions
substitute.hasInfer = hasInfer
substitute.matchPattern = matchPattern
substitute.conditional = conditional
substitute.substitute = substituteType
substitute.settle = settle

Methods.isSymbolic = isSymbolic
Methods.mentions = mentions
Methods.hasInfer = hasInfer
Methods.conditional = conditional
Methods.substitute = substituteType
Methods.settleConditional = settle

return substitute
