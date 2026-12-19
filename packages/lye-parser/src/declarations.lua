--[[
	Declaration statements: `local`, `const`, function statements and names, returns, and the
	assignment or call form of an expression statement.

	These are the statements that name things. Blocks and control flow are in
	`lye-parser.statements`; a declaration never parses a block of its own, so it does not need
	that module and is loaded first.
]]

local Parser = require("lye-parser.parser")
local tokens = require("lye-parser.tokens")
local build = require("lye-parser.build")
local expressions = require("lye-parser.expressions")
local ast = require("lye-parser.ast")
local lexer = require("lye-lexer")

local T = lexer.KIND
local AST = ast.KIND
local FLAG = ast.FLAG
local STRIDE, COLUMN = ast.STRIDE, ast.COLUMN

local COMPOUND = Parser.COMPOUND

local emit, check, accept = build.emit, tokens.check, tokens.accept
local skipComments, expect, lastStop = tokens.skipComments, tokens.expect, tokens.lastStop
local parseName, declare = tokens.parseName, build.declare
local activateDeclaration = build.activateDeclaration
local adopt, setInitializer = build.adopt, build.setInitializer
local isBlockEnd = build.isBlockEnd
local parseExpression, parsePrefix = expressions.parseExpression, expressions.parsePrefix
local parseFunctionBody, skipGenerics = expressions.parseFunctionBody, expressions.skipGenerics
local skipInlineType = expressions.skipInlineType

local declarations = {}

