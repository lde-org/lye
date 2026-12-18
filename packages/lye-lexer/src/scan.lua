--[[
	The byte-level scanners for each kind of token: comments, strings, numbers, labels, operators
	and long brackets.

	Every question about a byte is a table lookup or a range compare, never a pattern match: the
	scanner runs once per byte of every file a check opens. Operators are keyed by their own bytes
	so the longest match is a handful of table lookups rather than a list of candidates.
]]

local token = require("lye-lexer.token")

local KIND = token.KIND
local emit, fail = token.emit, token.fail

--- Operators, in one list because the scanner does not try them one by one: each is stored in a
--- table keyed by its own bytes, and the longest match wins.
local OPERATORS = {
	"~>>=", "...", "..=", "::", "==", "~=", "!=", "<=", ">=", "<<=", ">>=",
	"<<", ">>", "~>>", "&&", "||", "+=", "-=", "*=", "/=", "%=", "^=", "|=",
	"&=", "?.", "??", "->", "..", "+", "-", "*", "/", "%", "^", "#", "&",
	"~", "|", "<", ">", "=", "?", ":", "(", ")", "{", "}", "[", "]", ";",
	",", ".", "!",
}

---@type table<integer, string>
local SYMBOL1, SYMBOL2, SYMBOL3, SYMBOL4 = {}, {}, {}, {}
--- The first bytes that can begin a three- or four-byte operator. Every other first byte has a
--- match of at most two bytes, so the deeper lookups are skipped for it.
local LONG_FIRST = {}
for _, symbol in ipairs(OPERATORS) do
	local length = #symbol
	local code = 0
	for at = 1, length do code = code * 256 + symbol:byte(at) end
	if length == 1 then
		SYMBOL1[code] = symbol
	elseif length == 2 then
		SYMBOL2[code] = symbol
	elseif length == 3 then
		SYMBOL3[code] = symbol
		LONG_FIRST[symbol:byte(1)] = true
	else
		SYMBOL4[code] = symbol
		LONG_FIRST[symbol:byte(1)] = true
	end
end

--- The bytes the scanner steps over between tokens.
local SPACE = {}
for _, byte in ipairs({ 32, 9, 10, 13, 11, 12 }) do SPACE[byte] = true end

---@param self lye.lexer.Lexer
---@param quote integer
---@param start integer
local function scanString(self, quote, start)
	local bytes, len = self.bytes, #self.source
	local escapes, i, newline = 0, start + 1, nil
	while true do
		if i > len then
			-- Nothing closes it, so the string is still being typed. The token ends with its own
			-- line and the writer keeps the rest of the file as code, which is what an editor
			-- needs while a quote is open. A string that really does span lines has its close
			-- somewhere and never reaches this.
			local resume = newline or (len + 1)
			local stop = resume - 1
			fail(self, start, stop, "unterminated string")
			emit(self, KIND.string, start, stop, escapes)
			return resume
		end
		local byteAt = bytes[i]
		if byteAt == quote then
			emit(self, KIND.string, start, i, escapes)
			return i + 1
		end
		-- Remembered rather than acted on: a newline inside a short string is legal Lua, and
		-- only a string nothing closes is cut at one.
		if byteAt == 10 and not newline then newline = i end
		if byteAt == 92 then
			escapes += 1
			i += 2
		else
			i += 1
		end
	end
end

--- Find the close of a long bracket opened at `start`, whose level is `level`.
---@param bytes ffi.ptr<ffi.uint8_t>
---@param from integer first byte after the opening bracket
---@param level integer number of `=` between the brackets
---@param len integer
---@return integer? closeAt the offset of the closing `]`
local function findBracketClose(bytes, from, level, len)
	local i = from
	while i <= len do
		if bytes[i] == 93 then
			local at = i + 1
			local equals = 0
			while equals < level and bytes[at] == 61 do
				equals += 1
				at += 1
			end
			if equals == level and bytes[at] == 93 then return i end
			i = at
		else
			i += 1
		end
	end
	return nil
