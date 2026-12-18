--[[
	Table literals: a field and its separator, the inline and broken layouts, and the decision
	between them.
]]

local Printer = require("lye-lsp.format.printer")

---@param self lye.Printer
---@param owner integer
---@param index integer
---@param indent integer
---@return nil
function Printer:writeField(owner, index, indent)
	local tree = self.tree
	local kind = tree:fieldKind(owner, index)
	if kind == "name" then
		self:emit(tree:fieldName(owner, index) or "")
		self:emit(" = ")
		self:writeExpression(tree:fieldValue(owner, index), indent)
	elseif kind == "key" then
		self:emit("[")
		self:writeExpression(tree:fieldKey(owner, index), indent)
		self:emit("] = ")
		self:writeExpression(tree:fieldValue(owner, index), indent)
	else
		self:writeExpression(tree:fieldValue(owner, index), indent)
	end
end

---@param id integer
---@return boolean
---@param self lye.Printer
function Printer:tableHasComments(id)
	local tree = self.tree
	local count = tree:fieldCount(id)
	local index = self.lines:firstCommentAtOrAfter(tree:start(id))
	while index <= self.lines.commentCount do
		local start = self.lines.commentStarts[index]
		if start > tree:stop(id) then break end
		local stop = self.lines.commentStops[index]
		local inside = false
		for position = 1, count do
			local value = assert(tree:fieldValue(id, position))
			if start >= tree:start(value) and stop <= tree:stop(value) then inside = true break end
			if tree:fieldKind(id, position) == "key" then
				local key = tree:fieldKey(id, position)
				if key and start >= tree:start(key) and stop <= tree:stop(key) then
					inside = true
					break
				end
			end
		end
		if not inside then return true end
		index += 1
	end
	return false
end

---@param id integer
---@param indent integer
---@param self lye.Printer
---@return nil
function Printer:writeTableInline(id, indent)
	local tree = self.tree
	local count = tree:fieldCount(id)
	if count == 0 then
		self:emit("{}")
		return
	end
	local trail = self.settings.trailing_table_separator == "always"
	self:emit("{ ")
	for position = 1, count do
		self:writeField(id, position, indent)
		if position < count then
			self:emit2(self:fieldSeparator(id, position), " ")
		elseif trail then
			self:emit(self:fieldSeparator(id, position))
		end
	end
	self:emit(" }")
end

---@param id integer
---@param indent integer
---@param self lye.Printer
---@return nil
function Printer:writeTableBroken(id, indent)
	local tree = self.tree
	local count = tree:fieldCount(id)
	local trail = self.settings.trailing_table_separator == "always"
	self:emit("{")
	for position = 1, count do
		self:newline()
		self:writeIndent(indent + 1)
		self:writeField(id, position, indent + 1)
		if position < count or trail then self:emit(self:fieldSeparator(id, position)) end
	end
	self:newline()
	self:writeIndent(indent)
	self:emit("}")
end

---@param id integer
---@param indent integer
---@param self lye.Printer
---@return nil
function Printer:writeTable(id, indent)
	if self:tableHasComments(id) then
		self:writeTableWithComments(id, indent)
		return
	end
	self:beginMeasure()
	self:writeTableInline(id, indent)
	local length, column, hadNewline = self:endMeasure()
	if hadNewline or self.column - 1 + length > self.maxLineLength then
		self:writeTableBroken(id, indent)
	else
		self:acceptMeasure()
		self.column = column
	end
end

---@param id integer
---@param indent integer
---@param self lye.Printer
---@return nil
function Printer:writeTableWithComments(id, indent)
	local tree = self.tree
	local count = tree:fieldCount(id)
	local trail = self.settings.trailing_table_separator == "always"
	local index = self.lines:firstCommentAtOrAfter(tree:start(id))

	---@param start integer
	---@param stop integer
	---@return boolean
	local function insideField(start, stop)
		for position = 1, count do
			local value = assert(tree:fieldValue(id, position))
			if start >= tree:start(value) and stop <= tree:stop(value) then return true end
			if tree:fieldKind(id, position) == "key" then
				local key = tree:fieldKey(id, position)
				if key and start >= tree:start(key) and stop <= tree:stop(key) then return true end
			end
		end
		return false
	end

	---@param offset integer
	local function before(offset)
		while index <= self.lines.commentCount do
			local start = self.lines.commentStarts[index]
			if start >= offset then break end
			local stop = self.lines.commentStops[index]
			if not insideField(start, stop) then
				self:newline()
				self:writeIndent(indent + 1)
				self:emitText(self.lines:commentText(index))
			end
			index += 1
		end
	end

	---@param offset integer
	local function sameLine(offset)
		local line = self.lines:lineOf(offset)
		while index <= self.lines.commentCount do
			local start = self.lines.commentStarts[index]
			if start <= offset or self.lines:lineOf(start) ~= line then break end
			local stop = self.lines.commentStops[index]
			if not insideField(start, stop) then
				self:emit(" ")
				self:emitText(self.lines:commentText(index))
			end
			index += 1
		end
	end

	self:emit("{")
	local firstStart = count > 0 and self:fieldStart(id, 1) or tree:stop(id)
	before(firstStart)
	for position = 1, count do
		before(self:fieldStart(id, position))
		self:newline()
		self:writeIndent(indent + 1)
		self:writeField(id, position, indent + 1)
		if position < count or trail then self:emit(self:fieldSeparator(id, position)) end
		sameLine(tree:stop(assert(tree:fieldValue(id, position))))
	end
	while index <= self.lines.commentCount and self.lines.commentStarts[index] <= tree:stop(id) do
		local start = self.lines.commentStarts[index]
		local stop = self.lines.commentStops[index]
		if not insideField(start, stop) then
			self:newline()
			self:writeIndent(indent + 1)
			self:emitText(self.lines:commentText(index))
		end
		index += 1
	end
	self:newline()
	self:writeIndent(indent)
	self:emit("}")
end

---@param owner integer the table literal
---@param index integer the field's position
---@return integer
---@param self lye.Printer
function Printer:fieldStart(owner, index)
	local tree = self.tree
	local kind = tree:fieldKind(owner, index)
	if kind == "name" then
		local nameStart = tree:fieldNameStart(owner, index)
		if nameStart then return nameStart end
	end
	local held
	if kind == "key" then held = assert(tree:fieldKey(owner, index)) else held = assert(tree:fieldValue(owner, index)) end
	return tree:start(held)
end

---@param owner integer the table literal
---@param index integer the field's position
---@return string
---@param self lye.Printer
function Printer:fieldSeparator(owner, index)
	if self.settings.table_separator_style then return self.separator end
	return self.tree:fieldSeparator(owner, index) or self.separator
end

---@param id integer
---@param self lye.Printer

return Printer
