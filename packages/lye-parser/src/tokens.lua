--[[
	Token access for the parser: the cursor, the questions the grammar asks about the token at
	it, and diagnostics.

	A token is its index in the lexer's flat arrays, never a struct reference: `arena[index]` in
	the interpreter allocates a cdata reference, and the grammar reads a token several times.
]]

local Parser = require("lye-parser.parser")
local lexer = require("lye-lexer")

local T = lexer.KIND
local MAX_DIAGNOSTICS = Parser.MAX_DIAGNOSTICS

local tokens = {}

--- The token at the cursor. The scan always ends with an eof token and the cursor never steps
--- past it, so there is always one to answer with — an empty file peeks its eof.
---@return integer token index
---@param self lye.parser.Parser
function tokens.peek(self)
	return self.index
end

--- The byte the last token of a construct stops at. A comment is not part of the construct:
--- stepping over one leaves `index` past it, and a span that reached it would swallow the
--- comment written before the next statement. The previous content token is one lookup into the
--- marks `Parser.new` built, so a construct whose text ends in a comment costs the same as any
--- other and no loop is entered from a traced caller.
---@param self lye.parser.Parser
---@return integer
function tokens.lastStop(self)
	local index = self.index - 1
	if index <= 0 then return 0 end
	local at = self.marks[self.tokenCount + 1 + index]
	if at <= 0 then return 0 end
	return self.stops[at]
end

--- A token's text lives beside the arena, keyed by the token's own index, so a reader holding
--- a token needs nothing else.
---@param token integer
---@param self lye.parser.Parser
---@return string?
function tokens.text(self, token)
	return self.texts[token]
end

---@param token integer
---@param self lye.parser.Parser
---@return string
function tokens.variant(self, token)
	return lexer.variantOf(self.tokens.arena[token])
end

---@param ahead integer
---@param self lye.parser.Parser
---@return integer
function tokens.peekAt(self, ahead)
	local at = self.index + ahead - 1
	if at > self.tokenCount then at = self.tokenCount end
	return at
end

---@param self lye.parser.Parser
---@return integer the token stepped over
function tokens.advance(self)
	local index = self.index
	if self.kinds[index] ~= T.eof then self.index = index + 1 end
	return index
end

--- Whether the next token worth reading is `text`. A comment is not worth reading: it is content
--- the annotation pass wants, but it is written between any two tokens — `f(a --[[t]], b)` and
--- `if x --[[ why ]] then` are both ordinary — so asking what comes next means asking past them.
---
--- The scan is written out here rather than going through `peek` and `skipComments`: this is the
--- question the parser asks more than any other, once or twice per token, and the call is most
--- of what it costs.
---@param text string
---@return boolean
---@param self lye.parser.Parser
function tokens.check(self, text)
	local index = self.index
	local texts = self.texts
	-- The common answer is the token right here. A comment's text always starts with `--` and
	-- the eof token's is empty, so only a text match can mean the token itself.
	if texts[index] == text then return true end
	-- The token this one steps over to is itself when no comment is in between, which is the
	-- answer that leaves the cursor alone.
	local at = self.marks[index] --[[@as integer ]]
	if at == index then return false end
	self.index = at
	return self.kinds[at] ~= T.eof and texts[at] == text
end

---@return boolean
---@param text string
---@param self lye.parser.Parser
function tokens.accept(self, text)
	local index = self.index
	-- The common answer is the token right here, and comparing its text needs neither a kind
	-- read nor the comment walk. A comment's text always starts with `--`, and the eof token's
	-- is empty, so a text match cannot be either of them.
	local texts = self.texts
	if texts[index] == text then
		self.index = index + 1
		return true
	end
	local at = self.marks[index] --[[@as integer ]]
	if at ~= index then
		-- Comments stepped over are kept stepped over, as `skipComments` leaves them.
		self.index = at
		if texts[at] == text then
			self.index = at + 1
			return true
		end
	end
	return false
end

---@param self lye.parser.Parser
---@param token integer
---@param message string
---@return nil
function tokens.report(self, token, message)
	if #self.diagnostics >= MAX_DIAGNOSTICS then return end
	-- Which statement reported it, so a resume can tell a problem of the kept text from one the
	-- statement at the cut would report on its own.
	self.diagnostics[#self.diagnostics + 1] = {
		message = message, start = self.starts[token], stop = self.stops[token],
		statementStart = self.statementStart,
	}
end

---@return boolean
---@param text string
--- The token the parser found where it wanted another: its spelling, or the end of the file.
---@param self lye.parser.Parser
---@param index integer
---@return string
local function found(self, index)
	if self.kinds[index] == T.eof then return "end of file" end
	return "`" .. (self.texts[index] or "?") .. "`"
end

---@param self lye.parser.Parser
---@param text string
---@return boolean
function tokens.expect(self, text)
	local index = self.index
	-- The expected token is usually the one here; the fast path skips the call that would ask
	-- `accept`, which is the same question after a kind read and a comment walk.
	if self.texts[index] == text then
		self.index = index + 1
		return true
	end
	if tokens.accept(self, text) then return true end
	tokens.report(self, self.index, string.format("expected `%s`, found %s", text,
		found(self, self.index)))
	return false
end

--- A comment can sit anywhere a token can, including inside a table's field list, as LuaLS's
--- definitions write `---@type Proto[]` between two fields. Expressions and fields step over one;
--- annotations are read from their own offsets, so nothing depends on the parser stopping at them.
---@param self lye.parser.Parser
---@return nil
function tokens.skipComments(self)
	self.index = self.marks[self.index]
end

--- Whether a token is a name a reader may write. `const` and `continue` are words this parser
--- knows — a `const` parameter and a `continue` statement — but Lua has neither, so both are
--- ordinary identifiers wherever a name is wanted: `{ const = true }` is a table, and reading the
--- first field as something else left the rest of the table parsed as statements.
---
--- `goto` counts too, because LuaJIT keeps it a soft keyword: it only starts a statement when a
--- name follows, so anywhere a name is expected it is a name.
---@param token integer
---@param self lye.parser.Parser
---@return boolean
function tokens.isName(self, token)
	local kind = self.kinds[token]
	if kind == T.name then return true end
	if kind ~= T.keyword then return false end
	local text = self.texts[token]
	return text == "const" or text == "continue" or text == "goto"
end

---@param self lye.parser.Parser
---@return string?
---@return integer? token index
function tokens.parseName(self)
	local token = self.index
	local kind = self.kinds[token]
	-- The common case is a name token, answered without a second call.
	if kind == T.name then
		self.index = token + 1
		return self.texts[token], token
	end
	if kind == T.keyword then
		local text = self.texts[token]
		if text == "const" or text == "continue" or text == "goto" then
			self.index = token + 1
			return text, token
		end
	end
	tokens.report(self, token, "expected identifier, found " .. found(self, token))
	return nil, token
end

return tokens
