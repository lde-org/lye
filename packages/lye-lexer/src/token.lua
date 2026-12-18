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
-- The resume path allocates its arrays unzeroed: it overwrites the kept rows from the previous
-- scan and the scanner writes every field of the rows it adds, so the zero fill `ffi.new` does
-- would only touch memory twice. Tests and the guard tooling allocate through `ffi.new`.
pcall(ffi.cdef, [[
	void *malloc(size_t size);
	void free(void *pointer);
]])

--- An array from the C heap, freed when the last reference to it is collected.
---@param bytes integer
---@return ffi.array<lye.lexer.ffi.token>
local function allocArena(bytes)
	local pointer = ffi.C.malloc(bytes)
	if pointer == nil then error("out of memory allocating " .. bytes .. " bytes", 2) end
	local allocated = ffi.gc(ffi.cast("lye_token*", pointer), ffi.C.free)
	return allocated
end

---@param bytes integer
---@return ffi.array<ffi.int32_t>
local function allocInt32(bytes)
	local pointer = ffi.C.malloc(bytes)
	if pointer == nil then error("out of memory allocating " .. bytes .. " bytes", 2) end
	local allocated = ffi.gc(ffi.cast("int32_t*", pointer), ffi.C.free)
	return allocated
end

--- Token kinds are integers, so a token is a struct rather than a table and a scan allocates
--- nothing per token. The kind names are for readers; comparisons use KIND.
local KIND = {
	name = 1, number = 2, string = 3, keyword = 4, symbol = 5, comment = 6, label = 7, eof = 8,
}
local VARIANT = { "name", "number", "string", "keyword", "symbol", "comment", "label", "eof" }

--- A token is a struct in an FFI array: `tokens.arena[index]` holds `kind`, the byte span and
--- a number's value. Its text lives beside it in `tokens.texts`, one entry per token, because a
--- struct cannot hold a Lua string. Keywords and operators put one shared string there.
---@alias lye.lexer.ffi.token lye_token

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
---@field source string the text these tokens were scanned from, kept for suffix validation

---@class lye.lexer.Lexer
---@field source string
---@field bytes ffi.ptr<ffi.uint8_t> the source's bytes, offset so `bytes[1]` is its first byte
---@field pos integer
---@field arena ffi.array<lye.lexer.ffi.token> the FFI array of tokens, indexed like a list
---@field words ffi.ptr<ffi.int32_t> an `int32_t*` over the arena
---@field doubles ffi.ptr<ffi.double> a `double*` over the arena
---@field kinds ffi.array<ffi.int32_t>
---@field starts ffi.array<ffi.int32_t>
---@field stops ffi.array<ffi.int32_t>
---@field texts string[]
---@field capacity integer
---@field count integer
---@field problems lye.lexer.Problem[] what a scan could not finish, empty for a whole source
---@field resumePrefix lye.lexer.Tokens? the scan being continued, during a resumed tokenize
---@field resumeOld integer? the next old token the resumed scan can match
---@field resumeFrom integer where the resumed scan started
---@field resumeDelta integer bytes inserted before the resumed token positions
---@field resumeProblemCount integer how many prefix problems the resumed scan must preserve
---@field resumed boolean? whether the scan carried the old suffix
local Lexer = {}
Lexer.__index = Lexer

--- The arena's row is four `int32_t` and one `double`, so it is six int32 words and three
--- doubles, with the value in the third double. Naming those here keeps the arithmetic out of
--- the scanner.
local TOKEN_WORDS = 6
local TOKEN_DOUBLES = 3
local EXTRA_DOUBLE = 2

--- Tokens run about one per eight bytes of source over the corpus (a quarter of files are denser
--- than one per six), so the arena starts at one per six and doubles if a file packs more in. The
--- estimate is a memory decision: every reader of a tree keeps this arena alive, and reserving for
--- the densest file cost a third of the arena on ordinary code. A scan that only emits comments
--- asks for none, so it starts at the minimum instead of sizing itself for tokens it never adds.
---@param source string
---@param capacity integer? how many tokens to make room for
---@param unzeroed boolean? take the arrays from the C heap without a zero fill
---@return lye.lexer.Lexer
function Lexer.new(source, capacity, unzeroed)
	capacity = math.max(16, capacity or math.floor(#source / 5) + 8)
	local arena, kinds, starts, stops
	if unzeroed then
		arena = allocArena((capacity + 1) * ffi.sizeof("lye_token"))
		kinds = allocInt32((capacity + 1) * 4)
		starts = allocInt32((capacity + 1) * 4)
		stops = allocInt32((capacity + 1) * 4)
	else
		arena = ffi.new("lye_token[?]", capacity + 1)
		kinds = ffi.new("int32_t[?]", capacity + 1)
		starts = ffi.new("int32_t[?]", capacity + 1)
		stops = ffi.new("int32_t[?]", capacity + 1)
	end
	return setmetatable({
		source = source,
		-- A Lua string's bytes are addressable while it is referenced, and the pointer is
		-- shifted back one so a 1-based position is one load. The string's NUL terminator is
		-- the byte after its last one, which the scanner relies on to end a lookahead.
		bytes = ffi.cast("const uint8_t*", source) - 1,
		pos = 1, arena = arena,
		words = ffi.cast("int32_t*", arena),
		doubles = ffi.cast("double*", arena),
		kinds = kinds, starts = starts, stops = stops,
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
	-- The span carries the position; a message naming the line as well disagreed with it whenever
	-- the scan resumed mid-line.
	self.problems[#self.problems + 1] = {
		message = msg, start = at, stop = stop,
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
	-- A resumed scan's arena is unzeroed, so every row writes its value word; the store is one
	-- write into a row this function already touches.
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
