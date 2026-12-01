--[[
	The frozen store: one record per source file, on disk, read only while a query needs it.

	A record holds the sections a query answers from — diagnostics, semantic tokens, occurrences,
	symbols, facts and folding — and is named by the path, the hash of the text it was built for and
	an analysis digest (the code that read it, the plugins and target its configuration names, and
	the diagnostics policy). A change to any of those is a different key, so a stale record is never
	read as a current one. The manifest is the only thing a session keeps resident: path to key,
	text hash, interface digest and dependency paths.

	The record's header is a small byte table; a section's payload is either a `string.buffer`
	encoded Lua value or, for the packed kinds, the bytes themselves. Decoding is per section and
	happens when it is asked for; the record holds the file's text and nothing decoded.

	Writes go to a temporary name beside the record and are moved over it, so a reader sees the old
	record or the new one and never half of either. The manifest is written the same way.
]]

local ffi = require("ffi")
local fs = require("fs")
local rapidhash = require("rapidhash")
local serial = require("lye-doc.serial")
local buffer = require("string.buffer")
local cache = require("lye-lsp.cache")
local config = require("lye-lsp.config")
local shared = require("lye-lsp.check.shared")
local plugins = require("lye-lsp.check.plugins")

local files = {}

files.DIRECTORY = ".lye/files"
files.MANIFEST = "manifest"

-- The record's first bytes, and the shape it is read with. A version change is a miss rather than
-- another build's record read as this one's.
files.MAGIC = 0x5245594C -- "LYER", little endian
files.VERSION = 1
files.SECTION_VERSION = 1

-- The kinds read as raw bytes rather than as a `string.buffer` value.
files.PACKED = { tokens = true, occurrences = true }

ffi.cdef[[
	typedef struct {
		uint32_t magic;
		uint32_t version;
		uint32_t count;
	} lye_store_header;
]]

local HEADER_BYTES = ffi.sizeof("lye_store_header")

pcall(ffi.cdef, [[int getpid(void);]])
local PID = 0
do
	local ok, value = pcall(function() return ffi.C.getpid() end)
	if ok then PID = tonumber(value) or 0 end
end

--- A 32-bit little-endian word, the way the record's header is read.
---@param value integer
local function word(value)
	local n = value % 4294967296
	return string.char(n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256,
		math.floor(n / 16777216) % 256)
end

--- The value a little-endian 32-bit word at `at` holds.
---@param text string
---@param at integer
local function readWord(text, at)
	local a, b, c, d = text:byte(at), text:byte(at + 1), text:byte(at + 2), text:byte(at + 3)
	if not (a and b and c and d) then return nil end
	---@cast a -nil
	---@cast b -nil
	---@cast c -nil
	---@cast d -nil
	return a + b * 256 + c * 65536 + d * 16777216
end

--- The path a URI or path names, as the manifest keys it.
---@param pathOrUri string
---@return string
function files.pathOf(pathOrUri)
	local path = pathOrUri:gsub("^file://", "")
	return path
end

