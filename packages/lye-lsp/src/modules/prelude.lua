--[[
	The definitions' prelude as a module record holds it: names for the types a signature is looked
	up by, a byte estimate for the counters, and the digest a record is keyed with.
]]

local types = require("lye-doc.type")
local rapidhash = require("rapidhash")
local serial = require("lye-doc.serial")

local prelude = {}

---@type { names: table<unknown, string>, tables: table<string, unknown> }?
local preludeTypes

--- The shape the analyzer's prepared prelude adds to `lye.analyzer.Prelude`.
---@class lye.ModulesPrelude
---@field evolved table<string, table<string, unknown>>?
---@field built table<string, unknown>?
---@field aliases table<string, unknown>
---@field returns table<string, unknown>

---@param prelude lye.analyzer.Prelude?
function prelude.namedPreludeTypes(prelude)
	if preludeTypes then return preludeTypes end
	local names = {} ---@type table<unknown, string>
	local tables = {} ---@type table<string, unknown>
	if not prelude then return { names = names, tables = tables } end
	-- One name per table, chosen the same way in every process. `pairs` has no order, and the
	-- first spelling a table happened to be reached under decided which name an entry was written
	-- with; a later run that reached it under another spelled the same type differently, and the
	-- entry was rejected as damaged. A prelude table may be reached by several names, so the
	-- smallest of them is the one taken.
	---@type table<unknown, string>
	local chosen = {}
	---@param held unknown
	---@param name string
	local function add(held, name)
		if not types.isType(held) then return end
		local previous = chosen[held]
		if previous == nil or name < previous then chosen[held] = name end
	end
	-- A field's type is what the completion looks a signature up by, so it needs its name most:
	-- `evolved` is where the definitions' methods were put as they were declared.
	for className, fields in pairs(prelude.evolved or {}) do
		---@cast className string
		---@cast fields table<string, unknown>
		for field, held in pairs(fields) do
			---@cast field string
			add(held, "field:" .. className .. "." .. field)
		end
	end
	for name, alias in pairs(prelude.aliases) do
		---@cast name string
		add(alias, "alias:" .. name)
	end
	for name, held in pairs(prelude.returns) do
		---@cast name string
		add(held, "return:" .. name)
	end
	for text, held in pairs(prelude.built or {}) do
		---@cast text string
		add(held, "built:" .. text)
	end
	for held, name in pairs(chosen) do
		---@cast held lye.Type
		---@cast name string
		names[held] = name
		tables[name] = held
	end
	preludeTypes = { names = names, tables = tables }
	return preludeTypes
end

--- An estimate of what a held type costs, for the counters. A type graph is a set of arena rows
--- reached through handles; a recursive class is a cycle, so each row is counted once. The walk is
--- bounded so a pathological graph cannot make a keystroke pay for the bookkeeping.
---@param value unknown
function prelude.estimateBytes(value)
	local seen, left = {}, 2048
	---@param held unknown
	local function walk(held)
		if left <= 0 then return 0 end
		left -= 1
		local kind = type(held)
		if kind == "string" then return #held end
		local isRow = types.isType(held)
		if not isRow and kind ~= "table" then return 8 end
		if seen[held] then return 0 end
		seen[held] = true
		local bytes = 40
		local fields = isRow and types.snapshot(held --[[@as lye.Type]]) or held
		---@cast fields table<unknown, unknown>
		for key, entry in pairs(fields) do
			bytes += 8 + (type(key) == "string" and #key or 0) + walk(entry)
		end
		return bytes
	end
	return walk(value)
end

--- The graph `serial.write` keeps, hashed. The writer sorts every table's fields and its string
--- table, so the same graph writes the same bytes however `pairs` ordered it; no copy is needed
--- to make it canonical.
---@param held lye.Type?
---@param known { names: table<unknown, string>, tables: table<string, unknown> }
function prelude.typeText(held, known)
	if held == false or held == nil then return "false" end
	return serial.write(held, known)
end

---@param held lye.Type?
---@param known { names: table<unknown, string>, tables: table<string, unknown> }
function prelude.typeHash(held, known)
	local text = prelude.typeText(held, known)
	if not text then return nil end
	return rapidhash.hex(text)
end

--- One hash over every name a module asked another document for, and the answer it got. Two
--- sessions with the same answers can reuse the module's entry even when a different file is open;
--- an open buffer that declares a name the module looked up changes the digest and is a miss.
---@param view table<string, boolean|lye.Type> the declarations the analysis read
---@param base table<string, boolean|lye.Type> the same without open documents
---@param names table<string, boolean>?
---@param known { names: table<unknown, string>, tables: table<string, unknown> }
function prelude.foreignDigest(view, base, names, known)
	local parts = {}
	for name, found in pairs(names or {}) do
		local held = found and view[name] or nil
		local stable = base[name]
		-- A name that resolves to the very table the disk layer holds is not something an open
		-- buffer changed. Only a shadowing buffer can make this answer depend on what is open.
		if held ~= stable then
			local part
			if types.isType(held) then
				part = prelude.typeHash(held, known) or "?"
			elseif held == nil then
				part = "missing"
			else
				part = "present"
			end
			parts[#parts + 1] = name .. "=" .. part
		end
	end
	table.sort(parts)
	return rapidhash.hex(table.concat(parts, "\0"))
end

--- A definition file describes a library the prelude already built. Its own analysis builds the
--- same classes again, and a field it gives is a new callable; the prelude's field carries the
--- signature and documentation a reader is shown. Wire the two together by class and field name,
--- so a module read from disk and one analysed here answer with the same tables.
---@param held lye.Type?
---@param prelude lye.analyzer.Prelude?
function prelude.bindPrelude(held, prelude)
	local evolved = prelude and prelude.evolved
	if not types.isType(held) or not evolved then return held end
	local seenTypes, seenTables = {}, {}
	---@param value unknown
	local function walk(value)
		if types.isType(value) then
			local row = value --[[@as lye.Type]]
			if seenTypes[row] then return end
			seenTypes[row] = true
			local className = row:name()
			local known = type(className) == "string" and evolved[className] or nil
			if known then
				for field, signature in pairs(known) do
					if row:field(field) ~= nil then row:setField(field, signature) end
				end
			end
			walk(types.snapshot(row))
		elseif type(value) == "table" then
			if seenTables[value] then return end
			seenTables[value] = true
			for _, inner in pairs(value) do walk(inner) end
		end
	end
	walk(held)
	return held
end

--- Whether the files a stored entry required still hold the text it read. A required module whose
--- text did not move is the answer it was; one whose text moved is re-analysed rather than trusted.
---@param self lye.Modules
---@param entry lye.ModuleRecord
---@return boolean

return prelude
