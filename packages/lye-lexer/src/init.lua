--[[
	Tokenizer for LuaJIT, including its LuaJIT 3.0 syntax backports.

	Tokens live in an FFI arena, so a scan allocates nothing per token. Whitespace is not emitted;
	comments are, because a later annotation pass needs them.

	The scan reads the source through a byte pointer rather than through `string.byte`/`sub`
	calls: a Lua string keeps its bytes at a stable address while it is referenced, and an FFI
	pointer index is one load. The arena and its flat arrays live in `lye-lexer.token`; the
	scanners live in `lye-lexer.scan`.
]]

local ffi = require("ffi")

local token = require("lye-lexer.token")
local scan = require("lye-lexer.scan")

local KIND = token.KIND
local Lexer = token.Lexer
local emit, fail = token.emit, token.fail

local scanComment, scanString = scan.comment, scan.string
local scanNumber, scanLabel, scanSymbol = scan.number, scan.label, scan.symbol
local scanLongBracket = scan.longBracket
local SPACE = scan.SPACE

local KEYWORDS = {}
for word in string.gmatch("and break do else elseif end false for function if in local nil not or repeat return then true until while const continue", "%S+") do
	KEYWORDS[word] = true
end

local lexer = {}
lexer.KIND = KIND
lexer.Lexer = Lexer

---@param tokenRow lye.lexer.ffi.token
---@return string
function lexer.variantOf(tokenRow)
	return token.variantOf(tokenRow)
end

---@param self lye.lexer.Lexer
---@return lye.lexer.Tokens
function Lexer:tokenize()
	local source = self.source
	local bytes = self.bytes
	local len = #source
	local pos = self.pos

	-- Lua's own loader discards a first line that begins with `#`, which is how a script names
	-- its interpreter. The byte is not syntax, so tokenizing it would report the shebang's path
	-- as names and symbols and its words as undefined globals.
	if pos == 1 and len > 0 and bytes[pos] == 35 then
		while pos <= len and bytes[pos] ~= 10 do pos += 1 end
	end

	while pos <= len do
		local byteAt = bytes[pos]
		if SPACE[byteAt] then
			pos += 1
		elseif byteAt == 45 and bytes[pos + 1] == 45 then
			pos = scanComment(self, pos)
		elseif byteAt == 58 and bytes[pos + 1] == 58 then
			local after = scanLabel(self, pos)
			if after then
				pos = after
			else
				local symbol = scanSymbol(self, pos)
				if symbol then
					pos = symbol
				else
					fail(self, pos, pos, "unexpected ':'")
					pos += 1
				end
			end
		elseif byteAt == 91 then
			local _, stop = scanLongBracket(self, pos)
			if stop then
				emit(self, KIND.string, pos, stop, 0)
				pos = stop + 1
			else
				-- A byte the scanner cannot place is reported and stepped over rather than raised:
				-- a file with one stray byte in it is still a file an editor has open, and refusing
				-- to tokenize it is how one such file took a whole workspace's analysis down.
				local symbol = scanSymbol(self, pos)
				if symbol then
					pos = symbol
				else
					fail(self, pos, pos, "unexpected '['")
					pos += 1
				end
			end
		elseif byteAt == 34 or byteAt == 39 then
			pos = scanString(self, byteAt, pos)
		elseif byteAt >= 48 and byteAt <= 57 then
			pos = scanNumber(self, pos)
		elseif byteAt == 46 and bytes[pos + 1] >= 48 and bytes[pos + 1] <= 57 then
			pos = scanNumber(self, pos)
		elseif (byteAt >= 97 and byteAt <= 122) or (byteAt >= 65 and byteAt <= 90) or byteAt == 95 then
			-- The identifier test is written out here, and again for each following byte: a
			-- call per byte keeps the scan out of a single trace, and this loop is the whole
			-- tokenizer's hot path.
			local start = pos
			pos += 1
			while true do
				local byte = bytes[pos]
				if (byte >= 97 and byte <= 122) or (byte >= 65 and byte <= 90)
					or (byte >= 48 and byte <= 57) or byte == 95 then
					pos += 1
				else
					break
				end
			end
			local word = source:sub(start, pos - 1)
			emit(self, KEYWORDS[word] and KIND.keyword or KIND.name, start, pos - 1, nil, word)
		else
			local symbol = scanSymbol(self, pos)
			if symbol then
				pos = symbol
			else
				fail(self, pos, pos, string.format("unexpected byte 0x%02x", byteAt))
				pos += 1
			end
		end
		self.pos = pos
	end

	emit(self, KIND.eof, len + 1, len, nil, "")
	return {
		arena = self.arena, texts = self.texts, count = self.count,
		kinds = self.kinds, starts = self.starts, stops = self.stops,
		problems = self.problems,
	}
end

