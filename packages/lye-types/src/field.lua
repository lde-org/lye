--[[
	Reads of a value's fields and indices.

	`fieldOf` is a field read on one value; `indexResult` is the read an indexing expression gets,
	which a union answers with the union of what its members hold and an intersection with what
	they agree on. Recursion is bounded: a class graph can hold itself.
]]

local kind = require("lye-types.kind")
local store = require("lye-types.store")
local access = require("lye-types.access")

local KIND = kind.KIND
local FLAG = kind.FLAG

local kindOf = store.kindOf
local vecAt = store.vecAt
local vecCount = store.vecCount
local fieldFind = store.fieldFind
local indexOf = store.indexOf
local classDef = store.classDef

local field = {}

-- `access.lua` requires this module for the field methods, so these two are looked up lazily.
---@param st lye.types.Store
---@param id integer
---@return boolean
local function isInferredUnion(st, id)
	return access.isInferredUnion(st, id)
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function length(st, id)
	return access.length(st, id)
end


-- A class can hold a field of its own type; the walk stops at the same class twice.
local MAX_FIELD_DEPTH = 16

---@param st lye.types.Store
---@param id integer
---@param name string
---@param depth integer
---@return integer?
local function fieldOfDepth(st, id, name, depth)
	if depth > MAX_FIELD_DEPTH then return nil end
	local typeKind = kindOf(st, id)
	if typeKind == KIND.alias then
		local body = st:aliasBody(id)
		if body then return fieldOfDepth(st, body, name, depth + 1) end
		return nil
	end
	if typeKind == KIND.intersection then
		local parts = {}
		for index = 1, vecCount(st, 1, id) do
			local found = fieldOfDepth(st, vecAt(st, 1, id, index), name, depth + 1)
			if found then parts[#parts + 1] = found end
		end
		if #parts > 0 then return st:intersection(parts, #(parts)) end
		return nil
	end
	if typeKind == KIND.union then
		local parts = {}
		local hasHole = false
		local inferred = isInferredUnion(st, id)
		for index = 1, vecCount(st, 1, id) do
			local found = fieldOfDepth(st, vecAt(st, 1, id, index), name, depth + 1)
			if found then
				parts[#parts + 1] = found
			else
				hasHole = true
			end
		end
		if inferred and hasHole and #parts > 0 then parts[#parts + 1] = st:nilType() end
		if #parts > 0 then return st:union(parts, #(parts)) end
		return nil
	end
	if typeKind == KIND.object or typeKind == KIND.class then
		if typeKind == KIND.class and store.textOf(st, id) == "ffi.ptr" then
			local target = vecAt(st, 1, id, 1)
			if target then
				local found = fieldOfDepth(st, target, name, depth + 1)
				if found then return found end
			end
		end
		local found = fieldFind(st, id, name)
		if found then return found end
		-- A class's metatable is the class table: `getmetatable(instance).__index` names the
		-- class itself. The definitions read this through the ordinary indexed-access operator
		-- (`T["__metatable"]`), so aliased and debug calls resolve the same way.
		if typeKind == KIND.class and name == "__metatable" then
			return st:object({ __index = id }, nil, FLAG.INFERRED)
		end
		if typeKind == KIND.class then
			local def = classDef(st, id)
			if def then
				for index = 1, #def.parentIds do
					local inherited = fieldOfDepth(st, def.parentIds[index], name, depth + 1)
					if inherited then return inherited end
				end
			end
		end
		-- A shape or class with a string index signature holds a value under every name; a dot
		-- read is the same read a computed string key makes.
		local signature = indexOf(st, id)
		if signature then
			local keyType = access.indexKeyTypeOf(st, id, signature)
			if keyType then
				local keyKind = kindOf(st, keyType)
				if keyKind == KIND.string or keyKind == KIND.any then return signature.type end
			end
		end
	end
	return nil
end

---@param st lye.types.Store
---@param id integer
---@param name string
---@return integer?
local function fieldOf(st, id, name)
	return fieldOfDepth(st, id, name, 0)
end

---@param st lye.types.Store
---@param target integer
---@param field string?
---@param depth integer
---@return integer
local function indexResultDepth(st, target, field, depth)
	if depth > MAX_FIELD_DEPTH then return st:mutableUnknown() end
	local typeKind = kindOf(st, target)
	if typeKind == KIND.alias then
		local body = st:aliasBody(target)
		if body then return indexResultDepth(st, body, field, depth + 1) end
		return st:mutableUnknown()
	end
	if typeKind == KIND.unknown then return st:mutableUnknown() end
	if typeKind == KIND.any then return st:anyType() end
	if typeKind == KIND.intersection then
		if field then
			local parts = {}
			for index = 1, vecCount(st, 1, target) do
				local found = fieldOfDepth(st, vecAt(st, 1, target, index), field, depth + 1)
				if found then parts[#parts + 1] = found end
			end
			return #parts > 0 and st:intersection(parts, #(parts)) or st:mutableUnknown()
		end
		local parts = {}
		for index = 1, vecCount(st, 1, target) do
			parts[#parts + 1] = indexResultDepth(st, vecAt(st, 1, target, index), field, depth + 1)
		end
		return st:intersection(parts, #(parts))
	end
	if typeKind == KIND.union then
		if field then
			local inferred = isInferredUnion(st, target)
			local parts = {}
			local hasHole = false
			for index = 1, vecCount(st, 1, target) do
				local member = vecAt(st, 1, target, index)
				local found = fieldOfDepth(st, member, field, depth + 1)
				if not found and kindOf(st, member) == KIND.object then
					local indexSignature = indexOf(st, member)
					if indexSignature then
						local keyType = access.indexKeyTypeOf(st, member, indexSignature)
						if kindOf(st, keyType --[[@as integer]]) == KIND.string then found = indexSignature.type end
					end
				end
				if found then parts[#parts + 1] = found else hasHole = true end
			end
			if inferred and hasHole and #parts > 0 then parts[#parts + 1] = st:nilType() end
			if #parts > 0 then return st:union(parts, #(parts)) end
		else
			local parts = {}
			for index = 1, vecCount(st, 1, target) do
				local found = indexResultDepth(st, vecAt(st, 1, target, index), nil, depth + 1)
				local foundKind = kindOf(st, found)
				if foundKind ~= KIND.unknown and foundKind ~= KIND.any then parts[#parts + 1] = found end
			end
			if #parts > 0 then return st:union(parts, #(parts)) end
		end
	end
	if typeKind == KIND.object and field then
		local found = fieldOfDepth(st, target, field, depth + 1)
		if found then return found end
		if field == "length" then return length(st, target) end
		local index = indexOf(st, target)
		if index then return index.type end
		return st:nilType()
	end
	if typeKind == KIND.object and not field then
		local index = indexOf(st, target)
		if index then return index.type end
	end
	if typeKind == KIND.class and not field then
		local className = store.textOf(st, target)
		if className == "ffi.array" or className == "ffi.ptr" then
			local element = vecAt(st, 1, target, 1)
			if element then return access.scalarElement(st, element) end
		end
	end
	if typeKind == KIND.class then
		local index = indexOf(st, target)
		if index then
			if not field then return index.type end
				local keyType = access.indexKeyTypeOf(st, target, index)
				local keyKind = kindOf(st, keyType --[[@as integer]])
			if (keyKind == KIND.integer or keyKind == KIND.number) and field:match("^%-?%d+$") then
				return index.type
			end
		end
		if field then
			local found = fieldOfDepth(st, target, field, depth + 1)
			if found then return found end
			local stringIndex = indexOf(st, target)
			if stringIndex then
					local keyType = access.indexKeyTypeOf(st, target, stringIndex)
					if kindOf(st, keyType --[[@as integer]]) == KIND.string then return stringIndex.type end
			end
			return st:mutableUnknown()
		end
	end
	if typeKind == KIND.array then return store.aOf(st, target) end
	if typeKind == KIND.string or typeKind == KIND.stringLiteral then
		return field and st:nilType() or st:stringType()
	end
	if typeKind == KIND.union then
		local parts = {}
		for index = 1, vecCount(st, 1, target) do
			parts[#parts + 1] = indexResultDepth(st, vecAt(st, 1, target, index), field, depth + 1)
		end
		return st:union(parts, #(parts))
	end
	return st:mutableUnknown()
end

---@param st lye.types.Store
---@param target integer
---@param field string?
---@return integer
local function indexResult(st, target, field)
	return indexResultDepth(st, target, field, 0)
end


field.fieldOf = fieldOf
field.indexResult = indexResult
store.Methods.fieldOf = fieldOf
store.Methods.indexResult = indexResult

return field
