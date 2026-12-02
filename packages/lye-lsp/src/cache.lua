--[[
	What an earlier run already worked out, kept between runs.

	An entry is stored under a key its caller chooses — a hash of the text it is about and of what
	it was read against — and holds a plain Lua table, written and read by `lye-doc.serial`. Every
	entry carries the version of the code that wrote it: the sources of the packages that do the
	analysing, hashed, so a run of other code never reads this code's answers as its own.

	Everything a run keeps lives under one directory: `.lye` beside the project a check was called
	in, or wherever `cache.setRoot` or `LYE_CACHE_DIR` names — a build that wants its own, or an
	editor that wants the cache in the workspace it opened. `LYE_CACHE=off` turns the keeping off.

	The whole directory — every entry, whatever kind or version directory wrote it — is held to one
	byte budget, and the entries written longest ago are dropped first when it is over: every entry
	is disposable and an evicted answer is worked out again, so nothing here decides correctness.
	A version directory other than this run's is not reusable at all, so a sweep removes it rather
	than keeping it; that is what stops a cache growing by one copy of a workspace per build.
	`LYE_CACHE_BUDGET` names another budget, and `off` turns the dropping off.
]]

local fs = require("fs")
local rapidhash = require("rapidhash")
local serial = require("lye-doc.serial")
local ffi = require("ffi")

local cache = {}

-- A name no other session's write shares, so two of them can write the same file at once without
-- one moving the other's half-written text into place.
pcall(ffi.cdef, [[int getpid(void);]])
local PID = 0
do
	local ok, value = pcall(function() return ffi.C.getpid() end)
	if ok then PID = tonumber(value) or 0 end
end

local version = nil ---@type string?
--- The version this run writes under, when a caller said what it is. A run that keeps nothing —
--- a cold check with a private directory — has no answer to give an earlier run, so it does not
--- pay to hash the code that would decide one: `"cold"` is a version no other run reads.
local runVersion = nil ---@type string?
local rootDir
local enabled = nil ---@type boolean?
local named = nil ---@type string?

