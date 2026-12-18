--[[
	The formatter, shared by the language server and `lye format`.

	A document is parsed, and the printer writes it from the tree. The parser's spans and comments
	are the only trivia that survives: comments stay where they were written, a blank run becomes
	one blank line, and every literal is copied byte for byte. A file the parser could not read is
	returned unchanged: deleting text the formatter did not understand is worse than leaving it as
	the writer left it.

	An edit is a byte range in the source, `from` and `to` inclusive, and the text that stands
	there. `to = from - 1` is an insertion. The server turns those into LSP ranges; the command
	line applies them to the file.
]]

local Printer = require("lye-lsp.format.printer")
-- The statement and expression methods extend the printer's table; requiring the modules
-- installs them.
require("lye-lsp.format.comments")
require("lye-lsp.format.statements")
require("lye-lsp.format.direct_comments")
require("lye-lsp.format.expressions")
require("lye-lsp.format.tables")
require("lye-lsp.format.functions")
require("lye-lsp.format.chains")

local format = {}
---@type lye.Printer
local shared
local spaceUnit, spaceSize = "  ", 2

--- What the formatter kept on a tree it laid out, so the same tree is written once. The fields
--- are absent until the first format, and the source, unit and settings say when the answer
--- still stands. The tree holds no formatter data itself: the parse result is immutable, so the
--- answers live beside it, keyed weakly by the tree.
---@class lye.format.Cache
---@field text string? the text the last format wrote
---@field source string? the source it was written from
---@field unit string? the indentation unit it was written with
---@field settings table<string, string|number>? the settings it was written under
---@field max string|number? `max_line_length`, as the settings wrote it
---@field separator string|number? `table_separator_style`
---@field trailing string|number? `trailing_table_separator`
---@field parens string|number? `call_arg_parentheses`
---@field final string|number? `insert_final_newline`
---@field seen boolean? the tree has been formatted once

---@type table<lye.Tree, lye.format.Cache>
local caches = setmetatable({}, { __mode = "k" })

--- The string one indentation level is written with.
---@param settings table<string, string|number>?
---@return string
function format.unit(settings)
	settings = settings or {}
	if settings.indent_style == "space" then
		local size = tonumber(settings.indent_size) or 2
		if size ~= spaceSize then
			spaceSize = size
			spaceUnit = (" "):rep(size)
		end
		return spaceUnit
	end
	return "\t"
end

--- The whole document, laid out.
---@param source string
---@param tree lye.Tree
---@param settings table<string, string|number>?
---@return string
function format.text(source, tree, settings)
	if #tree.diagnostics > 0 then return source end
	local unit = format.unit(settings)
	local key = settings or {}
	local cache = caches[tree]
	if not cache then
		cache = {}
		caches[tree] = cache
	end
	local same = cache.source == source
		and cache.unit == unit
		and cache.settings == key
		and cache.max == key.max_line_length
		and cache.separator == key.table_separator_style
		and cache.trailing == key.trailing_table_separator
		and cache.parens == key.call_arg_parentheses
		and cache.final == key.insert_final_newline
	if cache.text and same then return cache.text end

	if not shared then
		shared = Printer.new(source, tree, settings, unit)
	else
		shared:reset(source, tree, settings, unit)
	end
	local insertNewline = not (settings and settings.insert_final_newline == "false")
	local text = shared:render(insertNewline)
	-- Keep the answer only when the same tree is formatted again. A one-shot `lye format`
	-- should not hold every output string in memory.
	if cache.seen then cache.text = text else cache.seen = true end
	cache.source = source
	cache.unit = unit
	cache.settings = key
	cache.max = key.max_line_length
	cache.separator = key.table_separator_style
	cache.trailing = key.trailing_table_separator
	cache.parens = key.call_arg_parentheses
	cache.final = key.insert_final_newline
	return text
end

