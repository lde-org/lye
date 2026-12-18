--[[
	Function parameters, arrows, and the whole function expression, laid out from its tree.
]]

local Printer = require("lye-lsp.format.printer")
local ast = require("lye-parser.ast")
local KIND, FLAG = ast.KIND, ast.FLAG

---@param self lye.Printer
---@param id integer
---@return nil
function Printer:writeParameters(id)
	local tree = self.tree
	local written = false
	local count = tree:parameterCount(id)
	if count < 0 then count = 0 end
	for index = 1, count do
		local parameter = tree:declaration(tree:parameterIdAt(id, index))
		if not parameter:isImplicit() then
			if written then self:emit(", ") end
			self:emit(parameter:name() or "")
			if parameter:isOptional() then self:emit("?") end
			local inlineType = parameter:inlineType()
			if inlineType then
				self:emit(": ")
				self:emitText(inlineType)
			end
			written = true
		end
	end
	if tree:is(id, FLAG.VARIADIC) then
		if written then self:emit(", ") end
		self:emit("...")
		local inlineVariadic = tree:inlineVariadic(id)
		if inlineVariadic then
			self:emit(": ")
			self:emitText(inlineVariadic)
		end
	end
end

--- The value an anonymous function gives back when it is only a single `return`.
---@param self lye.Printer
---@param id integer
---@return integer?
function Printer:arrowReturn(id)
	local tree = self.tree
	if tree:is(id, FLAG.ARROW) or tree:is(id, FLAG.LOCAL) or tree:nameId(id) ~= 0 then return nil end
	if tree:is(id, FLAG.VARIADIC) or tree:inlineGenerics(id) or tree:inlineReturns(id)
		or tree:inlineVariadic(id) then
		return nil
	end
	local parameters = tree:parameterCount(id)
	if parameters < 0 then parameters = 0 end
	for index = 1, parameters do
		local parameter = tree:declaration(tree:parameterIdAt(id, index))
		if parameter:isImplicit() or parameter:inlineType() or parameter:isOptional() then return nil end
	end
	if self.hasComments and self.lines:hasCommentIn(tree:start(id), tree:stop(id)) then return nil end
	local body = tree:bodyCount(id)
	if body ~= 1 then return nil end
	local statement = tree:bodyAt(id, 1)
	if tree:kind(statement) ~= KIND.returnStmt then return nil end
	local values = tree:childCount(statement)
	if values ~= 1 then return nil end
	return tree:childAt(statement, 1)
end

---@param id integer
---@param returned integer
---@param indent integer
---@param self lye.Printer
---@return nil
function Printer:writeArrow(id, returned, indent)
	local tree = self.tree
	local parameters = tree:parameterCount(id)
	if parameters < 0 then parameters = 0 end
	local visible = 0
	for index = 1, parameters do
		if not tree:declaration(tree:parameterIdAt(id, index)):isImplicit() then visible += 1 end
	end
	if visible == 0 then
		self:emit("|| -> ")
	elseif visible == 1 then
		self:writeParameters(id)
		self:emit(" -> ")
	else
		self:emit("|")
		self:writeParameters(id)
		self:emit("| -> ")
	end
	self:writeExpression(returned, indent)
end

---@param id integer
---@param indent integer
---@param self lye.Printer
---@return nil
function Printer:writeFunction(id, indent)
	local tree = self.tree
	local count = tree:bodyCount(id)
	if count < 0 then count = 0 end
	local name = tree:name(id)
	local isStatement = tree:is(id, FLAG.LOCAL) or name ~= nil

	if tree:is(id, FLAG.ARROW) then
		if tree:is(id, FLAG.BARE_ARROW) then
			self:writeParameters(id)
			self:emit(" -> ")
		else
			self:emit("|")
			self:writeParameters(id)
			self:emit("| -> ")
		end
		self:writeExpression(tree:body(id), indent)
		return
	end

	local returned = self:arrowReturn(id)
	if returned then
		self:writeArrow(id, returned, indent)
		return
	end

	if isStatement then self:writeIndent(indent) end
	if tree:is(id, FLAG.LOCAL) then
		if name then
			self:emit3("local function ", name, "")
		else
			self:emit("local function")
		end
	elseif name then
		self:emit2("function ", name)
	else
		self:emit("function")
	end
	local generics = tree:inlineGenerics(id)
	if generics then self:emitText(generics) end
	self:emit("(")
	self:writeParameters(id)
	self:emit(")")
	local returns = tree:inlineReturns(id)
	if returns then
		self:emit2(": ", returns)
	end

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
	self:writeBlock(id, Printer.BODY_LIST, 0, count, tree:bodyStart(id), tree:bodyStop(id), indent + 1)
	self:newline()
	self:writeIndent(indent)
	self:emit("end")
end

---@param self lye.Printer
---@param id integer

return Printer
