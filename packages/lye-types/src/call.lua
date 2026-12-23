--[[
	The signature a value is called with.

	`callSignatureOf(id)` answers the callable a call through a value reads: a function is
	itself, a union is the union of its members' callables, and a class (or an object with a
	`__call` field) answers with that metamethod, with the receiver the call passes removed
	from its parameters. A value with no callable answers 0.
]]

local kind = require("lye-types.kind")
local store = require("lye-types.store")

local KIND = kind.KIND
local FLAG = kind.FLAG
local LOCAL_BASE = kind.LOCAL_BASE

local Methods = store.Methods
local kindOf = store.kindOf
local hasFlag = store.hasFlag
local vecCount = store.vecCount
local vecAt = store.vecAt
local wordAt = store.wordAt
local fieldFind = store.fieldFind
local classDef = store.classDef

local MAX_CALL_DEPTH = 8

local call = {}

--- The `__call` field a class or shape declares, or inherits. An index signature answers every
--- name, but it is not a metamethod declaration, so this walk reads fields only.
---@param st lye.types.Store
---@param id integer
---@param depth integer
---@return integer
local function callFieldOf(st, id, depth)
	if depth > MAX_CALL_DEPTH then return 0 end
	local typeKind = kindOf(st, id)
	if typeKind ~= KIND.class and typeKind ~= KIND.object then return 0 end
	local found = fieldFind(st, id, "__call")
	if found then return found end
	if typeKind == KIND.class then
		local def = classDef(st, id)
		if def then
			for index = 1, #def.parentIds do
				local inherited = callFieldOf(st, def.parentIds[index], depth + 1)
				if inherited ~= 0 then return inherited end
			end
		end
	end
	return 0
end

--- The parameters a call passes before the written ones. A `__call` metamethod is written with
--- its subject, so the call removes it unless the signature already leaves it out.
---@param st lye.types.Store
---@param id integer
---@param owner integer
---@return integer
local function receiverCount(st, id, owner)
	local count = vecCount(st, 1, id)
	if count == 0 or hasFlag(st, id, FLAG.IMPLICIT_SELF) then return 0 end
	local first = vecAt(st, 1, id, 1)
	if first == 0 then return 0 end
	if first == owner or st:isAssignable(owner, first) then return 1 end
	return 0
end

