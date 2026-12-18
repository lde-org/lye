--[[
	Built-in utility types over classes, interfaces and table shapes.

	`Partial`, `Required`, `Pick` and `Omit` expand to the concrete shape of their operand. A row
	that still names a generic parameter stays an operation row until substitution replaces that
	parameter with a class or shape; `operate.operation` then expands it.
]]

local kind = require("lye-types.kind")
local store = require("lye-types.store")

local KIND = kind.KIND
local FLAG = kind.FLAG

local kindOf = store.kindOf
local hasFlag = store.hasFlag
local fieldCount = store.fieldCount
local fieldNameAt = store.fieldNameAt
local fieldTypeAt = store.fieldTypeAt
local classDef = store.classDef
local defTypeAt = store.defTypeAt
local textOf = store.textOf
local valueOf = store.valueOf

local utility = {}

local NAMES = {
	Partial = true,
	Required = true,
	Pick = true,
	Omit = true,
}

---@param op string
---@return boolean
function utility.isUtility(op)
	return NAMES[op] == true
end

--- Follow transparent aliases. An opaque alias is a distinct type, not a shape, so it stops.
---@param st lye.types.Store
---@param id integer
---@return integer
local function resolveAlias(st, id)
	for _ = 1, 16 do
		if kindOf(st, id) ~= KIND.alias or hasFlag(st, id, FLAG.OPAQUE) then return id end
		local body = st:aliasBody(id)
		if not body or body == 0 or body == id then return id end
		id = body
	end
	return id
end

---@param st lye.types.Store
---@param id integer
---@param fields table<string, integer>
---@param seen table<integer, boolean>
---@param depth integer
---@return boolean
local function collectFields(st, id, fields, seen, depth)
	if depth > 16 then return false end
	id = resolveAlias(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.object then
		for index = 1, fieldCount(st, id) do
			fields[fieldNameAt(st, id, index)] = fieldTypeAt(st, id, index)
		end
		return true
	end
	if typeKind ~= KIND.class or seen[id] then return false end
	seen[id] = true
	local def = classDef(st, id)
	if not def then seen[id] = nil; return false end
	for index = 1, #def.parentIds do
		if not collectFields(st, def.parentIds[index], fields, seen, depth + 1) then
			seen[id] = nil
			return false
		end
	end
	for index = 1, #def.names do
		local name = def.names[index]
		if name ~= nil then fields[name] = defTypeAt(def, index) end
	end
	seen[id] = nil
	return true
end

---@param st lye.types.Store
---@param id integer
---@param names table<string, boolean>
---@param seen table<integer, boolean>
---@param depth integer
---@return boolean
local function collectKeys(st, id, names, seen, depth)
	if depth > 16 then return false end
	id = resolveAlias(st, id)
	if seen[id] then return true end
	seen[id] = true
	local typeKind = kindOf(st, id)
	if typeKind == KIND.union then
		for index = 1, store.vecCount(st, 1, id) do
			if not collectKeys(st, store.vecAt(st, 1, id, index), names, seen, depth + 1) then
				seen[id] = nil
				return false
			end
		end
		seen[id] = nil
		return true
	end
	if typeKind == KIND.stringLiteral then
		names[textOf(st, id) or ""] = true
		seen[id] = nil
		return true
	end
	if typeKind == KIND.numberLiteral then
		names[tostring(valueOf(st, id))] = true
		seen[id] = nil
		return true
	end
	if typeKind == KIND.never then
		seen[id] = nil
		return true
	end
	seen[id] = nil
	return false
end

---@param st lye.types.Store
---@param op string
---@param operand integer
---@param keys integer
---@return integer?
function utility.apply(st, op, operand, keys)
	if not NAMES[op] then return nil end
	operand = resolveAlias(st, operand)
	local typeKind = kindOf(st, operand)
	if typeKind == KIND.union then
		local parts = {}
		for index = 1, store.vecCount(st, 1, operand) do
			local part = utility.apply(st, op, store.vecAt(st, 1, operand, index), keys)
			if part == nil then return nil end
			parts[index] = part
		end
		return st:union(parts, #parts)
	end
	if typeKind ~= KIND.class and typeKind ~= KIND.object then return nil end
	local fields = {}
	if not collectFields(st, operand, fields, {}, 0) then return nil end
	local index = store.indexOf(st, operand)
	if op == "Partial" then
		for name, fieldType in pairs(fields) do
			fields[name] = st:union({ fieldType, st:nilType() }, 2)
		end
	elseif op == "Required" then
		for name, fieldType in pairs(fields) do
			local present = st:excludeType(fieldType, st:nilType())
			fields[name] = present or st:neverType()
		end
	else
		if keys == 0 then return nil end
		local names = {}
		if not collectKeys(st, keys, names, {}, 0) then return nil end
		if op == "Pick" then
			for name in pairs(fields) do
				if not names[name] then fields[name] = nil end
			end
		else
			for name in pairs(names) do fields[name] = nil end
		end
	end
	return st:object(fields, index)
end

return utility