--- Apply edits, latest first, so an edit before one already applied keeps its own offsets.
---@param source string
---@param edits { from: integer, to: integer, text: string }[]
---@return string
function format.apply(source, edits)
	table.sort(edits, function(left, right)
		if left.from ~= right.from then return left.from > right.from end
		return left.to > right.to
	end)
	for _, edit in ipairs(edits) do
		local from = math.max(1, math.min(edit.from, #source + 1))
		local to = math.max(from - 1, math.min(edit.to, #source))
		source = source:sub(1, from - 1) .. edit.text .. source:sub(to + 1)
	end
	return source
end

--- A line and the byte range it stands in. `text` includes the newline, so a change at the end
--- of a file and a change to a line's content are both visible as a different string.
---@class lye.format.Line
---@field text string
---@field start integer
---@field stop integer one past the line, where the next one starts

---@param text string
---@return lye.format.Line[]
local function splitLines(text)
	local lines = {}
	local at = 1
	while at <= #text do
		local newline = text:find("\n", at, true)
		local stop = newline and (newline + 1) or #text
		lines[#lines + 1] = { text = text:sub(at, stop - 1), start = at, stop = stop }
		if not newline then break end
		at = stop
	end
	return lines
end

--- The edits that turn one text into another, a line at a time. A line that stayed is the
--- anchor: the run of changed lines before the next anchor is replaced as one range, so a
--- statement that grew from one line to five is one edit rather than a replacement followed by
--- insertions in the wrong place. A one-line deletion or insertion is still one edit of its own,
--- which is what an editor wants for a blank line that collapsed.
---@param source string
---@param formatted string
---@return { from: integer, to: integer, text: string, line: integer }[]
local function diffLines(source, formatted)
	local before = splitLines(source)
	local after = splitLines(formatted)
	local edits = {}
	local left, right = 1, 1

	-- How far a change can run before the two texts are compared by replacing the rest. The
	-- formatter rewrites one statement at a time, so an anchor is found within a handful of lines.
	local WINDOW = 64

	--- The next pair of lines that are the same, after the current pair.
	---@return integer? beforeIndex
	---@return integer? afterIndex
	local function anchor()
		local lastBefore = math.min(#before, left + WINDOW)
		local lastAfter = math.min(#after, right + WINDOW)
		for written = left, lastBefore do
			for wanted = right, lastAfter do
				local writtenLine = before[written]
				local wantedLine = after[wanted]
				if writtenLine and wantedLine and (written > left or wanted > right)
					and writtenLine.text == wantedLine.text then
					return written, wanted
				end
			end
		end
		return nil, nil
	end

	--- Replace the lines before `left` with the lines at `right` up to the anchor.
	---@param toBefore integer one past the last source line replaced
	---@param toAfter integer one past the last target line used
	local function replaceRange(toBefore, toAfter)
		local firstLine = before[left]
		local from = firstLine and firstLine.start or (#source + 1)
		local lastBeforeLine = toBefore > left and before[toBefore - 1] or nil
		local to = lastBeforeLine and (lastBeforeLine.stop - 1) or (from - 1)
		local parts = {}
		for index = right, toAfter - 1 do
			local line = after[index]
			if line then parts[#parts + 1] = line.text end
		end

		-- One line for one line: the newline stayed, so an editor sees the content change on the
		-- line it belongs to, not an edit that swallowed the line below it.
		if toBefore == left + 1 and toAfter == right + 1 then
			local written = assert(before[left])
			local wanted = assert(after[right])
			if written.text:sub(-1) == "\n" and wanted.text:sub(-1) == "\n" then
				edits[#edits + 1] = {
					from = written.start, to = written.stop - 2,
					text = wanted.text:sub(1, -2), line = left,
				}
				return
			end
		end
		edits[#edits + 1] = { from = from, to = to, text = table.concat(parts), line = left }
	end

	while left <= #before or right <= #after do
		local written = before[left]
		local wanted = after[right]
		if written and wanted and written.text == wanted.text then
			left += 1
			right += 1
		elseif written and wanted and before[left + 1] and assert(before[left + 1]).text == wanted.text then
			edits[#edits + 1] = {
				from = written.start, to = written.stop - 1, text = "", line = left,
			}
			left += 1
		elseif written and wanted and after[right + 1] and written.text == assert(after[right + 1]).text then
			edits[#edits + 1] = {
				from = written.start, to = written.start - 1, text = wanted.text, line = left,
			}
			right += 1
		else
			local nextBefore, nextAfter = anchor()
			if nextBefore and nextAfter then
				replaceRange(nextBefore, nextAfter)
				left, right = assert(nextBefore), assert(nextAfter)
			elseif #before - left == #after - right then
				-- Nothing matches, but the two runs are the same length: each line is the same
				-- line rewritten. That is what an editor expects to see for a file whose every
				-- line changed.
				replaceRange(left + 1, right + 1)
				left += 1
				right += 1
			else
				replaceRange(#before + 1, #after + 1)
				left, right = #before + 1, #after + 1
			end
		end
	end
	return edits
end

--- The edits for the lines in a range, and, when `whole` is true, the document-level style: no
--- run of blank lines and a final newline unless the project turned it off.
---@param source string
---@param tree lye.Tree
---@param settings table<string, string|number>?
---@param firstLine integer 0-based
---@param lastLine integer 0-based
---@param whole boolean?
---@return { from: integer, to: integer, text: string }[]
function format.edits(source, tree, settings, firstLine, lastLine, whole)
	local formatted = format.text(source, tree, settings)
	if formatted == source then return {} end
	local edits = diffLines(source, formatted)
	if whole then
		local out = {}
		for _, edit in ipairs(edits) do
			out[#out + 1] = { from = edit.from, to = edit.to, text = edit.text }
		end
		return out
	end

	firstLine = firstLine or 0
	lastLine = lastLine or firstLine
	local out = {}
	for _, edit in ipairs(edits) do
		local line = edit.line - 1
		if line >= firstLine and line <= lastLine then
			out[#out + 1] = { from = edit.from, to = edit.to, text = edit.text }
		end
	end
	return out
end

return format
