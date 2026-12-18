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

--- Carry the old token suffix when the re-read text reaches a token the old scan already has.
--- The scan is deterministic from a boundary, so the first token whose kind, text and shifted
--- span agree is the point where the two streams are the same again. Everything after it is
--- copied with the edit's byte delta; only the tokens between the cut and that point are new.
---@param self lye.lexer.Lexer
---@param total integer
local function ensureTokenCapacity(self, total)
	if total <= self.capacity then return end
	local capacity = self.capacity
	while capacity < total do capacity *= 2 end
	local arena = ffi.new("lye_token[?]", capacity + 1)
	local kinds = ffi.new("int32_t[?]", capacity + 1)
	local starts = ffi.new("int32_t[?]", capacity + 1)
	local stops = ffi.new("int32_t[?]", capacity + 1)
	ffi.copy(arena, self.arena, (self.count + 1) * ffi.sizeof("lye_token"))
	ffi.copy(kinds, self.kinds, (self.count + 1) * 4)
	ffi.copy(starts, self.starts, (self.count + 1) * 4)
	ffi.copy(stops, self.stops, (self.count + 1) * 4)
	self.arena, self.kinds, self.starts, self.stops = arena, kinds, starts, stops
	self.words = ffi.cast("int32_t*", arena)
	self.doubles = ffi.cast("double*", arena)
	self.capacity = capacity
end

