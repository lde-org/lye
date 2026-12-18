--[[
	Blocks and control-flow statements: `if`, `while`, `repeat`, `for`, `do`, the statement
	dispatcher and the block loop with its error recovery.

	Declarations and assignment statements are in `lye-parser.declarations`.

	Nodes are integer ids in the parse tree; every list a statement owns is a slice the tree
	builds from a Lua list once, at emission.

	A token is its index in the lexer's flat arrays: `self.kinds[token]`, `self.starts[token]`
	and `self.stops[token]`. The parser asks a token several questions, and a struct reference
	per question is an allocation in the interpreter.

	Helpers are captured once and the block parser is a local: the grammar runs under the JIT,
	where a call the recorder can inline costs nothing and a metatable lookup per call does not.
]]

local tokens = require("lye-parser.tokens")
local build = require("lye-parser.build")
local expressions = require("lye-parser.expressions")
local declarations = require("lye-parser.declarations")
local ast = require("lye-parser.ast")
local lexer = require("lye-lexer")

local T = lexer.KIND
local AST = ast.KIND
local FLAG = ast.FLAG

--- The parser helpers, resolved once.
local emit, check, accept, advance = build.emit, tokens.check, tokens.accept, tokens.advance
local expect, lastStop = tokens.expect, tokens.lastStop
local isName, parseName, report, peekAt = tokens.isName, tokens.parseName, tokens.report,
	tokens.peekAt
local declare, declareAt = build.declare, build.declareAt
local activateDeclaration = build.activateDeclaration
local adopt, pushScope, popScope = build.adopt, build.pushScope, build.popScope

--- From the expression grammar, which loads before this module.
local parseExpression = expressions.parseExpression

--- From the declaration grammar, which loads before this module.
local parseLocal, parseConst = declarations.parseLocal, declarations.parseConst
local parseFunctionStatement = declarations.parseFunctionStatement
local parseReturn, parseExpressionStatement = declarations.parseReturn,
	declarations.parseExpressionStatement

--- Defined here; `parseBlock` is called by functions declared above it.
---@type fun(self: lye.parser.Parser): integer[]
local parseBlock

local statements = {}

