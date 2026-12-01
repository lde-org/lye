--[[
	Readers for the packed parts of a record.

	A record keeps its position answers as one sorted array of fixed-size spans, and the decoded
	sections beside them. Everything here is read for the query and dropped with the record: the
	span array is a view over the record's bytes, never a table of them.

	Span layout, little-endian uint32 × 6, sorted by start:

		start, stop, hover id, definition id, type-definition id, flags

	An id of 0 means the file has no answer there; the rest index the `strings` (hover markdown)
	and `locations` ({ uri, range }) arrays of the same `facts` section. Offsets are byte offsets in
	the text the record was written for.
]]

local ffi = require("ffi")
local bit = require("bit")

local records = {}

local SPAN_VALUES = 6
local SPAN_WORDS = SPAN_VALUES * ffi.sizeof("uint32_t")

--- The facts of one file, as a record stores them.
---@class lye.RecordFacts
---@field spans string?
---@field strings string[]?
---@field locations lye.lsp.Location[]?
---@field inlay lye.lsp.InlayHint[]?
---@field signatures lye.lsp.SignatureRegion[]?
---@field lenses lye.lsp.CodeLens[]?
---@field nodes string?
---@field calls lye.RecordCall[]?
---@field implementations lye.RecordImplementation[]?
---@field classes { name: string, parent: string?, start: integer, stop: integer }[]?
---@field hoverRanges table<integer, { integer, integer }>?

--- One call-hierarchy edge: the function a call is inside and the place the callee is declared.
---@class lye.RecordCall
---@field from { start: integer, stop: integer }
---@field to lye.lsp.Location
---@field ranges lye.lsp.Range[]

--- Classes in this file that implement a span's class.
---@class lye.RecordImplementation
---@field start integer
---@field stop integer
---@field locations lye.lsp.Location[]

-- The bits a span's flags carry, matching the record writer's.
records.FLAG = {
	field = 1, -- written after `.` or `:`
	annotation = 2, -- written inside an annotation
	declaration = 4, -- declares the name rather than reading it
}

--- One span of a record.
---@class lye.RecordSpan
---@field start integer
---@field stop integer
---@field hover integer
---@field definition integer
---@field typeDefinition integer
---@field flags integer

--- The packed span array of one record, read in place.
---@class lye.RecordSpans
---@field bytes string
---@field count integer
local Spans = {}
Spans.__index = Spans

--- Read a packed span array.
---@param bytes string?
---@return lye.RecordSpans?
function records.spans(bytes)
	if type(bytes) ~= "string" or #bytes < SPAN_WORDS then return nil end
	return setmetatable({ bytes = bytes, count = math.floor(#bytes / SPAN_WORDS) }, Spans)
end

--- One span by index, 1-based.
---@param index integer
---@return lye.RecordSpan?
function Spans:span(index)
	if index < 1 or index > self.count then return nil end
	local words = ffi.cast("const uint32_t*", self.bytes)
	local at = (index - 1) * SPAN_VALUES
	return {
		start = tonumber(words[at]),
		stop = tonumber(words[at + 1]),
		hover = tonumber(words[at + 2]),
		definition = tonumber(words[at + 3]),
		typeDefinition = tonumber(words[at + 4]),
		flags = tonumber(words[at + 5]),
	}
end

--- The last span whose start is not after `offset`.
---@param offset integer
---@return integer? index
function Spans:lowerBound(offset)
	local words = ffi.cast("const uint32_t*", self.bytes)
	local low, high = 1, self.count + 1
	while low < high do
		local middle = math.floor((low + high) / 2)
		if tonumber(words[(middle - 1) * SPAN_VALUES]) <= offset then low = middle + 1
		else high = middle end
	end
	return low - 1
end

--- The span an offset names: one whose bytes hold it, as the live answer reads the token there
--- (`syntax.tokenAt`). Spans never overlap, so only the last one starting at or before the cursor
--- can hold it; an earlier one ended before it.
---@param offset integer
---@return lye.RecordSpan?
function Spans:find(offset)
	local index = self:lowerBound(offset)
	if not index or index < 1 then return nil end
	local span = self:span(index)
	if span and span.start <= offset and offset <= span.stop then return span end
	return nil
end

--- The hover markdown a span id names.
---@param facts lye.RecordFacts
---@param id integer
---@return string?
function records.hover(facts, id)
	if id == 0 then return nil end
	local strings = facts.strings
	local value = strings and strings[id]
	if type(value) ~= "string" then return nil end
	return value
end

--- The location a definition id names.
---@param facts lye.RecordFacts
---@param id integer
---@return lye.lsp.Location?
function records.location(facts, id)
	if id == 0 then return nil end
	local locations = facts.locations
	return locations and locations[id] or nil
end

--- The signature help whose argument-list region holds the offset. A call written inside another
--- is answered by the innermost one.
---@param facts lye.RecordFacts
---@param offset integer
---@return lye.lsp.SignatureHelp?
function records.signatureAt(facts, offset)
	local best, bestStart
	for _, entry in ipairs(facts.signatures or {}) do
		if entry.start <= offset and offset <= entry.stop + 1 then
			if not bestStart or entry.start >= bestStart then
				best, bestStart = entry.help, entry.start
			end
		end
	end
	return best
end

--- The inlay hints whose position falls inside a byte range. The section holds the whole file's
--- hints; the query filters by the range the editor asked about.
---@param facts lye.RecordFacts
---@param from integer?
---@param to integer?
---@param offsetAt fun(line: integer, character: integer): integer?
---@return lye.lsp.InlayHint[]
function records.inlayIn(facts, from, to, offsetAt)
	local out = {}
	for _, hint in ipairs(facts.inlay or {}) do
		local offset = offsetAt(hint.position.line, hint.position.character)
		if offset then
			local inside = (from == nil or offset >= from) and (to == nil or offset <= to)
			if inside then out[#out + 1] = hint end
		end
	end
	return out
end

--- Whether a span is a field written after `.` or `:`.
---@param span lye.RecordSpan
---@return boolean
function records.isField(span)
	return bit.band(span.flags, records.FLAG.field) ~= 0
end

--- Whether a span is written inside an annotation.
---@param span lye.RecordSpan
---@return boolean
function records.isAnnotation(span)
	return bit.band(span.flags, records.FLAG.annotation) ~= 0
end

return records
