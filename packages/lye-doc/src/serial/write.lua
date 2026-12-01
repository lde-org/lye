--[[
	Writing a type graph out as bytes.

	A type is a row in the FFI arena (`lye-doc.arena`), not a Lua table, so this writer first turns
	each row into a plain snapshot table (`types.snapshot`) whose child references are the handles
	themselves. The snapshot is then written as a flat list of graph entries, every entry made
	before any reference is filled in, strings once, keys sorted. The builtin singletons and the
	tables a caller names — the definitions' own types, which the analysis reaches by identity —
	are written by name and read back as the very handles the caller holds.
]]

local arena = require("lye-doc.arena")
local types = require("lye-doc.type")
local buffer = require("string.buffer")
local format = require("lye-doc.serial.format")

local write = {}

--- The entries of a graph, in the order they were met. A named entry — a builtin singleton or a
--- table the caller named — is an entry of its own but not one this walk descends into: the
--- reader rebuilds it by name, so what it holds is no part of the bytes. Descending anyway wrote
--- the definitions' whole reachable graph into every interface, one unreferenced entry at a
--- time, which was most of what an interface cost.
---@param root unknown
---@param snapshotOf fun(value: lye.Type): lye.doc.TypeSnapshot
---@param fieldsOf fun(value: table<unknown, unknown>): (string|number)[]
---@param named table<unknown, string>?
---@return table<unknown, integer> at the position of each entry
---@return unknown[] order the entry at each position
---@return (lye.doc.TypeSnapshot|table<unknown, unknown>)[] holds the table it is read through
---@return (string|number)[][] fields the fields of that table, in written order
---@return integer[] kinds what kind of entry each one is
---@return (string|nil)[] names the name a singleton or known entry is written by
local function index(root, snapshotOf, fieldsOf, named)
	local at, order, holds, fields, kinds, names = {}, {}, {}, {}, {}, {}
	---@param value unknown
	local function visit(value)
		if at[value] then return end
		local held, kind, name
		if arena.isType(value) then
			name = named and named[value]
			if name then
				kind = format.KNOWN
			else
				name = format.SINGLETON_BY_TABLE[value]
				if name then
					kind = format.SINGLETON
				else
					kind = format.TYPE
					held = snapshotOf(value)
				end
			end
		elseif type(value) == "table" then
			kind = format.PLAIN
			held = value
		else
			return
		end
		local position = #order + 1
		at[value] = position
		order[position] = value
		kinds[position] = kind
		names[position] = name
		if kind == format.SINGLETON or kind == format.KNOWN then return end
		holds[position] = held
		---@cast held table<unknown, unknown>
		local keys = fieldsOf(held)
		fields[position] = keys
		for fieldIndex = 1, #keys do
			visit(held[keys[fieldIndex]])
		end
	end
	visit(root)
	return at, order, holds, fields, kinds, names
end

--- One snapshot per type, so an array inside a snapshot is the same table in the index walk, the
--- string walk and the entry writer.
---@return fun(value: lye.Type): lye.doc.TypeSnapshot
local function snapshotter()
	---@type table<lye.Type, lye.doc.TypeSnapshot>
	local snapshots = {}
	return function(value)
		local snap = snapshots[value]
		if not snap then
			snap = types.snapshot(value)
			snapshots[value] = snap
		end
		return snap
	end
end

---@param out string.buffer
---@param value integer
local function putVarint(out, value)
	while true do
		local byte = value % 128
		value = math.floor(value / 128)
		if value == 0 then
			out:put(string.char(byte))
			return
		end
		out:put(string.char(byte + 128))
	end
end

---@param out string.buffer
---@param key string|number
---@param strings table<string, integer>
local function putKey(out, key, strings)
	if type(key) == "number" then
		out:put(string.char(format.BY_INDEX))
		putVarint(out, key)
	else
		out:put(string.char(format.BY_NAME))
		putVarint(out, assert(strings[key], "serial: a key was not written"))
	end
end

