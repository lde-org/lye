--[[
	Reporting what an analysis found.

	An analyzer names a finding by byte offsets into the text it read. This is the one place that
	wants a line and a column, which is what a reader sees, and the workspace policy in force now
	rather than the one an entry was written under.
]]

local position = require("lye-framework.position")
local config = require("lye-lsp.config")
local directives = require("lye-doc.directives")
local report = require("lye-lsp.report")
local env = require("env")
local shared = require("lye-lsp.check.shared")

local phase = {}

--- The text of the line holding a byte offset, for the caret layout.
---@param source string
---@param offset integer
---@return string
local function lineTextAt(source, offset)
	local start = offset > 0 and offset or 1
	if start > #source then start = #source end
	while start > 1 do
		if source:byte(start - 1) == 10 then break end
		start = start - 1
	end
	local stop = source:find("\n", start, true)
	if stop == nil then stop = #source + 1 end
	return source:sub(start, stop - 1)
end

--- Report what a file's analysis found, from the entries' byte offsets: this is the one place
--- that wants 1-based line and column, which is what a reader sees.
---@param reporter lye.Report
---@param path string
---@param source string
---@param entries lye.DiagnosticEntry[]
---@return boolean
function phase.entries(reporter, path, source, entries)
	local index
	local isOk = true
	-- Severity and enablement are the workspace's to say, and a cached answer is held to the
	-- policy in force now rather than the one that wrote it. A default-off code is dropped here
	-- when no policy names it, which is why the policy is applied even when it is nil.
	local policy = config.policy(config.forFile(path))
	entries = directives.apply(entries, source, nil, policy)
	-- The passes that find them run one after another (calls, fields, operators), so a file's
	-- findings arrive grouped by pass. A reader goes down the file.
	table.sort(entries, function(a, b)
		if a.start ~= b.start then return a.start < b.start end
		if (a.stop or a.start) ~= (b.stop or b.start) then return (a.stop or a.start) < (b.stop or b.start) end
		return a.message < b.message
	end)
	for _, entry in ipairs(entries) do
		index = index or position.buildLineIndex(source)
		local line, character = position.toPosition(source, index, entry.start, position.UTF8)
		local endColumn
		local stop = entry.stop
		if stop ~= nil then
			if stop < entry.start then stop = entry.start end
			local exclusive = stop + 1
			if exclusive > #source then exclusive = #source end
			local endLine, endCharacter = position.toPosition(source, index, exclusive, position.UTF8)
			if endLine == line then endColumn = endCharacter + 1 end
		end
		report.diagnostic(reporter, path, line + 1, character + 1, entry.severity,
			entry.message, entry.code, entry.notes, endColumn, lineTextAt(source, entry.start))
		-- An unused local is a hint, and a build step that fails on one is a build step nobody
		-- keeps: it is printed and it does not decide the exit code.
		-- A parser diagnostic carries no severity: a syntax error is the loudest thing there is.
		if entry.severity == nil or entry.severity <= 2 then isOk = false end
	end
	return isOk
end

return phase
