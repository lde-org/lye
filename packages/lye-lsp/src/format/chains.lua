--[[
	Call, index and method suffixes: a chain stays on one line when it fits, and breaks before each
	suffix from a measured point when it does not.
]]

local ffi = require("ffi")
local Printer = require("lye-lsp.format.printer")
local ast = require("lye-parser.ast")
local KIND, FLAG = ast.KIND, ast.FLAG

-- A suffix's base is written as a primary: the chain says where its parentheses go, and the
-- operand writer needs the level the expression layout gives an atom with no precedence.
local PRIMARY_LEVEL = 14

---@param self lye.Printer
---@param owner integer
---@param list integer
---@param count integer
---@param indent integer
---@return nil
function Printer:writeExpressionList(owner, list, count, indent)
	for index = 1, count do
		if index > 1 then self:emit(", ") end
		self:writeExpression(self:listItemAt(owner, list, 0, index), indent)
	end
end

---@param self lye.Printer
---@param id integer
---@return nil
function Printer:writeCallPrefix(id)
	local tree = self.tree
	if tree:is(id, FLAG.METHOD) then
		if tree:is(id, FLAG.SAFE) then self:emit("?.:") else self:emit(":") end
		self:emit(tree:field(id) or "")
	elseif tree:is(id, FLAG.SAFE) then
		self:emit("?.")
	end
end

--- Whether a call writes its argument list between parentheses, as the settings and the shape
--- of the list decide.
---@param self lye.Printer
---@param id integer
---@param count integer
---@return boolean
function Printer:callHasParens(id, count)
	local tree = self.tree
	local hasParens = not tree:is(id, FLAG.PARENS_KNOWN) or tree:is(id, FLAG.HAS_PARENS)
	local setting = self.settings.call_arg_parentheses
	local only = count == 1 and tree:argAt(id, 1) or nil
	if setting == "always" then
		hasParens = true
	elseif setting == "none" then
		hasParens = not (only ~= nil
			and (tree:kind(only) == KIND.string or tree:kind(only) == KIND.table))
	end
	return hasParens
end

--- The one argument a call may write without parentheses, when it is a string or a table.
---@param self lye.Printer
---@param id integer
---@param count integer
---@return integer?
function Printer:bareArgument(id, count)
	if count ~= 1 then return nil end
	local only = self.tree:argAt(id, 1)
	local kind = self.tree:kind(only)
	if kind == KIND.string or kind == KIND.table then return only end
end

---@param self lye.Printer
---@param id integer
---@param indent integer
---@return nil
function Printer:writeSuffixInline(id, indent)
	local tree = self.tree
	if tree:kind(id) == KIND.index then
		if tree:is(id, FLAG.SAFE) then
			if tree:is(id, FLAG.DYNAMIC) then
				self:emit("?.[")
				self:writeExpression(tree:key(id), indent)
				self:emit("]")
			else
				self:emit2("?.", tree:field(id) or "")
			end
		elseif tree:is(id, FLAG.DYNAMIC) then
			self:emit("[")
			self:writeExpression(tree:key(id), indent)
			self:emit("]")
		else
			self:emit2(".", tree:field(id) or "")
		end
		return
	end

	self:writeCallPrefix(id)
	local count = tree:argCount(id)
	if count < 0 then count = 0 end
	if count == 0 then
		self:emit("()")
		return
	end
	if not self:callHasParens(id, count) and not tree:is(id, FLAG.SAFE) then
		local only = self:bareArgument(id, count)
		if only then
			self:writeExpression(only, indent)
			return
		end
	end
	self:emit("(")
	for position = 1, count do
		if position > 1 then self:emit(", ") end
		self:writeExpression(tree:argAt(id, position), indent)
	end
	self:emit(")")
end

---@param id integer
---@param indent integer
---@param self lye.Printer
---@return nil
function Printer:writeSuffixBroken(id, indent)
	local tree = self.tree
	self:writeCallPrefix(id)
	self:emit("(")
	local count = tree:argCount(id)
	if count < 0 then count = 0 end
	for position = 1, count do
		self:newline()
		self:writeIndent(indent + 1)
		self:writeExpression(tree:argAt(id, position), indent + 1)
		if position < count then self:emit(",") end
	end
	self:newline()
	self:writeIndent(indent)
	self:emit(")")
end

