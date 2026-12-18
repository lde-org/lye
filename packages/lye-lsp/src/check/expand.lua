--[[
	What a check is pointed at: a named file, or every file under a named directory.

	A directory stands for every Lua file under it, and for the files of any other language a
	plugin of the workspace claims. A file named twice is one file: the batch is split across
	processes, and a repeated file would be reported once per process that had it.
]]

local fs = require("fs")
local json = require("lye-json")
local shared = require("lye-lsp.check.shared")
local lyeConfig = require("lye-lsp.config")

-- `fs` matches a glob against a path spelled with the platform's separator and leaves the
-- separator in the pattern as written, so `**/*.lua` matches nothing on Windows.
local sep = string.sub(package.config, 1, 1)

local expand = {}

--- Patterns passed by `--exclude`, before the configuration files' own lists.
---@type string[]
local commandExcludes = {}

---@param patterns string[]
---@return nil
function expand.setExcludes(patterns)
	commandExcludes = patterns or {}
end

--- The directories holding the `lye.json` that applies under `base`: the nearest ancestor
--- configuration found by the shared rules, then any configurations nested below `base`.
---@param base string
---@return string[]
local function configDirectories(base)
	local dirs, seen = {}, {}
	---@param dir string
	local function add(dir)
		if not seen[dir] then
			seen[dir] = true
			dirs[#dirs + 1] = dir
		end
	end
	local ancestor = lyeConfig.directories(base)[1]
	if ancestor then add(ancestor) end
	-- A path that names nothing has nothing nested below it; the run reports it as missing.
	if not fs.isdir(base) then return dirs end
	for path in fs.scan(base, "**" .. sep .. "lye.json", {
		ignore = shared.ignored, absolute = false, followSymlinks = false,
	}) do
		local file = base .. "/" .. path:gsub("\\", "/")
		add(file:match("^(.*)/[^/]+$") or base)
	end
	return dirs
end

--- The exclusion patterns a `lye.json` declares, keyed by the directory they are relative to.
---@param base string
---@return { dir: string, patterns: string[] }[]
local function excludesFor(base)
	---@type { dir: string, patterns: string[] }[]
	local found = {}
	for _, dir in ipairs(configDirectories(base)) do
		local file = dir .. "/lye.json"
		local written = shared.readSource(file)
		if type(written) == "string" then
			local ok, decoded = pcall(json.decode, written)
			if ok and type(decoded) == "table" and type(decoded.exclude) == "table" then
				local patterns = {}
				for _, pattern in ipairs(decoded.exclude) do
					if type(pattern) == "string" and pattern ~= "" then patterns[#patterns + 1] = pattern end
				end
				if #patterns > 0 then
					found[#found + 1] = { dir = dir, patterns = patterns }
				end
			end
		end
	end
	return found
end

---@param path string the absolute file
---@param base string
---@param rules { dir: string, patterns: string[] }[]
---@return boolean
local function excluded(path, base, rules)
	for _, rule in ipairs(rules) do
		local prefix = rule.dir .. "/"
		if path:sub(1, #prefix) == prefix then
			local relative = path:sub(#prefix + 1)
			for _, pattern in ipairs(rule.patterns) do
				if relative:match(fs.globToPattern(pattern)) then return true end
			end
		end
	end
	local basePrefix = base .. "/"
	for _, pattern in ipairs(commandExcludes) do
		if path:sub(1, #basePrefix) == basePrefix then
			if path:sub(#basePrefix + 1):match(fs.globToPattern(pattern)) then return true end
		end
	end
	return false
end

--- Every file a check with no paths named checks: the Lua files under `root`, and the files of any
--- other language a plugin of the workspace claims. `.moon` is Lua to a project that said so, and a
--- walk that only knew `.lua` would check none of what such a project is made of.
---@param root string
---@return string[]
function expand.discover(root)
	---@type string[]
	local found = {}
	local base = shared.absolute(root)
	if not fs.isdir(base) then return found end
	local rules = excludesFor(base)
	-- The walk hands back the paths under the root, relative to it: what is checked is written the
	-- way the caller named it, so a run in a directory reports `./src/x.lua` and not the whole path.
	local cleaned = root:gsub("/+$", "")
	local prefix = (cleaned == "" or cleaned == ".") and "./" or (cleaned:gsub("^%./", "") .. "/")
	---@param glob string
	local function scan(glob)
		for path in fs.scan(base, glob, {
			ignore = shared.ignored, absolute = false, followSymlinks = false,
		}) do
			-- The walk yields the platform's separator; a path lye reports is written with `/`.
			found[#found + 1] = prefix .. path:gsub("\\", "/")
		end
	end
	scan("**" .. sep .. "*.lua")
	for _, extension in ipairs(expand.extensions(root)) do
		scan("**" .. sep .. "*." .. extension)
	end
	table.sort(found)
	---@type string[]
	local kept = {}
	for _, path in ipairs(found) do
		if not excluded(shared.absolute(path), base, rules) then kept[#kept + 1] = path end
	end
	return kept
end

--- The extensions the plugins of the packages under `root` say their languages are written in,
--- each once. Read from the `lye.json` files the walk finds rather than from every package's own
--- listing, so a directory that holds no plugin pays one walk and nothing else.
---@param root string
---@return string[]
function expand.extensions(root)
	local found, seen = {}, {}
	local base = shared.absolute(root)
	for _, dir in ipairs(configDirectories(base)) do
		local file = dir .. "/lye.json"
		local written = shared.readSource(file)
		if type(written) == "string" then
			local ok, decoded = pcall(json.decode, written)
			if ok and type(decoded) == "table" and type(decoded.plugins) == "table" then
				-- The plugins that file names, loaded the way the package's own check loads them,
				-- so that the extensions it walks for are the ones its files really have.
				local plugin = require("lye-plugin")
				local plugins = require("lye-lsp.check.plugins")
				---@param name string
				local function moduleAt(name) return plugins.modulePath(dir, name) end
				local specs = plugin.load(decoded.plugins, dir, moduleAt, function() end)
				for _, spec in ipairs(specs) do
					for _, extension in ipairs(spec.extensions or {}) do
						if not seen[extension] and extension ~= "lua" then
							seen[extension] = true
							found[#found + 1] = extension
						end
					end
				end
			end
		end
	end
	table.sort(found)
	return found
end

--- Whether `path` is a directory. A directory opens as a handle on Linux and then reads as nil,
--- where an empty file reads as an empty string, which is what tells the two apart.
---@param path string
local function isDirectory(path)
	return fs.isdir(path)
end

--- The files a list of arguments names: a directory stands for every file under it, so
--- `lye check packages` means what it says. A file named twice — beside a directory that holds it,
--- or twice over — is one file, checked once.
---@param paths string[]
---@return string[]
function expand.run(paths)
	local named = {}
	local seen = {}
	---@param path string
	local function add(path)
		if not seen[path] then
			seen[path] = true
			named[#named + 1] = path
		end
	end
	for _, path in ipairs(paths) do
		if isDirectory(path) then
			for _, found in ipairs(expand.discover(path)) do add(found) end
		else
			local full = shared.absolute(path)
			local base = full:match("^(.*)/[^/]+$") or shared.absolute(".")
			local rules = excludesFor(base)
			if not excluded(full, base, rules) then add(path) end
		end
	end
	return named
end

return expand
