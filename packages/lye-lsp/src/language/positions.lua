--[[
	Offsets, ranges and the names around a position.
]]

local position = require("lye-framework.position")

local positions = {}


--- A range in the text the offsets belong to, with no plugin view to carry it across. This is what
--- a frozen record's offsets are read with: the record holds the reader's own text, so nothing
--- moves.
---@param text string
---@param index lye.framework.LineIndex
---@param start integer
---@param stop integer
---@param encoding string?
---@return lye.lsp.Range
function positions.plainRange(text, index, start, stop, encoding)
	local used = encoding or position.UTF16
	local startLine, startCharacter = position.toPosition(text, index, start, used)
	local stopLine, stopCharacter = position.toPosition(text, index, stop + 1, used)
	return {
		start = { line = startLine, character = startCharacter },
		["end"] = { line = stopLine, character = stopCharacter },
	}
end

---@param server lye.Server
---@param text string
---@param index lye.framework.LineIndex
---@param start integer
---@param stop integer
---@return lye.lsp.Range
function positions.toRange(server, text, index, start, stop)
	-- A document a plugin lowered is read and answered about in two texts: the offsets are the
	-- lowered text's and the editor's positions are its own, so the range travels back before it is
	-- written down. With nothing lowered there is no view to find and nothing moves.
	local sourceMap = require("lye-lsp.language.source_map")
	local packages = require("lye-lsp.language.packages")
	---@type lye.View?
	local view = packages.viewOf(server, index)
	if view and not view.map:isEmpty() then
		local movedStart, movedStop = sourceMap.originalRange(view.map, start, stop)
		start, stop = movedStart, movedStop
		text = view.source or text
		index = view.sourceIndex or index
	end
	local encoding = server.server.encoding
	local startLine, startCharacter = position.toPosition(text, index, start, encoding)
	local stopLine, stopCharacter = position.toPosition(text, index, stop + 1, encoding)

	return {
		start = { line = startLine, character = startCharacter },
		["end"] = { line = stopLine, character = stopCharacter },
	}
end

--- The byte an editor's position names, in the text the analysis reads. It is the one place a
--- position from a client enters the server, so it is where a lowered document carries it across.
---@param server lye.Server
---@param uri string
---@param line integer
---@param character integer
---@return integer?
function positions.offsetAt(server, uri, line, character)
	local packages = require("lye-lsp.language.packages")
	---@type lye.framework.Document?
	local document = server.server.documents:get(uri)
	if not document then return nil end
	local offset = position.toOffset(
	document.text, document.lineIndex, line, character, server.server.encoding
	)
	local view = packages.view(server, uri)
	if view and not view.map:isEmpty() then offset = view.map:toLowered(offset) end
	-- A cursor one past the last character asks about the end of the text, not about an offset
	-- the parser never saw.
	local length = view and #view.text or #document.text
	return math.min(offset, length)
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return string? uri
---@return string? text
---@return lye.framework.LineIndex? index
---@return lye.engine.Result? names
---@return integer? offset
function positions.resolvePosition(server, params)
	local packages = require("lye-lsp.language.packages")
	local views = require("lye-lsp.language.views")
	local uri = params.textDocument?.uri
	local where = params.position
	if not uri or not where then return nil end

	---@type lye.framework.Document?
	local document = server.server.documents:get(uri)
	if not document then return nil end
	local view = packages.view(server, uri)
	local analyses = server.analysis
	local result = (analyses and analyses[uri]) or views.ensureForFeature(server, uri)
	local nameTable = server.names
	local names = nameTable and nameTable[uri]
	if not result or not names or not view then return nil end

	local offset = position.toOffset(
	document.text, document.lineIndex, where.line, where.character,
	server.server.encoding
	)
	-- The editor holds one text and lye reads another: the position is carried across before
	-- anything is asked about it. What is handed back is the text the offsets belong to, so every
	-- read a caller makes of it — the word under the cursor, a token, a field — is of that text.
	if not view.map:isEmpty() then offset = view.map:toLowered(offset) end
	return uri, view.text, view.index, names, offset
end

return positions
