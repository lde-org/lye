--[[
	Writing a statement: its keyword, its expressions, its body, and the blank lines and comments
	between one statement and the next.
]]

local Printer = require("lye-lsp.format.printer")
local ast = require("lye-parser.ast")
local KIND, FLAG = ast.KIND, ast.FLAG


-- Which list of a node a block walks. A body's list is not the same slot for every kind, and an
-- else-if body has two indexes, so the list is named rather than passed as a table: a formatter
-- that copies a list to walk it allocates on every nesting level.
local BODY_LIST, THEN_LIST, ELSE_LIST, ELSEIF_LIST = 1, 2, 3, 4
local CHILDREN_LIST, TARGET_LIST, VALUE_LIST, ITERATOR_LIST = 5, 6, 7, 8
--- The chunk's statements, already filtered into `topStatements`.
Printer.ARRAY_LIST = 9
local ARRAY_LIST = Printer.ARRAY_LIST
--- The body list, for the expression module that lays a function out.
Printer.BODY_LIST = BODY_LIST

--- One element of a node's list, by list and 1-based position.
---@param self lye.Printer
---@param owner integer
---@param list integer
---@param clause integer the else-if index, for `ELSEIF_LIST`; 0 otherwise
---@param index integer
---@return integer
function Printer:listItemAt(owner, list, clause, index)
	if list == ARRAY_LIST then return self.topStatements[index] end
	local tree = self.tree
	if list == BODY_LIST then return tree:bodyAt(owner, index) end
	if list == THEN_LIST then return tree:thenBodyAt(owner, index) end
	if list == ELSE_LIST then return tree:elseBodyAt(owner, index) end
	if list == ELSEIF_LIST then return tree:elseIfBodyAt(owner, clause, index) end
	if list == CHILDREN_LIST then return tree:childAt(owner, index) end
	if list == TARGET_LIST then return tree:targetAt(owner, index) end
	if list == VALUE_LIST then return tree:assignedValueAt(owner, index) end
	return tree:iteratorAt(owner, index)
end

