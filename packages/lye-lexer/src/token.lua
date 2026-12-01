--[[
	The token arena: the struct a consumer reads, the flat arrays the parser reads, and the
	operations that add a token to it.

	The arena's rows are also written through an `int32_t*` and a `double*` over the same
	memory. `arena[index]` in the interpreter creates a cdata reference to the row, and a scan
	that makes one per token allocates one object per token; the index math here writes the five
	words directly and allocates nothing.
]]

local ffi = require("ffi")
local newTable = require("table.new")

ffi.cdef[[
	typedef struct {
		int32_t index;
		int32_t kind;
		int32_t start;
		int32_t stop;
		double extra;
	} lye_token;
]]

--- Token kinds are integers, so a token is a struct rather than a table and a scan allocates
--- nothing per token. The kind names are for readers; comparisons use KIND.
local KIND = {
	name = 1, number = 2, string = 3, keyword = 4, symbol = 5, comment = 6, label = 7, eof = 8,
}
local VARIANT = { "name", "number", "string", "keyword", "symbol", "comment", "label", "eof" }

--- A token is a struct in an FFI array: `tokens.arena[index]` holds `kind`, the byte span and
--- a number's value. Its text lives beside it in `tokens.texts`, one entry per token, because a
--- struct cannot hold a Lua string. Keywords and operators put one shared string there.
---@class lye.lexer.ffi.token
---@field index integer its 1-based position in the arena
---@field kind integer one of KIND
---@field start integer 1-based byte offset of the first byte
---@field stop integer 1-based byte offset of the last byte
---@field extra number a number's value, or a string's escape count

--- A literal the scan could not finish. It is reported rather than raised: the tokens around
--- it are still what an editor needs, and the parser turns this into a diagnostic.
---@class lye.lexer.Problem
---@field message string the message, with the line it starts on
---@field start integer
---@field stop integer

---@class lye.lexer.Tokens
---@field arena ffi.array<lye.lexer.ffi.token> the struct array; index 0 is unused
---@field texts string[] one entry per token, indexed like the arena
---@field kinds ffi.array<ffi.int32_t> the same kinds, one flat array, for a reader that does not want a struct reference per token
---@field starts ffi.array<ffi.int32_t>
---@field stops ffi.array<ffi.int32_t>
---@field count integer how many tokens there are, the eof token included
---@field problems lye.lexer.Problem[] what a scan could not finish, empty for a whole source

---@class lye.lexer.Lexer
---@field source string
---@field bytes ffi.cdata* the source's bytes, offset so `bytes[1]` is its first byte
---@field pos integer
---@field arena ffi.array<lye.lexer.ffi.token> the FFI array of tokens, indexed like a list
---@field words ffi.cdata* an `int32_t*` over the arena
---@field doubles ffi.cdata* a `double*` over the arena
---@field kinds ffi.array<ffi.int32_t>
---@field starts ffi.array<ffi.int32_t>
---@field stops ffi.array<ffi.int32_t>
---@field texts string[]
---@field capacity integer
---@field count integer
---@field problems lye.lexer.Problem[] what a scan could not finish, empty for a whole source
local Lexer = {}
Lexer.__index = Lexer

--- The arena's row is four `int32_t` and one `double`, so it is six int32 words and three
--- doubles, with the value in the third double. Naming those here keeps the arithmetic out of
--- the scanner.
local TOKEN_WORDS = 6
local TOKEN_DOUBLES = 3
local EXTRA_DOUBLE = 2

--- Tokens run about one per five bytes of source; the arena starts a little under that and
--- doubles if a dense file needs more. A scan that only emits comments asks for none, so it
--- starts at the minimum instead of sizing itself for tokens it will never add.
---@param source string
---@param capacity integer? how many tokens to make room for
function Lexer.new(source, capacity)
	capacity = math.max(16, capacity or math.floor(#source / 5) + 8)
	local arena = ffi.new("lye_token[?]", capacity + 1)
	return setmetatable({
		source = source,
		-- A Lua string's bytes are addressable while it is referenced, and the pointer is
		-- shifted back one so a 1-based position is one load. The string's NUL terminator is
		-- the byte after its last one, which the scanner relies on to end a lookahead.
		bytes = ffi.cast("const uint8_t*", source) - 1,
		pos = 1, arena = arena,
		words = ffi.cast("int32_t*", arena),
		doubles = ffi.cast("double*", arena),
		kinds = ffi.new("int32_t[?]", capacity + 1),
		starts = ffi.new("int32_t[?]", capacity + 1),
		stops = ffi.new("int32_t[?]", capacity + 1),
		texts = newTable(capacity, 0), capacity = capacity, count = 0, problems = {},
	}, Lexer)
end

---@param self lye.lexer.Lexer
local function grow(self)
	local capacity = self.capacity * 2
	local arena = ffi.new("lye_token[?]", capacity + 1)
	ffi.copy(arena, self.arena, (self.count + 1) * ffi.sizeof("lye_token"))
	local kinds = ffi.new("int32_t[?]", capacity + 1)
	ffi.copy(kinds, self.kinds, (self.count + 1) * 4)
	local starts = ffi.new("int32_t[?]", capacity + 1)
	ffi.copy(starts, self.starts, (self.count + 1) * 4)
	local stops = ffi.new("int32_t[?]", capacity + 1)
	ffi.copy(stops, self.stops, (self.count + 1) * 4)
	self.arena, self.words, self.doubles = arena, ffi.cast("int32_t*", arena),
		ffi.cast("double*", arena)
	self.kinds, self.starts, self.stops = kinds, starts, stops
	self.capacity = capacity
end

--- A source that is being typed holds half-written literals, and refusing to tokenize it is
--- how a completion stops working the moment a quote is opened. A scanner that cannot finish
--- reads to the end of the input instead and records what it could not finish, which the
--- parser reports as the syntax error it is.
---@param self lye.lexer.Lexer
---@param at integer
---@param stop integer
---@param msg string
local function fail(self, at, stop, msg)
	local line = 1
	local bytes = self.bytes
	for i = 1, at - 1 do
		if bytes[i] == 10 then line += 1 end
	end
	self.problems[#self.problems + 1] = {
		message = string.format("%s at line %d", msg, line), start = at, stop = stop,
	}
end

--- A token's text is its own source slice, except for keywords and operators, whose text is
--- one shared string. A scanner that copies a slice per operator allocates on every one.
---@param self lye.lexer.Lexer
---@param kind integer
---@param start integer
---@param stop integer
---@param extra number?
---@param text string?
local function emit(self, kind, start, stop, extra, text)
	local count = self.count + 1
	if count > self.capacity then grow(self) end
	self.count = count
	local base = count * TOKEN_WORDS
	local words = self.words
	words[base] = count
	words[base + 1] = kind
	words[base + 2] = start
	words[base + 3] = stop
	self.doubles[count * TOKEN_DOUBLES + EXTRA_DOUBLE] = extra or 0
	self.kinds[count] = kind
	self.starts[count] = start
	self.stops[count] = stop
	self.texts[count] = text or self.source:sub(start, stop)
end

---@param token lye.lexer.ffi.token
local function variantOf(token)
	return VARIANT[token.kind]
end

return {
	KIND = KIND,
	Lexer = Lexer,
	emit = emit,
	fail = fail,
	grow = grow,
	variantOf = variantOf,
}