---@param self lye.lexer.Lexer
---@return boolean
local function tryResume(self)
	local prefix = self.resumePrefix
	if prefix == nil or #self.problems > self.resumeProblemCount then return false end
	-- A stale problem on the carried suffix would have to be shifted and revalidated; rescanning
	-- the suffix is cheaper than trusting a diagnostic span from an earlier generation.
	for _, problem in ipairs(prefix.problems or {}) do
		if problem.start >= self.resumeFrom then return false end
	end
	local oldIndex = assert(self.resumeOld)
	local oldCount = prefix.count
	local delta = assert(self.resumeDelta)
	local count = self.count
	local start = self.starts[count]
	local oldStarts = prefix.starts
	while oldIndex <= oldCount and oldStarts[oldIndex] + delta < start do oldIndex += 1 end
	self.resumeOld = oldIndex
	if oldIndex > oldCount or oldStarts[oldIndex] + delta ~= start then return false end
	if prefix.kinds[oldIndex] ~= self.kinds[count] or prefix.texts[oldIndex] ~= self.texts[count] then
		return false
	end
	-- Token texts are the old scan's own slices. They can be stale when the tree being resumed was
	-- itself resumed, so compare every carried row with the bytes this source has at its shifted
	-- span before trusting the rest of the suffix.
	local source = self.source
	local newFirst = oldStarts[oldIndex] + delta
	local oldSource = prefix.source
	if oldSource ~= nil then
		local oldFirst = oldStarts[oldIndex]
		if #source - newFirst ~= #oldSource - oldFirst
			or source:sub(newFirst) ~= oldSource:sub(oldFirst) then
			self.resumeOld = oldIndex + 1
			return false
		end
	else
		local oldStops = prefix.stops
		local oldTexts = prefix.texts
		for offset = 0, oldCount - oldIndex do
			local old = oldIndex + offset
			local first, last = oldStarts[old] + delta, oldStops[old] + delta
			if first < 1 or last > #source or source:sub(first, last) ~= oldTexts[old] then
				self.resumeOld = oldIndex + 1
				return false
			end
		end
	end
	-- Drop the just-scanned duplicate and copy the old suffix in its place.
	local kept = count - 1
	local moved = oldCount - oldIndex + 1
	local total = kept + moved
	ensureTokenCapacity(self, total)
	local at = kept + 1
	local arena = self.arena
	ffi.copy(arena + at, prefix.arena + oldIndex, moved * ffi.sizeof("lye_token"))
	ffi.copy(self.kinds + at, prefix.kinds + oldIndex, moved * 4)
	ffi.copy(self.starts + at, prefix.starts + oldIndex, moved * 4)
	ffi.copy(self.stops + at, prefix.stops + oldIndex, moved * 4)
	for index = at, total do
		self.starts[index] += delta
		self.stops[index] += delta
		local row = arena[index]
		row.index = index
		row.start = self.starts[index]
		row.stop = self.stops[index]
	end
	table.move(prefix.texts, oldIndex, oldCount, at, self.texts)
	self.count = total
	self.pos = #self.source + 1
	self.resumePrefix = nil
	self.resumed = true
	return true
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
		-- The most common token is a name, so the name test comes first and the rest of the
		-- dispatch only runs for the other kinds. Its letters are case-folded with an or rather
		-- than compared twice, and this loop asks the question once per byte of the file.
		local folded = byteAt | 0x20
		if (folded >= 97 and folded <= 122) or byteAt == 95 then
			-- The name's bytes are walked here rather than in a helper: a call per byte keeps the
			-- scan out of a single trace, and this is the tokenizer's hot path. A byte that
			-- cannot continue a name ends it, and the terminator after the last byte is one.
			local start = pos
			pos += 1
			while true do
				local byte = bytes[pos]
				local lower = byte | 0x20
				if (lower >= 97 and lower <= 122) or byte == 95 or (byte >= 48 and byte <= 57) then
					pos += 1
				else
					break
				end
			end
			local stop = pos - 1
			local word = source:sub(start, stop)
			emit(self, KEYWORDS[word] and KIND.keyword or KIND.name, start, stop, nil, word)
		elseif byteAt == 32 or (byteAt >= 9 and byteAt <= 13) then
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
					fail(self, pos, pos, "unexpected `:`")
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
					fail(self, pos, pos, "unexpected `[`")
					pos += 1
				end
			end
		elseif byteAt == 34 or byteAt == 39 then
			pos = scanString(self, byteAt, pos)
		elseif byteAt >= 48 and byteAt <= 57 then
			pos = scanNumber(self, pos)
		elseif byteAt == 46 and bytes[pos + 1] >= 48 and bytes[pos + 1] <= 57 then
			pos = scanNumber(self, pos)
		else
			local symbol = scanSymbol(self, pos)
			if symbol then
				pos = symbol
			else
				fail(self, pos, pos, string.format("invalid byte 0x%02x in source", byteAt))
				pos += 1
			end
		end
		self.pos = pos
		if self.resumePrefix ~= nil and tryResume(self) then break end
	end

	if self.resumed then
		return {
			arena = self.arena, texts = self.texts, count = self.count,
			kinds = self.kinds, starts = self.starts, stops = self.stops,
			problems = self.problems, source = source,
		}
	end
	emit(self, KIND.eof, len + 1, len, nil, "")
	return {
		arena = self.arena, texts = self.texts, count = self.count,
		kinds = self.kinds, starts = self.starts, stops = self.stops,
		problems = self.problems, source = source,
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
	-- The kept tokens are copied in below, so the arena only has to hold the prefix plus what
	-- the re-read text can scan to; sizing it from the whole source would reserve that again for
	-- text this scan has already been handed. A short new source says little about how many
	-- tokens came before the change, hence `keep` in the maximum.
	local estimate = math.floor((#source - from + 1) / 5) + 8
	local needed = keep + estimate
	-- A resumed scan allocates its own arrays. The prefix's arrays belong to a tree a reader may
	-- still hold, so writing into them would corrupt a live token stream; a fresh allocation is
	-- the only ownership proof that does not depend on generation parity.
	-- Without the test setup or the guard, the arrays come from the C heap unzeroed: the prefix
	-- copy above fills the kept rows and the scan fills the rest.
	local self = Lexer.new(source, needed, package.loaded["lye-lexer.testing.setup"] == nil)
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
	-- The kept texts move over in one C call; a loop over them was a table write per token.
	if keep > 0 then table.move(prefix.texts, 1, keep, 1, self.texts) end
	self.count = keep
	local problems = {}
	for _, problem in ipairs(prefix.problems or {}) do
		if problem.start < from then problems[#problems + 1] = problem end
	end
	self.problems = problems
	self.pos = from
	self.resumePrefix = prefix
	self.resumeOld = keep + 1
	self.resumeFrom = from
	local oldLength = prefix.source and #prefix.source or 0
	if oldLength == 0 and prefix.count > 0 then oldLength = prefix.stops[prefix.count] or 0 end
	self.resumeDelta = #source - oldLength
	self.resumeProblemCount = #problems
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
			local _, stop = scanLongBracket(scanner, pos + 2, "unterminated long string or comment")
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
		problems = scanner.problems, source = source,
	}
end

return lexer