---@param st lye.types.Store
---@param id integer
---@param owner integer
---@return integer
local function stripReceiver(st, id, owner)
	local skip = receiverCount(st, id, owner)
	if skip == 0 then return id end

	local params = {}
	local count = vecCount(st, 1, id)
	for index = skip + 1, count do params[index - skip] = vecAt(st, 1, id, index) end

	local returns = {}
	local returnCount = vecCount(st, 2, id)
	for index = 1, returnCount do returns[index] = vecAt(st, 2, id, index) end

	local overloads
	local overloadCount = vecCount(st, 3, id)
	if overloadCount > 0 then
		overloads = {}
		for index = 1, overloadCount do
			overloads[index] = stripReceiver(st, vecAt(st, 3, id, index), owner)
		end
	end

	local generics, order, constraints, consts
	local nameIds = store.genericNamesOf(st, id)
	if nameIds then
		generics, order = {}, {}
		for index = 1, #nameIds do
			local name = store.nameTextOf(st, nameIds[index])
			generics[name] = true
			order[index] = name
		end
		constraints = store.constraintsOf(st, id)
		consts = store.constsOf(st, id)
	end

	local predicates
	local predicateList = store.predicatesOf(st, id)
	if predicateList then
		local kept = {}
		for index = 1, #predicateList do
			local predicate = predicateList[index]
			if predicate.index > skip then
				kept[#kept + 1] = {
					index = predicate.index - skip,
					type = predicate.type,
					negated = predicate.negated,
					asserts = predicate.asserts,
				}
			end
		end
		if #kept > 0 then predicates = kept end
	end

	return st:fn(params, returnCount > 0 and returns or nil, {
		isVariadic = hasFlag(st, id, FLAG.VARIADIC),
		isSpread = hasFlag(st, id, FLAG.SPREAD),
		method = hasFlag(st, id, FLAG.METHOD),
		receiver = hasFlag(st, id, FLAG.RECEIVER),
		implicitSelf = hasFlag(st, id, FLAG.IMPLICIT_SELF),
		noescape = hasFlag(st, id, FLAG.NOESCAPE),
		async = hasFlag(st, id, FLAG.ASYNC),
		deprecated = hasFlag(st, id, FLAG.DEPRECATED),
		nodiscard = hasFlag(st, id, FLAG.NODISCARD),
		extraFlags = hasFlag(st, id, FLAG.NEVER_CANDIDATE) and FLAG.NEVER_CANDIDATE or 0,
		variadic = hasFlag(st, id, FLAG.VARIADIC) and wordAt(st, id, 3) or nil,
		generics = generics,
		genericOrder = order,
		constraints = constraints,
		consts = consts,
		overloads = overloads,
		predicates = predicates,
	}, #(params))
end

--- A signature carrying more overloads, keeping the first one's parameters, returns, flags and
--- generics. Used for an intersection of callables, whose members are all overloads.
---@param st lye.types.Store
---@param primary integer
---@param overloads integer[]
---@return integer
local function overloaded(st, primary, overloads)
	local params, paramCount = {}, vecCount(st, 1, primary)
	for index = 1, paramCount do params[index] = vecAt(st, 1, primary, index) end
	local returns, returnCount = {}, vecCount(st, 2, primary)
	for index = 1, returnCount do returns[index] = vecAt(st, 2, primary, index) end
	local generics, order, constraints, consts
	local nameIds = store.genericNamesOf(st, primary)
	if nameIds then
		generics, order = {}, {}
		for index = 1, #nameIds do
			local name = store.nameTextOf(st, nameIds[index])
			generics[name] = true
			order[index] = name
		end
		constraints = store.constraintsOf(st, primary)
		consts = store.constsOf(st, primary)
	end
	return st:fn(params, returnCount > 0 and returns or nil, {
		isVariadic = hasFlag(st, primary, FLAG.VARIADIC),
		isSpread = hasFlag(st, primary, FLAG.SPREAD),
		method = hasFlag(st, primary, FLAG.METHOD),
		receiver = hasFlag(st, primary, FLAG.RECEIVER),
		implicitSelf = hasFlag(st, primary, FLAG.IMPLICIT_SELF),
		noescape = hasFlag(st, primary, FLAG.NOESCAPE),
		async = hasFlag(st, primary, FLAG.ASYNC),
		deprecated = hasFlag(st, primary, FLAG.DEPRECATED),
		nodiscard = hasFlag(st, primary, FLAG.NODISCARD),
		extraFlags = hasFlag(st, primary, FLAG.NEVER_CANDIDATE) and FLAG.NEVER_CANDIDATE or 0,
		variadic = hasFlag(st, primary, FLAG.VARIADIC) and wordAt(st, primary, 3) or nil,
		generics = generics,
		genericOrder = order,
		constraints = constraints,
		consts = consts,
		overloads = overloads,
		predicates = store.predicatesOf(st, primary),
	}, #(params))
end

---@param st lye.types.Store
---@param id integer
---@param strip boolean
---@param owner integer
---@param depth integer
---@return integer
local function signatureOf(st, id, strip, owner, depth)
	if id == 0 or depth > MAX_CALL_DEPTH then return 0 end
	local typeKind = kindOf(st, id)
	if typeKind == KIND.alias then
		local body = st:aliasBody(id)
		if body then return signatureOf(st, body, strip, owner, depth + 1) end
		return 0
	end
	if typeKind == KIND.union then
		local members, count = {}, 0
		for index = 1, vecCount(st, 1, id) do
			local one = signatureOf(st, vecAt(st, 1, id, index), strip, owner, depth + 1)
			if one ~= 0 then
				count = count + 1
				members[count] = one
			end
		end
		if count == 0 then return 0 end
		return count == 1 and members[1] or st:union(members, #(members))
	end
	if typeKind == KIND.intersection then
		-- An intersection carrying several callables is one overloaded function: each member is
		-- an overload, in the store's member order, so the answer does not depend on which member
		-- happened to be written first, and no member is dropped.
		local members, count = {}, 0
		for index = 1, vecCount(st, 1, id) do
			local one = signatureOf(st, vecAt(st, 1, id, index), strip, owner, depth + 1)
			if one ~= 0 then
				count = count + 1
				members[count] = one
			end
		end
			if count == 0 then return 0 end
			if count == 1 then return members[1] --[[@as integer]] end
			local overloads = {}
			for index = 2, count do overloads[#overloads + 1] = members[index] --[[@as integer]] end
			return overloaded(st, members[1] --[[@as integer]], overloads)
	end
	if typeKind == KIND.fn then
		if strip then return stripReceiver(st, id, owner) end
		return id
	end
	if typeKind == KIND.indexed then
		-- `T[K]` is a deferred read: a call through it is a call of what that key holds. A
		-- signature such as `rawget<T: table, K>(t: T, k: K): T[K]` therefore stays callable
		-- when the instantiated key is a literal field of the table.
		local resolved = require("lye-types.access").indexedAccess(st,
			store.aOf(st, id), store.bOf(st, id))
		if resolved ~= 0 and resolved ~= id then
			return signatureOf(st, resolved, strip, owner, depth + 1)
		end
		return 0
	end
	if typeKind == KIND.class or typeKind == KIND.object then
		local metamethod = callFieldOf(st, id, 0)
		if metamethod ~= 0 then
			return signatureOf(st, metamethod, true, id, depth + 1)
		end
		if typeKind == KIND.class then
			-- `---@operator call` is the annotation spelling of a callable class: its parameters
			-- and returns are the signature the call checker uses, with no implicit receiver.
			local declared = store.declClassCall(st, id)
			if declared ~= 0 and declared ~= id then
				return signatureOf(st, declared, false, id, depth + 1)
			end
		end
	end
	return 0
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function callSignatureOf(st, id)
	if id == 0 then return 0 end
	-- A local store's answer may hold rows it interned itself (stripping a receiver builds a
	-- function row in that store), so it may never share the global cache keyed by a global id:
	-- a later global reader would see a local id and fail the owner check.
	local target = st.isLocal and st or st.global
	local cache = target.callCache
	if not cache then
		cache = {}
		target.callCache = cache
	end
	local cached = cache[id]
	if cached ~= nil then return cached or 0 end
	local result = signatureOf(st, id, false, id, 0)
	cache[id] = result ~= 0 and result or false
	return result
end

call.callSignatureOf = callSignatureOf
Methods.callSignatureOf = callSignatureOf
call.stripReceiver = stripReceiver
Methods.stripReceiver = stripReceiver
Methods.overloaded = overloaded

return call