--- Names a declaration list writes but the initializer list does not reach take their value from
--- the last expression, at the position it gives them: only the last expression may produce more
--- than one value, and Lua fills the rest of the names from it. `local a, b, c = 1, f()` is `1`,
--- then `f`'s two, so `b` is recorded as the second value of `f`. Both `local` and `const` read
--- their initializers this way, so the two forms agree on what each name is.
---@param self lye.parser.Parser
---@param first integer? the declaration the statement starts with, nil when no name was read
---@param count integer how many names the statement declares
---@param valueIdxs integer[] the expressions written after `=`, in order
local function fillRemainingValues(self, first, count, valueIdxs)
	local last = valueIdxs[#valueIdxs]
	if not first or not last then return end
	for offset = #valueIdxs, count - 1 do
		self.tree:setDeclarationValue(first + offset, last, offset - #valueIdxs + 2)
	end
end

--- Emit the base name of a dotted function statement as a name node, with its binding. The
--- lowering needs to know whether the receiver is a local, an upvalue or a global, and this is
--- the one place that can answer it while the scope is known. The rest of the path stays a field.
---@param self lye.parser.Parser
---@param name string
---@param token integer
---@return integer
local function emitBase(self, name, token)
	local tree = self.tree
	local nameId = tree:intern(name)
	local index = emit(self, AST.prefix, self.starts[token], self.stops[token])
	tree.columns[index * STRIDE + COLUMN.a] = nameId
	tree.binding[index] = self.names[nameId] or 0
	return index
end

---@return string? name
---@return integer? token index
---@return boolean isMethod
---@return integer? baseIdx the name node of a dotted name's base, nil for a plain name
---@param self lye.parser.Parser
function declarations.parseFunctionName(self)
	local name, token = parseName(self)
	if not name then return nil, token, false, nil end

	local baseName, baseToken = name, token
	local full = name
	local isDotted = false
	while accept(self, ".") do
		isDotted = true
		local field, fieldToken = parseName(self)
		if not field then break end
		full = full .. "." .. field
		token = fieldToken
	end

	local isMethod = false
	if accept(self, ":") then
		isDotted = true
		local method, methodToken = parseName(self)
		if method then
			full = full .. ":" .. method
			token = methodToken
		end
		isMethod = true
	end
	local baseIdx
	if isDotted then
		baseIdx = emitBase(self, baseName, baseToken --[[@as integer ]])
	end
	return full, token, isMethod, baseIdx
end

---@param self lye.parser.Parser
---@return integer?
function declarations.parseFunctionStatement(self)
	local tree = self.tree
	local start, startIdx = self.starts[self.index], self.index
	expect(self, "function")

	local name, token, isMethod, baseIdx = declarations.parseFunctionName(self)
	if name and token then
		-- A global function declaration names one variable for the whole workspace, so it is not
		-- made visible here: every reference to a name without a local declaration binds 0 and is
		-- resolved by name in the global index. Activating it would make a reference depend on
		-- whether it sits after the declaration in the same scope.
		local qualifier = name:find("[%.:]") and "field" or "global"
		declare(self, name, qualifier, token, true)
	end
	local declarationIdx = self.lastDeclaration
	if declarationIdx then tree:setDeclarationAnchor(declarationIdx, startIdx) end
	-- `function f<T: number>(x: T)` names the types the signature works for.
	local generics = self.definition and skipGenerics(self) or nil
	local bodyIdx = parseFunctionBody(self, start, isMethod, name, false, generics, true)
	if declarationIdx then setInitializer(self, declarationIdx, "function", bodyIdx) end
	if baseIdx then
		tree:setFunctionBase(bodyIdx, baseIdx)
		tree:setParent(baseIdx, bodyIdx)
	end
	return bodyIdx
end

---@param self lye.parser.Parser
---@param start integer
---@return integer?
function declarations.parseLocal(self, start)
	local tree = self.tree
	local startIdx = self.index
	expect(self, "local")
	if accept(self, "function") then
		local name, token = parseName(self)
		if name and token then
			local declaration = declare(self, name, "local", token, true)
			activateDeclaration(self, declaration)
		end
		local declarationIdx = self.lastDeclaration
		if declarationIdx then tree:setDeclarationAnchor(declarationIdx, startIdx) end
		-- The declaration has to be remembered before the body is parsed: parsing it declares the
		-- parameters, and `lastDeclaration` moves to the last of them.
		local generics = self.definition and skipGenerics(self) or nil
		local bodyIdx = parseFunctionBody(self, start, false, name, true, generics, true)
		if declarationIdx then setInitializer(self, declarationIdx, "function", bodyIdx) end
		return bodyIdx
	end

	local first, count = nil, 0
	local declared = {}
	local name, token = parseName(self)
	while true do
		if name and token then
			local declaration = declare(self, name, "local", token, nil, count + 1)
			declared[#declared + 1] = declaration
			-- `local held: number = 1` writes the type where the name is, which only a
			-- definition file accepts; in ordinary code the colon is a syntax error naming the
			-- annotation that writes the type instead.
			if self.kinds[self.index] == T.comment then skipComments(self) end
			if self.definition then
				if accept(self, ":") then
					local text, from, to = skipInlineType(self)
					tree:setDeclarationInlineType(declaration, text, from, to)
				end
			elseif self.texts[self.index] == ":" then
				tokens.report(self, self.index,
					"unexpected `:`; a type after a local name is only allowed in definition files — use `---@type` here")
				self.index += 1
			end
			first = first or self.lastDeclaration
			count += 1
		else
			-- The name failed, but the initializer still has to be consumed or the next
			-- statement reports a second, misleading error for the same mistake.
			count = math.max(count, 1)
			first = first or self.lastDeclaration
		end
		local at = self.index
		local more
		if self.texts[at] == "," then
			self.index = at + 1
			more = true
		else
			more = accept(self, ",")
		end
		if not more then break end
		name, token = parseName(self)
	end

	-- The initializer expressions become this statement's children, listed explicitly.
	local valueIdxs = {}
	if accept(self, "=") then
		-- Fewer values than names is legal (`local a, b = 1`), so stop at the last one.
		-- With no declaration at all, `first` is nil and there is nothing to backfill.
		for offset = 0, count - 1 do
			self.lastKind = nil
			local valueIdx = parseExpression(self)
			valueIdxs[#valueIdxs + 1] = valueIdx
			if first then setInitializer(self, first + offset, self.lastKind, valueIdx) end
			local at = self.index
			if self.texts[at] == "," then
				self.index = at + 1
			elseif not accept(self, ",") then
				break
			end
		end
	end
	-- The names the explicit list does not reach take the last expression's values.
	fillRemainingValues(self, first, count, valueIdxs)

	-- The names become visible only now: `local x = x` reads the outer `x` in its initializer,
	-- which is what Lua does, so the declaration cannot shadow it before the values are read.
	for index = 1, #declared do
		activateDeclaration(self, declared[index])
	end

	-- The statement's first token is the anchor: an annotation describes a declaration when it
	-- is the comment right before it, which is a question about tokens, not offsets.
	if first then
		if count == 1 then
			tree:setDeclarationAnchor(first, startIdx)
		else
			for index = first, first + count - 1 do
				tree:setDeclarationAnchor(index, startIdx)
			end
		end
	end
	local localIdx = emit(self, AST.localName, start, lastStop(self))
	tree:setDeclarations(localIdx, declared)
	adopt(self, localIdx, valueIdxs)
	return localIdx
end

---@param self lye.parser.Parser
---@param start integer
---@return integer
function declarations.parseConst(self, start)
	local tree = self.tree
	local startIdx = self.index
	expect(self, "const")
	local first, count = nil, 0
	local declared = {}
	repeat
		local name, token = parseName(self)
		if name and token then
			local declaration = declare(self, name, "local", token, nil, count + 1)
			declared[#declared + 1] = declaration
			-- The name is held, so nothing may write it again and its type is what it was given.
			tree:setDeclarationConst(declaration)
			tree:setDeclarationAnchor(declaration, startIdx)
			first = first or self.lastDeclaration
			count += 1
		else
			count = math.max(count, 1)
			first = first or self.lastDeclaration
		end
		local at = self.index
		local more
		if self.texts[at] == "," then
			self.index = at + 1
			more = true
		else
			more = accept(self, ",")
		end
	until not more

	-- The initializer is read the way `local` reads one, so `const n = 5` is a number rather than
	-- a name nothing knows.
	local valueIdxs = {}
	if accept(self, "=") then
		for offset = 0, count - 1 do
			self.lastKind = nil
			local valueIdx = parseExpression(self)
			valueIdxs[#valueIdxs + 1] = valueIdx
			if first then setInitializer(self, first + offset, self.lastKind, valueIdx) end
			local at = self.index
			if self.texts[at] == "," then
				self.index = at + 1
			elseif not accept(self, ",") then
				break
			end
		end
	end
	-- The names the explicit list does not reach take the last expression's values, exactly as
	-- `local` records them.
	fillRemainingValues(self, first, count, valueIdxs)
	-- A constant is readable from the statement after it, not from its own initializer.
	for index = 1, #declared do
		activateDeclaration(self, declared[index])
	end
	local constIdx = emit(self, AST.const, start, lastStop(self))
	tree:setDeclarations(constIdx, declared)
	adopt(self, constIdx, valueIdxs)
	return constIdx
end

---@param self lye.parser.Parser
---@return integer
function declarations.parseReturn(self)
	local start = self.starts[self.index]
	expect(self, "return")
	-- The returned expressions are linked to the statement, so a reader can ask what a function
	-- returns without searching the arena for what follows it.
	local valueIdxs = {}
	if not isBlockEnd(self) and not check(self, ";") then
		repeat
			valueIdxs[#valueIdxs + 1] = parseExpression(self)
		until not accept(self, ",")
	end
	accept(self, ";")
	local returnIdx = emit(self, AST.returnStmt, start, lastStop(self))
	adopt(self, returnIdx, valueIdxs)
	return returnIdx
end

--- An assignment or a call statement. The engine parses the prefix once and then decides
--- from the next token, which is why this reads the same way.
---@param self lye.parser.Parser
---@return integer
function declarations.parseExpressionStatement(self)
	local tree = self.tree
	local anchorIdx = self.index
	-- `parsePrefix` reports a node id, so the statement's span comes from that node.
	local target = parsePrefix(self, true)
	local start = tree:start(target)
	local text = self.texts[self.index]

	if text == "=" or text == "," then
		local firstTarget = target
		local targets
		while accept(self, ",") do
			if not targets then targets = { firstTarget } end
			target = parsePrefix(self, true)
			targets[#targets + 1] = target
		end
		expect(self, "=")
		local firstValue = parseExpression(self)
		local valueIdxs
		while accept(self, ",") do
			if not valueIdxs then valueIdxs = { firstValue } end
			valueIdxs[#valueIdxs + 1] = parseExpression(self)
		end
		-- The last value is the one the tree links. One name and one value is what almost every
		-- assignment is, and it carries nothing more than that: the lists below are for the rest.
		local lastTarget, lastValue = target, valueIdxs and valueIdxs[#valueIdxs] or firstValue
		local allTargets = targets or { firstTarget }
		local allValues = valueIdxs or { firstValue }
		-- A name past the last expression takes its value at that position in it, the way a name
		-- in a declaration does: `ok, err = pcall(f)` gives `err` the second value of the call.
		-- Every other name takes the expression written for it. The list written in the source is
		-- kept separately, so a formatter never repeats the last expression to fill the names.
		local values, positions = {}, {}
		for index = 1, #allTargets do
			if index <= #allValues then
				values[index], positions[index] = allValues[index], 1
			else
				values[index] = allValues[#allValues]
				positions[index] = index - #allValues + 1
			end
		end
		local index = emit(self, AST.assignment, start, lastStop(self), lastTarget, lastValue)
		tree:setAssignmentOp(index, "=")
		tree:setTarget(index, lastTarget)
		tree:setTargets(index, allTargets)
		tree:setAssignedValues(index, allValues)
		tree:setTargetValues(index, values --[[@as integer[] ]])
		tree:setTargetPositions(index, positions)
		tree:setValueIndex(index, lastValue)
		tree:setAnchor(index, anchorIdx)
		return index
	end

	if COMPOUND[text] then
		self.index += 1
		local valueIdx = parseExpression(self)
		local index = emit(self, AST.assignment, start, lastStop(self), target, valueIdx)
		tree:setAssignmentOp(index, text --[[@as string ]])
		tree:setTarget(index, target)
		tree:setValueIndex(index, valueIdx)
		tree:setAnchor(index, anchorIdx)
		return index
	end
	if not tree:is(target, FLAG.CALL) then
		local textAt = self.texts[anchorIdx] or ""
		tokens.report(self, anchorIdx, "unexpected `" .. (textAt ~= "" and textAt or "?") .. "`")
	end
	return target
end

return declarations
