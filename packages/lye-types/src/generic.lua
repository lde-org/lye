--[[
	Generics.

	`instantiate(id, args)` substitutes a callable's declared generic names, or a class's
	positional arguments, and caches the answer by `(id, argument ids)`. `bindings(pattern,
	actual, names)` is inference's pure half: it walks the parameter's written type and the
	argument's type and returns what each name holds, without touching either operand.
]]

local kind = require("lye-types.kind")
local store = require("lye-types.store")
local access = require("lye-types.access")
local substitute = require("lye-types.substitute")
local compare = require("lye-types.compare")
require("lye-types.construct")

local KIND = kind.KIND
local FLAG = kind.FLAG
local LOCAL_BASE = kind.LOCAL_BASE

local Methods = store.Methods
local classDef = store.classDef
local kindOf = store.kindOf
local vecAt = store.vecAt
local vecCount = store.vecCount
local fieldCount = store.fieldCount
local fieldNameAt = store.fieldNameAt
local fieldTypeAt = store.fieldTypeAt
local indexOf = store.indexOf
local hasFlag = store.hasFlag
local textOf = store.textOf

local isPack = Methods.isPack
local isPackVariable = Methods.isPackVariable

local generic = {}
local mix, hashStart = store.mix, store.hashStart

---@param left integer[]
---@param right integer[]
---@param count integer
---@return boolean
local function sameArgs(left, right, count)
	for index = 1, count do
		if left[index] ~= right[index] then return false end
	end
	return true
end

---@param st lye.types.Store
---@param id integer
---@param args integer[]
---@return integer
local function cacheKey(st, id, args)
	local count = #args
	if count == 0 then return id end
	if count == 1 then return id * 2 ^ 26 + args[1] end
	local key = mix(hashStart(KIND.fn, 0), id)
	for index = 1, count do key = mix(key, args[index]) end
	return key
end

