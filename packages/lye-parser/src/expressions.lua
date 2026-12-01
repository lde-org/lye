--[[
	Expression grammar: precedence climbing and the unary operators on top of the prefix parser.

	Every child is an integer node id in the tree. The slots a kind uses are documented on the
	setters in `lye-parser.ast`.

	A token is its index in the lexer's flat arrays: `self.kinds[token]`, `self.starts[token]`
	and `self.stops[token]`. The arena's struct rows are for consumers; indexing one in the
	interpreter allocates a reference, which a parser that reads a token five times cannot pay.

	The parser's helpers are captured once, so a call is a local call rather than a lookup
	through the instance's metatable. The grammar is interpreted by LuaJIT on purpose: its
	mutual recursion makes traces run to the recorder's limits, so the recursive functions are
	`jit.off` in `lye-parser` and only the leaf helpers compile.

	The prefix/suffix grammar is in `lye-parser.prefix` and function bodies are in
	`lye-parser.functions`; both are handed this module's expression entry point once.
]]

local Parser = require("lye-parser.parser")
local tokens = require("lye-parser.tokens")
local build = require("lye-parser.build")
local ast = require("lye-parser.ast")
local lexer = require("lye-lexer")
local textOf = require("lye-parser.text")
local prefix = require("lye-parser.prefix")
local functions = require("lye-parser.functions")

local T = lexer.KIND
local AST = ast.KIND
local FLAG = ast.FLAG

--- Resolved once: the operator tables never change after the parser module loads, and reading
--- `Parser.BINARY_LEVEL` per operand is two table lookups where one will do.
local BINARY_LEVEL = Parser.BINARY_LEVEL

--- The grammar functions that are still being defined when an earlier one mentions them. A
--- forward local lets a call be one local call instead of a metatable lookup and a call.
---@type fun(self: lye.parser.Parser, allowTernaryColon?: boolean): integer
local parseExpression
---@type fun(self: lye.parser.Parser, minPrecedence: integer, allowTernaryColon?: boolean): integer
local parseBinary
---@type fun(self: lye.parser.Parser, allowTernaryColon?: boolean): integer
local parsePrefix
---@type fun(self: lye.parser.Parser): integer
local parseTable
---@type fun(self: lye.parser.Parser, start: integer, isMethod: boolean, name: string?, isLocal: boolean?, generics: string?, isStatementForm: boolean?): integer
local parseFunctionBody

--- The helpers on the parser, resolved once. The grammar asks these several times per token,
--- and `self:accept(...)` is a table lookup through the metatable before it is a call.
local emit, check, accept = build.emit, tokens.check, tokens.accept
local skipComments, expect, lastStop = tokens.skipComments, tokens.expect, tokens.lastStop
local parseName = tokens.parseName
local pushScope, popScope = build.pushScope, build.popScope
local declare, declareAt = build.declare, build.declareAt

