--[[
	Where a builtin is declared.

	The definitions are embedded in the binary, so they are written into a cache directory and every
	jump into them points at that copy: the same text the analyzer reads, so offsets line up.
]]

local fs = require("fs")
local rapidhash = require("rapidhash")
local cache = require("lye-lsp.cache")
local Uri = require("lye-resolve.uri")

local definitions = {}

---@class lye.DefinitionLocation
---@field uri string
---@field start integer
---@field stop integer
---@field name string?

---@class lye.Definitions
---@field types table<string, lye.DefinitionLocation>
---@field names table<string, lye.DefinitionLocation>
---@field fields table<string, lye.DefinitionLocation>
---@field text table<string, string>
---@field lines table<string, lye.framework.LineIndex>
---@field modules table<string, { uri: string, path: string }>

--- Where the definitions are written: beside the entries, under the directory this run keeps
--- everything in. A client opens them from here, so they are real files, written whole.
local function cacheDir()
	local path = cache.root() .. "/defs"
	fs.mkdirAll(path)
	return path
end

--- The marker in the generated directory. It holds the digest of the definition text that wrote
--- the files, so a later lye release regenerates them instead of leaving a client to open code
--- from a different build.
definitions.MARKER = ".lye-defs"
local MARKER_SCHEMA = "lye-defs-1"

--- The digest of a definition source bundle. The names are sorted, so two processes that read the
--- same definitions agree whichever table order they got.
---@param sources table<string, string>
---@return string
function definitions.version(sources)
	local names = {} ---@type string[]
	for name in pairs(sources) do names[#names + 1] = name end
	table.sort(names)
	local parts = { MARKER_SCHEMA }
	for _, name in ipairs(names) do
		parts[#parts + 1] = name
		parts[#parts + 1] = sources[name]
	end
	return MARKER_SCHEMA .. ":" .. rapidhash.hex(table.concat(parts, "\0"))
end

--- Write the current definition sources when their marker is not this run's digest. A stale
--- directory is replaced whole and files a previous release wrote are removed, so no old module
--- keeps answering beside the new ones.
---@param sources table<string, string>
---@return boolean changed
function definitions.ensure(sources)
	local dir = cacheDir()
	local marker = dir .. "/" .. definitions.MARKER
	local expected = definitions.version(sources)
	local current = fs.read(marker)
	if current == expected or current == expected .. "\n" then return false end

	-- One bundle, one directory: a file that is not part of this digest is the previous release's.
	local known = {}
	for name in pairs(sources) do known[name] = true end
	for path in fs.scan(dir, "**" .. string.sub(package.config, 1, 1) .. "*.lua", {
		absolute = true, followSymlinks = false, ignore = function() return false end,
	}) do
		local name = path:match("([^/\\]+)%.lua$")
		if name == nil or not known[name] then os.remove(path) end
	end

	local complete = true
	for name, text in pairs(sources) do
		local path = dir .. "/" .. name .. ".lua"
		if fs.read(path) ~= text and not cache.writeWhole(path, text) then complete = false end
	end
	if complete then cache.writeWhole(marker, expected) end
	return true
end

--- Write the sources where a client can open them, and index what each file declares: a class or
--- an alias by name, a function by the name it is declared under (`math.floor`), and a field by
--- the class it belongs to (`Point.x`).
---@param sources table<string, string> definition text by name
---@return lye.Definitions index
function definitions.prepare(sources)
	definitions.ensure(sources)
	local Parser = require("lye-parser")
	local AST_KIND = require("lye-parser.ast").KIND
	local doc = require("lye-doc")
	local dir = cacheDir()
	local index = { types = {}, names = {}, fields = {}, text = {}, lines = {}, modules = {} }

	-- A name two files declare goes to the first one read, so the files are read in one order:
	-- `pairs` would make a jump land in a different file from one process to the next.
	---@type string[]
	local order = {}
	for name in pairs(sources) do order[#order + 1] = name end
	table.sort(order)
	for _, name in ipairs(order) do
		local text = assert(sources[name])
		local path = dir .. "/" .. name .. ".lua"
		-- Beside the entries and written the same way: a session that already has this text writes
		-- nothing, and one that has to write cannot be read half way through.
		cache.writeWhole(path, text)
		local uri = Uri.fromPath(path)
		index.text[uri] = text

		-- A class, an alias and the fields of each, in the order they are written.
		local current
		for _, annotation in ipairs(doc.parse(text).annotations) do
			if annotation.tag == "class" or annotation.tag == "alias" or annotation.tag == "opaque" then
				current = annotation.name
				if annotation.name then
					index.types[annotation.name] = {
						uri = uri,
						start = annotation.nameStart or annotation.start,
						stop = annotation.nameStop or annotation.stop,
					}
				end
			elseif annotation.tag == "field" and current and annotation.name then
				index.fields[current .. "." .. annotation.name] = {
					uri = uri,
					start = annotation.nameStart or annotation.start,
					stop = annotation.nameStop or annotation.stop,
				}
			end
		end

		-- The declarations themselves, `function math.floor()` among them.
		local parsed = Parser.new(text):parse()
		-- A definition file that returns a value is a module `require` may name. Over the whole
		-- corpus that is the same question as "does the engine ship this module": the sixteen that
		-- return one are the sixteen names `require` accepts — `ffi`, `jit`, `jit.util`,
		-- `string.buffer`, `table.new` and the rest — and `basic` and `builtin`, which only
		-- declare globals, are the two it refuses.
		for at = 1, parsed:topLevelCount() do
			if parsed:kind(parsed:topLevelAt(at)) == AST_KIND.returnStmt then
				index.modules[name] = { uri = uri, path = path }
				break
			end
		end
		for at = 1, parsed:declarationCount() do
			local declaration = parsed:declarationAt(at)
			local declaredName = declaration:name()
			if declaredName and not index.names[declaredName] then
				index.names[declaredName] = {
					uri = uri, start = declaration:start(), stop = declaration:stop(),
				}
			end
		end
	end

	return index
end

--- Write one definition source on demand and return its path. A require naming a builtin needs
--- the file a client may open, not the whole name index; the full index is built only when a
--- definition/declaration query actually asks it.
---@param sources table<string, string> definition text by name
---@param name string
---@return string?
function definitions.pathFor(sources, name)
	local text = sources[name]
	if text == nil then return nil end
	definitions.ensure(sources)
	local path = cacheDir() .. "/" .. name .. ".lua"
	cache.writeWhole(path, text)
	return path
end

---@param index lye.Definitions
---@param name string?
---@return lye.DefinitionLocation?
local function locationOf(index, name)
	if not name then return nil end
	local found = index.types[name] or index.names[name] or index.fields[name]
	if not found then return nil end
	return { uri = found.uri, start = found.start, stop = found.stop, name = name }
end

--- The text of a definition file, and its line index, built when a jump first needs one.
---@param index lye.Definitions
---@param uri string
---@return string? text
---@return lye.framework.LineIndex? lineIndex
function definitions.sourceOf(index, uri)
	local text = index.text[uri]
	if not text then return nil end
	if not index.lines[uri] then
		index.lines[uri] = require("lye-framework.position").buildLineIndex(text)
	end
	return text, index.lines[uri]
end

--- The builtin a name refers to, when it is one.
---@param index lye.Definitions
---@param name string?
---@return lye.DefinitionLocation?
function definitions.find(index, name)
	return locationOf(index, name)
end

return definitions
