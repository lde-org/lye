--[[
	Comments and statements whose own syntax holds a comment: they are copied as written and
	reindented, because no expression walk can reproduce where the comment sat.
]]

local Printer = require("lye-lsp.format.printer")

---@param self lye.Printer
---@param from integer
---@param to integer
---@param indent integer
---@param lastLine integer?
---@param wrote boolean
---@return integer? lastLine
---@return integer cursor
---@return boolean wrote
function Printer:writeCommentsBefore(from, to, indent, lastLine, wrote)
	local index = self.lines:firstCommentAtOrAfter(from)
	while index <= self.lines.commentCount do
		local start = self.lines.commentStarts[index]
		if start >= to then break end
		local commentLine = self.lines:lineOf(start)
		if wrote then self:newline() end
		if lastLine and commentLine - lastLine > 1 then self:newline() end
		self:writeComment(index, indent)
		lastLine = self.lines:lineOf(self.lines.commentStops[index])
		from = self.lines.commentStops[index] + 1
		wrote = true
		index += 1
	end
	return lastLine, from, wrote
end

---@param self lye.Printer
---@param index integer
---@param indent integer
---@return nil
function Printer:writeComment(index, indent)
	local start = self.lines.commentStarts[index]
	local stop = self.lines.commentStops[index]
	local text = self.lines:commentText(index)
	if not text:find("\n", 1, true) then
		self:writeIndent(indent)
		self:emit(text)
		return
	end

	local baseStart = self.lines:lineStartOf(start)
	local baseLen = start - baseStart
	local line = self.lines:lineOf(start)
	local first = true
	while true do
		local lineStart = self.lines.lineStarts[line]
		local lineStop = math.min(self.lines:lineEndOf(lineStart), stop)
		local from = first and start or lineStart
		if not first then
			local limit = math.min(from + baseLen - 1, lineStop)
			while from <= limit do
				local byte = self.text:byte(from)
				if byte ~= 32 and byte ~= 9 then break end
				from += 1
			end
		end
		self:writeIndent(indent)
		if from <= lineStop then self:emitSource(from, lineStop) end
		first = false
		if lineStop >= stop then break end
		self:newline()
		line += 1
	end
end

--- Write a statement copied from the source, reindented as a unit. Lines inside a multi-line
--- literal are copied exactly.
---@param self lye.Printer
---@param id integer
---@param indent integer
---@return nil
function Printer:writeRawStatement(id, indent)
	local tree = self.tree
	local from = tree:start(id)
	local to = tree:stop(id)
	local baseStart = self.lines:lineStartOf(from)
	local baseLen = from - baseStart
	local line = self.lines:lineOf(from)
	local first = true
	while true do
		local lineStart = self.lines.lineStarts[line]
		local lineStop = math.min(self.lines:lineEndOf(lineStart), to)
		if first then
			self:writeIndent(indent)
			self:emitSource(from, lineStop)
			first = false
		elseif self.lines:isProtectedLine(lineStart) then
			self:emitSource(lineStart, lineStop)
		else
			local start = lineStart
			local limit = math.min(start + baseLen - 1, lineStop)
			while start <= limit do
				local byte = self.text:byte(start)
				if byte ~= 32 and byte ~= 9 then break end
				start += 1
			end
			self:newline()
			self:writeIndent(indent)
			self:emitSource(start, lineStop)
		end
		if lineStop >= to then break end
		line += 1
	end
end

--- Whether a statement can be written on the line its block header is on.
---@param self lye.Printer
---@param id integer
---@param count integer
---@return boolean
function Printer:isCompact(id, count)
	local tree = self.tree
	local start, stop = tree:start(id), tree:stop(id)
	if self.lines:lineOf(start) ~= self.lines:lineOf(stop) then return false end
	if count > 1 then return false end
	if self.hasComments and self.lines:hasCommentIn(start, stop) then return false end
	return true
end

--- Measure one statement at indent 0 and copy it when it stays on one line.
---@param self lye.Printer
---@param id integer
---@return boolean
function Printer:writeInlineStatement(id)
	self:beginMeasure()
	self:writeStatement(id, 0)
	local _, column, hadNewline = self:endMeasure()
	if hadNewline then return false end
	self:acceptMeasure()
	self.column = column
	return true
end

return Printer