--- Lay out a block's statements and the comments written between them.
---@param self lye.Printer
---@param owner integer the node whose list is written
---@param list integer which of the node's lists holds the statements
---@param clause integer the else-if index, for an else-if body; 0 otherwise
---@param count integer
---@param bodyStart integer?
---@param bodyStop integer?
---@param indent integer
---@param isChunk boolean?
---@return boolean wrote
function Printer:writeBlock(owner, list, clause, count, bodyStart, bodyStop, indent, isChunk)
	local tree = self.tree
	local cursor = bodyStart or 1
	local limit = bodyStop or #self.text
	local lastLine
	local wrote = false
	local comments = self.lines.commentCount > 0
		and self.lines:hasCommentIn(bodyStart or 1, bodyStop or #self.text)

	-- A blank line above the first function or comment is a line the writer put there, and a
	-- block whose first item it is has no previous item to remember it. Start the block with one
	-- blank line when the source has one there, so a single line survives and a run becomes one.
	if comments or count > 0 then
		local firstLine, firstIsFunction
		if count > 0 then
			local first = self:listItemAt(owner, list, clause, 1)
			firstLine = self.lines:lineOf(tree:start(first))
			firstIsFunction = tree:kind(first) == KIND["function"]
		end
		local firstIsComment = false
		if comments then
			local index = self.lines:firstCommentAtOrAfter(cursor)
			if index <= self.lines.commentCount then
				local start_ = self.lines.commentStarts[index]
				local firstStart = count > 0
						and tree:start(self:listItemAt(owner, list, clause, 1))
					or (limit + 1)
				if start_ < firstStart then
					local line = self.lines:lineOf(start_)
					if not firstLine or line < firstLine then
						firstLine, firstIsFunction, firstIsComment = line, false, true
					end
				end
			end
		end
		if firstLine and (firstIsFunction or firstIsComment)
			and firstLine > 1 and self.lines:isBlankLine(firstLine - 1) then
			lastLine = firstLine - 2
		end
	end

	for position = 1, count do
		local id = self:listItemAt(owner, list, clause, position)
		local start, stop = tree:start(id), tree:stop(id)
		if comments then
			lastLine, cursor, wrote = self:writeCommentsBefore(cursor, start, indent, lastLine, wrote)
		end
		local nodeLine = self.lines:lineOf(start)
		if wrote then self:newline() end
		if lastLine and nodeLine - lastLine > 1 then self:newline() end
		self:writeStatement(id, indent)
		lastLine = self.lines:lineOf(stop)
		cursor = stop + 1
		wrote = true

		if comments then
			local nextStart = position < count
					and tree:start(self:listItemAt(owner, list, clause, position + 1))
				or (limit + 1)
			local index = self.lines:firstCommentAtOrAfter(cursor)
			if index <= self.lines.commentCount then
				local start_ = self.lines.commentStarts[index]
				local stop_ = self.lines.commentStops[index]
				local text = self.lines:commentText(index)
				if start_ < nextStart and start_ <= self.lines:lineEndOf(stop)
					and not text:find("\n", 1, true) then
					self:emit(" ")
					self:emitText(text)
					lastLine = self.lines:lineOf(stop_)
					cursor = stop_ + 1
				end
			end
		end
	end

	if comments then
		lastLine, cursor, wrote = self:writeCommentsBefore(cursor, limit + 1, indent, lastLine, wrote)
	end

	if not isChunk and wrote and lastLine
		and self.lines:lineOf(limit) - lastLine > 1 then
		self:newline()
	end
	return wrote
end

---@param self lye.Printer
---@param id integer
---@param indent integer
---@return nil
function Printer:writeStatement(id, indent)
	local tree = self.tree
	local kind = tree:kind(id)
	local start, stop = tree:start(id), tree:stop(id)
	local isExpression = kind == KIND.call or kind == KIND.index or kind == KIND.prefix
		or kind == KIND.binary or kind == KIND.unary or kind == KIND.ternary or kind == KIND.table
	if not isExpression and self.hasComments and self.lines:hasCommentIn(start, stop) then
		if self:hasDirectComment(id) then return self:writeRawStatement(id, indent) end
	end

	if kind == KIND["if"] then
		self:writeIndent(indent)
		self:emit("if ")
		self:writeExpression(tree:condition(id), indent)
		self:emit(" then")
		local count = tree:thenBodyCount(id)
		if count < 0 then count = 0 end
		local elseIfCount = tree:elseIfCount(id)
		local elseCount = tree:elseBodyCount(id)
		if elseIfCount == 0 and elseCount < 0 and self:isCompact(id, count) then
			if count == 0 then
				self:emit(" end")
				return
			end
			self:emit(" ")
			if self:writeInlineStatement(tree:thenBodyAt(id, 1)) then
				self:emit(" end")
				return
			end
			-- The measurement wrote nothing, so lay the body out below.
			self:newline()
		else
			self:newline()
		end
		self:writeBlock(id, THEN_LIST, 0, count, tree:thenStart(id), tree:thenStop(id), indent + 1)
		for clause = 1, elseIfCount do
			local clauseCount = tree:elseIfBodyCount(id, clause)
			if clauseCount < 0 then clauseCount = 0 end
			self:newline()
			self:writeIndent(indent)
			self:emit("elseif ")
			self:writeExpression(tree:elseIfCondition(id, clause), indent)
			self:emit(" then")
			self:newline()
			self:writeBlock(id, ELSEIF_LIST, clause, clauseCount, tree:elseIfBodyStart(id, clause),
				tree:elseIfBodyStop(id, clause), indent + 1)
		end
		if elseCount >= 0 then
			self:newline()
			self:writeIndent(indent)
			self:emit("else")
			self:newline()
			self:writeBlock(id, ELSE_LIST, 0, elseCount, tree:elseStart(id), tree:elseStop(id), indent + 1)
		end
		self:newline()
		self:writeIndent(indent)
		self:emit("end")
		return
	end

	if kind == KIND["while"] then
		self:writeIndent(indent)
		self:emit("while ")
		self:writeExpression(tree:condition(id), indent)
		self:emit(" do")
		local count = tree:bodyCount(id)
		if count < 0 then count = 0 end
		if self:isCompact(id, count) then
			if count == 0 then
				self:emit(" end")
				return
			end
			self:emit(" ")
			if self:writeInlineStatement(tree:bodyAt(id, 1)) then
				self:emit(" end")
				return
			end
			self:newline()
		else
			self:newline()
		end
		self:writeBlock(id, BODY_LIST, 0, count, tree:bodyStart(id), tree:bodyStop(id), indent + 1)
		self:newline()
		self:writeIndent(indent)
		self:emit("end")
		return
	end

	if kind == KIND["repeat"] then
		self:writeIndent(indent)
		self:emit("repeat")
		local count = tree:bodyCount(id)
		if count < 0 then count = 0 end
		if self:isCompact(id, count) then
			if count == 0 then
				self:emit(" until ")
				self:writeExpression(tree:condition(id), indent)
				return
			end
			self:emit(" ")
			if self:writeInlineStatement(tree:bodyAt(id, 1)) then
				self:emit(" until ")
				self:writeExpression(tree:condition(id), indent)
				return
			end
			self:newline()
		else
			self:newline()
		end
		self:writeBlock(id, BODY_LIST, 0, count, tree:bodyStart(id), tree:bodyStop(id), indent + 1)
		self:newline()
		self:writeIndent(indent)
		self:emit("until ")
		self:writeExpression(tree:condition(id), indent)
		return
	end

	if kind == KIND.forLoop then
		self:writeIndent(indent)
		self:emit("for ")
		local names = tree:controlNameCount(id)
		if names < 0 then names = 0 end
		for index = 1, names do
			if index > 1 then self:emit(", ") end
			self:emit(tree:controlName(id, index) or "")
		end
		if tree:is(id, FLAG.NUMERIC) then
			self:emit(" = ")
			self:writeExpression(tree:fromValue(id), indent)
			self:emit(", ")
			self:writeExpression(tree:toValue(id), indent)
			local step = tree:stepValue(id)
			if step then
				self:emit(", ")
				self:writeExpression(step, indent)
			end
		else
			self:emit(" in ")
			local iterators = tree:iteratorCount(id)
			if iterators < 0 then iterators = 0 end
			self:writeExpressionList(id, ITERATOR_LIST, iterators, indent)
		end
		self:emit(" do")
		local count = tree:bodyCount(id)
		if count < 0 then count = 0 end
		if self:isCompact(id, count) then
			if count == 0 then
				self:emit(" end")
				return
			end
			self:emit(" ")
			if self:writeInlineStatement(tree:bodyAt(id, 1)) then
				self:emit(" end")
				return
			end
			self:newline()
		else
			self:newline()
		end
		self:writeBlock(id, BODY_LIST, 0, count, tree:bodyStart(id), tree:bodyStop(id), indent + 1)
		self:newline()
		self:writeIndent(indent)
		self:emit("end")
		return
	end

	if kind == KIND.doBlock then
		self:writeIndent(indent)
		self:emit("do")
		local count = tree:bodyCount(id)
		if count < 0 then count = 0 end
		if self:isCompact(id, count) then
			if count == 0 then
				self:emit(" end")
				return
			end
			self:emit(" ")
			if self:writeInlineStatement(tree:bodyAt(id, 1)) then
				self:emit(" end")
				return
			end
			self:newline()
		else
			self:newline()
		end
		self:writeBlock(id, BODY_LIST, 0, count, tree:bodyStart(id), tree:bodyStop(id), indent + 1)
		self:newline()
		self:writeIndent(indent)
		self:emit("end")
		return
	end

	if kind == KIND["function"] then return self:writeFunction(id, indent) end

	if kind == KIND.localName or kind == KIND.const then
		self:writeIndent(indent)
		self:emit2(tree:kindName(kind) or "local", " ")
		local count = tree:declarationCountAt(id)
		if count < 0 then count = 0 end
		for index = 1, count do
			local declaration = tree:declaration(tree:declarationIdAt(id, index))
			if index > 1 then self:emit(", ") end
			self:emit(declaration:name() or "")
			if declaration:isOptional() then self:emit("?") end
			local inlineType = declaration:inlineType()
			if inlineType then self:emit2(": ", inlineType) end
		end
		local values = tree:childCount(id)
		if values < 0 then values = 0 end
		if values > 0 then
			self:emit(" = ")
			self:writeExpressionList(id, CHILDREN_LIST, values, indent)
		end
		return
	end

	if kind == KIND.assignment then
		self:writeIndent(indent)
		local targets = tree:targetCount(id)
		local single
		if targets < 0 then
			targets, single = 1, tree:target(id)
		end
		for index = 1, targets do
			if index > 1 then self:emit(", ") end
			self:writeExpression(single or tree:targetAt(id, index), indent)
		end
		self:emit2(" ", tree:op(id) or "=")
		self:emit(" ")
		local values = tree:assignedValueCount(id)
		local held
		if values < 0 then
			values, held = 1, tree:valueIndex(id)
		end
		for index = 1, values do
			if index > 1 then self:emit(", ") end
			self:writeExpression(held or tree:assignedValueAt(id, index), indent)
		end
		return
	end

	if kind == KIND.returnStmt then
		self:writeIndent(indent)
		self:emit("return")
		local values = tree:childCount(id)
		if values < 0 then values = 0 end
		if values > 0 then
			self:emit(" ")
			self:writeExpressionList(id, CHILDREN_LIST, values, indent)
		end
		return
	end

	if kind == KIND.breakStmt then
		self:writeIndent(indent)
		self:emit(tree:keyword(id) or "break")
		return
	end
	if kind == KIND.gotoStmt then
		self:writeIndent(indent)
		self:emit2("goto ", tree:name(id) or "")
		return
	end
	if kind == KIND.label then
		self:writeIndent(indent)
		self:emit3("::", tree:name(id) or "", "::")
		return
	end

	if kind == KIND.call or kind == KIND.index or kind == KIND.prefix or kind == KIND.binary
		or kind == KIND.unary or kind == KIND.ternary or kind == KIND.table or kind == KIND.string
		or kind == KIND.number or kind == KIND.literal then
		self:writeIndent(indent)
		self:writeExpression(id, indent)
		return
	end

	self:writeRawStatement(id, indent)
end

return Printer
