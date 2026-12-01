--[[
	Reporting what an analysis found.

	An analyzer names a finding by byte offsets into the text it read. This is the one place that
	wants a line and a column, which is what a reader sees, and the workspace policy in force now
	rather than the one an entry was written under.
]]

local position = require("lye-framework.position")
local config = require("lye-lsp.config")
local directives = require("lye-analyzer.directives")
local report = require("lye-lsp.report")
local env = require("env")
local shared = require("lye-lsp.check.shared")

local phase = {}

--- Report what a file's analysis found, from the entries' byte offsets: this is the one place
--- that wants 1-based line and column, which is what a reader sees.
---@param reporter lye.Report
---@param path string
---@param source string
---@param entries lye.DiagnosticEntry[]
function phase.entries(reporter, path, source, entries)
	local index
	local isOk = true
	-- Severity and enablement are the workspace's to say, and a cached answer is held to the
	-- policy in force now rather than the one that wrote it. A default-off code is dropped here
	-- when no policy names it, which is why the policy is applied even when it is nil.
	local policy = config.policy(config.forPath(shared.packageOf(path), shared.absolute(env.cwd())))
	entries = directives.apply(entries, source, nil, policy)
	for _, entry in ipairs(entries) do
		index = index or position.buildLineIndex(source)
		local line, character = position.toPosition(source, index, entry.start, position.UTF8)
		report.diagnostic(reporter, path, line + 1, character + 1, entry.severity, entry.message)
		-- An unused local is a hint, and a build step that fails on one is a build step nobody
		-- keeps: it is printed and it does not decide the exit code.
		-- A parser diagnostic carries no severity: a syntax error is the loudest thing there is.
		if entry.severity == nil or entry.severity <= 2 then isOk = false end
	end
	return isOk
end

return phase
