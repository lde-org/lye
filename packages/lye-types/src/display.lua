--[[
	Display.

	Output only: no cache key, no equality, no interning ever reads this. A recursive type stops at
	the name it is being printed under, which is why an alias and a class print their name rather
	than expanding. Shapes are cut so one diagnostic does not become a screenful.
]]

local kind = require("lye-types.kind")
local store = require("lye-types.store")

local KIND = kind.KIND
local NAME = kind.NAME
local FLAG = kind.FLAG

local Methods = store.Methods
local kindOf = store.kindOf
local vecAt = store.vecAt
local vecCount = store.vecCount
local fieldCount = store.fieldCount
local fieldFind = store.fieldFind
local fieldNameAt = store.fieldNameAt
local indexOf = store.indexOf
local hasFlag = store.hasFlag
local textOf = store.textOf
local valueOf = store.valueOf

local displaying = {}
local MAX_DESCRIBE = 220
-- Whether a closed application of a computed alias prints the type it evaluates to rather than
-- the application as written. Only `displayEvaluated` sets it.
local evaluating = false
-- The alias bodies whose applications are a computation: a reader wants the answer, not the
-- expression. An alias for a shape (`Box<T> = { value: T }`) keeps its name.
local COMPUTED = {
	[KIND.conditional] = true, [KIND.operation] = true, [KIND.indexed] = true,
	[KIND.keyof] = true, [KIND.mapped] = true, [KIND.template] = true, [KIND.alias] = true,
}
local UTILITY = { Partial = true, Required = true, Pick = true, Omit = true }

---@param text string
---@return string
local function quoted(text)
	if not text:find('"', 1, true) then return '"' .. text .. '"' end
	if not text:find("'", 1, true) then return "'" .. text .. "'" end
	return '"' .. (text:gsub('"', '\\"')) .. '"'
end

local displayOf

---@param st lye.types.Store
---@param id integer
---@return string
local function display(st, id)
	local shown = displaying[id]
	if shown then return shown end
	displaying[id] = true
	local text = displayOf(st, id)
	displaying[id] = nil
	return text
end

---@param st lye.types.Store
---@param id integer
---@return string
local function elementDisplay(st, id)
	local inner = display(st, id)
	local innerKind = kindOf(st, id)
	if innerKind == KIND.union or innerKind == KIND.fn then return "(" .. inner .. ")" end
	return inner
end

