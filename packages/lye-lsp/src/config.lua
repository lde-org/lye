--[[
	`lye.json`, read the same way by the editor session and by `lye check`.

	The file holds the plugins and search paths a package reads with, and the policy a diagnostic
	code is held to. A package's file is read first and the workspace's after it, matching the
	order plugins are loaded in. Nothing here is allowed to raise: a malformed file is a workspace
	that reads as it did before, and a caller can carry on.
]]

local fs = require("fs")
local json = require("lye-json")
local directives = require("lye-doc.directives")
local shared = require("lye-lsp.check.shared")

local config = {}

---@class lye.Config
---@field plugins string[]?
---@field requirePaths string[]?
---@field diagnostics lye.DiagnosticSettings?
---@field strict boolean? turn on every rule that is off by default
---@field target lye.Target? the platform `jit.os` and `ffi.os` are compared against
---@field features string|string[]? feature flags this package turns on, or `all`

---@type table<string, { text: string, value: lye.Config? }>
local loaded = {}

--- How many times a file's text has changed under the cache. A reader that keeps an answer which
--- depends on the configuration compares this number instead of re-merging the files.
config.generation = 0

--- Drop what has been read. A configuration notification or a changed file calls this.
---@return nil
function config.clear()
	loaded = {}
	config.generation = config.generation + 1
end

---@param dir string?
local function fileName(dir)
	if not dir or dir == "" then return nil end
	local base = dir:gsub("[/\\]+$", "")
	if base == "" then return nil end
	return base .. "/lye.json"
end

--- The configuration in `dir`, or nil when there is none or it does not parse.
---@param dir string?
---@return lye.Config?
function config.read(dir)
	local path = fileName(dir)
	if not path then return nil end
	local text = fs.read(path)
	local held = loaded[path]
	if type(text) ~= "string" then
		if held ~= nil then
			loaded[path] = nil
			config.generation = config.generation + 1
		end
		return nil
	end
	if held and held.text == text then return held.value end
	local ok, value = pcall(json.decode, text)
	local parsed = ok and type(value) == "table" and value or nil
	loaded[path] = { text = text, value = parsed }
	config.generation = config.generation + 1
	return parsed
end

---@param into lye.Config
---@param from lye.Config
local function merge(into, from)
	local plugins = from.plugins
	if plugins ~= nil then
		local target = into.plugins or {}
		into.plugins = target
		for _, entry in ipairs(plugins) do target[#target + 1] = entry end
	end
	local requirePaths = from.requirePaths
	if requirePaths ~= nil then
		local target = into.requirePaths or {}
		into.requirePaths = target
		for _, entry in ipairs(requirePaths) do target[#target + 1] = entry end
	end
	if type(from.strict) == "boolean" then into.strict = from.strict end
	local fromTarget = from.target
	if fromTarget ~= nil and type(fromTarget) == "table" then
		into.target = into.target or {}
		local target = into.target
		if type(fromTarget.os) == "string" then target.os = fromTarget.os end
		if type(fromTarget.arch) == "string" then target.arch = fromTarget.arch end
	end
	local fromFeatures = from.features
	if fromFeatures == "all" then
		into.features = "all"
	elseif type(fromFeatures) == "table" and into.features ~= "all" then
		local features = into.features or {}
		into.features = features
		local list = features 
		for _, entry in ipairs(fromFeatures) do
			if type(entry) == "string" then list[#list + 1] = entry end
		end
	end
	local fromDiagnostics = from.diagnostics
	if fromDiagnostics ~= nil then
		local diagnostics = into.diagnostics or {}
		into.diagnostics = diagnostics
		for key, value in pairs(fromDiagnostics) do
			if key == "severity" and type(value) == "table" then
				diagnostics.severity = diagnostics.severity or {}
				for code, wanted in pairs(value) do diagnostics.severity[code] = wanted end
			elseif key == "disable" and type(value) == "table" then
				diagnostics.disable = diagnostics.disable or {}
				for _, code in ipairs(value) do diagnostics.disable[#diagnostics.disable + 1] = code end
			elseif key == "enable" and type(value) == "table" then
				diagnostics.enable = diagnostics.enable or {}
				for _, code in ipairs(value) do diagnostics.enable[#diagnostics.enable + 1] = code end
			else
				diagnostics[key] = value
			end
		end
	end
end

--- The configuration a path is read under: its package's file, then the workspace's.
---@param packageRoot string?
---@param workspaceRoot string?
---@return lye.Config?
function config.forPath(packageRoot, workspaceRoot)
	local merged = {}
	local package = config.read(packageRoot)
	if package then merge(merged, package) end
	if workspaceRoot and workspaceRoot ~= packageRoot then
		local workspace = config.read(workspaceRoot)
		if workspace then merge(merged, workspace) end
	end
	if next(merged) == nil then return nil end
	return merged
end

--- The directory a path's configuration is read from: the path itself when it is a directory,
--- else the directory holding it.
---@param path string
---@return string?
function config.directory(path)
	if type(path) ~= "string" or path == "" then return nil end
	local absolute = shared.absolute(path)
	if fs.isdir(absolute) then return absolute end
	local dir = absolute:match("^(.*)/[^/]+$")
	if dir == "" then return "/" end
	return dir or absolute
end

--- The directories holding a `lye.json` from `path`'s directory up to the filesystem root,
--- nearest first. The run's working directory is never consulted for an absolute path, and a
--- relative one is resolved against it first.
---@param path string
---@return string[]
function config.directories(path)
	local dir = config.directory(path)
	local dirs = {}
	while dir ~= nil and dir ~= "" and dir ~= "/" do
		if fs.exists(dir .. "/lye.json") then dirs[#dirs + 1] = dir end
		local parent = dir:match("^(.*)[/\\][^/\\]+$")
		if parent == nil then break end
		if parent == "" then parent = "/" end
		dir = parent
	end
	return dirs
end

--- The configuration a file is checked under: every `lye.json` from its directory up to the
--- filesystem root, the nearest one merged first and each outer one after it (a package's file,
--- then its workspace's). The run's working directory is never consulted: `lye check /a/project`
--- read from anywhere uses that project's files, and a batch holding files from two projects
--- gives each file its own.
---@param path string
---@return lye.Config?
function config.forFile(path)
	local dirs = config.directories(path)
	if #dirs == 0 then return nil end
	local merged = {}
	-- dirs[1] is the nearest file; merging outward makes the workspace's answer win the scalars,
	-- the same order `forPath` uses for a package and its workspace.
	for index = 1, #dirs do
		local settings = config.read(dirs[index])
		if settings then merge(merged, settings) end
	end
	if next(merged) == nil then return nil end
	return merged
end

--- The diagnostic policy a merged configuration asks for.
---@param settings lye.Config?
---@return lye.DiagnosticPolicy?
function config.policy(settings)
	if not settings then return nil end
	local diagnostics = type(settings.diagnostics) == "table" and settings.diagnostics or nil
	return directives.policy(diagnostics, settings.strict == true)
end

return config