--- Tokens for `source` from `from` on, with everything before it taken from `prefix`.
--- `from` must be a point where no literal or comment is open, which a statement's first byte is.
---@param source string
---@param from integer byte offset to resume at, 1-based
---@param prefix lye.lexer.Tokens the scan being continued
---@return lye.lexer.Tokens? nil when the cut falls inside a literal or comment, so no prefix agrees with the text
function lexer.resume(source, from, prefix)
	local keep = 0
	local prefixStarts, prefixStops = prefix.starts, prefix.stops
	while keep < prefix.count and prefixStarts[keep + 1] < from do keep += 1 end
	-- A kept token must end before the cut: a token that starts before it and runs past it is a
	-- literal or comment whose bytes and text belong to the old source, and the scan below would
	-- begin in the middle of it. A statement boundary never lies inside one, so this is a cut the
	-- token stream does not have and no prefix describes the new text at: nil says to scan afresh.
	if keep > 0 and prefixStops[keep] >= from then return nil end
	-- The same holds for a problem's span. A problem that starts before the cut and reaches past
	-- it describes text the resumed scan re-reads, and keeping it would report it twice at best
	-- and at a stale span at worst.
	for _, problem in ipairs(prefix.problems or {}) do
		if problem.start < from and problem.stop >= from then return nil end
	end
	local self = Lexer.new(source)
	-- A short new source says little about how many tokens came before the change: deleting a
	-- large tail leaves a long prefix and a small estimate, and the copy below would run past the
	-- arena. Size it from the tokens that survive instead.
	if keep > self.capacity then
		self.capacity = keep
		local arena = ffi.new("lye_token[?]", keep + 1)
		self.arena = arena
		self.words = ffi.cast("int32_t*", arena)
		self.doubles = ffi.cast("double*", arena)
		self.kinds = ffi.new("int32_t[?]", keep + 1)
		self.starts = ffi.new("int32_t[?]", keep + 1)
		self.stops = ffi.new("int32_t[?]", keep + 1)
	end
	-- `ffi.copy` counts from the start of the array and index 0 is unused, so one slot more.
	ffi.copy(self.arena, prefix.arena, (keep + 1) * ffi.sizeof("lye_token"))
	if keep > 0 then
		ffi.copy(self.kinds, prefix.kinds, (keep + 1) * 4)
		ffi.copy(self.starts, prefix.starts, (keep + 1) * 4)
		ffi.copy(self.stops, prefix.stops, (keep + 1) * 4)
	end
	for index = 1, keep do self.texts[index] = prefix.texts[index] end
	self.count = keep
	local problems = {}
	for _, problem in ipairs(prefix.problems or {}) do
		if problem.start < from then problems[#problems + 1] = problem end
	end
	self.problems = problems
	self.pos = from
	return self:tokenize()
end

---@param source string
---@return lye.lexer.Tokens
function lexer.tokenize(source)
	assert(type(source) == "string", "lexer.tokenize expects a string")
	return Lexer.new(source):tokenize()
end

--- The comments a source holds, in the order they are written.
---
--- A reader that wants the `---@` annotations wants the comments and nothing else, and a lexer
--- that hands back every token pays for every name, number and operator on the way — a file's
--- annotations are read from its comments alone, and reading them is the larger half of what a
--- check lexes. This walks the bytes once and steps over everything that is not a comment: a
--- short string, a long bracket, and the code between, so a `--` written inside a string stays
--- the text it is.
---@param source string
---@return lye.lexer.Tokens
function lexer.comments(source)
	assert(type(source) == "string", "lexer.comments expects a string")

	local len = #source
	-- A comments scan emits only comments, but it uses the same scanner state and arena as a full
	-- scan: every field a scanner reads is built, the long-bracket reader reports into the lexer's
	-- problem list, and the tokens it does emit are the same struct rows a full scan hands back.
	-- The arena starts at the minimum because a file's comments are a handful, not one per token.
	local scanner = Lexer.new(source, 0)
	local bytes = scanner.bytes
	local pos = 1
	-- The same shebang the tokenizer skips: what is written on that line is not a comment, even
	-- when the interpreter and its arguments look like one.
	if len > 0 and bytes[pos] == 35 then
		while pos <= len and bytes[pos] ~= 10 do pos += 1 end
	end

	while pos <= len do
		local byteAt = bytes[pos]
		if byteAt == 45 and bytes[pos + 1] == 45 then
			-- A comment runs to the end of its line, or to the close of the long bracket it
			-- opened — `--[[@as Vec]]` is written inside an expression and ends where it says.
			local start = pos
			local _, stop = scanLongBracket(scanner, pos + 2)
			if stop then
				pos = stop + 1
			else
				local i = pos + 2
				while i <= len and bytes[i] ~= 10 do i += 1 end
				stop = i <= len and i - 1 or len
				pos = i <= len and i or len + 1
			end
			emit(scanner, KIND.comment, start, stop, nil)
		elseif byteAt == 34 or byteAt == 39 then
			-- A short string: what is inside it is text, and a `--` there is not a comment.
			local quote = byteAt
			pos = pos + 1
			while pos <= len do
				local inner = bytes[pos]
				if inner == 92 then
					pos = pos + 2
				elseif inner == quote then
					pos = pos + 1
					break
				else
					pos = pos + 1
				end
			end
		elseif byteAt == 91 then
			-- A long bracket that opens a string, which runs to its own close.
			local _, stop = scanLongBracket(scanner, pos)
			if stop then
				pos = stop + 1
			else
				pos = pos + 1
			end
		else
			pos = pos + 1
		end
	end

	return {
		arena = scanner.arena, texts = scanner.texts, count = scanner.count,
		kinds = scanner.kinds, starts = scanner.starts, stops = scanner.stops,
		problems = scanner.problems,
	}
end

return lexer
