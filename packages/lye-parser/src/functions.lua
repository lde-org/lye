--[[
	Function bodies and the types a definition file writes inline: parameters, return types,
	generic lists and variadic element types.

	`new(parseExpression)` returns the body reader. The expression entry point is a parameter
	because a default value is an expression and precedence climbing calls back into these
	functions; handing it in once keeps the cross-module call an upvalue read.
]]

local tokens = require("lye-parser.tokens")
local build = require("lye-parser.build")
local ast = require("lye-parser.ast")
local lexer = require("lye-lexer")

local T = lexer.KIND
local AST = ast.KIND
local FLAG = ast.FLAG

--- Whether a token can be part of a type written inline, the way a definition file writes
--- `n: number`. Types hold no statement, so the reader only has to know where one ends.
---@param self lye.parser.Parser
---@param token integer
local function isTypeToken(self, token)
	local kind = self.kinds[token]
	if kind == T.name or kind == T.number or kind == T.string then return true end
	local text = self.texts[token]
	if kind == T.keyword then
		return text == "nil" or text == "true" or text == "false" or text == "function"
			or text == "table"
	end
	return text == "|" or text == "." or text == "?" or text == "*" or text == "[" or text == "]"
		or text == "<" or text == ">" or text == "(" or text == ")" or text == "{" or text == "}"
		or text == ":" or text == "," or text == "-" or text == "..." or text == "fun"
end

--- Read a type written inline in a definition file — `n: number` — and give back its text. The
--- tokens are consumed, so what the caller sees next is what follows the type.
---@param self lye.parser.Parser
---@return string? text
---@return integer? from where the type starts, for a reader that colours it
---@return integer? to where it ends
local function skipInlineType(self)
	local depth, arrow = 0, false
	---@type integer?
	local from
	---@type integer?
	local to
	local kinds, texts, starts, stops = self.kinds, self.texts, self.starts, self.stops
	while true do
		local token = self.index
		if kinds[token] == T.eof then break end
		local text = texts[token]
		if text == "(" or text == "{" or text == "[" or text == "<" then
			depth = depth + 1
		elseif text == ")" or text == "}" or text == "]" then
			if depth == 0 then break end
			depth = depth - 1
		elseif text == ">" then
			-- `->` is the arrow a function type is written with, not the end of a parameter list.
			if depth == 0 and not arrow then break end
			if depth > 0 then depth = depth - 1 end
		elseif depth == 0
			and (text == "," or text == "=" or text == "end" or text == "do") then
			-- A function type's return list starts after `):`/`) ->`; its commas separate
			-- results, not the next declaration, and run to the enclosing delimiter.
			local written = from and self.source:sub(from, starts[token] - 1) or ""
			local functionType = written:match("^%s*fn?%s*") ~= nil
			local returnsList = functionType
				and (written:find("%)%s*:") ~= nil or written:find("%)%s*%-%>") ~= nil)
			if text ~= "," or not returnsList then break end
		elseif not isTypeToken(self, token) then
			break
		end
		arrow = text == "-"
		if not from then from = starts[token] end
		to = stops[token]
		self.index += 1
	end
	if not from then return nil end
	return self.source:sub(from, to), from, to
end

--- Read the `<T: number, V>` a definition file writes after a function's name, and give back its
--- text. The list is balanced, so the reader stops at the `>` that closes it.
---@param self lye.parser.Parser
local function skipGenerics(self)
	if not tokens.check(self, "<") then return nil end
	local kinds, texts, stops = self.kinds, self.texts, self.stops
	local first = self.index
	if kinds[first] == T.eof then return nil end
	local from, depth = self.starts[first], 0
	---@type integer?
	local to
	while true do
		local token = self.index
		if kinds[token] == T.eof then break end
		local text = texts[token]
		to = stops[token]
		self.index += 1
		if text == "<" then
			depth = depth + 1
		elseif text == ">" then
			depth = depth - 1
			if depth == 0 then break end
		end
	end
	return to and self.source:sub(from, to) or nil
end

