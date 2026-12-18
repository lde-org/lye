--[[
	Expression layout. The tree already holds the grouping the parser worked out; this module
	only decides where a pair of parentheses is needed to keep the same tree when the text is
	read again, and writes the operators with the spaces the engine's style asks for.
]]

local Parser = require("lye-parser")
local ast = require("lye-parser.ast")
local Printer = require("lye-lsp.format.printer")
local KIND, FLAG = ast.KIND, ast.FLAG

local TERNARY_LEVEL = 0
local UNARY_LEVEL = 12
local PRIMARY_LEVEL = 14

---@type table<string, integer>
local LEVEL = {}
for operator, level in pairs(Parser.BINARY_LEVEL or {}) do LEVEL[operator] = level end
LEVEL["^"] = 13

---@param tree lye.Tree
---@param id integer
local function levelOf(tree, id)
	local kind = tree:kind(id)
	if kind == KIND.binary then return LEVEL[tree:op(id) or ""] or 1 end
	if kind == KIND.unary then return UNARY_LEVEL end
	if kind == KIND.ternary then return TERNARY_LEVEL end
	return PRIMARY_LEVEL
end

--- Whether an operand needs a pair of parentheses of its own.
---@param tree lye.Tree
---@param id integer
---@param parentLevel integer
---@param isRight boolean
---@param parentOp string?
local function needsParens(tree, id, parentLevel, isRight, parentOp)
	if parentOp == "^" and tree:kind(id) == KIND.unary then return false end
	local held = levelOf(tree, id)
	if held < parentLevel then return true end
	if held > parentLevel then return false end
	if parentOp == ".." then return false end
	if parentOp == "^" or parentOp == "??" then return not isRight end
	return isRight
end

---@param text string
local function isLineComment(text)
	return text:byte(1) == 45 and text:byte(2) == 45 and text:find("^%-%-%[=*%[") == nil
end

---@param self lye.Printer
---@param index integer?
---@param indent integer
---@param parentLevel integer?
---@param isRight boolean?
---@param parentOp string?
---@return nil
function Printer:writeOperand(index, indent, parentLevel, isRight, parentOp)
	if not index then return end
	local tree = self.tree
	local kind = tree:kind(index)
	local grouped = tree:is(index, FLAG.GROUPED)
	if not grouped then
		if kind == KIND.literal then
			self:emit(tree:text(index) or "")
			return
		end
		if kind == KIND.string or kind == KIND.number then
			self:emitSource(tree:start(index), tree:stop(index))
			return
		end
		if kind == KIND.prefix and not tree:group(index) then
			self:emit(tree:callee(index) or "")
			return
		end
	end
	-- An arrow body reaches as far right as it can. A converted function must be grouped when
	-- it is an operand, or the operator after it would be read as part of the body.
	local arrowLike = kind == KIND["function"] and not tree:is(index, FLAG.ARROW)
		and self:arrowReturn(index) ~= nil
	local wrap = grouped
		or (arrowLike and parentLevel ~= nil)
		or (parentLevel ~= nil and needsParens(tree, index, parentLevel, isRight == true, parentOp))
	if wrap then self:emit("(") end
	if self.hasComments and self:hasDirectComment(index) then
		self:writeCommentedExpression(index, indent)
	else
		self:writePlainExpression(index, indent)
	end
	if wrap then self:emit(")") end
end

---@param index integer?
---@param indent integer
---@param self lye.Printer
---@return nil
function Printer:writeExpression(index, indent)
	self:writeOperand(index, indent, nil, false, nil)
end

--- Write comments in one gap between two children. Returns whether the last one ended its line.
---@param from integer
---@param to integer
---@param indent integer
---@return boolean
---@param self lye.Printer
function Printer:writeGapComments(from, to, indent)
	local endsLine = false
	local index = self.lines:firstCommentAtOrAfter(from)
	while index <= self.lines.commentCount do
		local start = self.lines.commentStarts[index]
		if start > to then break end
		local stop = self.lines.commentStops[index]
		if stop <= to then
			local text = self.lines:commentText(index)
			self:emit(" ")
			self:emitText(text)
			endsLine = isLineComment(text)
			if endsLine then
				self:newline()
				self:writeIndent(indent + 1)
			end
		end
		index += 1
	end
	return endsLine
end