end

---@param self lye.lexer.Lexer
---@param start integer offset of the opening `[`
---@param unfinished string? problem text when no close exists; the LuaJIT wording differs
---@return integer? level the level when this opens a long bracket
---@return integer? stop the closing bracket when it has one
local function scanLongBracket(self, start, unfinished)
	local bytes, len = self.bytes, #self.source
	if bytes[start] ~= 91 then return nil end
	local at = start + 1
	while bytes[at] == 61 do at += 1 end
	if bytes[at] ~= 91 then return nil end
	local level = at - start - 1
	local closeAt = findBracketClose(bytes, at + 1, level, len)
	if not closeAt then
		fail(self, start, len, unfinished or "unterminated long string or comment")
		return level, len
	end
	return level, closeAt + level + 1
end

---@param self lye.lexer.Lexer
---@param start integer offset of the first `-`
local function scanComment(self, start)
	local bytes, len = self.bytes, #self.source
	-- A `--[[` that never closes is an unfinished *comment*: that is what LuaJIT rejects, and
	-- `--[[@as T]` with one `]` is exactly that, not a line comment.
	local _, stop = scanLongBracket(self, start + 2, "unterminated long string or comment")
	if stop then
		emit(self, KIND.comment, start, stop, nil)
		return stop + 1
	end
	local i = start + 2
	while i <= len and bytes[i] ~= 10 do i += 1 end
	if i <= len then
		emit(self, KIND.comment, start, i - 1, nil)
		return i
	end
	emit(self, KIND.comment, start, len, nil)
	return len + 1
end

---@param byteAt integer
local function isDigit(byteAt)
	return byteAt >= 48 and byteAt <= 57
end

---@param byteAt integer
local function isHexDigit(byteAt)
	return (byteAt >= 48 and byteAt <= 57) or (byteAt >= 97 and byteAt <= 102)
		or (byteAt >= 65 and byteAt <= 70)
end

