--[[
	Whether a statement has a comment written inside its own syntax, which decides whether it is
	laid out from the tree or copied as it was written.
]]

local Printer = require("lye-lsp.format.printer")
local ast = require("lye-parser.ast")
local KIND = ast.KIND

---@param self lye.Printer
---@param id integer
---@return boolean
function Printer:hasDirectComment(id)
	local tree = self.tree
	local index = self.lines:firstCommentAtOrAfter(tree:start(id))
	local kind = tree:kind(id)
	---@param childIndex integer?
	---@return boolean
	local function inside(childIndex)
		return childIndex ~= nil and index <= self.lines.commentCount
			and self.lines.commentStarts[index] >= tree:start(childIndex)
			and self.lines.commentStops[index] <= tree:stop(childIndex)
	end
	---@param child integer?
	---@return boolean
	local function covers(child)
		return child ~= nil and self.lines.commentStarts[index] >= tree:start(child)
			and self.lines.commentStops[index] <= tree:stop(child)
	end
	while index <= self.lines.commentCount do
		local start = self.lines.commentStarts[index]
		if start > tree:stop(id) then break end
		local stop = self.lines.commentStops[index]
		local held = false
		if kind == KIND.binary then
			held = inside(tree:left(id)) or inside(tree:right(id))
		elseif kind == KIND.unary then
			held = inside(tree:operand(id))
		elseif kind == KIND.ternary then
			held = inside(tree:left(id)) or inside(tree:right(id)) or inside(tree:alternative(id))
		elseif kind == KIND.call then
			held = inside(tree:target(id))
			if not held then
				local count = tree:argCount(id)
				if count < 0 then count = 0 end
				for at = 1, count do
					if inside(tree:argAt(id, at)) then held = true break end
				end
			end
		elseif kind == KIND.index then
			held = inside(tree:target(id)) or inside(tree:key(id))
		elseif kind == KIND.table then
			return self:tableHasComments(id)
		elseif kind == KIND["function"] then
			local bodyStart, bodyStop = tree:bodyStart(id), tree:bodyStop(id)
			held = inside(tree:body(id))
				or (bodyStart ~= nil and bodyStop ~= nil
					and start >= bodyStart and stop <= bodyStop)
		elseif kind == KIND.prefix then
			held = inside(tree:group(id))
		elseif kind == KIND.localName or kind == KIND.const or kind == KIND.returnStmt then
			local count = tree:childCount(id)
			if count < 0 then count = 0 end
			for at = 1, count do
				if covers(tree:childAt(id, at)) then held = true break end
			end
		elseif kind == KIND.assignment then
			local count = tree:targetCount(id)
			if count < 0 then count = 1 end
			for at = 1, count do
				local child = count == 1 and tree:target(id) or tree:targetAt(id, at)
				if covers(child) then held = true break end
			end
			if not held then
				count = tree:assignedValueCount(id)
				if count < 0 then count = 1 end
				for at = 1, count do
					local child = count == 1 and tree:valueIndex(id) or tree:assignedValueAt(id, at)
					if covers(child) then held = true break end
				end
			end
		elseif kind == KIND["if"] then
			held = covers(tree:condition(id))
			if not held then
				local clauses = tree:elseIfCount(id)
				for clause = 1, clauses do
					if covers(tree:elseIfCondition(id, clause)) then
						held = true
						break
					end
				end
			end
			if not held then
				local thenStart, thenStop = tree:thenStart(id), tree:thenStop(id)
				local elseStart, elseStop = tree:elseStart(id), tree:elseStop(id)
				held = (thenStart and thenStop and start >= thenStart and stop <= thenStop)
					or (elseStart and elseStop and start >= elseStart and stop <= elseStop)
				if not held then
					local clauses = tree:elseIfCount(id)
					for clause = 1, clauses do
						local bodyStart, bodyStop = tree:elseIfBodyStart(id, clause),
							tree:elseIfBodyStop(id, clause)
						if bodyStart and bodyStop and start >= bodyStart and stop <= bodyStop then
							held = true
							break
						end
					end
				end
			end
		elseif kind == KIND["while"] or kind == KIND["repeat"] then
			local bodyStart, bodyStop = tree:bodyStart(id), tree:bodyStop(id)
			held = covers(tree:condition(id))
				or (bodyStart ~= nil and bodyStop ~= nil and start >= bodyStart and stop <= bodyStop)
		elseif kind == KIND.forLoop then
			local bodyStart, bodyStop = tree:bodyStart(id), tree:bodyStop(id)
			if bodyStart and bodyStop and start >= bodyStart and stop <= bodyStop then
				held = true
			else
				if covers(tree:fromValue(id)) or covers(tree:toValue(id)) or covers(tree:stepValue(id)) then
					held = true
				end
				if not held then
					local count = tree:iteratorCount(id)
					for at = 1, count do
						if covers(tree:iteratorAt(id, at)) then held = true break end
					end
				end
			end
		elseif kind == KIND.doBlock or kind == KIND["function"] then
			local bodyStart, bodyStop = tree:bodyStart(id), tree:bodyStop(id)
			held = bodyStart ~= nil and bodyStop ~= nil and start >= bodyStart and stop <= bodyStop
		end
		if not held then return true end
		index += 1
	end
	return false
end

--- Lay out the whole document.
---@param insertFinalNewline boolean?
---@return string

return Printer