---@param st lye.types.Store
---@param id integer
---@param args integer[]
---@return integer
local function instantiate(st, id, args)
	local firstKey = args and next(args)
	if firstKey and type(firstKey) == "string" then
		local named = args --[[@as table<string, integer>]]
		return substitute.substitute(st, id, named)
	end
	local target = st
	if st.isLocal then
		local allGlobal = id < LOCAL_BASE
		if allGlobal then
			for index = 1, #args do
				if args[index] >= LOCAL_BASE then allGlobal = false break end
			end
		end
		if allGlobal then target = st.global end
	end
	local cache = target.genericCache[id]
	if not cache then
		cache = {}
		target.genericCache[id] = cache
	end
	local key = cacheKey(st, id, args)
	local entry = cache[key]
	while entry do
		if sameArgs(entry.args, args, #args) then
			return entry.id
		end
		entry = entry.next
	end

	local bindings = {}
	local nameIds = store.genericNamesOf(st, id)
	if not nameIds and kindOf(st, id) == KIND.class then
		local params = store.declParamsOf(st, store.declOf(st, id))
		if params then
			for index = 1, #params do
				bindings[store.nameTextOf(st, params[index])] = args[index] or st:unknownType()
			end
		end
	elseif nameIds then
		for index = 1, #nameIds do
			bindings[store.nameTextOf(st, nameIds[index])] = args[index] or st:unknownType()
		end
	end
	-- A global cache entry must hold a global result. Substitution through this store keeps the
	-- common local path fast, but a result local to a workspace belongs in that workspace's
	-- cache: putting it in `global.genericCache` would hand it to a later workspace whose local
	-- store has dropped that row.
	local result = substitute.substitute(st, id, bindings)
	if target ~= st and result >= LOCAL_BASE then
		local localCache = st.genericCache[id]
		if not localCache then
			localCache = {}
			st.genericCache[id] = localCache
		end
		localCache[key] = { args = args, id = result, next = localCache[key] }
		return result
	end
	cache[key] = { args = args, id = result, next = cache[key] }
	return result
end

---@param st lye.types.Store
---@param pattern integer
---@param names table<string, boolean>
---@param bindings table<string, integer>
---@param seen table<integer, boolean>
---@return nil
local function bindAny(st, pattern, names, bindings, seen)
	if not pattern or pattern == 0 or seen[pattern] then return end
	seen[pattern] = true
	local patternKind = kindOf(st, pattern)
	if patternKind == KIND.extern or patternKind == KIND.generic then
		local name = textOf(st, pattern)
		if name and names[name] then bindings[name] = st.anyId or st:anyType() end
	elseif patternKind == KIND.union or patternKind == KIND.intersection then
		for index = 1, vecCount(st, 1, pattern) do
			bindAny(st, vecAt(st, 1, pattern, index), names, bindings, seen)
		end
	elseif patternKind == KIND.array or patternKind == KIND.keyof then
		bindAny(st, store.aOf(st, pattern), names, bindings, seen)
	elseif patternKind == KIND.fn then
		for index = 1, vecCount(st, 1, pattern) do
			bindAny(st, vecAt(st, 1, pattern, index), names, bindings, seen)
		end
		for index = 1, vecCount(st, 2, pattern) do
			bindAny(st, vecAt(st, 2, pattern, index), names, bindings, seen)
		end
	elseif patternKind == KIND.indexed then
		bindAny(st, store.aOf(st, pattern), names, bindings, seen)
		bindAny(st, store.bOf(st, pattern), names, bindings, seen)
	elseif patternKind == KIND.object or patternKind == KIND.class then
		for index = 1, fieldCount(st, pattern) do
			bindAny(st, fieldTypeAt(st, pattern, index), names, bindings, seen)
		end
		local indexSignature = indexOf(st, pattern)
		if indexSignature then
			if indexSignature.keyType then bindAny(st, indexSignature.keyType, names, bindings, seen) end
			bindAny(st, indexSignature.type, names, bindings, seen)
		end
		if patternKind == KIND.class then
			for index = 1, vecCount(st, 1, pattern) do
				bindAny(st, vecAt(st, 1, pattern, index), names, bindings, seen)
			end
		end
	end
end

---@param st lye.types.Store
---@param value integer
---@param concrete integer[]
---@param count integer
---@return boolean
local function acceptedByConcrete(st, value, concrete, count)
	for index = 1, count do
		if st:isAssignable(value, concrete[index] --[[@as integer]]) then return true end
	end
	return false
end

---@class lye.types.BindState
---@field conflict table<string, boolean>
---@field exact table<string, boolean>

--- An alias names the same type as its body; two claims that differ only by an alias application
--- agree. A generic alias whose body is unresolved keeps its own identity.
---@param st lye.types.Store
---@param id integer
---@param depth integer
---@return integer
local unalias = access.unalias

--- Two claims on one generic name from a container's type arguments must name the same type.
--- Literals widen first (`Box<1>` and `Box<number>` are both `Box<number>`), and an open type
--- (a generic or `any`) leaves the claim undecided. A disagreement is recorded on the shared
--- binding state because it means the call does not fit; the combined value still fills in for
--- a caller that only infers.
---@param st lye.types.Store
---@param held integer
---@param actual integer
---@param state lye.types.BindState
---@param name string
---@return integer
local function exactClaim(st, held, actual, state, name)
	if st:equal(held, actual) then return held end
	held = unalias(st, held, 0)
	actual = unalias(st, actual, 0)
	if st:equal(held, actual) then return held end
	local heldKind, actualKind = kindOf(st, held), kindOf(st, actual)
	if heldKind == KIND.any or actualKind == KIND.any
		or heldKind == KIND.unknown or actualKind == KIND.unknown
		or heldKind == KIND.generic or actualKind == KIND.generic
		or heldKind == KIND.infer or actualKind == KIND.infer
		or heldKind == KIND.extern or actualKind == KIND.extern then
		return st:combine(held, actual)
	end
	held = st:widenLiterals(held)
	actual = st:widenLiterals(actual)
	if st:equal(held, actual) then return held end
	state.conflict[name] = true
	return st:combine(held, actual)
end

--- Record what one occurrence of a generic name says it holds, beside what earlier ones said.
---@param st lye.types.Store
---@param name string
---@param actual integer
---@param bindings table<string, integer>
---@param exact boolean?
---@param state lye.types.BindState
---@return nil
local function claim(st, name, actual, bindings, exact, state)
	local held = bindings[name]
	if held == nil then
		bindings[name] = actual
	elseif not st:equal(held, actual) then
		-- A pack's first claim stands: two lists of types do not merge position by
		-- position, and the call checks every other claim against the one that stands.
		if isPack(st, held) or isPack(st, actual) then return end
		if exact or state.exact[name] then
			bindings[name] = exactClaim(st, held, actual, state, name)
		else
			bindings[name] = st:combine(held, actual)
		end
	end
	if exact then state.exact[name] = true end
end

---@type fun(st: lye.types.Store, pattern: integer, actual: integer, names: table<string, boolean>, bindings: table<string, integer>, seen: table<integer, boolean>, exact: boolean?, state: lye.types.BindState)
local bind

--- A value of `A & B` is each of its parts at once, so a pattern is met by the parts that have its
--- shape. The first part that says what a name holds decides it: `Type<number> & Type<string>` is
--- a `Type<number>`, which is all a `Type<T>` asks.
---@param st lye.types.Store
---@param pattern integer
---@param actual integer
---@param names table<string, boolean>
---@param bindings table<string, integer>
---@param exact boolean?
---@param state lye.types.BindState
---@return nil
local function bindParts(st, pattern, actual, names, bindings, exact, state)
	---@type table<string, boolean>
	local decided = {}
	for index = 1, vecCount(st, 1, actual) do
		---@type table<string, integer>
		local found = {}
		---@type lye.types.BindState
		local part = { exact = {}, conflict = {} }
		bind(st, pattern, vecAt(st, 1, actual, index), names, found, {}, exact, part)
		for name, value in pairs(found) do
			if not decided[name] then
				decided[name] = true
				if part.conflict[name] then state.conflict[name] = true end
				claim(st, name, value, bindings, part.exact[name], state)
			end
		end
	end
end

---@param st lye.types.Store
---@param id integer
---@param names table<string, boolean>
---@return boolean
local function isVariable(st, id, names)
	local typeKind = kindOf(st, id)
	return (typeKind == KIND.extern or typeKind == KIND.generic) and names[textOf(st, id) or ""] == true
end

---@param st lye.types.Store
---@param pattern integer
---@param actual integer
---@param names table<string, boolean>
---@param bindings table<string, integer>
---@param seen table<integer, boolean>
---@param exact boolean?
---@param state lye.types.BindState
---@return nil
bind = function(st, pattern, actual, names, bindings, seen, exact, state)
	if not pattern or not actual then return end
	-- A structure is matched against what a name stands for; a bare variable keeps the name.
	local structure = unalias(st, actual, 0)
	local structureKind = kindOf(st, structure)
	if structureKind == KIND.any then
		bindAny(st, pattern, names, bindings, {})
		return
	end
	if isVariable(st, pattern, names) then
		return claim(st, assert(textOf(st, pattern)), actual, bindings, exact, state)
	end
	local patternKind = kindOf(st, pattern)
	if patternKind == KIND.intersection then
		for index = 1, vecCount(st, 1, pattern) do
			bind(st, vecAt(st, 1, pattern, index), actual, names, bindings, seen, exact, state)
		end
		return
	end
	if patternKind == KIND.union then
		if structureKind == KIND.union then actual = structure end
		local variables, concrete = {}, {}
		for index = 1, vecCount(st, 1, pattern) do
			local member = vecAt(st, 1, pattern, index)
			local mentioned = {}
			bindAny(st, member, names, mentioned, {})
			if next(mentioned) then variables[#variables + 1] = member
			else concrete[#concrete + 1] = member end
		end
		if #variables == 0 then return end
		local remaining = actual
		local matchedConcrete = false
		if kindOf(st, actual) == KIND.union then
			local kept = {}
			for index = 1, vecCount(st, 1, actual) do
				local member = vecAt(st, 1, actual, index)
				if not acceptedByConcrete(st, member, concrete, #concrete) then kept[#kept + 1] = member end
			end
			if #kept == 0 then return end
			remaining = #kept == 1 and kept[1] or st:union(kept, #(kept))
		elseif acceptedByConcrete(st, actual, concrete, #concrete) then
			matchedConcrete = true
		end
		local shape = unalias(st, remaining, 0)
		local remainingKind = kindOf(st, shape)
		if remainingKind == KIND.intersection then
			local hasBare = false
			for index = 1, #variables do
				if isVariable(st, variables[index], names) then hasBare = true; break end
			end
			if not hasBare then return bindParts(st, pattern, shape, names, bindings, exact, state) end
		end
		-- A member of the same shape as the argument binds it: two class patterns of the same
		-- kind may still be different classes, so compare the written class name as well. This
		-- is what lets `ffi.ptr<T>|ffi.array<T>|ffi.cdata*` bind T from a typed array and leave
		-- an opaque `ffi.cdata*` to the member that accepts it whole.
		local chosen
		if remainingKind == KIND.class or remainingKind == KIND.array or remainingKind == KIND.object
			or remainingKind == KIND.fn then
			for index = 1, #variables do
				local member = variables[index]
				local memberKind = kindOf(st, member)
				if memberKind == remainingKind then
					if memberKind ~= KIND.class then
						chosen = member
						break
					end
					local wanted = textOf(st, member)
					if wanted == textOf(st, shape) then
						chosen = member
						break
					end
					-- An array is a pointer, and a subclass is its base: select the member whose
					-- class names an ancestor of the argument before settling for a concrete
					-- member such as `ffi.cdata*`.
					local pending, depthSeen = { shape }, 0
					while #pending > 0 and depthSeen < 32 and chosen == nil do
						local nextPending = {}
						for at = 1, #pending do
							local def = classDef(st, pending[at])
							if def ~= nil then
								for parent = 1, #def.parentIds do
									local candidate = def.parentIds[parent]
									if kindOf(st, candidate) == KIND.class then
										if textOf(st, candidate) == wanted then
											chosen = member
											break
										end
										nextPending[#nextPending + 1] = candidate
									end
								end
							end
							if chosen ~= nil then break end
						end
						pending = nextPending
						depthSeen = depthSeen + 1
					end
					if chosen ~= nil then break end
				end
			end
		end
		if chosen ~= nil then
			bind(st, chosen, remaining, names, bindings, seen, exact, state)
			return
		end
		if matchedConcrete then return end
		for index = 1, #variables do
			local member = variables[index]
			if kindOf(st, member) == KIND.extern or kindOf(st, member) == KIND.generic then
				chosen = member
				break
			end
		end
		bind(st, (chosen or variables[1]) --[[@as integer]], remaining, names, bindings, seen, exact, state)
		return
	end
	actual = structure
	if structureKind == KIND.intersection then
		return bindParts(st, pattern, actual, names, bindings, exact, state)
	end
	if patternKind == KIND.array then
		local actualKind = kindOf(st, actual)
		if actualKind == KIND.array then
			return bind(st, store.aOf(st, pattern), store.aOf(st, actual), names, bindings, seen, exact, state)
		elseif actualKind == KIND.class then
			if compare.isTableClass(st, actual) then
				local arrayParent = compare.classArrayAncestor(st, actual)
				if arrayParent ~= 0 then
					return bind(st, store.aOf(st, pattern), store.aOf(st, arrayParent), names, bindings, seen, exact, state)
				end
				local mapElement = compare.classMapElement(st, actual)
				if mapElement ~= 0 then
					return bind(st, store.aOf(st, pattern), mapElement, names, bindings, seen, exact, state)
				end
			end
		elseif actualKind == KIND.object then
			local indexSignature = indexOf(st, actual)
			if indexSignature then
				local keyType = indexSignature.keyType
				local keyKind = keyType and kindOf(st, keyType) or nil
				if keyKind == KIND.integer or keyKind == KIND.number
					or (not keyType and (indexSignature.key == "integer" or indexSignature.key == "number")) then
					return bind(st, store.aOf(st, pattern), indexSignature.type, names, bindings, seen, exact, state)
				end
			end
		end
		return
	end
	if patternKind == KIND.fn and kindOf(st, actual) == KIND.fn then
		-- A parameter the argument function does not have is an argument it ignores: there is no
		-- constraint to bind, and an absent slot is not a type id to hand the store.
		for index = 1, math.min(vecCount(st, 1, pattern), vecCount(st, 1, actual)) do
			local actualParam = vecAt(st, 1, actual, index)
			if actualParam ~= 0 and not st:isOpaque(actualParam) and not hasFlag(st, actualParam, FLAG.MUTABLE) then
				bind(st, vecAt(st, 1, pattern, index), actualParam, names, bindings, seen, false, state)
			end
		end
		-- `fun(...: A...)` binds A to the parameters the argument declares past the fixed ones.
		local patternVariadic = store.variadicOf(st, pattern)
		if patternVariadic ~= 0 and isPackVariable(st, patternVariadic) then
			local fixed = vecCount(st, 1, pattern)
			local members, count = {}, 0
			for index = fixed + 1, vecCount(st, 1, actual) do
				local actualParam = vecAt(st, 1, actual, index)
				count = count + 1
				members[count] = actualParam ~= 0 and actualParam or st:unknownType()
			end
			local actualVariadic = hasFlag(st, actual, FLAG.VARIADIC)
			if actualVariadic then
				local repeated = store.variadicOf(st, actual)
				count = count + 1
				members[count] = repeated ~= 0 and repeated or st:anyType()
			end
			bind(st, patternVariadic, st:pack(members, count, actualVariadic), names, bindings, seen, false, state)
		end
		-- `fun(): R...` binds R to the values the argument returns from that position on.
		local patternValues = vecCount(st, 2, pattern)
		local spreadPack = patternValues > 0 and hasFlag(st, pattern, FLAG.SPREAD)
			and isPackVariable(st, vecAt(st, 2, pattern, patternValues))
		if spreadPack then
			local actualValues = vecCount(st, 2, actual)
			if actualValues == 1 and kindOf(st, vecAt(st, 2, actual, 1)) == KIND.void then actualValues = 0 end
			for index = 1, math.min(patternValues - 1, actualValues) do
				bind(st, vecAt(st, 2, pattern, index), vecAt(st, 2, actual, index), names, bindings, seen, false, state)
			end
			local members, count = {}, 0
			for index = patternValues, actualValues do
				count = count + 1
				members[count] = vecAt(st, 2, actual, index)
			end
			local open = count > 0 and hasFlag(st, actual, FLAG.SPREAD)
			return bind(st, vecAt(st, 2, pattern, patternValues), st:pack(members, count, open), names, bindings, seen, false, state)
		end
		local patternReturns = patternValues > 0 and vecAt(st, 2, pattern, 1) or st:voidType()
		local actualReturns = vecCount(st, 2, actual) > 0 and vecAt(st, 2, actual, 1) or st:voidType()
		return bind(st, patternReturns, actualReturns, names, bindings, seen, false, state)
	end
	if patternKind == KIND.class then
		if kindOf(st, actual) == KIND.class then
			if textOf(st, pattern) ~= textOf(st, actual) then
				-- A subclass application stands for its parent: `ffi.array<T, N>` is an
				-- `ffi.ptr<T>`, and a written `Box<T>` parameter accepts a class that extends
				-- `Box`. Bind the arguments from the ancestor with the pattern's name.
				local found, depth = nil, 0
				local pending = { actual }
				while #pending > 0 and depth < 16 and found == nil do
					local nextPending = {}
					for index = 1, #pending do
						local def = classDef(st, pending[index])
						if def ~= nil then
							for parent = 1, #def.parentIds do
								local candidate = def.parentIds[parent]
								if kindOf(st, candidate) == KIND.class then
									if textOf(st, candidate) == textOf(st, pattern) then
										found = candidate
										break
									end
									nextPending[#nextPending + 1] = candidate
								end
							end
						end
						if found ~= nil then break end
					end
					pending = nextPending
					depth = depth + 1
				end
				if found == nil then return end
				actual = found
			end
			for index = 1, math.min(vecCount(st, 1, pattern), vecCount(st, 1, actual)) do
				local actualArg = vecAt(st, 1, actual, index)
				if actualArg ~= 0 then
					-- A class application's arguments are part of its identity: `Box<T>` against
					-- `Box<number>` binds T, and a second `Box<string>` claim is a conflict.
					bind(st, vecAt(st, 1, pattern, index), actualArg, names, bindings, seen, true, state)
				end
			end
			return
		end
		if kindOf(st, actual) ~= KIND.object then return end
	end
	if patternKind ~= KIND.object and patternKind ~= KIND.class then return end
	local actualKind = kindOf(st, actual)
	if actualKind == KIND.object or actualKind == KIND.class then
		for index = 1, fieldCount(st, pattern) do
			local name = fieldNameAt(st, pattern, index)
			local actualField = store.fieldFind(st, actual, name)
			if actualField then
				bind(st, fieldTypeAt(st, pattern, index), actualField, names, bindings, seen, exact, state)
			end
		end
	end
	local patternIndex = indexOf(st, pattern)
	if patternIndex then
		local key = patternIndex.key
		local keyName = (key and names[key]) and key or nil
		if actualKind == KIND.array then
			bind(st, patternIndex.type, store.aOf(st, actual), names, bindings, seen, exact, state)
			if keyName then bindings[keyName] = st:numberType() end
		elseif actualKind == KIND.object then
			local actualIndex = indexOf(st, actual)
			if actualIndex then
				bind(st, patternIndex.type, actualIndex.type, names, bindings, seen, exact, state)
				if keyName then
					local keyType = access.indexKeyTypeOf(st, actual, actualIndex)
					-- A map generic binds the key type the map actually declares. Narrowing it to
					-- string/number made `next<K, V>(table<K, V>)` answer every map as an array of
					-- its values, and lost a class key entirely.
					local declaredKey = actualIndex.keyType
					bindings[keyName] = keyType ~= 0 and keyType
						or (declaredKey ~= nil and kindOf(st, declaredKey) == KIND.string and st:stringType() or st:numberType())
				end
			else
				local value
				local count = fieldCount(st, actual)
				if count > 0 then
					for indexValue = 1, count do
						local field = fieldTypeAt(st, actual, indexValue)
						value = value ~= nil and st:combine(value, field) or field
					end
					bind(st, patternIndex.type, value --[[@as integer]], names, bindings, seen, exact, state)
					if keyName then bindings[keyName] = st:stringType() end
				end
			end
		end
	end
end

---@type fun(st: lye.types.Store, pattern: integer, actual: integer, names: table<string, boolean>): table<string, integer> , table<string, boolean>?
local bindings

---@param st lye.types.Store
---@param fnId integer
---@param args integer[]
---@param argCount integer
---@return table<string, integer>
---@return boolean ok false when two container claims on one generic name disagree
local function bindCall(st, fnId, args, argCount)
	local nameIds = store.genericNamesOf(st, fnId)
	local names = {}
	if nameIds then
		for index = 1, #nameIds do names[store.nameTextOf(st, nameIds[index])] = true end
	end
	local result = {}
	local state = { exact = {}, conflict = {} }
	for index = 1, math.min(vecCount(st, 1, fnId), argCount) do
		bind(st, vecAt(st, 1, fnId, index), args[index] --[[@as integer]], names, result, {}, false, state)
	end
	return result, next(state.conflict) == nil
end

--- Bind a written parameter type against the argument type. Returns the bindings; neither
--- operand is changed, and a conflict between two class type arguments is reported as a second
--- result (the bindings still carry a combined value for callers that only infer). The third
--- result names the bindings a container fixed exactly.
---@param st lye.types.Store
---@param pattern integer
---@param actual integer
---@param names table<string, boolean>
---@return table<string, integer>
---@return table<string, boolean>? conflicts
---@return table<string, boolean>? exact names a container's type argument fixed
bindings = function(st, pattern, actual, names)
	local result = {}
	local state = { exact = {}, conflict = {} }
	bind(st, pattern, actual, names, result, {}, false, state)
	return result, state.conflict, state.exact
end

generic.instantiate = instantiate
generic.bind = bindCall
generic.bindings = bindings

Methods.instantiate = instantiate
Methods.inferBindings = bindings
Methods.bind = bindCall

return generic
