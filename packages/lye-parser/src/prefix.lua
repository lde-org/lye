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
local bit = require("bit")

local T = lexer.KIND
local AST = ast.KIND
local FLAG = ast.FLAG
local STRIDE, COLUMN = ast.STRIDE, ast.COLUMN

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
		tree:setMapEntry(mapIds[at] --[[@as integer ]], kind, valueIdx, anchor)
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
	local setArgumentsAndChildren = build.setArgumentsAndChildren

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
					-- The argument is the expression the reader returns, not the last node emitted:
					-- a grouped argument emits a wrapper for its parentheses after the expression,
					-- and that wrapper is not the value.
					local valueIdx = parseExpression(self)
					if valueIdx > 0 and tree:start(valueIdx) >= start then
						args[#args + 1] = valueIdx
					end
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
		tree:setStringValue(index, textOf(texts[token] --[[@as string ]]))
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
				-- The `[` is where the field starts, so an annotation block above the field sits on
				-- it: `["covers:find"] = function(message)` is a handler whose name is not a Lua
				-- name, and its `@param` lines belong to it.
				local bracketIdx = self.index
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
						addMap(tree, mapIds, mapIndex, keyName, self.lastKind or "unknown", valueIdx, bracketIdx)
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
				addMap(tree, mapIds, mapIndex, fieldName --[[@as string ]], self.lastKind or "unknown", valueIdx, anchorIdx)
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
		-- An all-element literal has no name map and no element map entry of its own; absent is
		-- not the same as an empty map.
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
		if #members > 0 then adopt(self, index, members ) end
		self.lastKind = "table"
		return index
	end

	--- Prefix expressions, with the suffix chain attached: calls, indexing, fields, method
	--- calls and safe navigation all belong to one loop, which is how the engine parses them.
	---
	--- This is the function every name, call and field read in a file passes through, so its
	--- writes are made to the columns directly: a method call per slot and a `setFlag` per flag
	--- were most of what a suffix cost. The flags of a fresh row start at zero, so they are
	--- gathered in a local and stored once.
	---@param self lye.parser.Parser
	---@param allowTernaryColon boolean?
	---@return integer
	parsePrefix = function(self, allowTernaryColon)
		local tree = self.tree
		local token = self.index
		local starts, stops, kinds, texts = self.starts, self.stops, self.kinds, self.texts
		local stringIds = tree.stringIds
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
			report(self, token, "expected expression, found "
				.. (self.kinds[token] == T.eof and "end of file"
					or ("`" .. (self.texts[token] or "?") .. "`")))
			advance(self)
			return emit(self, AST.prefix, startOffset, stops[token])
		end

		-- The prefix is the expression's identity until a suffix wraps it. Nothing is auto-parented:
		-- the child lists are explicit, so there is one mechanism, not two.
		local expressionIdx = emit(self, AST.prefix, startOffset, prefixStop)
		local columns = tree.columns
		if callee then
			-- The text is interned once and the row and the binding are written directly: a name is
			-- the commonest node there is, and the binding is a lookup on the same id the callee
			-- column stores.
			local nameId = stringIds[callee] or tree:intern(callee)
			columns[expressionIdx * STRIDE + COLUMN.a] = nameId
			tree.binding[expressionIdx] = self.names[nameId] or 0
		end
		if groupIdx then columns[expressionIdx * STRIDE + COLUMN.b] = groupIdx end
		-- The wrapper is the expression's identity while a suffix has something to wrap. A group that
		-- nothing wrapped is the expression it holds: Lua's parentheses cut a call down to one value,
		-- and one value is what a call gives here anyway, so `(part:gsub(...))` is the call itself.
		local wrapper = expressionIdx

		local marks = self.marks
		local nextToken = marks[self.index] --[[@as integer ]]
		if nextToken ~= self.index then self.index = nextToken end
		local nextText = texts[nextToken]
		local nextKind = kinds[nextToken]
		if nextText == "?." or nextText == "." or nextText == "[" or nextText == "(" or nextText == "{"
			or nextKind == T.string or (nextText == ":" and allowTernaryColon) then
			while true do
				local nextToken = marks[self.index] --[[@as integer ]]
			if nextToken ~= self.index then self.index = nextToken end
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
			-- The suffix's last token, with a trailing comment stepped over: `lastStop`, inlined
			-- because this loop asks it once per suffix.
			local stopToken = self.index - 1
			while kinds[stopToken] == T.comment do
				stopToken -= 1
			end
			local index = emit(self, linkKind, startOffset,
				stopToken > 0 and stops[stopToken] or 0, expressionIdx)
			-- `emit` may have grown the arena, which replaces the columns.
			columns = tree.columns
			stringIds = tree.stringIds
			local base = index * STRIDE
			columns[base + COLUMN.a] = expressionIdx
			local flags = isSafe and FLAG.SAFE or 0
			if linkKind == AST.index then
				if fieldLink then
					flags = bit.bor(flags, FLAG.FIELD)
					if fieldName then
						columns[base + COLUMN.b] = stringIds[fieldName] or tree:intern(fieldName)
					end
				end
				if keyIdx then
					columns[base + COLUMN.c] = keyIdx
					flags = bit.bor(flags, FLAG.DYNAMIC)
				end
			else
				flags = bit.bor(flags, FLAG.CALL)
				if methodName then
					columns[base + COLUMN.c] = stringIds[methodName] or tree:intern(methodName)
					flags = bit.bor(flags, FLAG.METHOD)
				else
					-- The old node carried `hasParens` as a boolean for a call written with an
					-- argument suffix, and had no such field for a method call. The flag says the
					-- field was written; the second says what it was.
					flags = bit.bor(flags, FLAG.PARENS_KNOWN)
				end
				if callCallee then columns[base + COLUMN.b] = stringIds[callCallee] end
				if hasParens then flags = bit.bor(flags, FLAG.HAS_PARENS) end
			end
			if flags ~= 0 then columns[base + COLUMN.flags] = flags end
			-- Arguments are a list of any length, so they are adopted by loop rather than passed,
			-- and they are the call's children: one slice and one parent walk serve both.
			if args then
				setArgumentsAndChildren(self, index, args)
			end
				expressionIdx = index
				self.lastKind = linkKind == AST.call and "call" or "index"
			end
		end

			if expressionIdx == wrapper and groupIdx then
			-- The parentheses are gone from the tree, but not from the program: `local a, b = (f())`
			-- gives `a` one value, while `local a, b = f()` gives it all of them. The marker is what
			-- lets a formatter put the pair back. The wrapper that read the pair is not part of the
			-- statement it was written in, so it is flagged as discarded for a walker to skip.
			columns = tree.columns
			local wrapperFlags = wrapper * STRIDE + COLUMN.flags
			columns[wrapperFlags] = bit.bor(columns[wrapperFlags], FLAG.DISCARDED)
			local groupFlags = groupIdx * STRIDE + COLUMN.flags
			columns[groupFlags] = bit.bor(columns[groupFlags], FLAG.GROUPED)
			return groupIdx
		end
		return expressionIdx
	end

	return { parsePrefix = parsePrefix, parseArguments = parseArguments, parseTable = parseTable }
end

return { new = new }