---@param id integer
---@param indent integer
---@param self lye.Printer
---@return nil
function Printer:writeCommentedExpression(id, indent)
	local tree = self.tree
	local kind = tree:kind(id)

	if kind == KIND.binary then
		local left, right = assert(tree:left(id)), assert(tree:right(id))
		local op = tree:op(id)
		self:writeOperand(left, indent, levelOf(tree, id), false, op)
		local endsLine = self:writeGapComments(tree:stop(left), tree:start(right), indent)
		if not endsLine then self:emit3(" ", op or "?", " ")
		else self:emit2(op or "?", " ") end
		self:writeOperand(right, indent, levelOf(tree, id), true, op)
		return
	end

	if kind == KIND.unary then
		local op = tree:op(id) or "not"
		self:emit2(op, " ")
		local operand = assert(tree:operand(id))
		local endsLine = self:writeGapComments(tree:start(id) + #op, tree:start(operand), indent)
		if not endsLine then self:emit(" ") end
		self:writeOperand(operand, indent, UNARY_LEVEL, false, op)
		return
	end

	if kind == KIND.index then
		local target = assert(tree:target(id))
		self:writeOperand(target, indent, PRIMARY_LEVEL, false, "suffix")
		local endsLine = self:writeGapComments(tree:stop(target), tree:stop(id), indent)
		if not endsLine then self:emit(" ") end
		local safe = tree:is(id, FLAG.SAFE)
		local dynamic = tree:is(id, FLAG.DYNAMIC)
		if safe then
			if dynamic then
				self:emit("?.[")
				self:writeExpression(tree:key(id), indent)
				self:emit("]")
			else
				self:emit2("?.", tree:field(id) or "")
			end
		elseif dynamic then
			self:emit("[")
			self:writeExpression(tree:key(id), indent)
			self:emit("]")
		else
			self:emit2(".", tree:field(id) or "")
		end
		return
	end

	if kind == KIND.call then
		if (tree:is(id, FLAG.PARENS_KNOWN) and not tree:is(id, FLAG.HAS_PARENS))
			or tree:is(id, FLAG.SAFE) then
			self:emitSource(tree:start(id), tree:stop(id))
			return
		end
		local target = assert(tree:target(id))
		self:writeOperand(target, indent, PRIMARY_LEVEL, false, "suffix")
		if tree:is(id, FLAG.METHOD) then self:emit2(":", tree:field(id) or "") end
		self:emit("(")
		local previous = tree:stop(target)
		local count = tree:argCount(id)
		if count < 0 then count = 0 end
		for position = 1, count do
			local argument = tree:argAt(id, position)
			local endsLine = self:writeGapComments(previous, tree:start(argument), indent)
			if position > 1 then self:emit(", ") end
			if count > 0 and not endsLine and previous > tree:stop(target) then self:emit(" ") end
			self:writeExpression(argument, indent)
			previous = tree:stop(argument)
		end
		local endsLine = self:writeGapComments(previous, tree:stop(id), indent)
		if not endsLine and previous > tree:stop(target) then self:emit(" ") end
		self:emit(")")
		return
	end

	if kind == KIND.ternary then
		local condition = assert(tree:left(id))
		local thenNode = assert(tree:right(id))
		local alternative = assert(tree:alternative(id))
		self:writeOperand(condition, indent, TERNARY_LEVEL, false, "?")
		local endsLine = self:writeGapComments(tree:stop(condition), tree:start(thenNode), indent)
		if not endsLine then self:emit(" ") end
		self:emit("? ")
		local held = thenNode
		local grouped = held ~= nil and not tree:is(held, FLAG.GROUPED)
			and tree:kind(held) == KIND["function"]
			and not tree:is(held, FLAG.ARROW) and self:arrowReturn(held) ~= nil
		if grouped then
			self:emit("(")
			self:writeExpression(thenNode, indent)
			self:emit(")")
		else
			self:writeExpression(thenNode, indent)
		end
		endsLine = self:writeGapComments(tree:stop(thenNode), tree:start(alternative), indent)
		if not endsLine then self:emit(" ") end
		self:emit(": ")
		self:writeExpression(alternative, indent)
		return
	end

	if kind == KIND.table then return self:writeTableWithComments(id, indent) end
	self:emitSource(tree:start(id), tree:stop(id))
end

---@param id integer
---@param indent integer
---@param self lye.Printer
---@return nil
function Printer:writePlainExpression(id, indent)
	local tree = self.tree
	local kind = tree:kind(id)

	if kind == KIND.prefix then
		local group = tree:group(id)
		if group then
			self:emit("(")
			self:writeExpression(group, indent)
			self:emit(")")
			return
		end
		local callee = tree:callee(id)
		if callee then
			self:emit(callee)
			return
		end
		self:emitSource(tree:start(id), tree:stop(id))
		return
	end

	if kind == KIND.index or kind == KIND.call then
		local target = tree:target(id)
		local targetKind = target and tree:kind(target)
		if not self.noBreak and targetKind
			and (targetKind == KIND.call or targetKind == KIND.index) then
			self:writeChain(id, indent)
			return
		end
		self:writeOperand(target, indent, PRIMARY_LEVEL, false, "suffix")
		self:writeSuffix(id, indent)
		return
	end

	if kind == KIND.binary then
		local level = levelOf(tree, id)
		local op = tree:op(id)
		self:writeOperand(tree:left(id), indent, level, false, op)
		self:emit3(" ", op or "?", " ")
		self:writeOperand(tree:right(id), indent, level, true, op)
		return
	end

	if kind == KIND.unary then
		local op = tree:op(id) or "not"
		self:emit(op)
		local operand = assert(tree:operand(id))
		if op == "not" then
			self:emit(" ")
		elseif op == "-" and tree:kind(operand) == KIND.unary and tree:op(operand) == "-" then
			self:emit(" ")
		end
		self:writeOperand(operand, indent, UNARY_LEVEL, false, op)
		return
	end

	if kind == KIND.ternary then
		self:writeOperand(tree:left(id), indent, TERNARY_LEVEL, false, "?")
		self:emit(" ? ")
		local held = tree:right(id)
		local grouped = held ~= nil and not tree:is(held, FLAG.GROUPED)
			and (tree:kind(held) == KIND.ternary
				or (tree:kind(held) == KIND["function"] and not tree:is(held, FLAG.ARROW)
					and self:arrowReturn(held) ~= nil))
		if grouped then
			self:emit("(")
			self:writeExpression(held, indent)
			self:emit(")")
		else
			self:writeExpression(held, indent)
		end
		self:emit(" : ")
		self:writeOperand(tree:alternative(id), indent, TERNARY_LEVEL, true, "?")
		return
	end

	if kind == KIND["function"] then
		self:writeFunction(id, indent)
		return
	end
	if kind == KIND.table then
		self:writeTable(id, indent)
		return
	end
	if kind == KIND.string or kind == KIND.number then
		self:emitSource(tree:start(id), tree:stop(id))
		return
	end
	if kind == KIND.literal then
		self:emit(tree:text(id) or "")
		return
	end
	self:emitSource(tree:start(id), tree:stop(id))
end

---@param owner integer the table literal
---@param index integer the field's position
---@param indent integer
---@param self lye.Printer

return Printer
