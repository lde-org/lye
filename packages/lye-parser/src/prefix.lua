--[[
	Prefix expressions: a name or a group, then the suffix chain of calls, indexing, fields,
	method calls and safe navigation, plus the argument and table-literal lists those suffixes
	carry.

	`new(parseExpression)` returns the three functions. The expression entry point is a
	parameter because precedence climbing and prefixes call each other; handing it in once keeps
	cross-module calls as upvalue reads rather than a table lookup per expression.
]]

local tokens = require("lye-parser.tokens")
local build = require("lye-parser.build")
local ast = require("lye-parser.ast")
local lexer = require("lye-lexer")
local textOf = require("lye-parser.text")

local T = lexer.KIND
local AST = ast.KIND
local FLAG = ast.FLAG

--- Add or overwrite a named entry in a table literal's map. A literal may write the same name
--- twice, and the later field is the one a reader sees, so an existing entry is rewritten in
--- place rather than appended.
---@param tree lye.Tree
---@param mapIds integer[]
---@param mapIndex table<string, integer>
---@param name string
---@param kind string
---@param valueIdx integer
---@param anchor integer?
local function addMap(tree, mapIds, mapIndex, name, kind, valueIdx, anchor)
	local at = mapIndex[name]
	if at then
		tree:setMapEntry(mapIds[at], kind, valueIdx, anchor)
	else
		local record = tree:addMapEntry(name, kind, valueIdx, anchor)
		mapIds[#mapIds + 1] = record
		mapIndex[name] = #mapIds
	end
end

--- The suffixes a guard covers rather than a field name. `.` is not among them: the guard owns its
--- own dot, so `a?..b` writes a second one, which the engine rejects.
local GUARDED = { ["["] = true, [":"] = true, ["("] = true, ["{"] = true }

---@param parseExpression fun(self: lye.parser.Parser, allowTernaryColon?: boolean): integer
local function new(parseExpression)
	--- The helpers on the parser, resolved once. The grammar asks these several times per token,
	--- and `self:accept(...)` is a table lookup through the metatable before it is a call.
	local emit, check, accept, advance = build.emit, tokens.check, tokens.accept, tokens.advance
	local skipComments, expect, lastStop = tokens.skipComments, tokens.expect, tokens.lastStop
	local isName, parseName, report = tokens.isName, tokens.parseName, tokens.report
	local adopt = build.adopt

	--- The prefix and its suffixes, and the two list forms they carry.
	---@type fun(self: lye.parser.Parser, allowTernaryColon?: boolean): integer
	local parsePrefix
	---@type fun(self: lye.parser.Parser): integer
	local parseTable
	---@type fun(self: lye.parser.Parser): integer, integer[], boolean
	local parseArguments

	---@return integer
	---@return integer[] arguments arena indices, like every other child in the tree
	---@return boolean hasParens the call wrote its arguments inside `(` `)`
	---@param self lye.parser.Parser
	parseArguments = function(self)
		local tree = self.tree
		local token = self.index
		local texts = self.texts
		if texts[token] == "(" then
			local start = self.starts[token]
			self.index += 1
			local args = {}
			if not check(self, ")") then
				local texts = self.texts
				repeat
					local from = self.index
					parseExpression(self)
					local last = tree:nodeCount()
					if last > 0 and tree:start(last) >= start then args[#args + 1] = last end
					if self.index == from then advance(self) end
					-- A comma is the usual next token; asking its text skips a helper call, and only
					-- a comment before the comma needs the helper's walk.
					local at = self.index
					local more
					if texts[at] == "," then
						self.index = at + 1
						more = true
					else
						more = accept(self, ",")
					end
				until not more
			end
			expect(self, ")")
			return start, args, true
		end
		-- The argument is the index of the node, like every other one: a reader takes an argument out
		-- of the arena by that index, and a node table put here instead reads as no argument at all.
		if texts[token] == "{" then
			local tableIdx = parseTable(self)
			return tree:start(tableIdx), { tableIdx }, false
		end

		-- A string literal used directly as an argument: `print[[hello]]`.
		local start = self.starts[token]
		self.index += 1
		local index = emit(self, AST.string, start, self.stops[token])
		tree:setStringValue(index, textOf(texts[token]))
		return start, { index }, false
	end

	---@return integer
	---@param self lye.parser.Parser
	parseTable = function(self)
		local tree = self.tree
		local start = self.starts[self.index]
		---@type integer[] the field records, in source order
		local fieldIds = {}
		-- The other lists exist only when a field of that shape does: an element list, a key list and
		-- a map are absent on most literals, and a table per literal that stays empty is garbage the
		-- scan made for nothing.
		---@type integer[]?
		local elementIds, keyIds, mapIds
		---@type table<string, integer>?
		local mapIndex
		expect(self, "{")
		local kinds, texts = self.kinds, self.texts
		while not check(self, "}") and kinds[self.index] ~= T.eof do
			local fieldKind, fieldName, nameStart, nameStop, keyIdx, valueIdx
			if check(self, "[") then
				self.index += 1
				keyIdx = parseExpression(self)
				keyIds = keyIds or {}
				keyIds[#keyIds + 1] = keyIdx
				expect(self, "]")
				expect(self, "=")
				valueIdx = parseExpression(self)
				fieldKind = ast.FIELD_KIND.key
				-- A key written as a string literal is a field like any other: `["end"] = v` holds what
				-- `{ end = v }` holds, and leaving it out made a shape miss a member an annotation asked
				-- for — `{ end = 2 }` read as an object with no `end` at all.
				if tree:kind(keyIdx) == AST.string then
					local keyName = tree:value(keyIdx)
					if type(keyName) == "string" then
						mapIds = mapIds or {}
						mapIndex = mapIndex or {}
						addMap(tree, mapIds, mapIndex, keyName, self.lastKind or "unknown", valueIdx, nil)
					end
				end
			elseif (kinds[self.index] == T.name or isName(self, self.index))
				and texts[tokens.peekAt(self, 2)] == "=" then
				local anchorIdx = self.index
				local keyToken = self.index
				fieldName = texts[advance(self)]
				self.index += 1
				valueIdx = parseExpression(self)
				nameStart, nameStop = self.starts[keyToken], self.stops[keyToken]
				fieldKind = ast.FIELD_KIND.name
				mapIds = mapIds or {}
				mapIndex = mapIndex or {}
				addMap(tree, mapIds, mapIndex, fieldName, self.lastKind or "unknown", valueIdx, anchorIdx)
			else
				-- A positional element. Its node is kept, so the literal's element type comes from
				-- what the elements actually are rather than from a kind name.
				valueIdx = parseExpression(self)
				elementIds = elementIds or {}
				elementIds[#elementIds + 1] = valueIdx
				fieldKind = ast.FIELD_KIND.element
			end
			---@type string?
			local separator
			if accept(self, ",") then separator = ","
			elseif accept(self, ";") then separator = ";" end
			local record = tree:addField(fieldKind, fieldName, nameStart, nameStop, keyIdx, valueIdx,
				separator)
			fieldIds[#fieldIds + 1] = record
			if not separator then break end
		end
		expect(self, "}")
		local stop = lastStop(self)
		local index = emit(self, AST.table, start, stop)
		tree:setFields(index, fieldIds)
		-- An all-element literal has no name map and no element map entry of its own; a map that is
		-- absent is not the same as an empty one, and the old tables kept that difference.
		if mapIds and #mapIds > 0 then tree:setFieldMap(index, mapIds) end
		if elementIds and #elementIds > 0 then tree:setElements(index, elementIds) end
		-- The members belong to the literal, the way an operator's operands belong to it: without this
		-- they stayed unparented and were taken for statements of the chunk, which is what a guard's
		-- `fallsThrough` reads when it asks whether the clause ends in a `return` — `if not x then
		-- return { y = "z" } end` looked like it fell through, so nothing after it was narrowed.
		local members = {}
		if mapIds then
			for at = 1, #mapIds do members[#members + 1] = tree:mapValue(index, at) end
		end
		if elementIds then
			for at = 1, #elementIds do members[#members + 1] = elementIds[at] end
		end
		if keyIds then
			for at = 1, #keyIds do members[#members + 1] = keyIds[at] end
		end
		if #members > 0 then adopt(self, index, members) end
		self.lastKind = "table"
		return index
	end

	--- Prefix expressions, with the suffix chain attached: calls, indexing, fields, method
	--- calls and safe navigation all belong to one loop, which is how the engine parses them.
	---@param self lye.parser.Parser
	---@param allowTernaryColon boolean?
	---@return integer
	parsePrefix = function(self, allowTernaryColon)
		local tree = self.tree
		local token = self.index
		local starts, stops, kinds, texts = self.starts, self.stops, self.kinds, self.texts
		local startOffset = starts[token]

		-- The prefix spans the token it is written with. It was one byte before, so a diagnostic on a
		-- bare name, and a highlight, covered one character instead of the name. A group spans its
		-- opening parenthesis, which is the token the prefix is written with.
		local callee, groupIdx, prefixStop
		if kinds[token] == T.name or isName(self, token) then
			callee = texts[token]
			prefixStop = stops[token]
			self.index += 1
		elseif texts[token] == "(" then
			prefixStop = stops[token]
			self.index += 1
			groupIdx = parseExpression(self)
			expect(self, ")")
		else
			-- Still a node, so every caller sees a valid index and there is a span to report on.
			report(self, token, "expected an expression")
			advance(self)
			return emit(self, AST.prefix, startOffset, stops[token])
		end

		-- The prefix is the expression's identity until a suffix wraps it. Nothing is auto-parented:
		-- the child lists are explicit, so there is one mechanism, not two.
		local expressionIdx = emit(self, AST.prefix, startOffset, prefixStop)
		if callee then tree:setCallee(expressionIdx, callee) end
		if groupIdx then tree:setGroup(expressionIdx, groupIdx) end
		-- The wrapper is the expression's identity while a suffix has something to wrap. A group that
		-- nothing wrapped is the expression it holds: Lua's parentheses cut a call down to one value,
		-- and one value is what a call gives here anyway, so `(part:gsub(...))` is the call itself.
		local wrapper = expressionIdx

		while true do
			if kinds[self.index] == T.comment then skipComments(self) end
			local nextToken = self.index
			local text = texts[nextToken]

			-- `?.` guards whatever suffix is written after it: `a?.b`, `a?.[k]`, `a?.:m()`, `a?.(x)`.
			-- Only the field form was read, so every other spelling stopped there.
			local isSafe = text == "?."
			if isSafe then
				self.index += 1
				nextToken = self.index
				text = texts[nextToken]
			end

			-- A guard is read as the suffix after it. A name is the field it reads, and so is nothing at
			-- all: `a?.` is an access being written, and the value's fields are what is about to be
			-- offered. The rest — `[`, `:`, `(` and a literal — are suffixes of their own, read below.
			local isField = isSafe and not (GUARDED[text] or kinds[nextToken] == T.string)

			local linkKind
			local fieldLink = false
			local fieldName, keyIdx, methodName, args, hasParens, callCallee
			if isField or (text == "." and not isSafe) then
				-- The guard consumed its own dot, so only a plain `.` has one left to step past.
				if not isField then self.index += 1 end
				fieldLink = true
				fieldName = parseName(self)
				linkKind = AST.index
			elseif text == "[" then
				self.index += 1
				-- The key is kept: `t[k]` is an index like any other, and what it reads with is what
				-- says whether the value has anything there.
				keyIdx = parseExpression(self)
				expect(self, "]")
				linkKind = AST.index
			elseif text == ":" and allowTernaryColon then
				self.index += 1
				methodName = parseName(self)
				-- The arguments are kept and the node is a call: a method call has a result, and one
				-- represented as a plain index node silently has none.
				local _
				_, args = parseArguments(self)
				linkKind = AST.call
			elseif text == "(" or text == "{" or kinds[nextToken] == T.string then
				local before = self.index
				-- A call names the name it is written on only when nothing has been wrapped yet:
				-- `load("x").lazy(f)` calls `lazy`, and carrying `load` onto that node had every
				-- argument of the second call checked against the first call's parameters.
				callCallee = expressionIdx == wrapper and callee or nil
				local _
				_, args, hasParens = parseArguments(self)
				if self.index > before then
					linkKind = AST.call
				end
			end

			if not linkKind then break end
			local index = emit(self, linkKind, startOffset, lastStop(self), expressionIdx)
			if isSafe then tree:setFlag(index, FLAG.SAFE) end
			tree:setTarget(index, expressionIdx)
			if linkKind == AST.index then
				if fieldLink then
					tree:setFlag(index, FLAG.FIELD)
					if fieldName then tree:setField(index, fieldName) end
				end
				if keyIdx then
					tree:setKey(index, keyIdx)
					tree:setFlag(index, FLAG.DYNAMIC)
				end
			else
				tree:setFlag(index, FLAG.CALL)
				if methodName then
					tree:setCallField(index, methodName)
					tree:setFlag(index, FLAG.METHOD)
				else
					-- The old node carried `hasParens` as a boolean for a call written with an
					-- argument suffix, and had no such field for a method call. The flag says the
					-- field was written; the second says what it was.
					tree:setFlag(index, FLAG.PARENS_KNOWN)
				end
				if callCallee then tree:setCallCallee(index, callCallee) end
				if hasParens then tree:setFlag(index, FLAG.HAS_PARENS) end
			end
			-- Arguments are a list of any length, so they are adopted by loop rather than passed.
			if args then
				tree:setArguments(index, args)
				adopt(self, index, args)
			end
			expressionIdx = index
			self.lastKind = linkKind == AST.call and "call" or "index"
		end

		if expressionIdx == wrapper and groupIdx then
			-- The parentheses are gone from the tree, but not from the program: `local a, b = (f())`
			-- gives `a` one value, while `local a, b = f()` gives it all of them. The marker is what
			-- lets a formatter put the pair back.
			tree:setFlag(groupIdx, FLAG.GROUPED)
			return groupIdx
		end
		return expressionIdx
	end

	return { parsePrefix = parsePrefix, parseArguments = parseArguments, parseTable = parseTable }
end

return { new = new }
