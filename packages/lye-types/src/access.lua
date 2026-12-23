--[[
	Reads of a type: a field, an index, a length, a key set, a mapped shape.

	These are the operations a checker asks while it types an expression. They build a type with
	the store's constructors, so the answer is interned like any other type. Recursion is bounded:
	a class graph can hold itself, and the walk stops at the same class twice.
]]

local kind = require("lye-types.kind")
local store = require("lye-types.store")

local KIND = kind.KIND
local FLAG = kind.FLAG

local Methods = store.Methods
local kindOf = store.kindOf
local vecAt = store.vecAt
local vecCount = store.vecCount
local fieldFind = store.fieldFind
local fieldCount = store.fieldCount
local fieldNameAt = store.fieldNameAt
local fieldTypeAt = store.fieldTypeAt
local indexOf = store.indexOf
local hasFlag = store.hasFlag
local intern = store.intern

local access = {}
local SCALAR_INT = {
	["ffi.int8_t"] = true, ["ffi.int16_t"] = true, ["ffi.int32_t"] = true,
	["ffi.uint8_t"] = true, ["ffi.uint16_t"] = true, ["ffi.uint32_t"] = true,
	["ffi.char"] = true, ["ffi.schar"] = true, ["ffi.uchar"] = true,
	["ffi.short"] = true, ["ffi.ushort"] = true, ["ffi.int"] = true, ["ffi.uint"] = true,
	["ffi.size_t"] = true, ["ffi.ssize_t"] = true, ["ffi.ptrdiff_t"] = true,
	["ffi.intptr_t"] = true, ["ffi.uintptr_t"] = true, ["ffi.cnum"] = true,
	["ffi.bool"] = true,
}
local SCALAR_NUMBER = {
	["ffi.float"] = true, ["ffi.double"] = true, ["ffi.longdouble"] = true,
}

--- A scalar C element read through a pointer/array is a Lua value, not cdata. Values wider
--- than 32 bits keep their class (int64/uint64 stay cdata in LuaJIT).
---@param st lye.types.Store
---@param element integer
---@return integer
function access.scalarElement(st, element)
	if kindOf(st, element) ~= KIND.class then return element end
	local name = store.textOf(st, element) or ""
	if name == "ffi.bool" then return st:booleanType() end
	if SCALAR_NUMBER[name] then return st:numberType() end
	if SCALAR_INT[name] then return st:integerType() end
	return element
end


local indexWords = { 0, 0 }
local lengthWords = { 0 }
local keyofWords = { 0 }
local mappedWords = { 0, 0, 0 }

---@param st lye.types.Store
---@param object integer
---@param key integer
---@return integer
local function internIndexed(st, object, key)
	indexWords[1] = object
	indexWords[2] = key
	return intern(st, KIND.indexed, 0, indexWords, 2)
end

