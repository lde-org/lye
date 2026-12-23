--[[
	The operators a class declares with `---@operator`.

	A class may declare one operator several times, once per operand type. The declaration that
	takes the operand answers, the way an overload does for a call. The declarations are read as
	written, so asking for one never evaluates a body.
]]

local types = require("lye-types")
local context = require("lye-signature.context")
local fields = require("lye-signature.fields")

local KIND = types.KIND

---@class lye.sig.OperatorsApi
local operators = {}

--- The name `---@operator` gives each binary operator. `>` and `>=` are `<` and `<=` with the
--- operands exchanged.
---@type table<string, string>
operators.BINARY = {
	["+"] = "add", ["-"] = "sub", ["*"] = "mul", ["/"] = "div", ["%"] = "mod", ["^"] = "pow",
	["//"] = "idiv", [".."] = "concat", ["<"] = "lt", ["<="] = "le", [">"] = "lt", [">="] = "le",
}
---@type table<string, string>
operators.UNARY = { ["-"] = "unm", ["#"] = "len", ["~"] = "bnot" }

local MAX_DEPTH = 16

--- The first operand a declaration names: `table<string, number>` in `add(table<string, number>)`.
---@param text string
---@return string?
local function firstOperand(text)
	local depth = 0
	for at = 1, #text do
		local char = text:sub(at, at)
		if char == "<" or char == "(" or char == "{" or char == "[" then
			depth = depth + 1
		elseif char == ">" or char == ")" or char == "}" or char == "]" then
			depth = depth - 1
		elseif char == "," and depth == 0 then
			text = text:sub(1, at - 1)
			break
		end
	end
	return text:match("%S") and text or nil
end

--- The class record behind a class type, when it declares the operator itself.
---@param ws lye.sig.Workspace
---@param store lye.types.Store
---@param class integer
---@param name string
---@return lye.skeleton.Class?
---@return integer file
local function declaringRecord(ws, store, class, name)
	local file, index = fields.sourceOf(ws, class, store)
	local source = file ~= 0 and ws.files[file] or nil
	local record = source and source.skeleton.classes[index] or nil
	if record == nil then return nil, 0 end
	for _, declared in ipairs(record.operators) do
		if declared.op == name then return record, file end
	end
	return nil, 0
end

--- One type a declaration writes, with the class's parameters replaced by the arguments of the
--- application the operator is used on.
---@param ws lye.sig.Workspace
---@param store lye.types.Store
---@param class integer
---@param record lye.skeleton.Class
---@param file integer
---@param text string
---@return integer
local function writtenType(ws, store, class, record, file, text)
	local generics = record.generics
	context.pushFrame(ws, file)
	for index = 1, #generics do
		local generic = generics[index]
		context.addGeneric(ws.store:nameId(generic.name), ws.store:genericParam(generic.name, nil, generic.pack))
	end
	local id = context.parse(text, record.start, record.stop) or ws.store:unknownType()
	context.popFrame()
	if #generics == 0 then return id end
	return fields.instanceField(ws, class, id, store)
end

--- The result of the first declaration that takes `operand`, or 0.
---@param store lye.types.Store
---@param operands integer[]
---@param results integer[]
---@param operand integer
---@return integer
local function pick(store, operands, results, operand)
	for index = 1, #operands do
		local wanted = assert(operands[index])
		if wanted == 0 or store:isAssignable(operand, wanted) then return assert(results[index]) end
	end
	return 0
end

