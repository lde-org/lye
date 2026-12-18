--[[
	Semantic token spans: encoding, shifting and overlaying plugin answers.
]]

local ffi = require("ffi")
local position = require("lye-framework.position")
local tokensLegend = require("lye-lsp.language.tokens_legend")
local tokensPacked = require("lye-lsp.language.tokens_packed")

local tokensSpans = {}

--- The first buffer a token stream is written into. The number of tokens a span splits into
--- depends on the newlines inside it, so the size is known only after the walk; growing this
--- buffer is a copy of what has been written so far.
local INITIAL_WORDS = 1024

---@param source string
---@param index lye.framework.LineIndex
---@param encoding string
---@return fun(from: integer, to: integer, kind: integer, modifiers: integer?)
---@return fun(): ffi.array<ffi.uint32_t>, integer
function tokensSpans.tokenEncoder(source, index, encoding)
	local data = ffi.new("uint32_t[?]", INITIAL_WORDS)
	local capacity, count = INITIAL_WORDS, 0
	local lastLine, lastStart, lastStop, isFirst = 0, 0, 0, true
	-- Spans arrive in source order, so the line cursor advances through the line index once rather
	-- than searching the text for a newline at every token.
	local starts = index.starts
	local line = 0

	--- Move the line cursor to the line holding `offset`.
	---@param offset integer
	local function advanceTo(offset)
		while starts[line + 2] and starts[line + 2] <= offset do line += 1 end
	end

	--- The code-unit distance from the start of the current line to `offset`.
	---@param offset integer
	local function characterAt(offset)
		local lineStart = assert(starts[line + 1])
		local byteCount = offset - lineStart
		if encoding == position.UTF8 or byteCount <= 0 then return byteCount end
		if not (index.wide and index.wide[line + 1]) then return byteCount end
		return position.utf16Length(source:sub(lineStart, offset - 1), byteCount)
	end

	--- Room for the five words one token writes.
	local function reserve()
		if count + 5 <= capacity then return end
		local grown = capacity
		while grown < count + 5 do grown = grown * 2 end
		local nextData = ffi.new("uint32_t[?]", grown)
		ffi.copy(nextData, data, count * 4)
		data, capacity = nextData, grown
	end

	---@param from integer
	---@param to integer
	---@param kind integer
	---@param modifiers integer?
	local function write(from, to, kind, modifiers)
		if from <= lastStop then from = lastStop + 1 end
		if from > to then return end
		local at = from
		while at <= to do
			advanceTo(at)
			local nextStart = starts[line + 2]
			-- A token may not cross a line break: the newline itself is not part of the line the
			-- editor colours. The last content byte is two back from the next line's start, and
			-- three when the terminator is `\r\n`, whose carriage return is not a column either.
			local lineLimit
			if nextStart then
				local last = nextStart - 2
				if last >= 1 and source:byte(last) == 13 then last -= 1 end
				lineLimit = math.min(to, last)
			else
				lineLimit = to
			end
			local lineStop = math.min(to, lineLimit)
			if lineStop >= at then
				local start = characterAt(at)
				-- `characterAt` counts the units before an offset, so the inclusive end's length is
				-- the distance to one past it. A wide character at the end is one unit, not the
				-- extra byte its last byte would otherwise contribute.
				local stopCharacter = characterAt(lineStop + 1)
				local deltaLine = isFirst and line or (line - lastLine)
				local deltaStart = isFirst and start or (deltaLine == 0 and (start - lastStart) or start)
				reserve()
				data[count] = deltaLine
				data[count + 1] = deltaStart
				data[count + 2] = math.max(stopCharacter - start, 1)
				data[count + 3] = kind
				data[count + 4] = modifiers or 0
				count += 5
				lastLine, lastStart, isFirst, lastStop = line, start, false, lineStop
			end
			if not nextStart or to <= lineLimit then break end
			line += 1
			at = nextStart
		end
	end

	---@return ffi.array<ffi.uint32_t>
	---@return integer
	local function finish()
		-- The answer is held for as long as its document is open, so it is sized for exactly what
		-- it holds; the working buffer was only room to grow.
		if capacity ~= count then
			local exact = ffi.new("uint32_t[?]", count)
			if count > 0 then ffi.copy(exact, data, count * 4) end
			data = exact
			capacity = count
		end
		return data, count
	end
	return write, finish
end