--- Every string the graph writes, each once, with the index a field refers to it by. The strings
--- repeat — `variant` is a key of nearly every table — so they are written once and pointed at.
---@param order unknown[] the entry at each position
---@param holds (lye.doc.TypeSnapshot|table<unknown, unknown>)[]
---@param fields (string|number)[][]
---@param names (string|nil)[]
---@return table<string, integer>
---@return string[]
local function stringsOf(order, holds, fields, names)
	local at, list = {}, {}
	---@param text string
	local function add(text)
		if at[text] then return end
		at[text] = #list + 1
		list[#list + 1] = text
	end
	for position = 1, #order do
		local name = names[position]
		if name then
			add(name)
		else
			local held = holds[position]
			if held then
				---@cast held table<unknown, unknown>
				local keys = fields[position]
				for fieldIndex = 1, #keys do
					local key = keys[fieldIndex]
					if type(key) == "string" then add(key) end
					local field = held[key]
					if type(field) == "string" then add(field) end
				end
			end
		end
	end
	return at, list
end

--- Write a value as bytes that `serial.read` rebuilds. `known` names the tables that must come
--- back as the very tables they were — the definitions' own types, which the analysis reaches by
--- identity. Returns nil and an explanation for a graph this cannot write: a table used as a key,
--- which a type never has.
---@param root unknown
---@param known { names: table<unknown, string>, tables: table<string, unknown>? }? the caller's own tables, by the name to write each as
---@return string? text
---@return string? err
function write.write(root, known)
	local named = known and known.names
	local snapshotOf = snapshotter()
	-- Every walk over one entry's fields must see them in the same order, and the three walks
	-- (index, strings, bytes) see the same tables. The key list is built once per table: sorting
	-- it again for a walk that has already done so was most of what writing an entry cost.
	---@type table<unknown, (string|number)[]>
	local orders = {}
	---@param value table<unknown, unknown>
	local function fieldsOf(value)
		local keys = orders[value]
		if not keys then
			keys = format.orderedFields(value)
			orders[value] = keys
		end
		return keys
	end
	local at, order, holds, fields, kinds, names = index(root, snapshotOf, fieldsOf, named)
	local strings, list = stringsOf(order, holds, fields, names)

	local out = buffer.new()
	out:put(format.MAGIC)
	putVarint(out, #order)
	putVarint(out, #list)
	for _, text in ipairs(list) do
		putVarint(out, #text)
		out:put(text)
	end

	for position = 1, #order do
		local kind, name = kinds[position], names[position]
		out:put(string.char(kind))
		if kind == format.SINGLETON or kind == format.KNOWN then
			putVarint(out, assert(strings[name --[[@as string]]], "serial: a name was not written"))
		else
			local held = holds[position]
			if not held then return nil, "a graph entry holds nothing" end
			-- A field of another table is counted apart from the scalars, so every entry is made
			-- before any of them points at another: a class with a field of its own type needs it.
			-- The keys are kept rather than `{ key, value }` pairs: an entry's fields are written
			-- twice over the same list, and a table per field was garbage the write did not need.
			local keys = fields[position]
			local scalars, references = {}, {}
			for fieldIndex = 1, #keys do
				local key = keys[fieldIndex]
				local field = held[key]
				local fieldKind = type(field)
				if fieldKind == "table" or (fieldKind == "cdata" and arena.isType(field)) then
					references[#references + 1] = key
				elseif field ~= nil then
					scalars[#scalars + 1] = key
				end
			end
			putVarint(out, #scalars)
			for scalarIndex = 1, #scalars do
				local key = scalars[scalarIndex]
				putKey(out, key, strings)
				local heldValue = held[key]
				local heldKind = type(heldValue)
				if heldKind == "boolean" then
					out:put(string.char(heldValue and format.TRUE or format.FALSE))
				elseif heldKind == "number" and heldValue >= 0 and heldValue == math.floor(heldValue)
					and heldValue < 2 ^ 53 then
					out:put(string.char(format.INTEGER))
					putVarint(out, heldValue)
				elseif heldKind == "number" then
					-- Exact, and rare: a literal value that is not a whole, positive number.
					out:put(string.char(format.NUMBER))
					local text = string.format("%.17g", heldValue)
					putVarint(out, #text)
					out:put(text)
				elseif heldKind == "string" then
					out:put(string.char(format.TEXT))
					putVarint(out, strings[heldValue])
				else
					return nil, "a field holds " .. heldKind
				end
			end
			putVarint(out, #references)
			for referenceIndex = 1, #references do
				local key = references[referenceIndex]
				putKey(out, key, strings)
				local target = at[held[key]]
				if not target then return nil, "serial: a reference was not indexed" end
				putVarint(out, target)
			end
		end
	end
	return out:tostring()
end

return write