--- Declare one name of a `for` control list. The names belong to the loop rather than to the
--- body, so they carry the loop qualifier; the list is built before the scope closes.
---@param self lye.parser.Parser
---@param names integer[]
---@param declarationsList integer[]
---@param name string
---@param token integer
local function declareControl(self, names, declarationsList, name, token)
	names[#names + 1] = self.tree:intern(name)
	declarationsList[#declarationsList + 1] = declare(self, name, "loop", token)
end

---@param self lye.parser.Parser
---@return integer
function statements.parseIf(self)
	local tree = self.tree
	local start = self.starts[self.index]
	expect(self, "if")
	local conditionIdx = parseExpression(self)
	expect(self, "then")
	local thenScope = pushScope(self, self.starts[self.index], conditionIdx)
	local thenBody = parseBlock(self)
	popScope(self, self.starts[self.index] - 1, "then")
	local thenStart, thenStop = tree:scopeStartAt(thenScope), tree:scopeStopAt(thenScope)

	local elseIfs = {}
	while check(self, "elseif") do
		local clauseStart = self.starts[self.index]
		self.index += 1
		local clauseIdx = parseExpression(self)
		expect(self, "then")
		local clauseScope = pushScope(self, self.starts[self.index], clauseIdx)
		local body = parseBlock(self)
		popScope(self, self.starts[self.index] - 1, "elseif")
		elseIfs[#elseIfs + 1] = tree:addElseIf(clauseIdx, tree:newSlice(body),
			tree:scopeStartAt(clauseScope), tree:scopeStopAt(clauseScope), clauseStart)
	end

	local elseBody, elseStart, elseStop
	if check(self, "else") then
		self.index += 1
		local elseScope = pushScope(self, self.starts[self.index])
		elseBody = parseBlock(self)
		popScope(self, self.starts[self.index] - 1, "else")
		elseStart, elseStop = tree:scopeStartAt(elseScope), tree:scopeStopAt(elseScope)
	end
	expect(self, "end")
	local index = emit(self, AST["if"], start, lastStop(self))
	tree:setCondition(index, conditionIdx)
	tree:setThenBody(index, thenBody)
	tree:setThenSpan(index, thenStart, thenStop)
	tree:setElseIfs(index, elseIfs)
	if elseBody then
		tree:setElseBody(index, elseBody)
		tree:setElseSpan(index, assert(elseStart), assert(elseStop))
	end
	return index
end

---@param self lye.parser.Parser
---@param start integer?
---@param conditionIdx integer?
---@return integer[] body
---@return integer bodyStart
---@return integer bodyStop
local function parseDoBlock(self, start, conditionIdx)
	local scopeStart = start or self.starts[self.index]
	expect(self, "do")
	local bodyStart = self.starts[self.index]
	pushScope(self, scopeStart, conditionIdx)
	local body = parseBlock(self)
	popScope(self, self.starts[self.index] - 1)
	local bodyStop = self.starts[self.index] - 1
	expect(self, "end")
	return body, bodyStart, bodyStop
end

---@param self lye.parser.Parser
---@return integer
function statements.parseWhile(self)
	local tree = self.tree
	local start = self.starts[self.index]
	expect(self, "while")
	local conditionIdx = parseExpression(self)
	local body, bodyStart, bodyStop = parseDoBlock(self, nil, conditionIdx)
	local index = emit(self, AST["while"], start, lastStop(self))
	tree:setCondition(index, conditionIdx)
	tree:setBodyStatements(index, body)
	tree:setBodySpan(index, bodyStart, bodyStop)
	return index
end

---@param self lye.parser.Parser
---@return integer
function statements.parseRepeat(self)
	local tree = self.tree
	local start = self.starts[self.index]
	expect(self, "repeat")
	local bodyStart = self.starts[self.index]
	local scope = pushScope(self, self.starts[self.index])
	local body = parseBlock(self)
	local bodyStop = self.starts[self.index] - 1
	-- The condition is parsed after the body, so the scope it guards takes it afterwards: the
	-- scope closes once the condition is read, so a local of the body still resolves there.
	expect(self, "until")
	local conditionIdx = parseExpression(self)
	popScope(self, bodyStop)
	tree:setScopeCondition(scope, conditionIdx)
	local index = emit(self, AST["repeat"], start, lastStop(self))
	tree:setCondition(index, conditionIdx)
	tree:setBodyStatements(index, body)
	tree:setBodySpan(index, bodyStart, bodyStop)
	return index
end

---@param self lye.parser.Parser
---@return integer
function statements.parseFor(self)
	local tree = self.tree
	local start = self.starts[self.index]
	expect(self, "for")
	-- The control names need a scope around the body, and the body opens one of its own. The
	-- marker tells a reader that this outer scope is not another indentation level.
	pushScope(self, self.starts[self.index], nil, true)

	-- The control variables belong to the loop rather than to the body, so they carry their own
	-- kind: a numeric `for` counts, and a generic one takes what its expressions yield.
	-- The names are visible in the body, not in the expressions that produce the values: `for i
	-- = i, n` reads the outer `i`. So they are activated after the control list is parsed.
	local names, controlDecls = {}, {}
	local name, token = parseName(self)
	if name and token then
		declareControl(self, names, controlDecls, name, token)
	end

	local values, isNumeric = {}, false
	local fromValue, toValue, stepValue
	if accept(self, "=") then
		isNumeric = true
		fromValue = parseExpression(self)
		expect(self, ",")
		toValue = parseExpression(self)
		if accept(self, ",") then stepValue = parseExpression(self) end
	else
		while accept(self, ",") do
			local extra, extraToken = parseName(self)
			if extra and extraToken then
				declareControl(self, names, controlDecls, extra, extraToken)
			end
		end
		expect(self, "in")
		repeat
			values[#values + 1] = parseExpression(self)
		until not accept(self, ",")
	end

	-- Pass the scope's own start: `parseDoBlock` would otherwise default to the current
	-- token, which by then is `do` at best and `end` if the body was empty.
	for at = 1, #controlDecls do
		activateDeclaration(self, controlDecls[at])
	end
	local doStart = self.starts[self.index]
	local body, bodyStart, bodyStop = parseDoBlock(self, doStart)
	popScope(self, lastStop(self))
	local forIdx = emit(self, AST.forLoop, start, lastStop(self))
	if isNumeric then tree:setFlag(forIdx, FLAG.NUMERIC) end
	if fromValue then tree:setFromValue(forIdx, fromValue) end
	if toValue then tree:setToValue(forIdx, toValue) end
	if stepValue then tree:setStepValue(forIdx, stepValue) end
	if #values > 0 then
		tree:setIteratorValues(forIdx, values)
		-- The expressions a generic `for` iterates over, so the loop's names can be typed from
		-- what the iterator yields.
		adopt(self, forIdx, values)
	end
	tree:setBodyStatements(forIdx, body)
	tree:setBodySpan(forIdx, bodyStart, bodyStop)
	tree:setControlDeclarations(forIdx, controlDecls)
	tree:setControlNames(forIdx, names)
	return forIdx
end

---@return boolean whether the token started a statement
---@return integer? index the statement's node, when it emitted one
---@param self lye.parser.Parser
function statements.parseStatement(self)
	local tree = self.tree
	-- The kind the last expression gave is read while a table is shaped, and a statement does not
	-- inherit it from the one before: `local t = { x = y }` asks what `y` is, not what the previous
	-- statement's last value was. Keeping it here is also what makes a parsed prefix and a resumed
	-- parse agree, since a resume starts with no such history.
	self.lastKind = nil
	-- The same for the declaration cursor: a `local` whose next token is not a name declares
	-- nothing, and reading the previous statement's cursor made it rewrite that statement's
	-- declaration — `local = 2` after `local a = 1` moved `a`'s initializer.
	self.lastDeclaration = nil
	local token = self.index
	local kind = self.kinds[token]
	-- Every problem reported from here until the statement is done belongs to it, even a problem
	-- an open argument list reports on the first token of the statement below. Only the outermost
	-- statement is recorded: a problem inside a block is still its top-level statement's, and that
	-- is the unit a resume keeps or re-reads.
	if self.depth == 0 then
		self.statementStart = self.starts[token]
		-- A resume keeps whole statements and re-reads the rest, so the pool sizes at a statement's
		-- first byte are the sizes the kept prefix ends with.
		tree:addPoolMark(self.statementStart)
	end
	-- The kind of the first token decides which words can matter, so a statement costs a handful
	-- of comparisons rather than every keyword the grammar knows.
	if kind == T.keyword then
		local text = self.texts[token]
		if text == "if" then return true, statements.parseIf(self) end
		if text == "while" then return true, statements.parseWhile(self) end
		if text == "repeat" then return true, statements.parseRepeat(self) end
		if text == "for" then return true, statements.parseFor(self) end
		if text == "do" then
			local start = self.starts[token]
			local body, bodyStart, bodyStop = parseDoBlock(self)
			local index = emit(self, AST.doBlock, start, lastStop(self))
			tree:setBodyStatements(index, body)
			tree:setBodySpan(index, bodyStart, bodyStop)
			return true, index
		end
		if text == "function" then return true, parseFunctionStatement(self) end
		if text == "local" then return true, parseLocal(self, self.starts[token]) end
		if text == "return" then return true, parseReturn(self) end
		if text == "const" then return true, parseConst(self, self.starts[token]) end
		if text == "break" or text == "continue" then
			self.index += 1
			local index = emit(self, AST.breakStmt, self.starts[token], self.stops[token])
			tree:setKeyword(index, text)
			return true, index
		end
		return false
	end

	if kind == T.name then
		local text = self.texts[token]
		-- A soft keyword starts a goto statement only when a name follows it.
		if text == "goto" and isName(self, peekAt(self, 2)) then
			local name = self.texts[peekAt(self, 2)]
			self.index += 1
			self.index += 1
			local index = emit(self, AST.gotoStmt, self.starts[token], lastStop(self))
			tree:setName(index, name --[[@as string ]])
			return true, index
		end
		return true, parseExpressionStatement(self)
	end

	if kind == T.symbol then
		local text = self.texts[token]
		-- A semicolon is a statement separator and may also stand alone.
		if text == ";" then
			self.index += 1
			return true
		end
		if text == "(" then
			return true, parseExpressionStatement(self)
		end
		return false
	end

	if kind == T.label then
		local text = self.texts[token] --[[@as string ]]
		self.index += 1
		local name = text:match("^::%s*([_%a][_%w]*)")
		local offset = name and text:find(name, 1, true)
		if name and offset then
			-- The name's bytes inside the label token: `:: name ::` writes whitespace around it.
			declareAt(self, name, "label", self.starts[token] + offset - 1,
				self.starts[token] + offset + #name - 2)
		end
		local index = emit(self, AST.label, self.starts[token], self.stops[token])
		if name then tree:setName(index, name) end
		return true, index
	end
	return false
end

---@param self lye.parser.Parser
---@return integer[] the statement nodes of the block, in source order
function parseBlock(self)
	local tree = self.tree
	local body = {}
	local kinds, texts = self.kinds, self.texts
	local marks = self.marks
	while true do
		-- Comments carry no syntax, but they do carry annotations, so they stay in the
		-- stream for other readers. `marks` names the token after them in one read: this loop
		-- is the parse's outermost, and a nested loop in it would end the trace that covers a
		-- whole statement. Skipping them here is also what keeps a comment before `end` from
		-- looking like trailing code.
		local index = marks[self.index]
		if index ~= self.index then self.index = index end
		-- The tokens that close a block, spelled out here: this is the question a statement
		-- loop asks once per iteration, and a helper call per statement is a third of its cost.
		local kind = kinds[index]
		local finished
		if kind == T.eof then
			finished = true
		elseif kind == T.keyword then
			local text = texts[index]
			finished = text == "end" or text == "else" or text == "elseif" or text == "until"
		end
		if finished then return body end

		local before = self.index
		local started, statementIdx = statements.parseStatement(self)
		if not started then
			if kinds[self.index] == T.eof then return body end
			report(self, self.index, "unexpected `" .. (texts[self.index] or "?") .. "`")
			advance(self)
		elseif statementIdx then
			tree:setFlag(statementIdx, FLAG.STATEMENT)
			body[#body + 1] = statementIdx
		end
		-- No progress means the recovery would loop forever.
		if self.index == before then advance(self) end
		-- At a top-level statement boundary the rest of the text may be the text the previous
		-- parse already described; carrying its rows avoids parsing the suffix again.
		if self.depth == 0 and self.resumeState ~= nil and self:trySpliceSuffix() then
			return body
		end
	end
end

statements.parseBlock = parseBlock
statements.parseDoBlock = parseDoBlock

return statements
