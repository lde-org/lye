--[[
	Headless checking.

	`check.files` runs the Phase 6 checker over a batch; `check.file` checks one file. Both filter
	inactive feature files the same way the build does.
]]

local report = require("lye-lsp.report")
local cache = require("lye-lsp.cache")
local shared = require("lye-lsp.check.shared")
local features = require("lye-lsp.features")
local expand = require("lye-lsp.check.expand")
local engineCheck = require("lye-lsp.check.engine")

local check = {}

--- What this process has done so far; the counters are read after `check.files` returns.
---@return lye.check.Stats
function check.stats()
	return shared.stats
end

---@param path string
---@param reporter lye.Report?
---@return boolean?
---@return string?
function check.file(path, reporter)
	if features.isInactiveFile(path) then return true end
	return engineCheck.file(path, reporter or report.new())
end

--- Every file a check with no paths named checks.
---@param root string
---@return string[]
function check.discover(root)
	return expand.discover(root)
end

--- The extensions the workspace's plugins claim.
---@param root string
---@return string[]
function check.extensions(root)
	return expand.extensions(root)
end

--- The files a list of arguments names, deduplicated.
---@param paths string[]
---@return string[]
function check.expand(paths)
	return expand.run(paths)
end

--- Check every file of a batch and report what was found. Returns whether the batch is clean.
---@param paths string[]
---@param reporter lye.Report?
---@return boolean
function check.files(paths, reporter)
	if cache.enabled() then require("lye-lsp.definitions").ensure(require("lye-defs")) end
	local active = {} ---@type string[]
	for _, path in ipairs(paths) do
		if not features.isInactiveFile(path) then active[#active + 1] = path end
	end
	return engineCheck.files(active, reporter or report.new())
end

return check
