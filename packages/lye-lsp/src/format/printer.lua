--[[
	The document printer. It walks the parser's tree and writes the engine's style straight into
	a `string.buffer`: no intermediate strings, no per-node tables, and no line arrays.

	The tree is the source of truth for what a statement is. The lexer's comments and line
	boundaries are the only trivia that survives: one blank line between things, comments where
	they were written, and the exact bytes of a literal. A statement whose comments sit inside its
	own syntax is copied as it was written, reindented.
]]

local ffi = require("ffi")
local buffer = require("string.buffer")
local Source = require("lye-lsp.format.source")
local ast = require("lye-parser.ast")

local FLAG = ast.FLAG

pcall(ffi.cdef, [[void *memchr(const void *s, int c, size_t n);]])

---@class lye.Printer
---@field text string
---@field tree lye.Tree
---@field texts string[]
---@field settings table<string, string|number>
---@field unit string
---@field unitLen integer
---@field indentByte integer
---@field separator string
---@field maxLineLength integer
---@field out string.buffer
---@field data ffi.array<ffi.uint8_t>
---@field capacity integer
---@field length integer
---@field measureDepth integer
---@field measureStack { length: integer, column: integer, had: boolean, noBreak: boolean }[]
---@field measureEnd integer
---@field sourcePtr ffi.ptr<ffi.char>
---@field column integer
---@field hadNewline boolean
---@field noBreak boolean
---@field chainDepth integer
---@field hasComments boolean
---@field chainArrays table<integer, ffi.array<ffi.int32_t>>
---@field topStatements ffi.array<ffi.int32_t>
---@field lines lye.Source
---@field ARRAY_LIST integer
---@field BODY_LIST integer
local Printer = {}
Printer.__index = Printer

--- The string a table's members are separated with, when the source did not say.
---@param settings table<string, string|number>
---@return string
local function tableSeparator(settings)
	return settings.table_separator_style == "semicolon" and ";" or ","
end

---@param source string
---@param tree lye.Tree
---@param settings table<string, string|number>?
---@param unit string one indentation level
---@return lye.Printer
function Printer.new(source, tree, settings, unit)
	local self = setmetatable({}, Printer)
	self.out = buffer.new(256)
	self.capacity = #source + 256
	self.data = ffi.new("uint8_t[?]", self.capacity)
	self.length = 0
	self.measureDepth = 0
	self.measureStack = {}
	self.chainDepth = 0
	self.chainArrays = {}
	self.lines = Source.new(source, tree.tokens)
	self:reset(source, tree, settings, unit)
	return self
end

--- Point an existing printer at another file, keeping its buffers and indexes. A process that
--- formats many files then allocates for the largest one, not for each one.
---@param source string
---@param tree lye.Tree
---@param settings table<string, string|number>?
---@param unit string one indentation level
---@return nil
function Printer:reset(source, tree, settings, unit)
	self.text = source
	self.tree = tree
	self.texts = tree.tokens.texts
	self.settings = settings or {}
	unit = unit or "\t"
	if unit ~= self.unit then
		self.unit = unit
		self.unitLen = #unit
		self.indentByte = unit:byte(1)
	end
	self.separator = tableSeparator(self.settings)
	self.maxLineLength = tonumber(self.settings.max_line_length) or 120
	self.sourcePtr = ffi.cast("const char*", source)
	self.column = 1
	self.hadNewline = false
	self.noBreak = false
	self.measureDepth = 0
	self.chainDepth = 0
	self.out:reset()
	self.length = 0
	self.hasComments = false
	local needed = #source + 256
	if self.capacity < needed then
		self.capacity = needed
		self.data = ffi.new("uint8_t[?]", self.capacity)
	end
	self.lines:reset(source, tree.tokens)
	self.hasComments = self.lines.commentCount > 0
end

--- Make room for `size` more bytes. The buffer grows by doubling and keeps what is written.
---@param size integer
---@return nil
function Printer:ensure(size)
	local needed = self.length + size
	if needed <= self.capacity then return end
	local capacity = self.capacity
	while capacity < needed do capacity *= 2 end
	local data = ffi.new("uint8_t[?]", capacity)
	if self.length > 0 then ffi.copy(data, self.data, self.length) end
	self.data = data
	self.capacity = capacity
end

--- Whether a node is short enough that even generous formatting cannot reach the line limit.
--- Measuring it would write it twice; most calls and tables are far below the limit.
---@param id integer
---@return boolean
function Printer:shortEnough(id)
	local tree = self.tree
	return self.column - 1 + (tree:stop(id) - tree:start(id) + 1) * 2 + 8 <= self.maxLineLength
end

---@param level integer
---@return nil
function Printer:writeIndent(level)
	local bytes = level * self.unitLen
	if bytes <= 0 then return end
	local needed = self.length + bytes
	if needed > self.capacity then self:ensure(bytes) end
	local data = self.data
	local at = self.length
	local byte = self.indentByte
	for index = 0, bytes - 1 do data[at + index] = byte end
	self.length = needed
	self.column += bytes
end

--- Write text that holds no newline.
---@param text string
---@return nil
function Printer:emit(text)
	local bytes = #text
	local needed = self.length + bytes
	if needed > self.capacity then self:ensure(bytes) end
	local data = self.data
	local at = self.length
	if bytes <= 32 then
		for index = 1, bytes do data[at + index - 1] = text:byte(index) end
	else
		ffi.copy(data + at, text, bytes)
	end
	self.length = needed
	self.column += bytes
end