--- A stable spelling of a configuration value: every key sorted, so two processes reading the same
--- `lye.json` make the same digest whatever order `pairs` visits them in.
---@param value unknown
---@param out string[]
local function flatten(value, out)
	local kind = type(value)
	if kind == "table" then
		local keys = {} ---@type string[]
		for key in pairs(value) do keys[#keys + 1] = tostring(key) end
		table.sort(keys)
		out[#out + 1] = "{"
		for _, key in ipairs(keys) do
			out[#out + 1] = key .. "="
			flatten(value[key], out)
			out[#out + 1] = ";"
		end
		out[#out + 1] = "}"
	else
		out[#out + 1] = tostring(value)
	end
end

--- The digest of what an analysis of this path was read under beyond its text: the code that read
--- it, the plugins and platform its configuration names, the feature flags it turns on and the
--- diagnostics policy it asks for. The text has a hash of its own and is not part of this.
---@param root string
---@param path string
---@param text string
---@return string
function files.digest(root, path, text)
	local owner = shared.packageOf(path)
	local settings = config.forPath(owner, root)
	local parts = { "lye-store-1", cache.codeVersion(), plugins.analysisKey(path, text, shared.absolute(root)) }
	flatten(settings, parts)
	return rapidhash.hex(table.concat(parts, "\0"))
end

--- The key a record is kept under: the file it is about, the text's hash and the analysis digest.
---@param root string
---@param path string
---@param text string
---@return string
function files.key(root, path, text)
	return rapidhash.hex(table.concat({
		files.pathOf(path), rapidhash.hex(text), files.digest(root, path, text),
	}, "\0"))
end

--- One record as it is read: the bytes, and where each section's payload sits in them.
---@class lye.store.Record
---@field path string
---@field key string
---@field hash string
---@field bytes string
---@field sections table<string, { at: integer, length: integer, isPacked: boolean }>
---@field order string[]
---@field decoded table<string, unknown>
local Record = {}
Record.__index = Record

--- The value a section holds, or nil when the record has none or it does not decode. A packed
--- section answers with its raw bytes; every other kind answers with the value written for it.
--- The answer is held for this record only, which is the duration of the query that read it.
---@param kind string
---@return unknown
function Record:section(kind)
	local held = self.sections[kind]
	if not held then return nil end
	if held.isPacked then return self.bytes:sub(held.at, held.at + held.length - 1) end
	local decoded = self.decoded
	if decoded[kind] ~= nil then return decoded[kind] end
	local ok, value = pcall(serial.read, self.bytes:sub(held.at, held.at + held.length - 1))
	if not ok then return nil end
	decoded[kind] = value
	return value
end

--- The section names this record holds, in the order they were written.
---@return string[]
function Record:kinds()
	return self.order
end

--- Put a value in the record's bytes: its kind, how it is read, and its length before the payload.
---@param out string.buffer
---@param kind string
---@param payload string
---@param isPacked boolean
local function putSection(out, kind, payload, isPacked)
	out:put(string.char(#kind))
	out:put(kind)
	out:put(string.char(isPacked and 1 or 0))
	out:put(word(#payload))
	out:put(payload)
end

--- The bytes of a whole record. Sections are written in a fixed order so two builds of one record
--- are the same bytes; a kind a caller did not supply is left out rather than written empty.
---@param sections table<string, unknown>
local function encodeRecord(sections)
	local order = {}
	for kind in pairs(files.KINDS) do
		if sections[kind] ~= nil then order[#order + 1] = kind end
	end
	table.sort(order)
	local out = buffer.new()
	out:put(word(files.MAGIC))
	out:put(word(files.VERSION))
	out:put(word(#order))
	for _, kind in ipairs(order) do
		local value = sections[kind]
		local isPacked = files.PACKED[kind] == true
		if isPacked then
			putSection(out, kind, value --[[@as string ]], true)
		else
			local ok, payload = pcall(serial.write, value)
			if ok and type(payload) == "string" then putSection(out, kind, payload, false) end
		end
	end
	return out:tostring()
end

--- The kinds a record may hold.
files.KINDS = {
	diagnostics = true, tokens = true, occurrences = true, symbols = true, facts = true,
	folding = true,
}

--- Read a record's bytes into the shape a query uses. Nil when the header is not this build's.
---@param path string
---@param key string
---@param hash string
---@param bytes string
local function decodeRecord(path, key, hash, bytes)
	if #bytes < HEADER_BYTES then return nil end
	if readWord(bytes, 1) ~= files.MAGIC or readWord(bytes, 5) ~= files.VERSION then return nil end
	local count = readWord(bytes, 9) or 0
	local at = HEADER_BYTES + 1
	local sections = {} ---@type table<string, { at: integer, length: integer, isPacked: boolean }>
	local order = {} ---@type string[]
	for _ = 1, count do
		local kindLength = bytes:byte(at)
		if not kindLength then return nil end
		local kind = bytes:sub(at + 1, at + kindLength)
		local isPacked = bytes:byte(at + 1 + kindLength) == 1
		local length = readWord(bytes, at + 2 + kindLength)
		if #kind == 0 or length == nil then return nil end
		local payloadAt = at + 6 + kindLength
		if payloadAt + length - 1 > #bytes then return nil end
		sections[kind] = { at = payloadAt, length = length, isPacked = isPacked }
		order[#order + 1] = kind
		at = payloadAt + length
	end
	return setmetatable({
		path = path, key = key, hash = hash, bytes = bytes, sections = sections,
		order = order, decoded = {},
	}, Record)
end

--- The directory a root's records live in.
---@param root string
local function storeDirectory(root)
	return (root:gsub("[/\\]+$", "")) .. "/" .. files.DIRECTORY
end

--- Where one key's record is written: a two-character shard of the key's own spelling.
---@param dir string
---@param key string
local function recordPath(dir, key)
	return dir .. "/" .. key:sub(1, 2) .. "/" .. key
end

--- Write `text` at `path` whole: a temporary name beside it, then a move over it. A reader never
--- finds half a record, and a writer that cannot finish leaves the old one in place.
---@param path string
---@param text string
---@return boolean
local function writeAtomic(path, text)
	local temporary = string.format("%s.tmp.%d-%d", path, PID, math.floor(math.random(1, 1e9)))
	if not fs.write(temporary, text) then return false end
	if fs.move(temporary, path) then return true end
	os.remove(temporary)
	return false
end

--- The manifest a root's records are named in: every path's key and what a dependent needs to
--- decide whether its own record still stands.
--- A path's record as the manifest names it. A `failed` entry is a file the indexer could not
--- freeze: the hash says which text was refused, and the router forwards that text to the engine
--- until it changes.
---@class lye.store.Entry
---@field key string
---@field hash string
---@field interface string
---@field deps string[]
---@field failed boolean?

---@class lye.store.Manifest
---@field files table<string, lye.store.Entry>
---@field version integer

--- Write a record for `path` and answer its manifest entry, without touching the manifest. The
--- indexer's workers write their own records while the process that started them merges the
--- entries and writes the manifest once.
---@param root string
---@param path string
---@param text string
---@param sections table<string, unknown>
---@return { key: string, hash: string, interface: string, deps: string[] }?
function files.writeRecord(root, path, text, sections)
	path = files.pathOf(path)
	local key = files.key(root, path, text)
	local bytes = encodeRecord(sections)
	local dir = storeDirectory(root)
	local shard = recordPath(dir, key)
	local parent = shard:match("^(.*)/[^/]+$")
	if parent then fs.mkdirAll(parent) end
	if not writeAtomic(shard, bytes) then return nil end
	return {
		key = key,
		hash = rapidhash.hex(text),
		interface = type(sections.interface) == "string" and sections.interface or "",
		deps = type(sections.deps) == "table" and sections.deps or {},
	}
end

--- A record from disk, when the manifest names it and the text it was built for is still the
--- text at `path`.
---@param root string
---@param path string
---@param text string
---@param manifest table<string, { key: string, hash: string, interface: string, deps: string[] }>
local function recordFor(root, path, text, manifest)
	path = files.pathOf(path)
	local entry = manifest[path]
	if not entry or entry.failed then return nil end
	local hash = rapidhash.hex(text)
	if entry.hash ~= hash then return nil end
	local key = files.key(root, path, text)
	if entry.key ~= key then return nil end
	local bytes = fs.read(recordPath(storeDirectory(root), key))
	if type(bytes) ~= "string" then return nil end
	return decodeRecord(path, key, hash, bytes)
end

--- Read a root's manifest, or an empty one when there is none or it does not read back.
---@param root string
---@return table<string, { key: string, hash: string, interface: string, deps: string[] }>
function files.readManifest(root)
	local dir = storeDirectory(root)
	local text = fs.read(dir .. "/" .. files.MANIFEST)
	if type(text) ~= "string" then return {} end
	local ok, value = pcall(serial.read, text)
	if not ok or type(value) ~= "table" or value.version ~= files.VERSION
		or type(value.files) ~= "table" then
		return {}
	end
	return value.files
end

--- Write a root's manifest whole.
---@param root string
---@param entries table<string, { key: string, hash: string, interface: string, deps: string[] }>
---@return boolean
function files.writeManifest(root, entries)
	local dir = storeDirectory(root)
	fs.mkdirAll(dir)
	local ok, text = pcall(serial.write, { version = files.VERSION, files = entries })
	if not ok or type(text) ~= "string" then return false end
	return writeAtomic(dir .. "/" .. files.MANIFEST, text)
end

--- One workspace root's store. Cheap: it holds the manifest and the directory name, and reads a
--- record only when a query asks for one.
---@class lye.store.Files
---@field root string
---@field dir string
---@field entries table<string, { key: string, hash: string, interface: string, deps: string[] }>
local Store = {}
Store.__index = Store

---@param root string
---@return lye.store.Files
function files.open(root)
	root = root:gsub("[/\\]+$", "")
	return setmetatable({
		root = root, dir = storeDirectory(root), entries = files.readManifest(root),
	}, Store)
end

--- Read the manifest again. The manifest is the one thing another store of the same root
--- rewrites, so a stored snapshot is stale as soon as the indexer names a record; every read
--- consults the file rather than the copy this object was opened with.
function Store:refresh()
	self.entries = files.readManifest(self.root)
end

--- The manifest this store holds: one entry per path, with the key its record is kept under, the
--- hash of the text it was built for, the digest of the interface it leaves and the paths it
--- depends on.
---@return table<string, { key: string, hash: string, interface: string, deps: string[] }>
function Store:manifest()
	self:refresh()
	return self.entries
end

--- The paths the manifest names, sorted.
---@return string[]
function Store:paths()
	self:refresh()
	local out = {} ---@type string[]
	for path in pairs(self.entries) do out[#out + 1] = path end
	table.sort(out)
	return out
end

--- Whether a current record exists for the text at `path`.
---@param path string
---@return boolean
function Store:has(path)
	self:refresh()
	local text = fs.read(files.pathOf(path))
	if type(text) ~= "string" then return false end
	return recordFor(self.root, path, text, self.entries) ~= nil
end

--- The record for `path`, when it was built for the text on disk.
---@param path string
---@return lye.store.Record?
function Store:read(path)
	self:refresh()
	local real = files.pathOf(path)
	local text = fs.read(real)
	if type(text) ~= "string" then return nil end
	return recordFor(self.root, real, text, self.entries)
end

--- The record for `path`, when it was built for `text` rather than for what is on disk. The text
--- an editor holds may be newer than the file, or older than the analysis of it.
---@param path string
---@param text string
---@return lye.store.Record?
function Store:readText(path, text)
	self:refresh()
	return recordFor(self.root, path, text, self.entries)
end

--- Write `text`'s record and name it in the manifest. The sections are the six kinds a query
--- reads, plus `interface` (the digest of the file's module interface) and `deps` (the paths its
--- analysis depended on), which are kept in the manifest rather than in the record.
---@param path string
---@param text string
---@param sections table<string, unknown>
---@return { key: string, hash: string, interface: string, deps: string[] }?
function Store:write(path, text, sections)
	path = files.pathOf(path)
	self:refresh()
	local entry = files.writeRecord(self.root, path, text, sections)
	if not entry then return nil end
	self:put(path, entry)
	self:save()
	return entry
end

--- Name a record in the manifest without writing it there: the indexer's workers return their
--- entries and the process that started them writes the manifest once.
---@param path string
---@param entry { key: string, hash: string, interface: string, deps: string[] }
function Store:put(path, entry)
	path = files.pathOf(path)
	local previous = self.entries[path]
	self.entries[path] = entry
	if previous and previous.key ~= entry.key then
		local stale = recordPath(self.dir, previous.key)
		if fs.exists(stale) then fs.delete(stale) end
	end
end

--- Merge entries a worker wrote, and write the manifest once.
---@param entries table<string, { key: string, hash: string, interface: string, deps: string[] }>
function Store:merge(entries)
	-- Another store of the same root — the indexer's, or a worker's — may have named a record
	-- since this one was opened. A merge is against what is there now, not what was there then.
	self:refresh()
	for path, entry in pairs(entries) do self:put(path, entry) end
	self:save()
end

--- Write the manifest as it now stands.
---@return boolean
function Store:save()
	if not files.writeManifest(self.root, self.entries) then return false end
	return true
end

--- Drop a path's record and its manifest entry.
---@param path string
function Store:remove(path)
	path = files.pathOf(path)
	self:refresh()
	local entry = self.entries[path]
	if entry then
		local stale = recordPath(self.dir, entry.key)
		if fs.exists(stale) then fs.delete(stale) end
		self.entries[path] = nil
	end
	self:save()
end

--- The paths that depend on `path`: the files whose stored analysis read it. A file saved is
--- re-indexed, and so is every file whose interface answer can change with it.
---@param path string
---@return string[]
function Store:dependents(path)
	path = files.pathOf(path)
	self:refresh()
	local out = {} ---@type string[]
	for candidate, entry in pairs(self.entries) do
		for _, dep in ipairs(entry.deps) do
			if dep == path then
				out[#out + 1] = candidate
				break
			end
		end
	end
	table.sort(out)
	return out
end

return files
