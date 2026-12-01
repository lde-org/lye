--[[
	What a check is pointed at: a named file, or every file under a named directory.

	A directory stands for every Lua file under it, and for the files of any other language a
	plugin of the workspace claims. A file named twice is one file: the batch is split across
	processes, and a repeated file would be reported once per process that had it.
]]

local fs = require("fs")
local json = require("lye-json")
local plugin = require("lye-plugin")
local shared = require("lye-lsp.check.shared")
local plugins = require("lye-lsp.check.plugins")

local expand = {}

--- Every file a check with no paths named checks: the Lua files under `root`, and the files of any
--- other language a plugin of the workspace claims. `.moon` is Lua to a project that said so, and a
--- walk that only knew `.lua` would check none of what such a project is made of.
---@param root string
---@return string[]
function expand.discover(root)
	local found = {}
	local base = shared.absolute(root)
	if not fs.isdir(base) then return found end
	-- The walk hands back the paths under the root, relative to it: what is checked is written the
	-- way the caller named it, so a run in a directory reports `./src/x.lua` and not the whole path.
	local cleaned = root:gsub("/+$", "")
	local prefix = (cleaned == "" or cleaned == ".") and "./" or (cleaned:gsub("^%./", "") .. "/")
	---@param glob string
	local function scan(glob)
		for path in fs.scan(base, glob, {
			ignore = shared.ignored, absolute = false, followSymlinks = false,
		}) do
			found[#found + 1] = prefix .. path
		end
	end
	scan("**/*.lua")
	for _, extension in ipairs(expand.extensions(root)) do
		scan("**/*." .. extension)
	end
	table.sort(found)
	return found
end

--- The extensions the plugins of the packages under `root` say their languages are written in,
--- each once. Read from the `lye.json` files the walk finds rather than from every package's own
--- listing, so a directory that holds no plugin pays one walk and nothing else.
---@param root string
---@return string[]
function expand.extensions(root)
	local found, seen = {}, {}
	local base = shared.absolute(root)
	for path in fs.scan(base, "**/lye.json", {
		ignore = shared.ignored, absolute = false, followSymlinks = false,
	}) do
		local file = base .. "/" .. path
		local written = shared.readSource(file)
		if type(written) == "string" then
			local ok, config = pcall(json.decode, written)
			if ok and type(config) == "table" and type(config.plugins) == "table" then
				local dir = file:match("^(.*)/[^/]+$")
				-- The plugins that file names, loaded the way the package's own check loads them,
				-- so that the extensions it walks for are the ones its files really have.
				---@param name string
				local function moduleAt(name) return plugins.modulePath(dir, name) end
				local specs = plugin.load(config.plugins, dir, moduleAt, function() end)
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
			add(path)
		end
	end
	return named
end

return expand