---@param st lye.types.Store
---@param id integer
displayOf = function(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.alias then
		local name = textOf(st, id) --[[@as string]]
		local argCount = Methods.aliasArgCount(st, id)
		if argCount == 0 then return name end
		if evaluating and not hasFlag(st, id, FLAG.OPAQUE) then
			local body = store.declBodyOf(st, store.declOf(st, id))
			-- An application whose arguments still name a type variable has no answer yet.
			if body ~= 0 and COMPUTED[kindOf(st, body)] and not Methods.isSymbolic(st, id) then
				local value = Methods.resolveValue(st, id)
				local valueKind = kindOf(st, value)
				if value ~= id and valueKind ~= KIND.alias and valueKind ~= KIND.unknown then
					return display(st, value)
				end
			end
		end
		local parts = {}
		for index = 1, argCount do
			parts[index] = display(st, Methods.aliasArgAt(st, id, index))
		end
		return name .. "<" .. table.concat(parts, ", ") .. ">"
	end
	if id == st.looseTableId then return "table" end
	if typeKind == KIND.intersection then
		local parts = {}
		for index = 1, vecCount(st, 1, id) do
			local member = vecAt(st, 1, id, index)
			local shown = display(st, member)
			if kindOf(st, member) == KIND.union then shown = "(" .. shown .. ")" end
			parts[#parts + 1] = shown
		end
		return table.concat(parts, " & ")
	end
	if typeKind == KIND.infer then return "infer " .. (textOf(st, id) or "") end
	if typeKind == KIND.length then return "#" .. display(st, store.aOf(st, id)) end
	if typeKind == KIND.operation then
		local op = textOf(st, id) or "?"
		local left = display(st, store.aOf(st, id))
		if UTILITY[op] then
			local rightId = store.bOf(st, id)
			if rightId == 0 then return op .. "<" .. left .. ">" end
			return op .. "<" .. left .. ", " .. display(st, rightId) .. ">"
		end
		local right = display(st, store.bOf(st, id))
		if kindOf(st, store.aOf(st, id)) == KIND.union then left = "(" .. left .. ")" end
		if kindOf(st, store.bOf(st, id)) == KIND.union then right = "(" .. right .. ")" end
		return left .. " " .. op .. " " .. right
	end
	if typeKind == KIND.keyof then return "keyof " .. display(st, store.aOf(st, id)) end
	if typeKind == KIND.indexed then
		return display(st, store.aOf(st, id)) .. "[" .. display(st, store.bOf(st, id)) .. "]"
	end
	if typeKind == KIND.conditional then
		local thenType = store.cOf(st, id)
		local elseType = store.dOf(st, id)
		local thenShown = display(st, thenType)
		local elseShown = display(st, elseType)
		return display(st, store.aOf(st, id)) .. " extends " .. display(st, store.bOf(st, id))
			.. " ? " .. thenShown .. " : " .. elseShown
	end
	if typeKind == KIND.mapped then
		return "{ [" .. (textOf(st, id) or "?") .. " in " .. display(st, store.aOf(st, id))
			.. "]: " .. display(st, store.bOf(st, id)) .. " }"
	end
	if typeKind == KIND.template then
		local parts = {}
		local list = store.templatePartsOf(st, id)
		for index = 1, #list do
			local part = list[index]
			if type(part) == "number" then
				parts[#parts + 1] = "${" .. display(st, part) .. "}"
			else
				parts[#parts + 1] = part
			end
		end
		return "`" .. table.concat(parts) .. "`"
	end
	if typeKind == KIND.class then
		local name = textOf(st, id) or "class"
		local prefix = hasFlag(st, id, FLAG.INTERFACE) and "interface " or ""
		local count = vecCount(st, 1, id)
		if count == 0 then return prefix .. name end
		local parts = {}
		for index = 1, count do
			local arg = vecAt(st, 1, id, index)
			-- A bound pack argument is its types, written in place: `Handle<number, string>`, and
			-- `Handle<>` for an empty one. Beside other arguments each pack is grouped:
			-- `Pool<(integer, string), (number)>`.
			if kindOf(st, arg) == KIND.fn and hasFlag(st, arg, FLAG.PACK) then
				if count > 1 then
					parts[#parts + 1] = "(" .. display(st, arg) .. ")"
				elseif vecCount(st, 2, arg) > 0 then
					parts[#parts + 1] = display(st, arg)
				end
			elseif kindOf(st, arg) == KIND.generic and hasFlag(st, arg, FLAG.VARIADIC) then
				parts[#parts + 1] = display(st, arg) .. "..."
			else
				parts[#parts + 1] = display(st, arg)
			end
		end
		return prefix .. name .. "<" .. table.concat(parts, ", ") .. ">"
	end
	if typeKind == KIND.booleanLiteral then
		return hasFlag(st, id, FLAG.VALUE_TRUE) and "true" or "false"
	end
	if typeKind == KIND.numberLiteral then return textOf(st, id) or tostring(valueOf(st, id)) end
	if typeKind == KIND.stringLiteral then return quoted(textOf(st, id) or "") end
	if typeKind == KIND.fn and hasFlag(st, id, FLAG.PACK) then
		local parts = {}
		local count = vecCount(st, 2, id)
		local open = hasFlag(st, id, FLAG.SPREAD)
		for index = 1, count do
			local shown = display(st, vecAt(st, 2, id, index))
			parts[index] = (open and index == count) and shown .. "..." or shown
		end
		return table.concat(parts, ", ")
	end
	if typeKind == KIND.fn then
		local prefix = hasFlag(st, id, FLAG.ASYNC) and "async " or ""
		if Methods.isAnyFn(st, id) then return prefix .. "function" end
		local nameIds = store.genericNamesOf(st, id)
		local fnHead = "fn"
		if nameIds then
			local header = {}
			for index = 1, #nameIds do header[index] = store.nameTextOf(st, nameIds[index]) end
			fnHead = "fn<" .. table.concat(header, ", ") .. ">"
		end
		local parts = {}
		local count = vecCount(st, 1, id)
		local shown = math.min(count, 6)
		for index = 1, shown do parts[#parts + 1] = display(st, vecAt(st, 1, id, index)) end
		if count > shown then parts[#parts + 1] = "..." end
		if hasFlag(st, id, FLAG.VARIADIC) then parts[#parts + 1] = "..." end
		local valueCount = vecCount(st, 2, id)
		if valueCount > 1 and not hasFlag(st, id, FLAG.SPREAD) then
			local values = {}
			for index = 1, valueCount do values[index] = display(st, vecAt(st, 2, id, index)) end
			return prefix .. fnHead .. "(" .. table.concat(parts, ", ") .. ") -> " .. table.concat(values, ", ")
		end
		local spread = hasFlag(st, id, FLAG.SPREAD) and "..." or ""
		local returns = valueCount > 0 and vecAt(st, 2, id, 1) or st.voidId or st:voidType()
		if kindOf(st, returns) == KIND.void then
			return prefix .. fnHead .. "(" .. table.concat(parts, ", ") .. ")" .. spread
		end
		return prefix .. fnHead .. "(" .. table.concat(parts, ", ") .. ") -> " .. display(st, returns) .. spread
	end
	if typeKind == KIND.array then return elementDisplay(st, store.aOf(st, id)) .. "[]" end
	if typeKind == KIND.object then
		local indexed = indexOf(st, id)
		local keyShown = indexed
			and (indexed.keyType and display(st, indexed.keyType) or indexed.key)
		local names = {}
		local count = fieldCount(st, id)
		for index = 1, count do names[#names + 1] = fieldNameAt(st, id, index) end
		table.sort(names)
		local parts = {}
		local shown = math.min(#names, 4)
		for index = 1, shown do
			local name = names[index] --[[@as string]]
			local held = fieldFind(st, id, name)
			if held then parts[#parts + 1] = name .. ": " .. display(st, held) end
		end
		if #names > shown then parts[#parts + 1] = "..." end
		if indexed then
			local bang = indexed.total and "!" or ""
			parts[#parts + 1] = "[" .. (keyShown or indexed.key or "?") .. "]" .. bang .. ": "
				.. display(st, indexed.type)
		end
		if #parts == 0 then return "table" end
		if count == 0 and indexed then
			local inner = display(st, indexed.type)
			local keyKind = indexed.keyType and kindOf(st, indexed.keyType) or nil
			if indexed.total then
				return "{ [" .. (keyShown or indexed.key or "?") .. "]!: " .. inner .. " }"
			end
			if keyKind == KIND.integer or keyKind == KIND.number
				or (not indexed.keyType and (indexed.key == "integer" or indexed.key == "number")) then
				return elementDisplay(st, indexed.type) .. "[]"
			end
			return "table<" .. (keyShown or indexed.key or "?") .. ", " .. inner .. ">"
		end
		table.sort(parts)
		return "{ " .. table.concat(parts, ", ") .. " }"
	end
	if typeKind == KIND.union then
		local parts = {}
		for index = 1, vecCount(st, 1, id) do parts[index] = display(st, vecAt(st, 1, id, index)) end
		table.sort(parts)
		local shown = math.min(#parts, 12)
		if #parts > shown then parts[shown + 1] = "..." end
		for index = #parts, shown + 2, -1 do parts[index] = nil end
		if #parts == 2 then
			local other, hasNil = nil, false
			for _, part in ipairs(parts) do
				if part == "nil" then hasNil = true else other = part end
			end
			if hasNil and other then
				if other:sub(1, 2) == "fn" then return "(" .. other .. ")?" end
				return other .. "?"
			end
		end
		return table.concat(parts, "|")
	end
	if typeKind == KIND.extern or typeKind == KIND.generic then return textOf(st, id) or "" end
	if typeKind == KIND.string then return "string" end
	if typeKind == KIND.number then return "number" end
	if typeKind == KIND.integer then return "integer" end
	if typeKind == KIND.boolean then return "boolean" end
	if typeKind == KIND["nil"] then return "nil" end
	return NAME[typeKind] or "?"
end

---@param st lye.types.Store
---@param id integer
---@return string
local function describe(st, id)
	local text = display(st, id)
	if #text > MAX_DESCRIBE then return text:sub(1, MAX_DESCRIBE - 1) .. "…" end
	return text
end

--- A type as a reader wants it in a message: an application of a computed alias whose arguments
--- are all known prints what it evaluates to, `{ 1: 6 }` rather than `{ 1: WasmAdd<…> }`.
---@param st lye.types.Store
---@param id integer
---@return string
local function displayEvaluated(st, id)
	local outer = evaluating
	evaluating = true
	local text = display(st, id)
	evaluating = outer
	return text
end

Methods.display = display
Methods.describe = describe
Methods.displayEvaluated = displayEvaluated

return {
	display = display,
	describe = describe,
	displayEvaluated = displayEvaluated,
}