---@param self lye.parser.Parser
---@param allowTernaryColon boolean?
---@return integer
local function parsePrimary(self, allowTernaryColon)
	local tree = self.tree
	local token = self.index
	local kind = self.kinds[token]

	-- A name is an expression on its own and the commonest one there is, so it is answered
	-- before the token's text is read: the rest of the questions are about what a token spells.
	if kind == T.name then return parsePrefix(self, allowTernaryColon) end
	local text = self.texts[token]

	if kind == T.keyword then
		if text == "function" then
			local start = self.starts[token]
			self.index += 1
			return parseFunctionBody(self, start, false)
		end
		if text == "nil" or text == "true" or text == "false" then
			self.index += 1
			local index = emit(self, AST.literal, self.starts[token], self.stops[token])
			tree:setText(index, text)
			-- The literal itself is the kind: nil and true are different types.
			self.lastKind = text
			return index
		end
	end

	-- A complete parameter list here is `|a, b| -> expr`, or `|| -> expr` for one that takes
	-- nothing — the two bars are one token when there is nothing between them. `x -> e` is
	-- recognised once the left operand has been parsed.
	if text == "|" or text == "||" then
		local start = self.starts[token]
		local takesNothing = text == "||"
		self.index += 1
		pushScope(self, start)
		local params = {}
		local kinds = self.kinds
		if not takesNothing then
			while true do
				-- A comment may precede a parameter name, which is read without skipping.
				if kinds[self.index] == T.comment then skipComments(self) end
				if check(self, "|") or kinds[self.index] == T.eof then break end
				local nameText, nameToken = parseName(self)
				if nameText and nameToken then
					params[#params + 1] = declare(self, nameText, "param", nameToken)
				end
				if not accept(self, ",") then break end
			end
			expect(self, "|")
		end
		expect(self, "->")
		-- The expression is the body, and what an arrow returns.
		local bodyIdx = parseExpression(self)
		popScope(self, lastStop(self))
		-- The body is passed as the emitted node's child, so the parent link is written at
		-- emission: an expression there is the function's result, not a statement of the block.
		local index = emit(self, AST["function"], start, lastStop(self), bodyIdx)
		tree:setFlag(index, FLAG.FUNCTION)
		tree:setFlag(index, FLAG.ARROW)
		tree:setBody(index, bodyIdx)
		tree:setParameters(index, params)
		self.lastKind = "function"
		return index
	end

	if text == "{" then return parseTable(self) end

	if kind == T.number or kind == T.string then
		self.index += 1
		-- A literal is the value it spells, which is what lets `local n = 2149` be 2149 rather
		-- than the whole of `number`, and `5 + 6912` be worked out where it is written.
		if kind == T.string then
			local index = emit(self, AST.string, self.starts[token], self.stops[token])
			tree:setStringValue(index, textOf(text))
			self.lastKind = "string"
			return index
		end
		local index = emit(self, AST.number, self.starts[token], self.stops[token])
		tree:setNumber(index, text, tonumber(text))
		self.lastKind = "number"
		return index
	end

	if text == "..." then
		self.index += 1
		local index = emit(self, AST.literal, self.starts[token], self.stops[token])
		tree:setText(index, text)
		self.lastKind = text
		return index
	end

	return parsePrefix(self, allowTernaryColon)
end

---@param self lye.parser.Parser
---@param allowTernaryColon boolean?
---@return integer
local function parseUnary(self, allowTernaryColon)
	local tree = self.tree
	local token = self.index
	local kind = self.kinds[token]
	-- The unary operators are three symbols and the word `not`, and asking a token's text five
	-- times per operand is most of what this function does. The kind prunes it to one question.
	local symbol
	if kind == T.symbol then
		local text = self.texts[token]
		if text == "-" or text == "#" or text == "~" or text == "!" then symbol = text end
	elseif kind == T.keyword and self.texts[token] == "not" then
		symbol = "not"
	end
	if symbol then
		local startOffset = self.starts[token]
		self.index += 1
		-- A comment may precede the operand, which is read without skipping.
		if self.kinds[self.index] == T.comment then skipComments(self) end
		local operandIdx = parseUnary(self, allowTernaryColon)
		local index = emit(self, AST.unary, startOffset, tree:stop(operandIdx), operandIdx)
		tree:setOp(index, symbol)
		tree:setOperand(index, operandIdx)
		return index
	end

	local idx = parsePrimary(self, allowTernaryColon)
	-- `->` is almost never there. Asking the text directly skips the helper call; a comment
	-- before the arrow is the only case that needs the helper's comment walk.
	local arrowAt = self.index
	local isArrow = self.texts[arrowAt] == "->"
	if not isArrow and self.kinds[arrowAt] == T.comment then isArrow = check(self, "->") end
	if isArrow then
		local startOffset = tree:start(idx)
		self.index += 1
		-- `x -> e` names its one parameter on the left of the arrow. That name was read as an
		-- expression, so it has to be declared as the parameter here: without it every use inside
		-- the body is an undefined global, and the argument a caller passes is never bound.
		local params = {}
		local written
		if tree:kind(idx) == AST.prefix then written = tree:callee(idx) end
		if written then
			pushScope(self, startOffset)
			params[1] = declareAt(self, written, "param", tree:start(idx), tree:stop(idx))
		end
		local bodyIdx = parseBinary(self, 1, allowTernaryColon)
		if written then popScope(self, tree:stop(bodyIdx)) end
		-- A bare arrow's body is not re-parented: the old emission passed a list where the child
		-- id belonged, so `x -> e` leaves `e` parentless until the chunk adopts it. The field
		-- form `|a| -> e` does parent its body, and that difference is what callers see.
		idx = emit(self, AST["function"], startOffset, tree:stop(bodyIdx))
		tree:setFlag(idx, FLAG.FUNCTION)
		tree:setFlag(idx, FLAG.ARROW)
		tree:setFlag(idx, FLAG.BARE_ARROW)
		tree:setBody(idx, bodyIdx)
		tree:setParameters(idx, params)
		-- Set last, since parsing the body overwrites it.
		self.lastKind = "function"
	end
	return idx
end

--- `allowTernaryColon` is false inside a ternary's middle branch, where a `:` closes the
--- branch rather than starting a method call. The engine threads the same flag, and
--- without it `a ? b : c` reads the `:` as a method call.
--- Operands are node ids. A span comes from the node an id names, never from the id itself,
--- which is why every name here says which it holds.
---@param self lye.parser.Parser
---@param minPrecedence integer
---@param allowTernaryColon boolean?
---@return integer
function parseBinary(self, minPrecedence, allowTernaryColon)
	local tree = self.tree
	-- An expression never begins at a comment, which can appear before one.
	if self.kinds[self.index] == T.comment then skipComments(self) end
	local leftIdx = parseUnary(self, allowTernaryColon)
	local startOffset = tree:start(leftIdx)
	local texts = self.texts
	local kinds = self.kinds

	while true do
		local token = self.index
		-- A comment can sit before an operator, and the operator is read here.
		if kinds[token] == T.comment then
			skipComments(self)
			token = self.index
		end
		local text = texts[token]

		if text == "?" then
			if minPrecedence > 1 then break end
			self.index += 1
			-- The middle branch is parsed with the colon disabled, so a `:` there closes the
			-- ternary instead of starting a method call.
			local thenIdx = parseExpression(self, false)
			expect(self, ":")
			local elseIdx = parseExpression(self, allowTernaryColon)
			local ternary = emit(self, AST.ternary, startOffset, lastStop(self),
				leftIdx, thenIdx, elseIdx)
			tree:setLeft(ternary, leftIdx)
			tree:setRight(ternary, thenIdx)
			tree:setAlternative(ternary, elseIdx)
			leftIdx = ternary
			self.lastKind = "ternary"
		else
			local level = BINARY_LEVEL[text]
			if not level or level < minPrecedence then break end

			self.index += 1
			local isRight = text == "^" or text == "??"
			local rightIdx = parseBinary(self, isRight and level or (level + 1), allowTernaryColon)
			local stopOffset = tree:stop(rightIdx)
			local binary = emit(self, AST.binary, startOffset, stopOffset, leftIdx, rightIdx)
			tree:setOp(binary, text)
			tree:setLeft(binary, leftIdx)
			tree:setRight(binary, rightIdx)
			leftIdx = binary
			self.lastKind = "binary"
		end
	end
	return leftIdx
end

--- The single expression entry point, as a local for the grammar's own calls.
---@param self lye.parser.Parser
---@param allowTernaryColon boolean? absent is the form that allows one
---@return integer
parseExpression = function(self, allowTernaryColon)
	return parseBinary(self, 1, allowTernaryColon ~= false)
end

-- The two sub-grammars call back into this module's entry point; they are built once, after
-- the entry point exists, so their calls stay upvalue reads.
local prefixFunctions = prefix.new(parseExpression)
parsePrefix = prefixFunctions.parsePrefix
parseTable = prefixFunctions.parseTable
local bodyFunctions = functions.new(parseExpression)
parseFunctionBody = bodyFunctions.parseFunctionBody

Parser.parsePrefix = parsePrefix
Parser.parseArguments = prefixFunctions.parseArguments
Parser.parseTable = prefixFunctions.parseTable
Parser.parseFunctionBody = parseFunctionBody
Parser.skipInlineType = bodyFunctions.skipInlineType
Parser.skipGenerics = bodyFunctions.skipGenerics
Parser.parsePrimary = parsePrimary
Parser.parseUnary = parseUnary
Parser.parseBinary = parseBinary

return {
	parseExpression = parseExpression,
	parsePrefix = parsePrefix,
	parseArguments = prefixFunctions.parseArguments,
	parseTable = prefixFunctions.parseTable,
	parseFunctionBody = parseFunctionBody,
	skipInlineType = bodyFunctions.skipInlineType,
	skipGenerics = bodyFunctions.skipGenerics,
	parsePrimary = parsePrimary,
	parseUnary = parseUnary,
	parseBinary = parseBinary,
}