---@param st lye.types.Store
---@param id integer
---@return integer?
local function baseOfLiteral(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.numberLiteral then return st:numberType() end
	if typeKind == KIND.booleanLiteral then return st:booleanType() end
	if typeKind == KIND.stringLiteral then return st:stringType() end
	return nil
end

---@param st lye.types.Store
---@param id integer
---@return string?
local function stringValueOf(st, id)
	if kindOf(st, id) ~= KIND.stringLiteral then return nil end
	return store.textOf(st, id)
end

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isOpaqueKey(st, id)
	if id == 0 then return false end
	for _ = 1, 16 do
		if kindOf(st, id) ~= KIND.alias then return false end
		if hasFlag(st, id, FLAG.OPAQUE) then return true end
		local body = st:aliasBody(id)
		if body == nil or body == 0 or body == id then return false end
		id = body
	end
	return false
end

---@param st lye.types.Store
---@param id integer
---@param index lye.types.IndexSignature
---@return integer?
local function indexKeyTypeOf(st, id, index)
	if index.keyType and index.keyType ~= 0 then return index.keyType end
	local word = index.key
	if word == "string" then return st.stringId or st:stringType() end
	if word == "integer" or word == "number" then return st.numberId or st:numberType() end
	if word == "any" then return st.anyId or st:anyType() end
	return nil
end

--- A total opaque-key map read with a key of another type is nullable, as for an ordinary map.
---@param st lye.types.Store
---@param objectKind integer
---@param object integer
---@param key integer
---@return integer
local function totalOpaqueRead(st, objectKind, object, key)
	if objectKind ~= KIND.object and objectKind ~= KIND.class then return 0 end
	local index = indexOf(st, object)
	if index == nil or not index.total then return 0 end
	local keyType = indexKeyTypeOf(st, object, index)
	if keyType and isOpaqueKey(st, keyType) and not st:isAssignable(key, keyType) then
		return st:union({ index.type, st:nilType() }, 2)
	end
	return 0
end

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isUnknownShape(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.table then return true end
	if typeKind ~= KIND.object then return false end
	return fieldCount(st, id) == 0 and indexOf(st, id) == nil
end

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isInferredShape(st, id)
	return kindOf(st, id) == KIND.object and hasFlag(st, id, FLAG.INFERRED)
end

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isInferredUnion(st, id)
	if kindOf(st, id) ~= KIND.union then return false end
	local count = vecCount(st, 1, id)
	for index = 1, count do
		if not isInferredShape(st, vecAt(st, 1, id, index)) then return false end
	end
	return count > 0
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function length(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.alias then
		local body = st:aliasBody(id)
		if body then return length(st, body) end
	end
	if typeKind == KIND.object then
		local index = indexOf(st, id)
		if index then
			local keyType = indexKeyTypeOf(st, id, index)
			if keyType then
				local keyKind = kindOf(st, keyType)
				if keyKind == KIND.integer or keyKind == KIND.number then return st:numberType() end
			end
		end
		local count = 0
		while fieldFind(st, id, tostring(count + 1)) ~= nil do count = count + 1 end
		return st:numberLiteral(count)
	end
	if typeKind == KIND.stringLiteral then
		return st:numberLiteral(#(store.textOf(st, id) or ""))
	end
	if typeKind == KIND.string or typeKind == KIND.array then return st:numberType() end
	if Methods.isSymbolic(st, id) then
		lengthWords[1] = id
		return intern(st, KIND.length, 0, lengthWords, 1)
	end
	return st:numberType()
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function keyof(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.alias then
		local body = st:aliasBody(id)
		if body then return keyof(st, body) end
	end
	if typeKind == KIND.union then
		local members = {}
		for index = 1, vecCount(st, 1, id) do
			members[index] = keyof(st, vecAt(st, 1, id, index))
		end
		return st:union(members, #(members))
	end
	if typeKind == KIND.object or typeKind == KIND.class then
		local keys = {}
		local count = fieldCount(st, id)
		for index = 1, count do
			local name = fieldNameAt(st, id, index)
			local number = name:match("^%d+$") and tonumber(name)
			keys[#keys + 1] = number and st:numberLiteral(number) or st:stringLiteral(name)
		end
		local index = indexOf(st, id)
		if index then
			local keyType = indexKeyTypeOf(st, id, index)
			if keyType then
				keys[#keys + 1] = keyType
			else
				local word = index.key
				if word == "string" then keys[#keys + 1] = st:stringType()
				elseif word == "integer" or word == "number" then keys[#keys + 1] = st:numberType()
				elseif word == "any" then
					keys[#keys + 1] = st:stringType()
					keys[#keys + 1] = st:numberType()
				end
			end
		end
		return st:union(keys, #(keys))
	end
	if typeKind == KIND.array then return st:numberType() end
	if typeKind == KIND.string or typeKind == KIND.stringLiteral then return st:numberType() end
	keyofWords[1] = id
	return intern(st, KIND.keyof, 0, keyofWords, 1)
end

---@param st lye.types.Store
---@param object integer
---@param key integer
---@return integer
local function indexedAccess(st, object, key)
	local objectKind = kindOf(st, object)
	if objectKind == KIND.alias then
		local body = st:aliasBody(object)
		if body then return indexedAccess(st, body, key) end
	end
	local keyKind = kindOf(st, key)
	if keyKind == KIND.alias then
		if isOpaqueKey(st, key) and (objectKind == KIND.object or objectKind == KIND.class) then
			local index = indexOf(st, object)
			if index and index.total then
				local keyType = indexKeyTypeOf(st, object, index)
				if keyType and st:isAssignable(key, keyType) then return index.type end
			end
		end
		local body = st:aliasBody(key)
		if body then return indexedAccess(st, object, body) end
	end
	-- `any` is compatible with every value, so a read through it is any, not the poison
	-- `unknown` a strictly unknown operand gives.
	if objectKind == KIND.any then
		-- A type that names no metatable does not say there is none.
		return stringValueOf(st, key) == "__metatable" and st:mutableUnknown() or object
	end
	if keyKind == KIND.any then return st:anyType() end
	if objectKind == KIND.unknown or keyKind == KIND.unknown then
		return st:mutableUnknown()
	end
	-- The bare `table` family holds any value under any key: `table[K]` is `any`, not a
	-- deferred read nobody resolves (a generic `rawget<T: table, K>(t: T, k: K): T[K]`).
	if objectKind == KIND.table then return st:anyType() end
	if keyKind == KIND.union then
		local members = {}
		for index = 1, vecCount(st, 1, key) do
			members[index] = indexedAccess(st, object, vecAt(st, 1, key, index))
		end
		return st:union(members, #(members))
	end
	if (keyKind == KIND.integer or keyKind == KIND.number) and objectKind == KIND.array then
		return store.aOf(st, object)
	end
	if (keyKind == KIND.integer or keyKind == KIND.number) and objectKind == KIND.class then
		-- Only a C array or pointer: it has no nil holes, so `a[i]` is its element. A Lua map
		-- (`table<integer, T>`) keeps v2's rule and may answer nil for a key it does not hold.
		local className = store.textOf(st, object)
		if className == "ffi.array" or className == "ffi.ptr" then
			local index = indexOf(st, object)
			if index then
				local keyType = indexKeyTypeOf(st, object, index)
				local numeric = kindOf(st, keyType --[[@as integer]])
				if numeric == KIND.integer or numeric == KIND.number or numeric == KIND.any then
					return index.type
				end
			end
			local element = vecAt(st, 1, object, 1)
			if element then return access.scalarElement(st, element) end
		end
	end
	local name = stringValueOf(st, key)
	if name then
		-- A type variable has no fields to read yet; substitution answers `T["value"]`.
		if objectKind == KIND.indexed or objectKind == KIND.extern or objectKind == KIND.generic
			or objectKind == KIND.keyof or objectKind == KIND.mapped or objectKind == KIND.conditional then
			return internIndexed(st, object, key)
		end
		local missingTotal = totalOpaqueRead(st, objectKind, object, key)
		if missingTotal ~= 0 and not (objectKind == KIND.object and fieldFind(st, object, name)) then
			return missingTotal
		end
		if name == "__metatable" and st:fieldOf(object, name) == nil then return st:mutableUnknown() end
		return st:indexResult(object, name)
	end
	local missingTotal = totalOpaqueRead(st, objectKind, object, key)
	if missingTotal ~= 0 then return missingTotal end
	if keyKind == KIND.numberLiteral then
		local value = store.valueOf(st, key)
		if objectKind == KIND.object then
			local found = fieldFind(st, object, tostring(value))
			if found then return found end
			local index = indexOf(st, object)
			if index then
				local keyType = indexKeyTypeOf(st, object, index)
				if keyType and kindOf(st, keyType) ~= KIND.string then return index.type end
			end
			return st:nilType()
		end
		if objectKind == KIND.array then return store.aOf(st, object) end
		if objectKind == KIND.class then
			local name = store.textOf(st, object)
			if name == "ffi.ptr" then
				local element = vecAt(st, 1, object, 1)
				return element and access.scalarElement(st, element) or nil
			end
			if name == "ffi.cdata*" or name == "ffi.cb*" or name == "ffi.cnum*" then
				return st:mutableUnknown()
			end
		end
	end
	if keyKind == KIND.string then
		if objectKind == KIND.object or objectKind == KIND.class then
			local index = indexOf(st, object)
			if index then
				local keyType = indexKeyTypeOf(st, object, index)
				local keyTypeKind = keyType and kindOf(st, keyType)
				if keyTypeKind == KIND.string or keyTypeKind == KIND.any then return index.type end
			end
			-- A Lua table read under a key no declaration names answers any: the same rule the
			-- checker's own `t[key]` read uses, so a generic `T[K]` with K = string stays a value.
			return st:anyType()
		end
		return internIndexed(st, object, key)
	end
	if keyKind == KIND.keyof then
		-- `C[keyof C]` in a generic body has no fields to read yet; substitution answers it.
		if Methods.isSymbolic(st, object) then return internIndexed(st, object, key) end
		local values = {}
		local members
		if objectKind == KIND.union then
			members = {}
			for index = 1, vecCount(st, 1, object) do members[index] = vecAt(st, 1, object, index) end
		else
			members = { object }
		end
		for index = 1, #members do
			local member = members[index]
			local memberKind = kindOf(st, member)
			if memberKind == KIND.object or memberKind == KIND.class then
				local count = fieldCount(st, member)
				for at = 1, count do values[#values + 1] = fieldTypeAt(st, member, at) end
			elseif memberKind == KIND.array then
				values[#values + 1] = store.aOf(st, member)
			end
		end
		return st:union(values, #(values))
	end
	return internIndexed(st, object, key)
end

---@param st lye.types.Store
---@param key string
---@param source integer
---@param value integer
---@return integer
local function mapped(st, key, source, value)
	if Methods.isSymbolic(st, source) then
		mappedWords[1] = source
		mappedWords[2] = value
		mappedWords[3] = store.nameId(st, key)
		return intern(st, KIND.mapped, 0, mappedWords, 3)
	end
	local fields = {}
	local keys
	if kindOf(st, source) == KIND.union then
		keys = {}
		for index = 1, vecCount(st, 1, source) do keys[index] = vecAt(st, 1, source, index) end
	else
		keys = { source }
	end
	for index = 1, #keys do
		local one = keys[index]
		local oneKind = kindOf(st, one)
		local name
		if oneKind == KIND.numberLiteral then
			name = tostring(store.valueOf(st, one))
		elseif oneKind == KIND.stringLiteral then
			name = store.textOf(st, one)
		elseif oneKind == KIND.string then
			-- A string index signature maps every name; a shape cannot spell them, so the mapped
			-- type stays open with that value under a string key.
			return st:object({}, { key = "string", type = value })
		end
		if name then
			local bindings = { [key] = one }
			local fieldType = Methods.substitute(st, value, bindings)
			-- A mapped type is evaluated here; an application whose arguments the key made
			-- concrete is its result (`Unwrap<S[K]>` reads as what it unwraps), not a deferral.
			if not Methods.isSymbolic(st, fieldType) then fieldType = st:aliasResolve(fieldType) end
			fields[name] = fieldType
		end
	end
	return st:object(fields)
end

--- Whether nil is one of the values a type can hold. A `nil` is one; an `any` is not known to
--- be, which is what keeps the answer about a name's own type rather than about every value.
---@param st lye.types.Store
---@param id integer
---@param depth integer?
---@return boolean
local function containsNil(st, id, depth)
	local level = depth or 0
	if level > 16 then return false end
	local typeKind = kindOf(st, id)
	if typeKind == KIND["nil"] then return true end
	if typeKind == KIND.alias then
		local body = st:aliasBody(id)
		return body ~= nil and containsNil(st, body, level + 1)
	end
	if typeKind == KIND.union then
		for index = 1, vecCount(st, 1, id) do
			if containsNil(st, vecAt(st, 1, id, index), level + 1) then return true end
		end
	end
	return false
end

access.containsNil = containsNil
access.indexOf = indexOf
access.length = length
access.keyof = keyof
access.indexedAccess = indexedAccess
access.mapped = mapped
access.baseOfLiteral = baseOfLiteral
access.stringValueOf = stringValueOf
access.indexKeyTypeOf = indexKeyTypeOf
access.isUnknownShape = isUnknownShape
access.isInferredShape = isInferredShape
access.isInferredUnion = isInferredUnion

---@param st lye.types.Store
---@param id integer
---@param depth integer?
---@return integer
local function unalias(st, id, depth)
	local level = depth or 0
	while level < 16 and kindOf(st, id) == KIND.alias and not hasFlag(st, id, FLAG.OPAQUE) do
		local body = st:aliasBody(id)
		if not body or body == 0 or body == id then break end
		id = body
		level = level + 1
	end
	return id
end
access.unalias = unalias

Methods.containsNil = containsNil
Methods.unalias = unalias
Methods.length = length
Methods.keyof = keyof
Methods.indexedAccess = indexedAccess
Methods.mapped = mapped
Methods.baseOfLiteral = baseOfLiteral
Methods.stringValueOf = stringValueOf
Methods.indexKeyTypeOf = indexKeyTypeOf
Methods.isUnknownShape = isUnknownShape
Methods.isInferredShape = isInferredShape
Methods.isInferredUnion = isInferredUnion

return access
