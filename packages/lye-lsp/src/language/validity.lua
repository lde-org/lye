--[[
	Protocol validity checks for an answer the server produced.

	The sweep asks an editor's questions and needs to say not just whether a handler threw but
	whether the answer it wrote is one an editor can read: positions in bounds and on code-point
	boundaries, ranges that end where they begin or later, locations that name files that exist,
	semantic-token data that is five numbers per token and inside the line, and folding lines inside
	the file. Every check returns a list of human-readable faults; an empty list is a valid answer.
]]

local position = require("lye-framework.position")
local Uri = require("lye-resolve.uri")

local validity = {}

---@class lye.validity.Options
---@field method string the request, by its short name (the answer's shape decides the checks)
---@field text string the document the answer is about
---@field index lye.framework.LineIndex
---@field uri string
---@field encoding string?
---@field textOf fun(uri: string): string?, lye.framework.LineIndex? text for a location's file
---@field tokenTypes integer? the legend's token-type count
---@field tokenModifiers integer? the legend's modifier count

---@param issues string[]
---@param message string
local function add(issues, message)
	issues[#issues + 1] = message
end

--- Whether a position is an integer pair inside a text and on a code-point boundary.
---@param at lye.lsp.Position
---@param text string?
---@param index lye.framework.LineIndex?
---@param encoding string
---@param where string
---@param issues string[]
---@return nil
function validity.position(at, text, index, encoding, where, issues)
	if type(at) ~= "table" then
		add(issues, where .. ": position is not a table")
		return
	end
	local line, character = at.line, at.character
	if type(line) ~= "number" or type(character) ~= "number" then
		add(issues, where .. ": position is not a pair of numbers")
		return
	end
	if line % 1 ~= 0 or character % 1 ~= 0 or line < 0 or character < 0 then
		add(issues, string.format("%s: position %s:%s is not a non-negative integer", where,
			tostring(line), tostring(character)))
		return
	end
	if text == nil or index == nil then
		add(issues, where .. ": position has no text to be checked against")
		return
	end
	local lines = #index.starts
	if line >= lines then
		add(issues, string.format("%s: line %d is one past the last line %d", where, line, lines - 1))
		return
	end
	local lineText = position.lineText(text, index, line)
	local units = position.utf16Length(lineText, #lineText)
	if character > units then
		add(issues, string.format("%s: character %d past the line's %d utf-16 units", where,
			character, units))
		return
	end
	-- A position inside a surrogate pair is invalid: converting it and back moves it.
	local offset = position.toOffset(text, index, line, character, encoding)
	local backLine, backCharacter = position.toPosition(text, index, offset, encoding)
	if backLine ~= line or backCharacter ~= character then
		add(issues, string.format("%s: position %d:%d splits a code point", where, line, character))
	end
end

--- Whether a range's ends are valid positions and are ordered. A range may be zero-width.
---@param range lye.lsp.Range
---@param text string?
---@param index lye.framework.LineIndex?
---@param encoding string
---@param where string
---@param issues string[]
---@return nil
function validity.range(range, text, index, encoding, where, issues)
	if type(range) ~= "table" or type(range.start) ~= "table" or type(range["end"]) ~= "table" then
		add(issues, where .. ": range is not a pair of positions")
		return
	end
	validity.position(range.start, text, index, encoding, where, issues)
	validity.position(range["end"], text, index, encoding, where, issues)
	if text ~= nil and index ~= nil
		and type(range.start.line) == "number" and type(range.start.character) == "number"
		and type(range["end"].line) == "number" and type(range["end"].character) == "number" then
		local from = position.toOffset(text, index, range.start.line, range.start.character, encoding)
		local to = position.toOffset(text, index, range["end"].line, range["end"].character, encoding)
		if from > to then add(issues, where .. ": range ends before it starts") end
	end
end

--- Walk every position, range and location in an answer. `uri` is the document the answer is
--- about until a location names its own.
---@param value unknown
---@param options lye.validity.Options
---@param issues string[]
---@param depth integer
---@param uri string
---@param seen table<unknown, boolean>
local function inspect(value, options, issues, depth, uri, seen)
	if type(value) ~= "table" or depth > 12 or seen[value] then return end
	seen[value] = true
	local record = value --[[@as table<string, unknown>]]
	local encoding = options.encoding or position.UTF16
	if type(record.uri) == "string" then
		uri = record.uri
	elseif type(record.targetUri) == "string" then
		uri = record.targetUri
	end
	local text, index
	if uri == options.uri then
		text, index = options.text, options.index
	elseif options.textOf ~= nil then
		text, index = options.textOf(uri)
		if text == nil then
			add(issues, string.format("%s: uri names a file that cannot be read: %s", uri, Uri.toPath(uri)))
		end
	end
	if type(record.line) == "number" and type(record.character) == "number" then
		validity.position(value --[[@as lye.lsp.Position]], text, index, encoding, uri, issues)
	end
	local range = value --[[@as lye.lsp.Range]]
	if type(record.start) == "table" and type(record["end"]) == "table"
		and type(range.start.line) == "number" and type(range["end"].line) == "number" then
		validity.range(range, text, index, encoding, uri, issues)
	end
	for key, held in pairs(record) do
		if type(held) == "table" and key ~= "data" then
			inspect(held, options, issues, depth + 1, uri, seen)
		end
	end
end

--- The `data` array of a semantic-token answer: five numbers per token, each token inside its
--- line, and every type and modifier inside the legend.
---@param answer { data: integer[]? }
---@param options lye.validity.Options
---@param issues string[]
local function tokens(answer, options, issues)
	local data = answer.data
	if data == nil then return end
	if type(data) ~= "table" then
		add(issues, "semantic tokens: data is not an array")
		return
	end
	if #data % 5 ~= 0 then
		add(issues, string.format("semantic tokens: data length %d is not a multiple of 5", #data))
		return
	end
	local text, index = options.text, options.index
	local encoding = options.encoding or position.UTF16
	local tokenTypes = options.tokenTypes or 0
	local tokenModifiers = options.tokenModifiers or 0
	local line, character = 0, 0
	for at = 1, #data, 5 do
		for offset = 0, 4 do
			local held = data[at + offset]
			if type(held) ~= "number" or held % 1 ~= 0 or held < 0 then
				add(issues, string.format("semantic tokens: entry %d is not a non-negative integer",
					at + offset))
				return
			end
		end
		local deltaLine = assert(data[at])
		local deltaStart = assert(data[at + 1])
		local length = assert(data[at + 2])
		local tokenType = assert(data[at + 3])
		local tokenModifiersValue = assert(data[at + 4])
		if deltaLine == 0 then character = character + deltaStart
		else line, character = line + deltaLine, deltaStart end
		if length <= 0 then
			add(issues, string.format("semantic tokens: zero-length token at %d:%d", line, character))
		end
		if tokenTypes > 0 and tokenType >= tokenTypes then
			add(issues, string.format("semantic tokens: token type %d outside legend (%d)", tokenType,
				tokenTypes))
		end
		if tokenModifiers > 0 and tokenModifiersValue >= 2 ^ math.min(tokenModifiers, 30) then
			add(issues, string.format("semantic tokens: modifiers %d outside legend (%d)",
				tokenModifiersValue, tokenModifiers))
		end
		if text == nil or index == nil then
			add(issues, "semantic tokens: no text to check the tokens against")
			return
		end
		if line >= #index.starts then
			add(issues, string.format("semantic tokens: token on line %d past the file", line))
		else
			local lineText = position.lineText(text, index, line)
			local units = position.utf16Length(lineText, #lineText)
			if character + length > units then
				add(issues, string.format("semantic tokens: token %d:%d+%d past the line's %d units",
					line, character, length, units))
			end
		end
	end
end

--- A semantic-token delta: each edit's start and delete count are non-negative and its data is
--- five numbers per token.
---@param answer { edits: { start: number?, deleteCount: number?, data: integer[]? }[]? }
---@param issues string[]
local function tokenDelta(answer, issues)
	for _, edit in ipairs(answer.edits or {}) do
		if type(edit.start) ~= "number" or edit.start < 0 or edit.start % 1 ~= 0 then
			add(issues, "semantic tokens delta: edit start is not a non-negative integer")
		end
		if type(edit.deleteCount) ~= "number" or edit.deleteCount < 0 or edit.deleteCount % 1 ~= 0 then
			add(issues, "semantic tokens delta: deleteCount is not a non-negative integer")
		end
		if edit.data ~= nil and #edit.data % 5 ~= 0 then
			add(issues, string.format("semantic tokens delta: data length %d is not a multiple of 5",
				#edit.data))
		end
	end
end

--- Folding ranges: lines are non-negative integers inside the file and start at or before the end.
---@param answer { startLine: number?, endLine: number? }[]
---@param options lye.validity.Options
---@param issues string[]
local function folding(answer, options, issues)
	local index = options.index
	if index == nil then
		add(issues, "folding range: no document to check against")
		return
	end
	local lines = #index.starts
	for _, fold in ipairs(answer) do
		if type(fold) ~= "table" then
			add(issues, "folding range: entry is not a table")
		else
			local startLine, endLine = fold.startLine, fold.endLine
			if type(startLine) ~= "number" or type(endLine) ~= "number"
				or startLine < 0 or endLine < 0 or startLine % 1 ~= 0 or endLine % 1 ~= 0 then
				add(issues, "folding range: lines are not non-negative integers")
			elseif startLine >= lines or endLine >= lines then
				add(issues, string.format("folding range: %d..%d past the %d-line file", startLine,
					endLine, lines))
			elseif startLine > endLine then
				add(issues, string.format("folding range: %d..%d starts after it ends", startLine,
					endLine))
			end
		end
	end
end

--- Every protocol fault in an answer. An answer with no faults returns an empty list.
---@param answer unknown
---@param options lye.validity.Options
---@return string[]
function validity.check(answer, options)
	local issues = {}
	if answer == nil then return issues end
	local method = options.method
	if method == "semanticTokens/full" or method == "semanticTokens/full/delta" then
		if type(answer) == "table" and type(answer.data) == "table" then
			tokens(answer, options, issues)
		elseif type(answer) == "table" and type(answer.edits) == "table" then
			tokenDelta(answer, issues)
		else
			add(issues, "semantic tokens: answer has neither data nor edits")
		end
		return issues
	end
	if method == "foldingRange" then
		folding(answer, options, issues)
		return issues
	end
	inspect(answer, options, issues, 0, options.uri, {})
	return issues
end

return validity