--- The version an entry was written by: every source file of the packages whose code decides what
--- an analysis finds, hashed together, with the definitions they are read through.
local function hashedVersion()
	if version then return version end

	local parts = {} ---@type string[]
	---@param path string
	local function addFile(path)
		local text = fs.read(path)
		if type(text) == "string" then parts[#parts + 1] = rapidhash.hex(text) end
	end

	-- One function from each package, and the directory it was loaded from: every `.lua` beside it
	-- is part of the code under test. A package that cannot be located — a bundled build — is
	-- versioned by the executable that carries it, below.
	local sources = {
		require("lye-analyzer").analyze,
		require("lye-doc").parse,
		require("lye-parser").parse,
		require("lye-lexer").tokenize,
		require("lye-cdef").parse,
		require("lye-plugin").types,
		cache.load,
	}
	local located = 0
	for _, fn in ipairs(sources) do
		local source = fn and debug.getinfo(fn, "S").source
		local at = source and source:sub(1, 1) == "@" and source:sub(2) or nil
		local dir = at and at:match("^(.*)/[^/]+$")
		if dir and fs.isdir(dir) then
			located += 1
			for path in fs.scan(dir, "**/*.lua", { absolute = true, followSymlinks = false, ignore = function() return false end }) do
				addFile(path)
			end
		end
	end
	-- A bundled build carries its code inside the executable, where none of the directories above
	-- is found: the executable itself is what changes when the code does. Without it every bundled
	-- build wrote under one version, and an upgraded lye answered with what the last one found.
	if located < #sources then
		local exe = require("env").execPath()
		if exe then addFile(exe) end
	end

	local defined = {} ---@type string[]
	for name, text in pairs(require("lye-defs")) do
		defined[#defined + 1] = name .. "=" .. tostring(text)
	end
	table.sort(defined)
	parts[#parts + 1] = rapidhash.hex(table.concat(defined))

	table.sort(parts)
	version = rapidhash.hex(table.concat(parts))
	return version
end

--- Whether this run keeps a cache at all. `LYE_CACHE=off` says no, and so does a caller that
--- wants a cold run out of a cache that is already there.
---@return boolean
function cache.enabled()
	if enabled ~= nil then return enabled end
	local set = os.getenv("LYE_CACHE")
	return set ~= "off" and set ~= "0"
end

---@param value boolean
function cache.setEnabled(value)
	enabled = value
end

--- Where this run keeps what it worked out. A caller that names a directory — the command line,
--- or a build that has its own idea — writes there instead of beside the project.
---@param dir string
function cache.setRoot(dir)
	rootDir = nil
	named = dir
end

--- Whether a directory has already been named, by a caller or by `LYE_CACHE_DIR`. The language
--- server asks before it points the cache at the workspace it was handed: a run that named one has
--- said where it wants everything, and the server is not the one to overrule it.
function cache.named()
	return named ~= nil or (os.getenv("LYE_CACHE_DIR") or "") ~= ""
end

--- The directory everything this run keeps goes under: what a caller named, else `LYE_CACHE_DIR`,
--- else `.lye` in the working directory — the project a check was called in.
function cache.root()
	if named then return named end
	local set = os.getenv("LYE_CACHE_DIR")
	if set and set ~= "" then return set end
	return "./.lye"
end

--- The version this run writes under and reads against. Everything a run keeps is keyed by it, so
--- a caller that knows its answers are for this run alone — a cold check with a directory of its
--- own — names one rather than paying to hash the code that decides the general answer.
---@return string
function cache.codeVersion()
	return runVersion or hashedVersion()
end

--- Name the version this run writes under, or nil to hash it again when it is next asked for.
---@param value string?
function cache.setVersion(value)
	runVersion = value
	rootDir = nil
end

--- The directory this version's entries live in, made when it is first asked for. Nil when there
--- is no cache to write to at all.
local function directory()
	if rootDir then return rootDir end
	if not cache.enabled() then return nil end
	local dir = cache.root() .. "/" .. cache.codeVersion()
	fs.mkdirAll(dir)
	rootDir = fs.isdir(dir) and dir or nil
	return rootDir
end

---@param key string
local function pathOf(key)
	local dir = directory()
	if not dir then return nil end
	return dir .. "/" .. key .. ".entry"
end

--- An entry on disk is its bytes and, in front of them, the hash of those bytes. A write that was
--- cut short or a block that came back damaged fails the hash and reads as a miss; the reader
--- never has to re-derive anything from what it decoded to know the entry is the one written.
local CHECKED = "LYEC"
local HASH_BYTES = 16

--- The entry written under `key`, or nil when there is none (or it cannot be read). `known` is the
--- caller's own tables for the names an entry was written with: a type the analysis reaches by
--- identity has to come back as the very table it was.
---@param key string
---@param known { tables: table<string, unknown> }?
---@return table<unknown, unknown>? value
---@return boolean present whether an entry file was found at all, so a miss can say why
function cache.load(key, known)
	if not cache.enabled() then return nil, false end
	local path = pathOf(key)
	if not path then return nil, false end
	local text = fs.read(path)
	if type(text) ~= "string" then return nil, false end
	local body = cache.verified(text)
	if not body then return nil, true end
	local value = serial.read(body, known)
	if type(value) ~= "table" then return nil, true end
	return value, true
end

--- The payload of an entry whose hash matches its bytes, or nil for a damaged or foreign one.
---@param text string
---@return string?
function cache.verified(text)
	local header = #CHECKED + HASH_BYTES
	if #text < header or text:sub(1, #CHECKED) ~= CHECKED then return nil end
	local body = text:sub(header + 1)
	if rapidhash.hex(body) ~= text:sub(#CHECKED + 1, header) then return nil end
	return body
end

--- Write `text` at `path`, unless the file already holds exactly that. A write that cannot happen
--- is not an error: the run goes on without one. The text lands whole or not at all — it goes to a
--- temporary name beside the file and is moved over it — so a reader never finds half of it.
---@param path string
---@param text string
---@return boolean
function cache.writeWhole(path, text)
	if fs.read(path) == text then return true end
	local temporary = string.format("%s.tmp.%d-%d", path, PID, math.floor(math.random(1, 1e9)))
	if not fs.write(temporary, text) then return false end
	if fs.move(temporary, path) then return true end
	os.remove(temporary)
	return false
end

--- Write `value` under `key`. A cache that cannot be written is not an error: the run goes on
--- without one.
---@param key string
---@param value table<unknown, unknown>
---@param known { names: table<unknown, string>, tables: table<string, unknown> }? the caller's own tables, written by name
function cache.save(key, value, known)
	if not cache.enabled() then return false end
	local path = pathOf(key)
	if not path then return false end
	local text = serial.write(value, known)
	if not text then return false end
	return cache.writeWhole(path, CHECKED .. rapidhash.hex(text) .. text)
end

--- A key from the parts that make an entry what it is: the text it is about, and what it was read
--- against. Two runs that agree on every part read the same entry.
---@param ... string
function cache.key(...)
	local count = select("#", ...)
	if count == 0 then return rapidhash.hex("") end
	if count == 1 then return rapidhash.hex((...)) end
	return rapidhash.hex(table.concat({ ... }, "\0"))
end

-- The name this format is written under. It is in every pre-pass key, so a change to what an
-- entry holds is a miss rather than another run's entry read as this one's — the code version
-- says the same thing for the code that decides the entry, and this says it for the shape.
local PREPASS = "prepass1"

--- The key one file's pre-pass is kept under: the text it is about, the plugins that read it, and
--- the code that worked it out. Every input the pre-pass has is in the key, so a change to any of
--- them is a miss and nothing needs a separate invalidation pass.
---@param source string
---@param digest string the digest of the plugins that read the file
function cache.preparedKey(source, digest)
	return cache.key("prepass", PREPASS, rapidhash.hex(source), digest, cache.codeVersion())
end

--- The pre-pass a previous run kept for a file of this text, when there is one. The entry is the
--- caller's to check against the text it read; this only says what was written under the key.
---@param source string
---@param digest string
function cache.loadPrepared(source, digest)
	return cache.load(cache.preparedKey(source, digest))
end

--- Keep what the pre-pass worked out about a file, under the key its inputs make.
---@param source string
---@param digest string
---@param value table<unknown, unknown>
function cache.savePrepared(source, digest, value)
	return cache.save(cache.preparedKey(source, digest), value)
end

-- The bytes a workspace's cache may hold, across every version directory and every kind of entry
-- in it. A build that wants another number names one in `LYE_CACHE_BUDGET`; `off` or `0` turns the
-- dropping off.
local DEFAULT_BUDGET = 64 * 1024 * 1024

-- How often a session that is already running looks at the directory again. One sweep is a walk
-- of every entry, so a server does it once at startup and then at this interval, never per
-- keystroke.
local SWEEP_SECONDS = 60

-- A temporary file this old was left by a write that never finished. No writer keeps one that
-- long, and a write that finds its own gone simply writes again.
local TEMP_SECONDS = 60 * 60

-- What an entry costs the filesystem rather than what its bytes come to: a small file still takes
-- a block, and a directory entry costs one too. The budget is about what the workspace's disk
-- holds, so charging only the bytes would let a directory of many small entries run past it.
local BLOCK_BYTES = 4096

--- The most the cache may take, or nil when nothing is dropped.
---@return integer?
function cache.budget()
	local set = os.getenv("LYE_CACHE_BUDGET")
	if set == "off" or set == "0" then return nil end
	local bytes = tonumber(set or "")
	if bytes and bytes > 0 then return math.floor(bytes) end
	return DEFAULT_BUDGET
end

-- A version directory is the hash `cache.codeVersion` returns, or whatever a caller named with
-- `cache.setVersion`. Nothing else under the root is one: `defs` holds definitions a client opens,
-- `index-records` the records of a build in flight. A directory nobody named is left alone rather
-- than guessed at, so a cache root that shares its parent with something else cannot lose it.
---@param name string
local function isVersionDirectory(name)
	return #name == 16 and name:match("^%x+$") ~= nil
end

--- Every version directory under the root: the current one and every hashed one an earlier build
--- left.
---@return { name: string, path: string }[]
local function versionDirectories()
	local found = {}
	local root = cache.root()
	if not fs.isdir(root) then return found end
	local current = cache.codeVersion()
	local iter = fs.readdir(root)
	if not iter then return found end
	for entry in iter do
		if entry.type == "dir" and (entry.name == current or isVersionDirectory(entry.name)) then
			found[#found + 1] = { name = entry.name, path = root .. "/" .. entry.name }
		end
	end
	return found
end

--- Every entry under the root, whatever version directory or kind wrote it: its size and when it
--- was written, for a caller that wants to know what the cache holds or to drop the oldest of it.
---@return { path: string, size: number, mtime: number, version: string }[]
function cache.entries()
	local found = {}
	if not cache.enabled() then return found end
	for _, dir in ipairs(versionDirectories()) do
		for path in fs.scan(dir.path, "**/*.entry", {
			absolute = true, followSymlinks = false, ignore = function() return false end,
		}) do
			local held = fs.stat(path)
			if held then
				found[#found + 1] = {
					path = path,
					size = tonumber(held.size) or 0,
					mtime = tonumber(held.modifyTime) or 0,
					version = dir.name,
				}
			end
		end
	end
	return found
end

--- Remove files a write abandoned under `dir`: a temporary beside an entry, or the shard record
--- of a build that never finished. Anything younger than `TEMP_SECONDS` may still be a writer's.
---@param dir string
---@param glob string
local function removeAbandonedFiles(dir, glob)
	local removed = 0
	local now = os.time()
	for path in fs.scan(dir, glob, {
		absolute = true, followSymlinks = false, ignore = function() return false end,
	}) do
		local held = fs.stat(path)
		local written = held and tonumber(held.modifyTime) or 0
		-- `modifyTime` counts seconds here, as `os.time` does.
		if now - written >= TEMP_SECONDS and fs.delete(path) then removed += 1 end
	end
	return removed
end

-- When the last sweep ran, and for which root: a caller that points the cache elsewhere asks
-- afresh rather than waiting out another root's interval.
local lastSweepAt = 0
local lastSweepRoot = nil ---@type string?
local hasSweptAtStartup = false

--- Drop every entry a run of other code wrote, then the least recently written entries of this
--- one, until what is left fits `maxBytes` — `cache.budget()` when the caller names none. Every
--- entry is disposable, so nothing here decides correctness: an evicted answer is worked out again
--- on the next run that wants it.
---
--- Entries of another version are not the current version's drop-oldest; no run can read them
--- again, so their whole directory goes. That is what keeps a cache from growing once per build.
--- The budget is over the whole root and every kind of entry in it, so one workspace cannot hold
--- more than its budget whatever wrote what.
---@param maxBytes integer?
---@return { entries: integer, bytes: integer, removed: integer, versions: integer }?
function cache.sweep(maxBytes)
	if not cache.enabled() then return nil end
	if maxBytes == false then return nil end
	local budget = maxBytes or cache.budget()
	if not budget then return nil end
	local current = cache.codeVersion()
	local found = {}
	local bytes, oldRemoved, versions = 0, 0, 0
	for _, dir in ipairs(versionDirectories()) do
		if dir.name ~= current then
			for path in fs.scan(dir.path, "**/*.entry", {
				absolute = true, followSymlinks = false, ignore = function() return false end,
			}) do
				oldRemoved += 1
			end
			-- The whole directory goes: entries, temporaries, and the directory itself.
			fs.rmdir(dir.path)
			versions += 1
		else
			for path in fs.scan(dir.path, "**/*.entry", {
				absolute = true, followSymlinks = false, ignore = function() return false end,
			}) do
				local held = fs.stat(path)
				if held then
					found[#found + 1] = {
						path = path,
						size = tonumber(held.size) or 0,
						mtime = tonumber(held.modifyTime) or 0,
						version = dir.name,
					}
				end
			end
			oldRemoved += removeAbandonedFiles(dir.path, "**/*.tmp.*")
		end
	end
	for _, entry in ipairs(found) do bytes = bytes + entry.size + BLOCK_BYTES end
	local before, evicted = #found, 0
	if bytes > budget then
		table.sort(found, function(left, right)
			if left.mtime ~= right.mtime then return left.mtime < right.mtime end
			return left.path < right.path
		end)
		for _, entry in ipairs(found) do
			if bytes <= budget then break end
			if fs.delete(entry.path) then
				bytes -= entry.size + BLOCK_BYTES
				evicted += 1
			end
		end
	end
	-- A build's shard records live beside the entries, not inside a version directory: one whose
	-- process died is not read again and would otherwise stay for the life of the workspace.
	local records = cache.root() .. "/index-records"
	if fs.isdir(records) then oldRemoved += removeAbandonedFiles(records, "**/*") end
	lastSweepAt, lastSweepRoot = os.time(), cache.root()
	return {
		entries = before,
		bytes = bytes,
		removed = oldRemoved + evicted,
		versions = versions,
	}
end

--- Sweep when the caller is a session that keeps running: once at startup, then every
--- `SWEEP_SECONDS`. A no-op otherwise, so a caller may ask at every quiet point.
---@return { entries: integer, bytes: integer, removed: integer, versions: integer }?
function cache.maybeSweep()
	if not cache.enabled() then return nil end
	local root = cache.root()
	if lastSweepRoot == root and os.time() - lastSweepAt < SWEEP_SECONDS then return nil end
	return cache.sweep()
end

--- Sweep the first time a session asks, and not again on its account: the server calls this once
--- when it learns where its workspace is.
---@return { entries: integer, bytes: integer, removed: integer, versions: integer }?
function cache.startupSweep()
	if hasSweptAtStartup then return nil end
	hasSweptAtStartup = true
	return cache.sweep()
end

return cache
