--[[
	Which strings a template literal names: ``v${number}`` is "v1" and not "x1".

	The same walk answers assignability and binds what `infer` captures. A placeholder takes as little
	as lets the rest match, except that a literal at the end is looked for at the end of the text:
	``${infer Name}.lua`` splits "a.lua.lua" into "a.lua" and ".lua".
]]

local kind = require("lye-types.kind")
local store = require("lye-types.store")

local KIND = kind.KIND
local kindOf = store.kindOf
local vecAt = store.vecAt
local vecCount = store.vecCount

local template = {}

---@class lye.types.TemplateMatch
---@field st lye.types.Store
---@field parts (string|integer)[]
---@field text string
---@field bindings table<string, integer>? # What `infer` captured, by name; without it nothing may be captured
---@field failed table<integer, boolean> # Places that were tried and do not match
---@field hasConflict boolean # Whether a name was captured twice with another text, so `failed` says too much

--- Whether a text can stand for a placeholder of this type, as Lua would write the value.
---@param st lye.types.Store
---@param text string
---@param id integer
---@return boolean
local function fitsPlaceholder(st, text, id)
	id = st:resolveValue(id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.string or typeKind == KIND.any or typeKind == KIND.unknown then return true end
	if typeKind == KIND.stringLiteral or typeKind == KIND.numberLiteral then return store.textOf(st, id) == text end
	if typeKind == KIND.number then return text:find("%s") == nil and tonumber(text) ~= nil end
	if typeKind == KIND.integer then return text:find("^%-?%d+$") ~= nil end
	if typeKind == KIND.boolean then return text == "true" or text == "false" end
	if typeKind == KIND.union then
		for index = 1, vecCount(st, 1, id) do
			if fitsPlaceholder(st, text, vecAt(st, 1, id, index)) then return true end
		end
		return false
	end
	if typeKind == KIND.template then return template.match(st, id, text) end
	return st:isAssignable(st:stringLiteral(text), id)
end

---@type fun(match: lye.types.TemplateMatch, index: integer, at: integer): boolean
local matchFrom

--- Gives a placeholder one part of the text and tries the parts after it.
---@param match lye.types.TemplateMatch
---@param index integer
---@param at integer
---@param last integer # The last byte of it; `at - 1` is nothing
---@return boolean
local function takeText(match, index, at, last)
	local st, part = match.st, match.parts[index] --[[@as integer]]
	local captured = match.text:sub(at, last)
	if kindOf(st, part) ~= KIND.infer then
		return fitsPlaceholder(st, captured, part) and matchFrom(match, index + 1, last + 1)
	end
	local bindings = match.bindings
	if not bindings then return false end
	local name = store.textOf(st, part) --[[@as string]]
	local value, held = st:stringLiteral(captured), bindings[name]
	if held and held ~= value then
		match.hasConflict = true
		return false
	end
	bindings[name] = value
	if matchFrom(match, index + 1, last + 1) then return true end
	bindings[name] = held
	return false
end

--- Whether a part takes any text at all, so one that begins later cannot do better.
---@param match lye.types.TemplateMatch
---@param index integer
---@return boolean
local function takesAnything(match, index)
	local part = match.parts[index]
	if type(part) ~= "number" then return false end
	local typeKind = kindOf(match.st, part)
	return typeKind == KIND.string or typeKind == KIND.infer and type(match.parts[index + 1]) ~= "number"
end

---@param match lye.types.TemplateMatch
---@param index integer
---@param at integer
---@return boolean
local function matchPlaceholder(match, index, at)
	local parts, text = match.parts, match.text
	if index == #parts then return takeText(match, index, at, #text) end
	local following = parts[index + 1]
	if type(following) == "string" then
		if index + 1 == #parts then
			local last = #text - #following
			return last >= at - 1 and takeText(match, index, at, last)
		end
		local found = text:find(following, at, true)
		while found do
			if takeText(match, index, at, found - 1) then return true end
			-- Unless this one or a name captured twice was what did not fit, the next is no better.
			if not match.hasConflict and takesAnything(match, index) and takesAnything(match, index + 2) then return false end
			found = text:find(following, found + 1, true)
		end
		return false
	end
	-- Two captures side by side: the first is one character.
	if kindOf(match.st, parts[index] --[[@as integer]]) == KIND.infer then return takeText(match, index, at, at) end
	for last = at - 1, #text do
		if takeText(match, index, at, last) then return true end
	end
	return false
end

matchFrom = function(match, index, at)
	local parts, text = match.parts, match.text
	if index > #parts then return at > #text end
	local place = index * (#text + 3) + at
	if match.failed[place] then return false end
	local part = parts[index]
	local isMatch
	if type(part) == "string" then
		isMatch = text:sub(at, at + #part - 1) == part and matchFrom(match, index + 1, at + #part)
	else
		isMatch = matchPlaceholder(match, index, at)
	end
	if not isMatch and not match.hasConflict then match.failed[place] = true end
	return isMatch
end

--- The parts without the empty texts between two placeholders.
---@param st lye.types.Store
---@param id integer
---@return (string|integer)[]
local function partsOf(st, id)
	local parts = {}
	for _, part in ipairs(store.templatePartsOf(st, id)) do
		if part ~= "" then parts[#parts + 1] = part end
	end
	return parts
end

--- Whether a template names this string. `bindings` takes what its `infer` placeholders capture.
---@param st lye.types.Store
---@param id integer
---@param text string
---@param bindings table<string, integer>?
---@return boolean
function template.match(st, id, text, bindings)
	return matchFrom({
		st = st,
		parts = partsOf(st, id),
		text = text,
		bindings = bindings,
		failed = {},
		hasConflict = false
	}, 1, 1)
end

--- Whether strings of one template can all be strings of another, by how both begin and end. What is in
--- the middle is not compared.
---@param st lye.types.Store
---@param source integer
---@param target integer
---@return boolean
function template.fits(st, source, target)
	local from, to = partsOf(st, source), partsOf(st, target)
	local first, wantedFirst = from[1], to[1]
	if type(wantedFirst) == "string" and (type(first) ~= "string" or first:sub(1, #wantedFirst) ~= wantedFirst) then
		return false
	end
	local last, wantedLast = from[#from], to[#to]
	return type(wantedLast) ~= "string" or type(last) == "string" and last:sub(-#wantedLast) == wantedLast
end

return template
