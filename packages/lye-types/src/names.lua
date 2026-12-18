--[[
	Name interning.

	A row never holds a string: a field name, a literal's text or a declaration's name is a name id
	into this one process-wide table. Each name is hashed once with rapidhash when it is first seen;
	the hash is the low 32 bits of the 64-bit digest, so a row hash built from names does not depend
	on the order names were met in, and stays the same across processes.
]]

local bit = require("bit")
local rapidhash = require("rapidhash")

---@opaque lye.NameId integer

---@class lye.types.Names
---@field idOf table<string, lye.NameId>
---@field text string[]
---@field hash integer[]
---@field count integer
local table_ = {
	idOf = {},
	text = {},
	hash = {},
	count = 0,
}

--- The 32-bit structural hash of a text, independently of whether it is interned yet.
---@param text string
---@return integer
local function hashText(text)
	return bit.tobit(rapidhash.hash(text))
end

---@param text string
---@return lye.NameId
local function addName(text)
	local id = (table_.count + 1) --[[@as lye.NameId]]
	table_.count = id
	table_.idOf[text] = id
	table_.text[id] = text
	table_.hash[id] = bit.tobit(rapidhash.hash(text))
	return id
end

--- The id of a name, interned on first sight.
---@param text string
---@return lye.NameId
local function nameId(text)
	local id = table_.idOf[text]
	if id then return id end
	return addName(text)
end

--- The id of a name that may never have been interned; 0 when it was not.
---@param text string
---@return integer
local function findName(text)
	return table_.idOf[text] or 0
end

--- The id of a name that may never have been interned, or nil.
---@param text string
---@return lye.NameId?
local function findNameId(text)
	return table_.idOf[text]
end

---@param id integer
---@return string
local function nameText(id)
	return table_.text[id] --[[@as string]]
end

--- The name's 32-bit hash; 0 for the empty id.
---@param id integer
---@return integer
local function nameHash(id)
	if id == 0 then return 0 end
	return table_.hash[id] --[[@as integer]]
end

--- Renumber the global name table through an old to new map. The map is 1-based dense.
---@param map table<integer, integer>
---@param count integer
local function compact(map, count)
	local newText, newHash, idOf = {}, {}, {}
	for old, new in pairs(map) do
		newText[new] = table_.text[old] --[[@as string]]
		newHash[new] = table_.hash[old] --[[@as integer]]
	end
	for id = 1, count do idOf[newText[id] --[[@as string]]] = id --[[@as lye.NameId]] end
	table_.text, table_.hash, table_.idOf, table_.count = newText, newHash, idOf, count
end

--- Reserve room for `extra` more names. Cold setup only: the bench and a prelude loader know how
--- many names a workspace will intern.
---@param extra integer
local function reserve(extra)
	local size = 64
	while size < table_.count + extra do size = size * 2 end
	local ok, tableNew = pcall(require, "table.new")
	if not ok then return end
	local idOf = tableNew(size, 0) 
	for text, id in pairs(table_.idOf) do idOf[text] = id end
	local text = tableNew(size, 0)
	for id = 1, table_.count do text[id] = table_.text[id] --[[@as string]] end
	local hash = tableNew(size, 0)
	for id = 1, table_.count do hash[id] = table_.hash[id] --[[@as integer]] end
	table_.idOf, table_.text, table_.hash = idOf, text, hash
end

---@return integer
local function nameCount()
	return table_.count
end

return {
	hash = hashText,
	reserve = reserve,
	compact = compact,
	nameCount = nameCount,
	nameId = nameId,
	findName = findName,
	findNameId = findNameId,
	nameText = nameText,
	nameHash = nameHash,
}
