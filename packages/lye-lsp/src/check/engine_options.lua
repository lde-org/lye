--[[
	The checker policy and platform for one file, read from the package configuration. The same
	module answers in the main process and inside a worker, so a shard and a --jobs 1 run agree.
]]

local env = require("env")
local config = require("lye-lsp.config")
local shared = require("lye-lsp.check.shared")

local options = {}

---@type table<string, { settings: lye.Config?, policy: lye.DiagnosticPolicy? }>
local policyCache = {}

---@param directory string
---@return lye.Config? settings
---@return lye.DiagnosticPolicy? policy
local function policyOf(directory)
	-- A relative directory means a different tree after a cwd change and the same place under
	-- `src` and `./src`; cache it by the place it names, not by that spelling.
	local absolute = shared.absolute(directory)
	local key = absolute .. "#" .. tostring(config.generation)
	local held = policyCache[key]
	if held == nil then
		-- Read from the file's own tree, never from the run's directory: a check started
		-- elsewhere still applies the project's `lye.json`, and files from two projects in one
		-- run each get their own.
		local settings = config.forFile(absolute)
		held = { settings = settings, policy = config.policy(settings) }
		policyCache[key] = held
	end
	return held.settings, held.policy
end

---@param path string
---@return string
local function packageRootOf(path)
	return shared.packageOf(path) or shared.moduleRoot(path) or shared.absolute(env.cwd())
end

--- The platform a file's comparisons are read against: its package's `lye.json`.
---@param path string
---@return lye.Target?
local function targetOf(path)
	local dir = shared.packageOf(path) or shared.moduleRoot(path)
	local settings = dir ~= nil and config.forFile(dir) or nil
	return settings and settings.target or nil
end

---@param policy lye.DiagnosticPolicy?
---@return table<string, integer|boolean>
local function severitiesOf(policy)
	local severities = {}
	if policy ~= nil then
		for code, severity in pairs(policy.severity or {}) do
			if severity ~= nil then severities[code] = severity end
		end
		for code in pairs(policy.disable or {}) do severities[code] = 0 end
	end
	return severities
end

---@param path string
---@return string root
---@return lye.Target target
---@return lye.DiagnosticPolicy? policy
local function keyInputs(path)
	local root = packageRootOf(path)
	local _, policy = policyOf(config.directory(path) or root)
	local target = targetOf(path) or {}
	return root, target, policy
end

---@param path string
---@return lye.check.Options
function options.of(path)
	local root, target, policy = keyInputs(path)
	local types = require("lye-types")
	---@type lye.check.Options
	local held = {
		path = path,
		root = root,
		target = target,
		strict = policy ~= nil and policy.strict == true,
		severities = {},
		platform = {
			os = types.global:stringLiteral(target.os or "Linux"),
			arch = types.global:stringLiteral(target.arch or "x64"),
		},
		-- The editor checks a literal when a query needs its body; the CLI publishes the same
		-- diagnostics, so it must use the same deferred mode and hand the parent's contextual
		-- parameters to each child body below.
		deferContextClosure = true,
	}
	if policy ~= nil then
		for code, severity in pairs(policy.severity or {}) do
			if severity ~= nil then held.severities[code] = severity end
		end
		for code in pairs(policy.disable or {}) do held.severities[code] = 0 end
	end
	return held
end

--- The fields a cache key is read from, without loading the type kernel for the platform ids.
---@param path string
---@return { root: string, target: lye.Target, strict: boolean, severities: table<string, integer|boolean> }
function options.keyOf(path)
	local root, target, policy = keyInputs(path)
	return {
		root = root,
		target = target,
		strict = policy ~= nil and policy.strict == true,
		severities = severitiesOf(policy),
	}
end

return options