--- What the declarations of one class answer for an operand.
---@param ws lye.sig.Workspace
---@param store lye.types.Store
---@param class integer
---@param record lye.skeleton.Class
---@param file integer
---@param name string
---@param operand integer
---@return integer result
---@return integer expected
local function answer(ws, store, class, record, file, name, operand)
	local operands, results = {}, {}
	for index = 1, #record.operators do
		local declared = record.operators[index]
		if declared.op == name then
			local result = writtenType(ws, store, class, record, file, declared.typeText)
			if operand == 0 then return result, 0 end
			local text = firstOperand(declared.paramText or "")
			operands[#operands + 1] = text and writtenType(ws, store, class, record, file, text) or 0
			results[#results + 1] = result
		end
	end
	local whole = pick(store, operands, results, operand)
	if whole ~= 0 then return whole, 0 end
	-- A union operand is one of its members at run time, so each may be taken by another
	-- declaration, and the result is any of theirs.
	local base = store:unalias(operand)
	if store:kindOf(base) == KIND.union then
		local found = {}
		for index = 1, store:vecCount(1, base) do
			local one = pick(store, operands, results, store:vecAt(1, base, index))
			if one == 0 then break end
			found[index] = one
		end
		if #found == store:vecCount(1, base) then return store:union(found), 0 end
	end
	local result = assert(results[1])
	for index = 2, #results do
		if not store:equal(assert(results[index]), result) then return store:errorType(), store:union(operands) end
	end
	return result, store:union(operands)
end

--- What an operator gives when `owner` is the operand that answers it. `operand` is the other
--- operand, or 0 for a unary operator.
---@param ws lye.sig.Workspace
---@param store lye.types.Store
---@param owner integer
---@param name string
---@param operand integer
---@param depth integer?
---@return integer result 0 when the owner declares no such operator
---@return integer expected the operands the owner takes when `operand` is none of them, otherwise 0
function operators.resolve(ws, store, owner, name, operand, depth)
	local level = depth or 0
	if owner == 0 or level > MAX_DEPTH then return 0, 0 end
	owner = store:unalias(owner)
	local kind = store:kindOf(owner)
	if kind == KIND.generic then
		local constraint = store:aOf(owner)
		if constraint == 0 or constraint == owner then return 0, 0 end
		return operators.resolve(ws, store, constraint, name, operand, level + 1)
	end
	if kind == KIND.intersection then
		for index = 1, store:vecCount(1, owner) do
			local result, expected = operators.resolve(ws, store, store:vecAt(1, owner, index), name, operand, level + 1)
			if result ~= 0 then return result, expected end
		end
		return 0, 0
	end
	if kind == KIND.union then
		local results = {}
		for index = 1, store:vecCount(1, owner) do
			local result, expected = operators.resolve(ws, store, store:vecAt(1, owner, index), name, operand, level + 1)
			if result == 0 or expected ~= 0 then return result, expected end
			results[index] = result
		end
		return store:union(results), 0
	end
	if kind ~= KIND.class then return 0, 0 end
	local record, file = declaringRecord(ws, store, owner, name)
	if record ~= nil then return answer(ws, store, owner, record, file, name, operand) end
	-- A value of a subclass is a value of its base, so what the base declares holds for it.
	local def = store:classDef(owner)
	if def == nil then return 0, 0 end
	for _, parent in ipairs(def.parentIds) do
		local result, expected = operators.resolve(ws, store, parent, name, operand, level + 1)
		if result ~= 0 then return result, expected end
	end
	return 0, 0
end

--- The function type a class's `---@operator call` declarations give, or 0 when it has none: the
--- first is the signature and the others are its overloads.
---@param ws lye.sig.Workspace
---@param store lye.types.Store
---@param class integer
---@return integer
function operators.callSignature(ws, store, class)
	local record, file = declaringRecord(ws, store, class, "call")
	if record == nil then return 0 end
	local signature, overloads = 0, {}
	for index = 1, #record.operators do
		local declared = record.operators[index]
		if declared.op == "call" then
			local result = declared.typeText ~= "" and declared.typeText or "unknown"
			local one = writtenType(ws, store, class, record, file,
				"fun(" .. (declared.paramText or "") .. "): " .. result)
			if store:kindOf(one) == KIND.fn then
				if signature == 0 then signature = one else overloads[#overloads + 1] = one end
			end
		end
	end
	if #overloads == 0 then return signature end
	return store:overloaded(signature, overloads)
end

return operators
