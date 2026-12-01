--[[
	Full, range and on-type formatting.
]]

local json = require("lye-json")
local editorconfig = require("lye-lsp.editorconfig")
local format = require("lye-lsp.format")
local packages = require("lye-lsp.language.packages")
local positions = require("lye-lsp.language.positions")


local formatting = {}

---@param server lye.Server
---@param uri string
---@param firstLine integer 0-based
---@param lastLine integer 0-based
---@param whole boolean? every line of the document
function formatting.formatRange(server, uri, firstLine, lastLine, whole)
	---@type lye.framework.Document?
	local document = server.server.documents:get(uri)
	local analyses = server.analysis
	local parsed = analyses and analyses[uri]
	if not document or not parsed then return json.array() end

	local text = document.text
	local settings = formatting.editorSettings(server, uri)
	local edits = json.array() --[[@as lye.lsp.TextEdit[] ]]
	for _, edit in ipairs(format.edits(text, parsed, settings, firstLine, lastLine, whole)) do
		edits[#edits + 1] = {
			range = positions.toRange(server, text, document.lineIndex, edit.from, edit.to),
			newText = edit.text,
		}
	end
	return edits
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.TextEdit[]
function formatting.onFormatting(server, params)
	local uri = params.textDocument?.uri
	---@type lye.framework.Document?
	local document = uri and server.server.documents:get(uri)
	if not uri or not document then return json.array() end
	-- A document a plugin lowered has lines lye did not write and must not lay out: a plugin that
	-- knows the language it lowered from is the one that knows its style.
	local view = packages.view(server, uri)
	if view and not view.map:isEmpty() then return json.array() end
	local text = document.text
	local lines = 0
	for _ in text:gmatch("\n") do lines += 1 end
	return formatting.formatRange(server, uri, 0, lines, true)
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.TextEdit[]
function formatting.onFormattingRange(server, params)
	local uri = params.textDocument?.uri
	local range = params.range
	if not uri or not range then return json.array() end
	return formatting.formatRange(server, uri, range.start.line, range["end"].line)
end

--- The `.editorconfig` that covers a document, read once per directory: the file is opened on
--- every keystroke otherwise, and it changes about as often as never.
---@param server lye.Server
---@param uri string
function formatting.editorSettings(server, uri)
	local path = uri:gsub("^file://", "")
	local directory = path:match("^(.*)/[^/]*$")
	server.settings = server.settings or {}
	local cached = server.settings[directory]
	if not cached then
		cached = editorconfig.forFile(directory, path)
		server.settings[directory] = cached
	end
	return cached
end

--- `textDocument/onTypeFormatting`: after a newline, the line being written gets its indentation.
--- A new line inside an alias gets the `--- | ` that continues it instead, and that is the only
--- edit then, because the indentation it needs is the alias's own.
---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.TextEdit[]
function formatting.onTypeFormatting(server, params)
	local uri = params.textDocument?.uri
	local where = params.position
	if not uri or not where then return json.array() end
	-- A document a plugin lowered is the plugin's text to lay out: lye's own style is about the
	-- lines it read, and those are not the lines the editor is showing.
	local view = packages.view(server, uri)
	if view and not view.map:isEmpty() then return json.array() end
	local continuation = formatting.aliasContinuation(server, uri, where.line)
	if continuation then
		local out = json.array()
		out[1] = continuation
		return out
	end
	return formatting.formatRange(server, uri, where.line, where.line)
end

--- The `--- | ` a new line inside an alias wants, or nil when the line above it is not one, or when
--- the line being written already holds something: enter in the middle of a line is a split rather
--- than the start of another member.
---@param server lye.Server
---@param uri string
---@param line integer
---@return lye.lsp.TextEdit?
function formatting.aliasContinuation(server, uri, line)
	---@type lye.framework.Document?
	local document = server.server.documents:get(uri)
	if not document or line < 1 then return nil end
	local lines = {}
	for piece in (document.text .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = piece end
	local writing, above = lines[line + 1], lines[line]
	if writing == nil or above == nil or not writing:match("^%s*$") then return nil end
	local body = above:match("^%s*%-%-%-?%s*(.*)$")
	if not body or not (body:match("^@alias%s") or body:match("^|")) then return nil end
	return {
		range = { start = { line = line, character = 0 }, ["end"] = { line = line, character = 0 } },
		newText = (above:match("^(%s*)") or "") .. "--- | ",
	}
end

return formatting