--- Write two pieces of text that hold no newline.
---@param first string
---@param second string
---@return nil
function Printer:emit2(first, second)
	local a, b = #first, #second
	local needed = self.length + a + b
	if needed > self.capacity then self:ensure(a + b) end
	local data = self.data
	local at = self.length
	if a <= 32 then
		for index = 1, a do data[at + index - 1] = first:byte(index) end
	else
		ffi.copy(data + at, first, a)
	end
	at += a
	if b <= 32 then
		for index = 1, b do data[at + index - 1] = second:byte(index) end
	else
		ffi.copy(data + at, second, b)
	end
	self.length = needed
	self.column += a + b
end

--- Write three pieces of text that hold no newline.
---@param first string
---@param second string
---@param third string
---@return nil
function Printer:emit3(first, second, third)
	local a, b, c = #first, #second, #third
	local needed = self.length + a + b + c
	if needed > self.capacity then self:ensure(a + b + c) end
	local data = self.data
	local at = self.length
	if a <= 32 then
		for index = 1, a do data[at + index - 1] = first:byte(index) end
	else
		ffi.copy(data + at, first, a)
	end
	at += a
	if b <= 32 then
		for index = 1, b do data[at + index - 1] = second:byte(index) end
	else
		ffi.copy(data + at, second, b)
	end
	at += b
	if c <= 32 then
		for index = 1, c do data[at + index - 1] = third:byte(index) end
	else
		ffi.copy(data + at, third, c)
	end
	self.length = needed
	self.column += a + b + c
end

--- Write text that may hold newlines.
---@param text string
---@return nil
function Printer:emitText(text)
	local bytes = #text
	local needed = self.length + bytes
	if needed > self.capacity then self:ensure(bytes) end
	local data = self.data
	local at = self.length
	if bytes <= 32 then
		for index = 1, bytes do data[at + index - 1] = text:byte(index) end
	else
		ffi.copy(data + at, text, bytes)
	end
	self.length = needed
	local newline = text:find("\n[^\n]*$")
	if newline then
		self.column = bytes - newline + 1
		self.hadNewline = true
	else
		self.column += bytes
	end
end

--- Write a slice of the source without making a string for it.
---@param from integer
---@param to integer
---@return nil
function Printer:emitSource(from, to)
	local bytes = to - from + 1
	if bytes <= 0 then return end
	local needed = self.length + bytes
	if needed > self.capacity then self:ensure(bytes) end
	local data = self.data
	local at = self.length
	if bytes <= 32 then
		local hadNewline = false
		for index = 0, bytes - 1 do
			local byte = self.text:byte(from + index)
			data[at + index] = byte
			if byte == 10 then hadNewline = true end
		end
		self.length = needed
		if hadNewline then
			self.column = to - self.lines:lineStartOf(to) + 1
			self.hadNewline = true
		else
			self.column += bytes
		end
		return
	end
	local ptr = self.sourcePtr + (from - 1)
	ffi.copy(data + at, ptr, bytes)
	self.length = needed
	if ffi.C.memchr(ptr, 10, bytes) ~= nil then
		self.column = to - self.lines:lineStartOf(to) + 1
		self.hadNewline = true
	else
		self.column += bytes
	end
end

---@return nil
function Printer:newline()
	local at = self.length
	if at + 1 > self.capacity then self:ensure(1) end
	self.data[at] = 10
	self.length = at + 1
	self.column = 1
	self.hadNewline = true
end

--- Measure what is written next. The bytes are written into the output buffer directly; a
--- rejected measurement moves the length back and the next layout overwrites them.
---@param self lye.Printer
---@return nil
function Printer:beginMeasure()
	local depth = self.measureDepth + 1
	self.measureDepth = depth
	local saved = self.measureStack[depth]
	if not saved then
		saved = {}
		self.measureStack[depth] = saved
	end
	saved.length = self.length
	saved.column = self.column
	saved.had = self.hadNewline
	saved.noBreak = self.noBreak
	self.hadNewline = false
	self.noBreak = true
end

---@param self lye.Printer
---@return integer length
---@return integer column
---@return boolean hadNewline
function Printer:endMeasure()
	local depth = self.measureDepth
	local saved = assert(self.measureStack[depth])
	local length = self.length - saved.length
	local column = self.column
	local hadNewline = self.hadNewline
	self.measureEnd = self.length
	self.length = saved.length
	self.column = saved.column
	self.hadNewline = saved.had
	self.noBreak = saved.noBreak
	self.measureDepth = depth - 1
	return length, column, hadNewline
end

--- Keep what the last measurement wrote.
---@return nil
function Printer:acceptMeasure()
	self.length = self.measureEnd
end

--- The statements of the chunk, in source order.
---@return ffi.array<ffi.int32_t>
---@return integer
function Printer:topLevel()
	local tree = self.tree
	local limit = tree:statementCount()
	local list = self.topStatements
	if not list or ffi.sizeof(list) < (limit + 1) * 4 then
		list = ffi.new("int32_t[?]", limit + 1)
		self.topStatements = list
	end
	local count = 0
	for at = 1, limit do
		local id = tree:statementAt(at)
		if tree:depth(id) == 0 and tree:is(id, FLAG.STATEMENT) then
			count += 1
			list[count] = id
		end
	end
	return list, count
end

--- Write the comments that start before an offset.
---@param self lye.Printer
---@param insertFinalNewline boolean?
---@return string
function Printer:render(insertFinalNewline)
	local _, count = self:topLevel()
	self:writeBlock(0, Printer.ARRAY_LIST, 0, count, 1, #self.text, 0, true)
	if insertFinalNewline and self.length > 0 and self.data[self.length - 1] ~= 10 then
		self:newline()
	end
	self.out:set(self.data, self.length)
	return self.out:tostring()
end

return Printer
