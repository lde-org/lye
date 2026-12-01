--[[
	Semantic tokens the way the protocol and the store carry them: five uint32 per token in the
	LSP's relative encoding, and four per span while a document is being coloured. A token answer
	is a byte string; the spans a walk builds before it is encoded are an FFI array. Both are packed
	word for word, so a document's colour costs its bytes rather than a table entry per number.
]]

local ffi = require("ffi")
local json = require("lye-json")
local tokensLegend = require("lye-lsp.language.tokens_legend")

ffi.cdef[[
	typedef struct {
		uint32_t from;
		uint32_t to;
		uint32_t kind;
		uint32_t modifiers;
	} lye_token_span;
]]

local tokensPacked = {}

--- One span in the walk: where it starts and stops in the editor's text, the legend's number for
--- its kind, and its modifier bits.
---@class lye.lsp.ffi.span
---@field from integer
---@field to integer
---@field kind integer
---@field modifiers integer

--- One span is four words, which is the stride the shifts and the packer index by.
tokensPacked.SPAN_BYTES = ffi.sizeof("lye_token_span")

--- More room than the list uses: a shift may colour the comment a keystroke inserted, and a
--- cache it hands back is the one the next keystroke shifts.
local SPAN_SLACK = 4

---@param count integer
---@param slack integer?
---@return ffi.array<lye.lsp.ffi.span> spans
---@return integer capacity
function tokensPacked.spans(count, slack)
	local capacity = count + (slack or SPAN_SLACK)
	return ffi.new("lye_token_span[?]", capacity), capacity
end

--- The span array seen as the four words a span is: reading or writing a cell of it this way
--- creates no reference per span, which is what a table of spans used to cost.
---@param spans ffi.array<lye.lsp.ffi.span>
---@return ffi.ptr<ffi.uint32_t>
function tokensPacked.words(spans)
	return ffi.cast("uint32_t*", spans)
end

--- The flat list the walk and its merge produce, as the struct array a cache holds. A kind the
--- legend does not have is left out rather than advertised, which is what the encoder did.
---@param flat (integer|string)[] from, to, kind, modifiers
---@param total integer
---@return ffi.array<lye.lsp.ffi.span> spans
---@return integer count
---@return integer capacity
function tokensPacked.packSpans(flat, total)
	local spans, capacity = tokensPacked.spans(total)
	local words = tokensPacked.words(spans)
	local count = 0
	for index = 1, total do
		local at = (index - 1) * 4
		local from, to = flat[at + 1], flat[at + 2]
		local kind, modifiers = flat[at + 3], flat[at + 4]
		---@cast from integer
		---@cast to integer
		---@cast kind string
		---@cast modifiers integer
		local kindNumber = tokensLegend.TOKEN_TYPE[kind]
		if kindNumber and from <= to then
			local base = count * 4
			words[base], words[base + 1] = from, to
			words[base + 2], words[base + 3] = kindNumber, modifiers
			count += 1
		end
	end
	return spans, count, capacity
end

--- The words just encoded, as the bytes the `tokens` record section holds and the protocol's data
--- carries. A string is four bytes per word and is copied once; the encoder's working array is
--- then free for the collector.
---@param data ffi.array<ffi.uint32_t>
---@param count integer
---@return string
function tokensPacked.bytes(data, count)
	return ffi.string(data, count * 4)
end

--- The protocol's numbers as the `tokens` section: five words per token, raw bytes. What the
--- handler answers with is a JSON array; a record keeps the same words packed.
---@param values integer[]
---@return string
function tokensPacked.section(values)
	local data = ffi.new("uint32_t[?]", #values)
	for index = 1, #values do data[index - 1] = values[index] end
	return ffi.string(data, #values * 4)
end

--- The answer's data as the JSON array the protocol sends. `data` is a byte string (what a store
--- record and a cache keep) or a `uint32_t` array with its word count.
---@param data string|ffi.array<ffi.uint32_t>
---@param count integer? words of a cdata array; a string says its own
---@return integer[] values
function tokensPacked.values(data, count)
	---@type integer[]
	local values = json.array()
	if type(data) == "string" then
		-- The cast points into the string's bytes, so the string has to stay a local until the
		-- loop is done: a pointer does not anchor what it points at.
		local words = ffi.cast("const uint32_t*", data)
		for index = 1, #data / 4 do values[index] = assert(tonumber(words[index - 1])) end
	else
		local total = assert(count, "a cdata answer needs its word count")
		for index = 1, total do values[index] = assert(tonumber(data[index - 1])) end
	end
	return values
end

return tokensPacked
