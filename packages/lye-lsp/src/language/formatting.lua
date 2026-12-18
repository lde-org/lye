--[[
	Full and range formatting, on the requests an editor sends when the writer asks for them.
	Formatting never runs while typing: there is no on-type request, so a blank line the writer
	just made cannot be laid out before the next line is written.
]]

local json = require("lye-json")
local Uri = require("lye-resolve.uri")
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
---@return lye.lsp.TextEdit[]
function formatting.formatRange(server, uri, firstLine, lastLine, whole)
	---@type lye.framework.Document?
	local document = server.server.documents:get(uri)
	local analyses = server.analysis
	local parsed = analyses and analyses[uri]
	if not document or not parsed then return json.array() end

	local text = document.text
	local settings = formatting.editorSettings(server, uri)
	local edits = json.array()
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
---@return table<string, string>
function formatting.editorSettings(server, uri)
	local path = Uri.toPath(uri)
	local directory = path:match("^(.*)/[^/]*$") or "."
	server.settings = server.settings or {}
	local cached = server.settings[directory]
	if not cached then
		cached = editorconfig.forFile(directory, path)
		server.settings[directory] = cached
	end
	return cached
end

return formatting
