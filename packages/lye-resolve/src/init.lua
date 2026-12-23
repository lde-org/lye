--[[
	Module name to file, in the layout lye and lde use.

	The order is v2's: the requiring package's `requirePaths`, the workspace's, the workspace
	layouts, the monorepo sibling, the owning package's `target/`, the installed test harness, and
	finally the engine's own modules (which `builtin` names rather than `module` returning a path).
	Every answer is canonicalised, so a dependency reached through a `target/` symlink is the same
	owned file with one identity and tier `owned`.
]]

local fs = require("fs")
local json = require("lye-json")
local defs = require("lye-defs")
local ffi = require("ffi")
local Uri = require("lye-resolve.uri")

local resolver = {}

---@class lye.resolve.Config
---@field root string
---@field requirePaths string[]
---@field packagePaths table<string, string[]>
---@field packageNames table<string, string|false>
---@field dependencyPaths table<string, string|false>
---@field owner table<string, string|false>
---@field ownerFiles table<string, string|false>
---@field answers table<string, lye.resolve.Answer|false>
---@field cache table<string, boolean>
---@field canonical table<string, string>
---@field libraryRoots string[]
---@field exclude string[]
---@field generation integer
---@field platformTarget { os: string?, arch: string? }? the platform whose arms the workspace checks
---@field error string?
---@field modules (fun(name: string): string?, string?)?
---@field modulePaths table<string, string>?

---@class lye.resolve.Answer
---@field path string
---@field tier lye.resolve.Tier

---@class lye.resolve.Settings
---@field requirePaths string[]?
---@field libraryRoots string[]?
---@field exclude string[]?

---@alias lye.resolve.Tier "owned"|"dependency"

ffi.cdef([[
	char *realpath(const char *path, char *resolved_path);
	int lye_resolve_MultiByteToWideChar(unsigned int page, unsigned long flags, const char *text, int size,
		uint16_t *wide, int wideSize) __asm__("MultiByteToWideChar");
	int lye_resolve_WideCharToMultiByte(unsigned int page, unsigned long flags, const uint16_t *wide, int wideSize,
		char *text, int size, const char *fallback, int *usedFallback) __asm__("WideCharToMultiByte");
	void *lye_resolve_CreateFileW(const uint16_t *name, unsigned long access, unsigned long share, void *security,
		unsigned long disposition, unsigned long flags, void *template) __asm__("CreateFileW");
	unsigned long lye_resolve_GetFinalPathNameByHandleW(void *handle, uint16_t *path, unsigned long size,
		unsigned long flags) __asm__("GetFinalPathNameByHandleW");
	int lye_resolve_CloseHandle(void *handle) __asm__("CloseHandle");
]])

local isWindows = ffi.os == "Windows"
-- Indexing ffi.C for a missing symbol raises; probe it once at load. Windows has no `realpath`;
-- there the file is opened and the system asked for the path it reached, through every symlink
-- and junction (`target/` links are junctions), which is the same answer.
local hasRealpath = not isWindows and pcall(function() return ffi.C.realpath end)
local pathBuffer = ffi.new("char[4096]")
-- Windows' longest path, in UTF-16 units, plus its terminator.
local WIDE_SIZE = 32768
local wideBuffer = isWindows and ffi.new("uint16_t[?]", WIDE_SIZE) or nil
local finalBuffer = isWindows and ffi.new("char[?]", WIDE_SIZE * 3) or nil
local CP_UTF8 = 65001
local SHARE_ALL = 7 -- read, write and delete: asking for a name must not lock anyone out
local OPEN_EXISTING = 3
local FILE_FLAG_BACKUP_SEMANTICS = 0x02000000 -- what lets a directory be opened