--- The spans of an answer for a text, with one edit applied. Spans wholly before it stand, spans
--- wholly after it move by the edit's delta, and spans it overlaps are dropped: the inserted text
--- is coloured by what it says of itself, and the next type pass colours the rest.
---@param spans ffi.array<lye.lsp.ffi.span>
---@param count integer
---@param capacity integer how many spans the array has room for
---@param from integer the first byte the edit replaces
---@param to integer the last byte it replaces
---@param delta integer inserted bytes minus replaced bytes
---@param inserted string
---@return ffi.array<lye.lsp.ffi.span> spans
---@return integer count
---@return integer capacity
function tokensSpans.shiftTokenSpans(spans, count, capacity, from, to, delta, inserted)
	-- The list is four words per span — from, to, kind and modifiers — in one FFI array, so a
	-- large document's colour is an array instead of a table with an entry per word, and the shift
	-- still happens in place.
	local words = tokensPacked.words(spans)
	local kept, insertAt = 0, nil
	for index = 0, count - 1 do
		local at = index * 4
		local spanFrom, spanTo = words[at], words[at + 1]
		-- Where a span the edit did not touch starts, the inserted text goes before it. The
		-- position is the count of spans kept so far, taken before this span is kept.
		if not insertAt and spanTo >= from then insertAt = kept + 1 end
		local kind, modifiers = words[at + 2], words[at + 3]
		if spanTo < from then
			local keepAt = kept * 4
			if keepAt ~= at then
				words[keepAt], words[keepAt + 1] = spanFrom, spanTo
				words[keepAt + 2], words[keepAt + 3] = kind, modifiers
			end
			kept += 1
		elseif spanFrom >= to then
			-- A span starting exactly where a replacement ends is after it; at a zero-width
			-- insertion, the span starting at the cursor moves with the text after it.
			local keepAt = kept * 4
			words[keepAt], words[keepAt + 1] = spanFrom + delta, spanTo + delta
			words[keepAt + 2], words[keepAt + 3] = kind, modifiers
			kept += 1
		end
	end
	if inserted:match("^%s*%-%-") then
		-- Typing a comment colours what was typed before the next type pass looks at the file.
		if kept >= capacity then
			local grown = capacity * 2
			if grown <= kept then grown = kept + 1 end
			local moved = ffi.new("lye_token_span[?]", grown)
			ffi.copy(moved, spans, kept * tokensPacked.SPAN_BYTES)
			spans, capacity = moved, grown
			words = tokensPacked.words(spans)
		end
		local at = insertAt or (kept + 1)
		local moveAt = kept
		while moveAt >= at do
			local toBase, fromBase = moveAt * 4, (moveAt - 1) * 4
			words[toBase], words[toBase + 1] = words[fromBase], words[fromBase + 1]
			words[toBase + 2], words[toBase + 3] = words[fromBase + 2], words[fromBase + 3]
			moveAt -= 1
		end
		local base = (at - 1) * 4
		words[base], words[base + 1] = from, from + #inserted - 1
		words[base + 2], words[base + 3] = tokensLegend.TOKEN_TYPE.comment, 0
		kept += 1
	end
	return spans, kept, capacity
end