---@param id integer
---@param indent integer
---@param self lye.Printer
---@return nil
function Printer:writeSuffix(id, indent)
	local tree = self.tree
	if tree:kind(id) == KIND.index then return self:writeSuffixInline(id, indent) end
	local count = tree:argCount(id)
	if count < 0 then count = 0 end
	if count == 0 then return self:writeSuffixInline(id, indent) end
	if not self:callHasParens(id, count) and not tree:is(id, FLAG.SAFE) then
		if self:bareArgument(id, count) then return self:writeSuffixInline(id, indent) end
	end
	if self.noBreak or self:shortEnough(id) then return self:writeSuffixInline(id, indent) end
	self:beginMeasure()
	self:writeSuffixInline(id, indent)
	local length, column, hadNewline = self:endMeasure()
	if hadNewline or self.column - 1 + length <= self.maxLineLength then
		self:acceptMeasure()
		self.column = column
		if hadNewline then self.hadNewline = true end
	else
		self:writeSuffixBroken(id, indent)
	end
end

---@param self lye.Printer
---@param id integer
---@return ffi.array<ffi.int32_t>
---@return integer baseIndex
---@return integer count
function Printer:collectChain(id)
	local tree = self.tree
	local depth = self.chainDepth + 1
	self.chainDepth = depth
	local slots = self.chainArrays[depth]
	if not slots then
		slots = ffi.new("int32_t[?]", 64)
		self.chainArrays[depth] = slots
	end
	local count = 0
	local current = id
	while true do
		local kind = tree:kind(current)
		if kind ~= KIND.call and kind ~= KIND.index then break end
		local target = tree:target(current)
		if not target then break end
		count += 1
		if count > ffi.sizeof(slots) / 4 - 1 then
			local bigger = ffi.new("int32_t[?]", count * 2)
			for index = 1, count - 1 do bigger[index] = slots[index] end
			slots = bigger
			self.chainArrays[depth] = slots
		end
		slots[count] = current
		local targetKind = tree:kind(target)
		if targetKind ~= KIND.call and targetKind ~= KIND.index then
			for left = 1, math.floor(count / 2) do
				local right = count - left + 1
				slots[left], slots[right] = slots[right], slots[left]
			end
			return slots, target, count
		end
		current = target
	end
	-- Not a chain: the caller still owns the depth and will restore it.
	return slots, tree:target(id) or id, 0
end

---@param self lye.Printer
---@param slots ffi.array<ffi.int32_t>
---@param count integer
---@param base integer
---@param indent integer
---@return nil
function Printer:writeChainInline(slots, count, base, indent)
	self:writeExpression(base, indent)
	for index = 1, count do
		self:writeSuffixInline(slots[index], indent)
	end
end

---@param self lye.Printer
---@param id integer
---@param indent integer
---@return nil
function Printer:writeChain(id, indent)
	local slots, base, count = self:collectChain(id)
	if count < 2 then
		self.chainDepth -= 1
		self:writeOperand(self.tree:target(id), indent, PRIMARY_LEVEL, false, "suffix")
		self:writeSuffix(id, indent)
		return
	end
	if self.noBreak or self:shortEnough(id) then
		self:writeChainInline(slots, count, base, indent)
		self.chainDepth -= 1
		return
	end
	self:beginMeasure()
	self:writeChainInline(slots, count, base, indent)
	local length, column, hadNewline = self:endMeasure()
	if hadNewline or self.column - 1 + length <= self.maxLineLength then
		self:acceptMeasure()
		self.column = column
		if hadNewline then self.hadNewline = true end
		self.chainDepth -= 1
		return
	end

	self:writeExpression(base, indent)
	local first = 1
	while first <= count do
		local held = slots[first]
		self:writeSuffix(held, indent)
		first += 1
		if self.tree:kind(held) == KIND.call then break end
	end
	if first <= count then
		self:newline()
		self:writeIndent(indent + 1)
	end
	local padBytes = (indent + 1) * self.unitLen
	while first <= count do
		local held = slots[first]
		self:beginMeasure()
		self:writeSuffixInline(held, indent + 1)
		local innerLength, innerColumn, innerHad = self:endMeasure()
		if not innerHad and self.column - 1 + innerLength <= self.maxLineLength then
			self:acceptMeasure()
			self.column = innerColumn
		else
			if self.column > padBytes + 1 then
				self:newline()
				self:writeIndent(indent + 1)
				self:beginMeasure()
				self:writeSuffixInline(held, indent + 1)
				innerLength, innerColumn, innerHad = self:endMeasure()
			end
			if not innerHad and self.column - 1 + innerLength <= self.maxLineLength then
				self:acceptMeasure()
			self.column = innerColumn
			else
				self:writeSuffixBroken(held, indent + 1)
			end
		end
		first += 1
	end
	self.chainDepth -= 1
end


return Printer