--- Numbers are scanned byte by byte. Reading the rest of the file into a string to match a
--- pattern against it copied the document once per number, which is quadratic in the file's
--- size and allocates on every token.
---@param self lye.lexer.Lexer
---@param start integer
local function scanNumber(self, start)
	local source, len = self.source, #self.source
	local bytes = self.bytes
	local i = start
	local value, hasDigits = 0, false

	local isHex, isBinary = false, false
	if bytes[i] == 48 then
		local mark = bytes[i + 1]
		if mark == 120 or mark == 88 then
			isHex = true
			i += 2
		elseif mark == 98 or mark == 66 then
			isBinary = true
			i += 2
		end
	end

	local isFloat = false
	while i <= len do
		local byteAt = bytes[i]
		if byteAt == 95 then
			i += 1
		elseif isHex and isHexDigit(byteAt) then
			-- Letters are case-folded with an or, not a mask: masking 0x20 off 'f' gives 70.
			local digit = byteAt <= 57 and byteAt - 48 or (byteAt | 0x20) - 87
			value = value * 16 + digit
			hasDigits = true
			i += 1
		elseif not isHex and not isBinary and isDigit(byteAt) then
			value = value * 10 + (byteAt - 48)
			hasDigits = true
			i += 1
		elseif isBinary and (byteAt == 48 or byteAt == 49) then
			value = value * 2 + (byteAt - 48)
			hasDigits = true
			i += 1
		else
			break
		end
	end

	if not isBinary then
		local dot = bytes[i]
		if dot == 46 then
			isFloat = true
			i += 1
			while i <= len do
				local byteAt = bytes[i]
				if byteAt == 95 then
					i += 1
				elseif isHex and isHexDigit(byteAt) or not isHex and isDigit(byteAt) then
					hasDigits = true
					i += 1
				else
					break
				end
			end
		end
		local mark = bytes[i]
		if (isHex and (mark == 112 or mark == 80)) or (not isHex and (mark == 101 or mark == 69)) then
			isFloat = true
			i += 1
			local sign = bytes[i]
			if sign == 43 or sign == 45 then i += 1 end
			local hasExponent = false
			while isDigit(bytes[i]) or bytes[i] == 95 do
				if isDigit(bytes[i]) then hasExponent = true end
				i += 1
			end
			if not hasExponent then fail(self, start, i - 1, "malformed number") end
		end
	end

	if not hasDigits then fail(self, start, i - 1, "malformed number") end
	local stop = i - 1

	-- Only the suffixes LuaJIT reads: `LL`, `ULL` and the imaginary `i`. Matching every letter
	-- aloud swallowed the start of an identifier written after a number (`1local` became `1l`
	-- and `ocal`) and typed the number as cdata.
	local first = bytes[i]
	local suffixLength = 0
	if first == 117 or first == 85 then
		local second = bytes[i + 1] | 0x20
		if second == 108 and (bytes[i + 2] | 0x20) == 108 then suffixLength = 3 end
	elseif first == 108 or first == 76 then
		if (bytes[i + 1] | 0x20) == 108 then suffixLength = 2 end
	elseif first == 105 or first == 73 then
		suffixLength = 1
	end
	if suffixLength > 0 then
		-- A cdata literal's value is not a Lua number, so only the span is recorded.
		i = i + suffixLength
		stop = i - 1
	end

	local text = source:sub(start, stop)
	-- A binary literal's value came from the scan, and a float or a cdata suffix needs the
	-- engine to read it, since neither is an integer the scan could accumulate.
	if (isFloat or suffixLength > 0) and not isBinary then
		local cleaned = text
		if text:find("_", 1, true) then cleaned = text:gsub("_", "") end
		value = tonumber(cleaned)
	end
	-- A cdata literal's value is not a number, and `suffix and nil or value` always yields
	-- the value, so the two cases are stated rather than folded.
	local extra = value
	if suffixLength > 0 then extra = nil end
	emit(self, KIND.number, start, stop, extra, text)
	return i
end

---@param self lye.lexer.Lexer
---@param start integer
local function scanLabel(self, start)
	local source = self.source
	local name = source:match("^::%s*([_%a][_%w]*)", start)
	if not name then return nil end

	-- Whitespace is allowed on either side of the name, so the close is found from the
	-- end of the name rather than from a fixed offset.
	local closeAt = source:find("::", start + 2 + #name, true)
	if not closeAt then
		fail(self, start, #source, "unterminated label")
		return nil
	end

	emit(self, KIND.label, start, closeAt + 1, nil)
	return closeAt + 2
end

---@param self lye.lexer.Lexer
---@param start integer
local function scanSymbol(self, start)
	local bytes, len = self.bytes, #self.source
	local first = bytes[start]
	local text = SYMBOL1[first]
	if not text then return nil end
	local second = bytes[start + 1]
	local two = SYMBOL2[first * 256 + second]
	if two then text = two end
	if LONG_FIRST[first] then
		-- A Lua string has one terminating NUL and no promise about the bytes after it, so the
		-- deeper bytes are read only while they are part of the text.
		local third = start + 2 <= len and bytes[start + 2] or 0
		local code = (first * 256 + second) * 256 + third
		local three = SYMBOL3[code]
		if three then
			text = three
			local fourth = start + 3 <= len and bytes[start + 3] or 0
			local four = SYMBOL4[code * 256 + fourth]
			if four then text = four end
		end
	end
	emit(self, KIND.symbol, start, start + #text - 1, nil, text)
	return start + #text
end

return {
	SPACE = SPACE,
	comment = scanComment,
	string = scanString,
	number = scanNumber,
	label = scanLabel,
	symbol = scanSymbol,
	longBracket = scanLongBracket,
}