--- Merge plugin spans over the scanner's spans. A plugin colours ranges of the editor's own
--- text, while the scanner's list is in source order; both are flat quadruples. The overlay is
--- normalized first — a later plugin span wins on overlap, as painting them in order did — and
--- then merged in one pass, so no per-byte map and no second sort is needed.
---@param spans (integer|string)[] from, to, kind, modifiers
---@param asked lye.plugin.Span[] what the plugins answered
---@param limit integer the last byte of the editor's text
---@return (integer|string)[] pieces
---@return integer count spans in the result
function tokensSpans.overlaySpans(spans, asked, limit)
	if #asked == 0 then return spans, #spans / 4 end
	---@type { from: integer, to: integer, kind: string, modifiers: integer }[]
	local valid = {}
	for _, span in ipairs(asked) do
		local from, to = span.from, span.to
		if tokensLegend.TOKEN_TYPE[span.type] and type(from) == "number" and type(to) == "number" then
			from, to = math.max(from, 1), math.min(to, limit)
			if to >= from then
				valid[#valid + 1] = { from = from, to = to, kind = span.type, modifiers = span.modifiers or 0 }
			end
		end
	end
	if #valid == 0 then return spans, #spans / 4 end

	-- Every start and one-past-end is a boundary; between two of them the set of plugin spans is
	-- constant, so one winner decides the whole segment.
	---@type integer[]
	local points = {}
	for _, span in ipairs(valid) do
		points[#points + 1] = span.from
		points[#points + 1] = span.to + 1
	end
	table.sort(points)
	---@type (integer|string)[]
	local overlay = {}
	local overlayCount = 0
	---@param from integer
	---@param to integer
	---@param kind string
	---@param modifiers integer
	local function addOverlay(from, to, kind, modifiers)
		-- Adjacent segments are kept apart: two plugin spans meeting at a byte are two answers,
		-- and the editor's test asks for each piece a plugin named.
		overlayCount += 4
		overlay[overlayCount - 3], overlay[overlayCount - 2] = from, to
		overlay[overlayCount - 1], overlay[overlayCount] = kind, modifiers
	end
	---@type integer?
	local previousPoint
	for _, point in ipairs(points) do
		if point ~= previousPoint then
			if previousPoint and point > previousPoint then
				local from, to = previousPoint, point - 1
				---@type { from: integer, to: integer, kind: string, modifiers: integer }?
				local winner
				for _, span in ipairs(valid) do
					if span.from <= from and span.to >= to then winner = span end
				end
				if winner then
					addOverlay(from , to ,
					winner.kind , winner.modifiers )
				end
			end
			previousPoint = point
		end
	end
	local overlayTotal = overlayCount / 4
	if overlayTotal == 0 then return spans, #spans / 4 end

	-- The scanner's spans with the overlay cut out of them, in source order.
	---@type (integer|string)[]
	local pieces = {}
	local pieceCount = 0
	---@param from integer
	---@param to integer
	---@param kind string
	---@param modifiers integer
	local function addPiece(from, to, kind, modifiers)
		if from > to then return end
		pieceCount += 4
		pieces[pieceCount - 3], pieces[pieceCount - 2] = from, to
		pieces[pieceCount - 1], pieces[pieceCount] = kind, modifiers
	end
	local overlayAt = 1
	for index = 1, #spans, 4 do
		local spanFrom = spans[index] --[[@as integer]]
		local spanTo = spans[index + 1] --[[@as integer]]
		local spanKind = spans[index + 2] --[[@as string]]
		local spanMods = spans[index + 3] --[[@as integer]]
		while overlayAt <= overlayTotal do
			local overlayTo = overlay[(overlayAt - 1) * 4 + 2] --[[@as integer]]
			if not (overlayTo < spanFrom) then break end
			overlayAt += 1
		end
		local cursor = spanFrom
		local at = overlayAt
		while at <= overlayTotal do
			local base = (at - 1) * 4
			local from = overlay[base + 1] --[[@as integer]]
			local to = overlay[base + 2] --[[@as integer]]
			if from > spanTo then break end
			if to >= cursor then
				addPiece(cursor, math.min(from - 1, spanTo), spanKind, spanMods)
				if to >= spanTo then
					cursor = spanTo + 1
					break
				end
				cursor = to + 1
			end
			at += 1
		end
		addPiece(cursor, spanTo, spanKind, spanMods)
		if at > overlayAt then overlayAt = at end
	end

	-- Interleave the cut-out scanner spans and the overlay spans. Both are already in order, so a
	-- merge is enough.
	local out = {}
	local outCount = 0
	local pieceTotal, pieceAt, overlayIndex = pieceCount / 4, 1, 1
	---@param from integer
	---@param to integer
	---@param kind string
	---@param modifiers integer
	local function addOut(from, to, kind, modifiers)
		outCount += 4
		out[outCount - 3], out[outCount - 2] = from, to
		out[outCount - 1], out[outCount] = kind, modifiers
	end
	while pieceAt <= pieceTotal or overlayIndex <= overlayTotal do
		local useOverlay
		if pieceAt > pieceTotal then
			useOverlay = true
		elseif overlayIndex > overlayTotal then
			useOverlay = false
		else
			local pieceBase, overlayBase = (pieceAt - 1) * 4, (overlayIndex - 1) * 4
			local pieceFrom = pieces[pieceBase + 1] --[[@as integer]]
			local overlayFrom = overlay[overlayBase + 1] --[[@as integer]]
			useOverlay = overlayFrom < pieceFrom
			if overlayFrom == pieceFrom then
				useOverlay = overlay[overlayBase + 2] --[[@as integer]]
					> pieces[pieceBase + 2] --[[@as integer]]
			end
		end
		if useOverlay then
			local base = (overlayIndex - 1) * 4
			addOut(overlay[base + 1] --[[@as integer]], overlay[base + 2] --[[@as integer]],
				overlay[base + 3] --[[@as string]], overlay[base + 4] --[[@as integer]])
			overlayIndex += 1
		else
			local base = (pieceAt - 1) * 4
			addOut(pieces[base + 1] --[[@as integer]], pieces[base + 2] --[[@as integer]],
				pieces[base + 3] --[[@as string]], pieces[base + 4] --[[@as integer]])
			pieceAt += 1
		end
	end
	return out, outCount / 4
end

--- The words that are grammar inside a type rather than the name of one.

return tokensSpans