--- The path Windows reached opening `path`, in its `\\?\` form, or nil when it cannot be opened.
---@param path string
---@return string?
local function finalPathWindows(path)
	-- A rooted path without a drive is a name lye made up (an editor buffer, a test's `/tmp/x`):
	-- opening it would read the current drive, and give it an identity it never had.
	if not path:match("^%a:") then return nil end
	local wide, final = assert(wideBuffer), assert(finalBuffer)
	local units = ffi.C.lye_resolve_MultiByteToWideChar(CP_UTF8, 0, path, #path, wide, WIDE_SIZE - 1)
	if units <= 0 then return nil end
	wide[units] = 0
	local handle = ffi.C.lye_resolve_CreateFileW(wide, 0, SHARE_ALL, nil, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, nil)
	if ffi.cast("intptr_t", handle) == -1 then return nil end
	local length = ffi.C.lye_resolve_GetFinalPathNameByHandleW(handle, wide, WIDE_SIZE, 0)
	ffi.C.lye_resolve_CloseHandle(handle)
	if length == 0 or length >= WIDE_SIZE then return nil end
	local size = ffi.C.lye_resolve_WideCharToMultiByte(CP_UTF8, 0, wide, length, final, WIDE_SIZE * 3, nil, nil)
	if size <= 0 then return nil end
	local resolved = ffi.string(final, size)
	-- `\\?\C:\x` names a drive path, `\\?\UNC\host\share\x` a network one.
	local unc = resolved:match("^\\\\%?\\UNC\\(.*)$")
	if unc then return "//" .. unc end
	return resolved:match("^\\\\%?\\(%a:.*)$")
end

local normalizeCache = setmetatable({}, { __mode = "k" })
local realpathCache = {}

---@param path string
---@return string
local function normalize(path)
	local held = normalizeCache[path]
	if held then return held end
	local source = path
	path = path:gsub("\\", "/"):gsub("/+", "/")
	if #path > 1 then path = path:gsub("/$", "") end
	-- A Windows drive is the root, not a segment: `c:/x` stays `c:/x`, in the lower-case spelling
	-- `Uri.toPath` writes, where a leading `/` would name a directory no file system has.
	local root = "/"
	local drive = path:match("^([A-Za-z]):")
	if drive then
		root = drive:lower() .. ":/"
		path = path:sub(3)
	end
	local parts = {}
	for segment in path:gmatch("[^/]+") do
		if segment == ".." then
			if #parts > 0 then parts[#parts] = nil end
		elseif segment ~= "." then
			parts[#parts + 1] = segment
		end
	end
	local result = root .. table.concat(parts, "/")
	normalizeCache[source] = result
	return result
end

--- Resolve a path's symlinks. `fs` has no realpath, and the pointer it returns is a view into a
--- buffer this call owns, so the bytes are copied before the buffer leaves scope.
---@param path string
---@return string
local function realpath(path)
	if hasRealpath then
		local resolved = ffi.C.realpath(path, pathBuffer)
		if resolved ~= nil then return normalize(ffi.string(pathBuffer)) end
	elseif isWindows then
		local resolved = finalPathWindows(path)
		if resolved then return normalize(resolved) end
	end
	return normalize(path)
end

---@param path string
---@return string?
local function readFile(path)
	local text = fs.read(path)
	return type(text) == "string" and text or nil
end

---@param path string
---@return table<string, unknown>?, string?
local function readJson(path)
	local text = readFile(path)
	if not text then return nil, nil end
	local ok, value = pcall(json.decode, text)
	if not ok then return nil, path .. ": invalid JSON" end
	if type(value) ~= "table" then return nil, path .. ": expected an object" end
	return value, nil
end

---@param path string
---@return string
local function parent(path)
	return path:match("^(.*)/[^/]+$") or path
end

---@param path string
---@param root string
---@return boolean
local function under(path, root)
	if path == root then return true end
	if #path <= #root or path:byte(#root + 1) ~= 47 then return false end
	return path:find(root, 1, true) == 1
end

---@param config lye.resolve.Config
---@param path string
---@return boolean
local function exists(config, path)
	local held = config.cache[path]
	if held == nil then
		held = fs.exists(path) == true
		config.cache[path] = held
	end
	return held
end

---@param config lye.resolve.Config
---@param path string
---@return string
local function canonical(config, path)
	local held = config.canonical[path]
	if held then return held end
	held = realpathCache[path]
	if held == nil then
		held = realpath(path)
		realpathCache[path] = held
	end
	config.canonical[path] = held
	return held
end

--- The name a package's `lde.json` declares, or nil. `require("<pkg>.x")` must name the
--- package's own sources: lde runs the copy built from them, and `target/` holds a stale copy of
--- it exactly while the source is edited.
---@param config lye.resolve.Config
---@param dir string
---@return string?
local function packageName(config, dir)
	local held = config.packageNames[dir]
	if held ~= nil then return held or nil end
	local settings = readJson(dir .. "/lde.json") 
	local name = settings and settings.name
	local value = type(name) == "string" and name ~= "" and name or false
	config.packageNames[dir] = value
	return value or nil
end

---@param config lye.resolve.Config
---@param dir string
---@return string[]
local function requirePathsOf(config, dir)
	local held = config.packagePaths[dir]
	if held then return held end
	local patterns = {}
	local settings = readJson(dir .. "/lye.json") 
	if settings and type(settings.requirePaths) == "table" then
		for _, pattern in ipairs(settings.requirePaths) do
			if type(pattern) == "string" and pattern ~= "" then
				patterns[#patterns + 1] = Uri.isAbsolute(pattern) and normalize(pattern)
					or normalize(dir .. "/" .. pattern)
			end
		end
	end
	config.packagePaths[dir] = patterns
	return patterns
end

--- The directory a `path` dependency of `owner` names in its own `lde.json`. lde installs a
--- dependency into `target/`; a project that never ran the installer still has the source the
--- dependency's `path` names, and that source is what `require` resolves to.
---@param config lye.resolve.Config
---@param owner string
---@param name string
---@return string?
local function dependencyDir(config, owner, name)
	local key = owner .. "\0" .. name
	local held = config.dependencyPaths[key]
	if held ~= nil then return held or nil end
	local settings = readJson(owner .. "/lde.json")
	local value = false
	if settings ~= nil then
		for _, group in ipairs({ "dependencies", "devDependencies" }) do
			local list = settings[group]
			local entry = type(list) == "table" and list[name] or nil
			local written = type(entry) == "table" and entry.path or nil
			if type(written) == "string" and written ~= "" then
				value = normalize(owner .. "/" .. written)
				break
			end
		end
	end
	config.dependencyPaths[key] = value
	return value or nil
end

--- The nearest ancestor directory that holds an `lde.json`, from a file's directory up to the
--- workspace root. Every directory strictly below the owner is memoized with the walk's answer,
--- so a package's files resolve in one lookup: a cached `false` means "no owner above this dir"
--- and a cached path is the owner, not "keep walking and `exists` the same chain again". The
--- owner dir itself is not memoized: a file directly in it must find its own `lde.json`, and a
--- walk that stored the answer there would answer for the whole workspace with one nested
--- package's root (making every `target/` path in the workspace classify as a source).
---@param config lye.resolve.Config
---@param fromFile string
---@return string?
local function ownerOf(config, fromFile)
	local fileHeld = config.ownerFiles[fromFile]
	if fileHeld ~= nil then return fileHeld or nil end
	local dir = parent(fromFile)
	local owner, settled, fresh = nil, false, false
	while dir and dir ~= "" and dir ~= "/" do
		local held = config.owner[dir]
		if held ~= nil then owner, settled = held, true; break end
		fresh = true
		if fs.exists(dir .. "/lde.json") then owner, settled = dir, true; break end
		if dir == config.root then break end
		local up = parent(dir)
		if up == dir then break end
		dir = up
	end
	local value = settled and owner or false
	-- Only a walk that found something new has directories to memoize; a cache hit is one
	-- `parent` and one table read.
	if fresh then
		local walk = parent(fromFile)
		while walk and walk ~= "" and walk ~= "/" do
			if config.owner[walk] ~= nil or walk == owner or walk == config.root then break end
			config.owner[walk] = value
			local up = parent(walk)
			if up == walk then break end
			walk = up
		end
	end
	local answer = value ~= false and value or nil
	config.ownerFiles[fromFile] = answer or false
	return answer
end

--- Where lde keeps its installs, by lde's own rule: `LDE_HOME`, else `.lde` under the first set of
--- `HOME` and `USERPROFILE`. Windows has no `HOME` unless a shell like Git Bash sets one, so
--- reading `HOME` alone finds no harness and no dependency tier there. Nil when neither is set.
---@return string?
function resolver.ldeHome()
	local home = os.getenv("LDE_HOME")
	if home ~= nil and home ~= "" then return normalize(home) end
	local user = os.getenv("HOME")
	if user == nil or user == "" then user = os.getenv("USERPROFILE") end
	if user == nil or user == "" then return nil end
	return normalize(user .. "/.lde")
end

---@type table<string, string|false>
local ldeTestByHome = {}

--- The harness `lde test` preloads, from the newest lde checkout lde installed: the one the runner
--- was built from. Checkouts sit one level under `<home>/git` (`lde-<rev>`, `lde-test-<rev>`), so
--- only that level is read; walking every checkout's tree for one file costs seconds.
---@return string?
function resolver.installedLdeTest()
	local home = resolver.ldeHome()
	if home == nil then return nil end
	local held = ldeTestByHome[home]
	if held ~= nil then return held or nil end
	local found, foundTime = nil, -1
	local git = home .. "/git"
	local entries = fs.isdir(git) and fs.readdir(git) or nil
	if entries ~= nil then
		for entry in entries do
			local name = entry.name
			if name:sub(1, 4) == "lde-" then
				local candidate = git .. "/" .. name .. "/packages/lde-test/src/init.lua"
				local stat = fs.stat(candidate)
				if stat ~= nil then
					local time = stat.modifyTime or 0
					if found == nil or time > foundTime or (time == foundTime and candidate < found) then
						found, foundTime = candidate, time
					end
				end
			end
		end
	end
	ldeTestByHome[home] = found or false
	return found
end

--- Whether `require(name)` names one of the engine's own modules. The definition bundle is the
--- single source of truth; no scan and no second list.
---@param name string
---@return boolean
function resolver.builtin(name)
	if type(name) ~= "string" or name == "basic" or name == "builtin" then return false end
	return defs[name] ~= nil
end

--- The configuration of a workspace root. Paths must be absolute: the LSP and `lye check` both
--- resolve their root once at the boundary, and a relative path here cannot be safely expanded.
--- Read the root's `lye.json`: requirePaths and libraryRoots are workspace settings.
---@param config lye.resolve.Config
local function loadSettings(config)
	config.requirePaths = {}
	config.libraryRoots = {}
	config.exclude = {}
	local settings, errorMessage = readJson(config.root .. "/lye.json")
	config.error = errorMessage
	if not settings then return end
	config.requirePaths = requirePathsOf(config, config.root)
	-- A pattern under some package's `target/` (`../host/target/?.lua`) names that package: a
	-- plugin runs inside the program it extends without depending on it, and the program's
	-- `target/` already links everything it runs with. Its classes are the plugin's types too, so
	-- the package is a library root. A class of the same name joins the plugin's own declaration
	-- the way one its own `target/` links does, so nothing the plugin declares is lost.
	-- `?.lua` and `?/init.lua` usually both point into one package, which is one root.
	local hosts = {}
	for _, pattern in ipairs(config.requirePaths) do
		local host = pattern:match("^(.-)[/\\]target[/\\]%?")
		if host and host ~= "" and host ~= config.root and not hosts[host] then
			hosts[host] = true
			config.libraryRoots[#config.libraryRoots + 1] = host
		end
	end
	if type(settings.libraryRoots) == "table" then
		for _, library in ipairs(settings.libraryRoots) do
			if type(library) == "string" and library ~= "" then
				config.libraryRoots[#config.libraryRoots + 1] =
					Uri.isAbsolute(library) and normalize(library)
					or normalize(config.root .. "/" .. library)
			end
		end
	end
	local excluded = settings and settings.exclude
	if type(excluded) == "table" then
		for _, pattern in ipairs(excluded) do
			if type(pattern) == "string" and pattern ~= "" then
				config.exclude[#config.exclude + 1] = pattern
			end
		end
	end
end

---@param root string
---@return lye.resolve.Config
function resolver.config(root)
	assert(type(root) == "string" and root ~= "", "resolve.config expects a root directory")
	assert(Uri.isAbsolute(root), "resolve.config expects an absolute root")
	-- Canonical, like every file it owns: a root reached through a symlink (macOS's `/var`, `/tmp`)
	-- or a Windows short name (`RUNNER~1`) must still contain the canonical files under it.
	root = realpath(normalize(root))
	---@type lye.resolve.Config
	local config = {
		root = root,
		requirePaths = {},
		packagePaths = {},
		packageNames = {},
		dependencyPaths = {},
		owner = {},
		ownerFiles = {},
		answers = {},
		cache = {},
		canonical = {},
		libraryRoots = {},
		exclude = {},
		generation = 0,
	}
	loadSettings(config)
	return config
end

---@type table<lye.resolve.Config, { home: string|false }>
local tierEnvCache = setmetatable({}, { __mode = "k" })

--- The tier of a canonical file.
---@param config lye.resolve.Config
---@param path string
---@return lye.resolve.Tier
local function tierOf(config, path)
	local held = tierEnvCache[config]
	if held == nil then
		held = { home = resolver.ldeHome() or false }
		tierEnvCache[config] = held
	end
	if held.home and under(path, held.home) then return "dependency" end
	for _, library in ipairs(config.libraryRoots) do
		if under(path, library) then return "dependency" end
	end
	if under(path, config.root) then
		local owner = ownerOf(config, path)
		if owner and under(path, owner .. "/target") then return "dependency" end
		return "owned"
	end
	return "dependency"
end

--- Whether a path is an authored source or a build copy of one module under an owning package's
--- `target/`. lde copies a dependency into `target/<module>/...`; those copies are artifacts of
--- the module, not declarations of their own.
---@class lye.resolve.Classification
---@field kind "source"|"copy"
---@field owner string?
---@field module string?
---@field tier lye.resolve.Tier

---@param config lye.resolve.Config
---@param path string
---@return lye.resolve.Classification
function resolver.classify(config, path)
	local cache = config.classifications
	if cache == nil then
		cache = {}
		config.classifications = cache
	end
	local held = cache[path]
	if held ~= nil then return held end
	local absolute = path
	if not Uri.isAbsolute(absolute) then
		absolute = (config.root == "/" and "/" or config.root .. "/") .. absolute
	end
	absolute = normalize(absolute)
	local owner = ownerOf(config, absolute)
	local prefix = owner and (owner .. "/target/") or ""
	if owner and under(absolute, owner .. "/target") then
		local rest = absolute:sub(#prefix + 1)
		held = { kind = "copy", owner = owner, module = rest:match("^([^/]+)"), tier = "dependency" }
	else
		held = { kind = "source", owner = owner, tier = tierOf(config, absolute) }
	end
	cache[path] = held
	return held
end

--- Whether `path` is excluded by the workspace root's `lye.json`. The same glob rule as the
--- check expansion: a pattern is relative to the configuration directory and matches the path
--- below it, so a fixture tree never enters the declaration index as workspace source.
---@param config lye.resolve.Config
---@param path string
---@return boolean
function resolver.excluded(config, path)
	if config.exclude == nil or #config.exclude == 0 then return false end
	local absolute = normalize(path)
	local prefix = config.root .. "/"
	if absolute:sub(1, #prefix) ~= prefix then return false end
	local relative = absolute:sub(#prefix + 1)
	for _, pattern in ipairs(config.exclude) do
		if relative:match(fs.globToPattern(pattern)) then return true end
	end
	return false
end

--- The source file a `target/` copy of the owning package's own module stands for, or nil when
--- the copy belongs to another package. lde runs the copy built from `src/`, so the source is the
--- file whose declarations answer; a build artifact must never declare a class the source already
--- declares.
---@param config lye.resolve.Config
---@param path string
---@return string?
local function sourceOfCopyUncached(config, path)
	local classified = resolver.classify(config, path)
	if classified.kind ~= "copy" or classified.owner == nil or classified.module == nil then
		return nil
	end
	local owner, module = classified.owner, classified.module
	local prefix = owner .. "/target/" .. module
	local rest
	if path == prefix .. ".lua" then
		rest = "init.lua"
	elseif path:sub(1, #prefix + 1) == prefix .. "/" then
		rest = path:sub(#prefix + 2)
	else
		return nil
	end
	-- lde lays a package's own files out under `target/`: `src/x.lua` as `target/<name>/x.lua`,
	-- and every other tree (`tests/`, `examples/`) with its own directory. The source exists at
	-- one of those two places; a dependency's copy exists at neither.
	if module == packageName(config, owner) then
		local source = owner .. "/src/" .. rest
		if exists(config, source) then return source end
	end
	-- A copy of the workspace's own package (`examples/lupa/target/wonderland/init.lua` inside a
	-- workspace rooted at wonderland): the source is the workspace root's tree, not a directory
	-- under the nested package. A build artifact must never answer for the source it copied.
	if module == packageName(config, config.root) then
		local source = config.root .. "/src/" .. rest
		if exists(config, source) then return source end
		source = config.root .. "/" .. rest
		if exists(config, source) then return source end
	end
	-- A path dependency copied into `target/<module>/...` stands for the dependency's own
	-- source tree, not a generated copy of this package. Read the dependency's declared path so
	-- the copy resolves to the file `require` answers from.
	local directory = dependencyDir(config, owner, module)
	if directory ~= nil then
		local candidate = directory .. "/src/" .. rest
		if exists(config, candidate) then return candidate end
		candidate = directory .. "/" .. rest
		if exists(config, candidate) then return candidate end
	end
	local source = owner .. "/" .. module .. "/" .. rest
	return exists(config, source) and source or nil
end

---@param config lye.resolve.Config
---@param path string
---@return string?
function resolver.sourceOfCopy(config, path)
	local cache = config.copySources
	if cache == nil then
		cache = {}
		config.copySources = cache
	end
	local held = cache[path]
	if held ~= nil then return held or nil end
	local result = sourceOfCopyUncached(config, path)
	cache[path] = result or false
	return result
end

---@param config lye.resolve.Config
---@param path string
---@return lye.resolve.Answer?
local function answerFor(config, path)
	if not exists(config, path) then return nil end
	local file = canonical(config, path)
	return { path = file, tier = tierOf(config, file) }
end

--- The file a module name resolves to, and its tier. `fromFile`, when given, must be absolute.
---@param config lye.resolve.Config
---@param name string
---@param fromFile string?
---@param host boolean
---@return string? path
---@return lye.resolve.Tier? tier
local function resolveModule(config, name, fromFile, host)
	assert(type(config) == "table" and config.root, "resolve.module expects a config")
	if type(name) ~= "string" or name == "" then return nil end
	if fromFile ~= nil then
		assert(type(fromFile) == "string", "resolve.module expects a fromFile string")
		-- The prelude's pseudo files are declarations without a filesystem identity.
		if fromFile:match("^lye%-defs:") then return nil end
		assert(Uri.isAbsolute(fromFile), "resolve.module expects an absolute fromFile")
		fromFile = normalize(fromFile)
	end
	if name:sub(1, 1) == "." or Uri.isAbsolute(name) then
		-- v2 has no relative form; the caller reports nothing rather than "module not found".
		return nil
	end

	local owner = fromFile and ownerOf(config, fromFile) or nil
	-- The host callback is a side effect of asking: a caller that only wants to know whether a
	-- file exists must not run it. Keep the two answers in separate cache slots.
	local key = (owner or "") .. "\0" .. name .. (host and "" or "\0file")
	local held = config.answers[key]
	if held ~= nil then
		if held == false then return nil end
		return held.path, held.tier
	end

	local tail = name:gsub("%.", "/")
	local answer = nil

	-- 1. requirePaths: the requiring package's file, then the workspace's.
	if owner then
		for _, pattern in ipairs(requirePathsOf(config, owner)) do
			answer = answerFor(config, normalize(pattern:gsub("%?", (tail:gsub("%%", "%%%%")))))
			if answer then break end
		end
	end
	if not answer and owner ~= config.root then
		for _, pattern in ipairs(config.requirePaths) do
			answer = answerFor(config, normalize(pattern:gsub("%?", (tail:gsub("%%", "%%%%")))))
			if answer then break end
		end
	end

	-- 2. The workspace layouts.
	if not answer then answer = answerFor(config, config.root .. "/" .. tail .. ".lua") end
	if not answer then answer = answerFor(config, config.root .. "/" .. tail .. "/init.lua") end
	if not answer then answer = answerFor(config, config.root .. "/src/" .. tail .. ".lua") end

	-- 3. The monorepo sibling.
	if not answer then
		local head, rest = name:match("^([%w_]+)%.(.+)$")
		if head then
			local underPath = rest:gsub("%.", "/")
			answer = answerFor(config, config.root .. "/packages/" .. head .. "/src/" .. underPath .. ".lua")
			if not answer then
				answer = answerFor(config, config.root .. "/packages/" .. head .. "/src/" .. underPath .. "/init.lua")
			end
		end
	end

	-- 4. The owning package's own name maps to its sources, never its `target/` copy: the copy is
	-- a stale artifact of the source, so answers must come from the file lde actually runs.
	if not answer and owner then
		local head, rest = name:match("^([^.]+)%.?(.*)$")
		if head ~= nil and head == packageName(config, owner) then
			if rest == "" then
				answer = answerFor(config, owner .. "/src/init.lua")
			else
				local underPath = rest:gsub("%.", "/")
				answer = answerFor(config, owner .. "/src/" .. underPath .. ".lua")
				if not answer then
					answer = answerFor(config, owner .. "/src/" .. underPath .. "/init.lua")
				end
			end
		end
	end

	-- 4b. The workspace root's own package name, from a nested package: the root is a package in
	-- this workspace too, so its modules answer from its sources, not from a copy a nested
	-- package built of it.
	if not answer and owner ~= config.root then
		local head, rest = name:match("^([^.]+)%.?(.*)$")
		if head ~= nil and head == packageName(config, config.root) then
			local underPath = rest == "" and "init" or rest:gsub("%.", "/")
			answer = answerFor(config, config.root .. "/src/" .. underPath .. ".lua")
			if not answer then
				answer = answerFor(config, config.root .. "/src/" .. underPath .. "/init.lua")
			end
		end
	end

	-- 5. The owning package's target/. A copy whose source is in this workspace answers with the
	-- source: lde runs the build, but the source is the declaration the workspace owns, and the
	-- copy would declare the same classes a second time (and load its own closure).
	if not answer and owner then
		answer = answerFor(config, owner .. "/target/" .. tail .. ".lua")
		if not answer then answer = answerFor(config, owner .. "/target/" .. tail .. "/init.lua") end
		if answer then
			local source = resolver.sourceOfCopy(config, answer.path)
			if source ~= nil then
				local fromSource = answerFor(config, source)
				if fromSource ~= nil then answer = fromSource end
			end
		end
	end

	-- 4c. A `path` dependency that was never installed into `target/`. The nested project's
	-- lde.json names the dependency's own directory; its `src/` layout is what its name means.
	if not answer and owner then
		local head, rest = name:match("^([^.]+)%.?(.*)$")
		rest = rest or ""
		local directory = head ~= nil and dependencyDir(config, owner, head) or nil
		if directory ~= nil then
			local underPath = rest == "" and "init" or rest:gsub("%.", "/")
			answer = answerFor(config, directory .. "/src/" .. underPath .. ".lua")
			if not answer then
				answer = answerFor(config, directory .. "/src/" .. underPath .. "/init.lua")
			end
			if not answer then answer = answerFor(config, directory .. "/" .. underPath .. ".lua") end
			if not answer then
				answer = answerFor(config, directory .. "/" .. underPath .. "/init.lua")
			end
		end
	end

	-- 6. The test harness lde installs, even when the package does not list it.
	if not answer and (name == "lde-test" or name == "lpm-test") then
		local harness = resolver.installedLdeTest()
		if harness then answer = { path = canonical(config, harness), tier = tierOf(config, canonical(config, harness)) } end
	end

	-- 7. A module only the host knows: its text comes from the callback. When the host also names
	-- the file it read, answer with that real path so every location built from the module's
	-- declarations names a file a client can open. A text-only callback keeps the virtual path,
	-- and the editor layer drops locations that still point at it.
	if host and not answer and config.modules ~= nil then
		local text, path = config.modules(name)
		if text ~= nil then
			config.modulePaths = config.modulePaths or {}
			if path ~= nil then
				local real = canonical(config, normalize(path))
				if fs.read(real) ~= nil then
					config.modulePaths[real] = name
					answer = { path = real, tier = "dependency" }
				end
			end
			if not answer then
				local virtual = normalize(config.root .. "/.lye-module/" .. name:gsub("%.", "/") .. ".lua")
				config.modulePaths[virtual] = name
				answer = { path = virtual, tier = "dependency" }
			end
		end
	end

	config.answers[key] = answer or false
	if answer then return answer.path, answer.tier end
	return nil
end

--- The same resolution without the host callback's virtual modules. A guarded `pcall(require, …)`
--- asks only whether a file exists; running the host's module loader to answer would read a
--- module the program never loaded.
---@param config lye.resolve.Config
---@param name string
---@param fromFile string|nil
---@return string? path
---@return lye.resolve.Tier? tier
function resolver.moduleFile(config, name, fromFile)
	return resolveModule(config, name, fromFile, false)
end

---@param config lye.resolve.Config
---@param name string
---@param fromFile string|nil
---@return string? path
---@return lye.resolve.Tier? tier
function resolver.module(config, name, fromFile)
	return resolveModule(config, name, fromFile, true)
end

--- Forget what a path answered. The watcher calls this when a file appears, disappears or changes.
---@param config lye.resolve.Config
---@param path string
---@return nil
function resolver.invalidate(config, path)
	config.generation = config.generation + 1
	path = normalize(path)
	config.cache[path] = nil
	config.canonical = {}
	realpathCache = {}
	config.classifications = nil
	config.copySources = nil
	config.owner[parent(path)] = nil
	config.ownerFiles = {}
	config.answers = {}
	if path:match("/lye%.json$") then
		local dir = parent(path)
		config.packagePaths[dir] = nil
		if dir == config.root then loadSettings(config) end
	elseif path:match("/lde%.json$") then
		-- The directory's owner, and every directory under it, may now be this package (or its
		-- parent again when the file goes away). A memo of the old walk would keep classifying the
		-- new package's files under the previous root.
		config.packageNames[parent(path)] = nil
		config.dependencyPaths = {}
		config.owner = {}
	end
end

--- Canonicalise a path for callers that compare identities (and for tools/tests).
---@param path string
---@return string
---@param path string
---@param config lye.resolve.Config?
---@return string
function resolver.canonical(path, config)
	assert(type(path) == "string" and Uri.isAbsolute(path), "resolve.canonical expects an absolute path")
	if config then return canonical(config, path) end
	return realpath(normalize(path))
end

return resolver
