--[[
	What a written type graph is made of: the entry and field tags, the builtin singletons, and
	the one order the writer walks a table's fields in.

	The tags are the format. A reader of another format refuses rather than guesses, and this is
	the only place either side spells them.
]]

local types = require("lye-doc.type")

local format = {}

-- The format this writes. A reader of another one refuses rather than guesses. It changed with
-- the arena representation, so an entry written by the table version is not read as this one.
format.MAGIC = "LYE2"

-- A scalar field is one of these, and nothing else: a table is written as a reference to the
-- table's own entry, so a cycle is a number rather than a walk that never ends.
format.FALSE, format.TRUE, format.INTEGER, format.NUMBER, format.TEXT = 1, 2, 3, 4, 5

-- A table's entry: plain, one of the singletons, a table the caller named, or an arena type.
format.PLAIN, format.SINGLETON, format.KNOWN, format.TYPE = 0, 1, 2, 3

-- A field's key: a name, or a position in an array — `params` of a function type is one.
format.BY_NAME, format.BY_INDEX = 0, 1

--- The singletons a written graph is rebuilt with, by the name the writer gives them. A type
--- compared by identity — `returns == types.VOID` — has to come back as the very handle it was.
format.SINGLETONS = {
	number = types.NUMBER, string = types.STRING, boolean = types.BOOLEAN, ["nil"] = types.NIL_TYPE,
	table = types.TABLE, void = types.VOID, never = types.NEVER, any = types.ANY_TYPE,
	unknown = types.UNKNOWN_TYPE, ["function"] = types.FUNCTION,
}
format.SINGLETON_BY_TABLE = {}
for name, held in pairs(format.SINGLETONS) do
	if held ~= nil then format.SINGLETON_BY_TABLE[held] = name end
end

--- A total order over the keys a graph holds: numbers before strings, numbers by value, strings
--- lexicographically. `pairs` has no order, and an entry written one way and read another is a
--- different hash for the same type; sorting every walk makes the bytes a function of the graph
--- alone.
--- The order is written as an insertion sort rather than `table.sort(keys, keyBefore)`: a snapshot
--- holds a handful of keys, and the comparator was a Lua call per comparison inside a C function
--- that cannot inline it. This loop traces, and the common case — a snapshot's keys already in
--- the order the arena names its columns — is one comparison per key.
---@param keys (string|number)[]
function format.sortKeys(keys)
	local count = #keys
	for index = 2, count do
		local key = keys[index]
		local keyKind = type(key)
		local position = index - 1
		while position >= 1 do
			local other = keys[position]
			local otherKind = type(other)
			local isBefore -- whether `other` sorts before `key`
			if otherKind == keyKind then
				isBefore = other < key
			else
				isBefore = otherKind == "number"
			end
			if not isBefore then break end
			keys[position + 1] = other
			position -= 1
		end
		keys[position + 1] = key
	end
end

--- The fields of a table in that order.
---@param value table<unknown, unknown>
---@return (string|number)[]
function format.orderedFields(value)
	local keys = {}
	for key in pairs(value) do
		---@cast key string|number
		if key ~= "fieldWrites" then keys[#keys + 1] = key end
	end
	format.sortKeys(keys)
	return keys
end

return format