---@param parseExpression fun(self: lye.parser.Parser, allowTernaryColon?: boolean): integer
local function new(parseExpression)
	--- The helpers on the parser, resolved once.
	local emit, check, accept = build.emit, tokens.check, tokens.accept
	local skipComments, expect, lastStop = tokens.skipComments, tokens.expect, tokens.lastStop
	local parseName = tokens.parseName
	local pushScope, popScope = build.pushScope, build.popScope
	local declare = build.declare
	local activateDeclaration = build.activateDeclaration
	local pushFunction, popFunction = build.pushFunction, build.popFunction

	--- A function body, from `(` to `end`. The name and the `local` marker are known by the caller
	--- before the body is read, so they are passed in and written at emission: no patch follows.
	---@param self lye.parser.Parser
	---@param start integer
	---@param isMethod boolean
	---@param name string?
	---@param isLocal boolean?
	---@param generics string?
	---@param isStatementForm boolean?
	local function parseFunctionBody(self, start, isMethod, name, isLocal, generics, isStatementForm)
		local tree = self.tree
		-- The body's scope opens at the parameter list, not at the statement: a `local function f`
		-- declares its name outside the scope that holds its parameters and body, so the name stays
		-- visible after the declaration. Opening it at the statement put the name inside it.
		local paramsStart = self.starts[self.index]
		local openIndex = self.index
		expect(self, "(")
		pushScope(self, paramsStart)
		pushFunction(self)
		local params = {}
		if isMethod then
			-- The `(` is the implicit receiver's own span. Declaring it at `self.index` after the
			-- expect gave it the first parameter's span, so every start-keyed map kept the
			-- parameter and a hover on `self` read the parameter's type.
			local implicit = declare(self, "self", "param", openIndex)
			tree:setDeclarationImplicit(implicit)
			activateDeclaration(self, implicit)
			params[#params + 1] = implicit
		end

		-- A comment may sit between any two of these: `f(a --[[string]], b)` is written that way. The
		-- lexer emits comments as tokens, so each step past one is a step past a token.
		local isVariadic, inlineVariadic, inlineVariadicStart, inlineVariadicStop = false, nil, nil, nil
		local kinds = self.kinds
		while true do
			-- Stepped over here rather than left to `check`: a comment may precede a parameter name,
			-- and the name is read without skipping.
			if kinds[self.index] == T.comment then skipComments(self) end
			if check(self, ")") or kinds[self.index] == T.eof then break end
			if accept(self, "...") then
				isVariadic = true
				-- `function f(...: string|number)` writes what the extra arguments have to be.
				if self.definition then
					if check(self, ":") then
						self.index += 1
						inlineVariadic, inlineVariadicStart, inlineVariadicStop = skipInlineType(self)
					end
				end
				break
			end
			local nameText, token = parseName(self)
			if nameText and token then
				local param = declare(self, nameText, "param", token)
				activateDeclaration(self, param)
				params[#params + 1] = param
				-- A definition file writes the type where a caller reads it: `function f(n: number)`.
				if self.definition then
					if kinds[self.index] == T.comment then skipComments(self) end
					-- `pc?: integer` marks a parameter a caller may leave out, the way `---@param pc?`
					-- does.
					if accept(self, "?") then tree:setDeclarationOptional(param) end
					if accept(self, ":") then
						---@type string?
						local text
						---@type integer?
						local typeFrom
						---@type integer?
						local typeTo
						text, typeFrom, typeTo = skipInlineType(self)
						tree:setDeclarationInlineType(param, text, typeFrom, typeTo)
					end
				end
			end
			if not accept(self, ",") then break end
		end
		expect(self, ")")

		-- `function f(): string` writes the type of what the body gives back.
		local inlineReturns, inlineReturnsStart, inlineReturnsStop
		if self.definition then
			if accept(self, ":") then
				inlineReturns, inlineReturnsStart, inlineReturnsStop = skipInlineType(self)
			end
		end

		local bodyStart = self.starts[self.index]
		local bodyStatements = self:parseBlock()
		popScope(self, self.starts[self.index] - 1)
		local bodyStop = self.starts[self.index] - 1
		expect(self, "end")
		local index = emit(self, AST["function"], start, lastStop(self))
		tree:setFlag(index, FLAG.FUNCTION)
		if isVariadic then tree:setFlag(index, FLAG.VARIADIC) end
		if isMethod then tree:setFlag(index, FLAG.METHOD) end
		if isLocal then tree:setFlag(index, FLAG.LOCAL) end
		if isStatementForm then tree:setFlag(index, FLAG.FUNCTION_STATEMENT) end
		if name then
			tree:setFunctionName(index, name)
			-- A plain `function f()` statement is the write half of a forward declaration:
			-- `local f; function f() end`. The statement node carries the binding so a consumer
			-- does not have to reconstruct it from a name.
			if isStatementForm and not name:find("[%.:]") then
				local nameId = tree:intern(name)
				tree.binding[index] = self.names[nameId] or 0
			end
		end
		if generics then tree:setInlineGenerics(index, generics) end
		tree:setParameters(index, params)
		tree:setBodyStatements(index, bodyStatements)
		tree:setBodySpan(index, bodyStart, bodyStop)
		tree:setInlineReturns(index, inlineReturns, inlineReturnsStart, inlineReturnsStop)
		tree:setInlineVariadic(index, inlineVariadic, inlineVariadicStart, inlineVariadicStop)
		popFunction(self, index)
		-- Set last, since parsing the body overwrites it.
		self.lastKind = "function"
		return index
	end

	return {
		parseFunctionBody = parseFunctionBody,
		skipInlineType = skipInlineType,
		skipGenerics = skipGenerics,
	}
end

return { new = new }
