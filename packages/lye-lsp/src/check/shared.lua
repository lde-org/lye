--[[
	What every phase of a check shares: the counters a run reports, text hashing, and the path
	rules for a package and its module search paths.
]]

local fs = require("fs")
local rapidhash = require("rapidhash")
local env = require("env")
local path = require("path")
local Uri = require("lye-resolve.uri")

local shared = {}

--- What lye reads of a document no plugin lowered: the text itself, and a map that moves nothing.
--- A shared one, since it holds no state: a check reads every file of a package through this.
shared.IDENTITY = require("lye-plugin.source").lower("", {})

--- Whether a file is a definition file: `.d.lua` describes a library the way a `---@meta` file
--- does, so a check holds it to its annotations rather than to bodies it does not have.
---@param path string
---@return boolean
function shared.isDefinitionPath(path)
	return path:match("%.d%.lua$") ~= nil
end

--- One source a prepared group signed, before any body check runs.
---@class lye.check.PreparedFile
---@field path string the path as the caller named it
---@field fullPath string the absolute path
---@field text string the bytes read from disk
---@field written string|nil the lowered text a plugin produced
---@field file lye.sig.File the signature workspace's file record
---@field map lye.plugin.Map|nil the plugin's position map
---@field tree lye.Tree|nil
---@field built lye.skeleton.Skeleton|nil
---@field nodeCount integer? the parsed tree's node count, the upper bound for its bodies

--- A worker's findings for one file, written by a child and read by the parent.
---@class lye.check.WorkerRow
---@field path string
---@field error unknown?
---@field entries lye.DiagnosticEntry[]?

--- One package root's prepared files and workspace for a batch chunk.
---@class lye.check.Group
---@field root string
---@field files lye.check.PreparedFile[]
---@field workspace lye.sig.Workspace

-- What this process has done so far; counters only, and nothing is decided by them.
---@class lye.check.Stats
---@field analyses integer
---@field interfaces { hits: integer, loaded: integer, misses: integer, stored: integer }
---@field documents { parsed: integer, loaded: integer }
---@type lye.check.Stats
shared.stats = {
	analyses = 0,
	interfaces = { hits = 0, loaded = 0, misses = 0, stored = 0 },
	documents = { parsed = 0, loaded = 0 },
}

--- The key a piece of source is cached under.
---@param source string
---@return string
function shared.textKey(source)
	return rapidhash.hex(source)
end

--- The text of a file, or nil when it cannot be read — a missing file and a directory alike.
---@param path string
---@return string?
function shared.readSource(path)
	return fs.read(path)
end

--- A path as the file system wants it. The walks take a real path and hand back the paths under
--- it, so a run started in a directory has to say where that directory is before walking it.
--- The segments are collapsed so two spellings of one file — `../src` and an absolute path, or
--- a path with `.` inside — have one identity for configuration and module resolution.
--- The answer is lye's own spelling, the one `Uri.toPath` writes: `/` separators and a lower-case
--- drive. `path.normalize` answers in the platform's, and every walk above a path splits on `/`.
---@param value string
---@return string
function shared.absolute(value)
	if Uri.isAbsolute(value) then return Uri.toPath(path.normalize(value)) end
	local cwd = assert(env.cwd())
	return Uri.toPath(path.normalize(cwd .. "/" .. value))
end

--- The directory a file's own configuration is read from: the path itself when it is a
--- directory, else the directory holding it. Used where a policy is read per file rather than
--- per package, so the answer never depends on the run's working directory.
---@param path string
---@return string?
function shared.directoryOf(path)
	if type(path) ~= "string" or path == "" then return nil end
	local absolute = shared.absolute(path)
	local trimmed = absolute:gsub("/+$", "")
	if trimmed == "" then return "/" end
	if fs.isdir(trimmed) then return trimmed end
	return trimmed:match("^(.*)/[^/]+$") or trimmed
end

--- The package a file belongs to: the nearest `lde.json` above it, which is what says where its
--- modules were built. A path named relatively is read from the run's own directory, so it is made
--- whole first — `src/x.lua` has a package above it that the walk over its own spelling never
--- reaches.
---@param path string
---@return string?
function shared.packageOf(path)
	local at = shared.absolute(path) ---@type string?
	while at and at ~= "" and at ~= "/" do
		if fs.exists(at .. "/lde.json") then return at end
		at = at:match("^(.*)/[^/]+$")
	end
end

--- The directory a file's `require` names resolve in when it belongs to no lde package: the
--- nearest `lye.json` above it, and the file's own directory when there is none. A project
--- without an `lde.json` is still a project, and its search paths are what its own requires mean.
---@param path string
---@return string?
function shared.moduleRoot(path)
	local at = shared.absolute(path) ---@type string?
	local first
	while at and at ~= "" and at ~= "/" do
		if fs.isdir(at) then
			first = first or at
			if fs.exists(at .. "/lde.json") or fs.exists(at .. "/lye.json") then return at end
		end
		at = at:match("^(.*)/[^/]+$")
	end
	return first
end



--- The harness `lde test` injects as `package.preload["lde-test"]` (and, for older runners,
--- `lpm-test`). It is not one of the package's dependencies, so a test file's `require` is valid
--- even when nothing in the workspace declares it. A package that does list it resolves through
--- its `target/` first, as any dependency does; otherwise the harness comes from the lde
--- installation — `LDE_HOME`, or `~/.lde` — and the newest installed checkout is the one the
--- runner was built from.
local ldeTestByHome = {}
---@param name string
---@return string?
function shared.installedLdeTest(name)
	if name ~= "lde-test" and name ~= "lpm-test" then return nil end
	local home = os.getenv("LDE_HOME")
	if home == nil or home == "" then
		local user = os.getenv("HOME")
		if user == nil then return nil end
		home = user .. "/.lde"
	end
	local cached = ldeTestByHome[home]
	if cached ~= nil then return cached ~= false and cached or nil end
	local found, foundTime = nil, -1
	local git = home .. "/git"
	if fs.isdir(git) then
		-- `fs` matches the glob against the platform's separator and leaves the pattern's as written.
		for path in fs.scan(git, ("**/lde-*/packages/lde-test/src/init.lua"):gsub("/", string.sub(package.config, 1, 1)), {
			absolute = true, followSymlinks = true,
		}) do
			local stat = fs.stat(path)
			local time = stat and stat.modifyTime or 0
			-- The walk yields the platform's separator; the tie-break compares the `/` spelling kept.
			path = path:gsub("\\", "/")
			if found == nil or time > foundTime or (time == foundTime and path < found) then
				found, foundTime = path, time
			end
		end
	end
	ldeTestByHome[home] = found or false
	return found
end

--- Directories that never hold source to check: a build output and a fetched dependency tree.
--- Anything whose name begins with a dot is refused too — version control, editor state, and the
--- like — because walking those is most of the cost on a project that has been built.
shared.SKIPPED = { ["target"] = true, ["node_modules"] = true }

---@param name string
---@return boolean
function shared.ignored(name)
	return shared.SKIPPED[name] or name:sub(1, 1) == "."
end

return shared
