--[[
	Narrowing and operators.

	A condition narrows a union by keeping the members that can be the value the branch holds. A
	narrowed unknown keeps the fact on the unknown itself (nil ruled out, or nil and false), which
	is what a later read sees without the type claiming a shape the source never wrote.

	Operators are folded only when every operand is a literal. A result that no Lua value could
	be (division by zero, overflow to infinity) is the plain family, never a literal.
]]

local kind = require("lye-types.kind")
local store = require("lye-types.store")
local access = require("lye-types.access")
local substitute = require("lye-types.substitute")

local KIND = kind.KIND
local FLAG = kind.FLAG

local Methods = store.Methods
local kindOf = store.kindOf
local vecAt = store.vecAt
local vecCount = store.vecCount
local fieldCount = store.fieldCount
local fieldNameAt = store.fieldNameAt
local fieldTypeAt = store.fieldTypeAt
local classDef = store.classDef
local intern = store.intern

local narrow = require("lye-types.narrow")
local utility = require("lye-types.utility")
local truthiness = narrow.truthiness
local narrowTruthiness = narrow.narrowTruthiness
local excludeType = narrow.excludeType
local combine = narrow.combine

local POINTER = { ["ffi.ptr"] = true, ["ffi.array"] = true }
local CNUM = {
	["ffi.cnum*"] = true, ["ffi.size_t"] = true, ["ffi.ssize_t"] = true,
	["ffi.ptrdiff_t"] = true, ["ffi.intptr_t"] = true, ["ffi.uintptr_t"] = true,
}

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isPointer(st, id)
	return kindOf(st, id) == KIND.class and POINTER[st:textOf(id) or ""] == true
end

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isCNum(st, id)
	return kindOf(st, id) == KIND.class and CNUM[st:textOf(id) or ""] == true
end

local operate = {}
local operationWords = { 0, 0, 0 }

---@param a number
---@param b number
---@return number
local function add(a, b) return a + b end
---@param a number
---@param b number
---@return number
local function subtract(a, b) return a - b end
---@param a number
---@param b number
---@return number
local function multiply(a, b) return a * b end
---@param a number
---@param b number
---@return number
local function divide(a, b) return a / b end
---@param a number
---@param b number
---@return number
local function modulo(a, b) return a % b end
---@param a number
---@param b number
---@return number
local function power(a, b) return a ^ b end

local ARITHMETIC_RESULT = {
	["+"] = add, ["-"] = subtract, ["*"] = multiply, ["/"] = divide, ["%"] = modulo, ["^"] = power,
}

---@param a number
---@param b number
---@return boolean
local function less(a, b) return a < b end
---@param a number
---@param b number
---@return boolean
local function lessEqual(a, b) return a <= b end
---@param a number
---@param b number
---@return boolean
local function greater(a, b) return a > b end
---@param a number
---@param b number
---@return boolean
local function greaterEqual(a, b) return a >= b end
local ORDER_RESULT = { ["<"] = less, ["<="] = lessEqual, [">"] = greater, [">="] = greaterEqual }

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isLiteral(st, id)
	local typeKind = kindOf(st, id)
	return typeKind == KIND.numberLiteral or typeKind == KIND.stringLiteral
		or typeKind == KIND.booleanLiteral or typeKind == KIND["nil"]
end

---@param value number
---@return boolean
local function isFiniteNumber(value)
	return type(value) == "number" and value == value
		and value ~= math.huge and value ~= -math.huge
end

---@param st lye.types.Store
---@param id integer
---@return integer?
local function opaqueBase(st, id)
	if kindOf(st, id) ~= KIND.alias or not store.hasFlag(st, id, FLAG.OPAQUE) then return nil end
	local base = st:aliasBody(id)
	if not base or base == 0 or base == id then return nil end
	return base
end

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isArithmeticOperand(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.alias then
		local base = opaqueBase(st, id)
		if base then id = base; typeKind = kindOf(st, id) end
	end
	if typeKind == KIND.number or typeKind == KIND.integer or typeKind == KIND.numberLiteral
		or typeKind == KIND.string or typeKind == KIND.stringLiteral then return true end
	if typeKind == KIND.union then
		for index = 1, vecCount(st, 1, id) do
			if not isArithmeticOperand(st, vecAt(st, 1, id, index)) then return false end
		end
		return true
	end
	return false
end

--- The object a literal spread `{ ...left, right }` builds. `right`'s positional keys follow the
--- left-hand shape's numeric keys, which is how a tuple literal appends an element.
---@param st lye.types.Store
---@param left integer
---@param right integer
---@return integer?
local function spreadMerge(st, left, right)
	local fields = {}
	---@type integer
	local numeric = 0
	---@param id integer
	---@param shift boolean
	---@return boolean
	local function add(id, shift)
		local typeKind = kindOf(st, id)
		if typeKind == KIND.array then
			numeric = numeric + 1
			fields[tostring(numeric)] = store.aOf(st, id)
			return true
		end
		local names, types
		if typeKind == KIND.object then
			local count = fieldCount(st, id)
			names, types = {}, {}
			for index = 1, count do
				names[index] = fieldNameAt(st, id, index)
				types[index] = fieldTypeAt(st, id, index)
			end
		elseif typeKind == KIND.class then
			local def = classDef(st, id)
			if not def then return false end
			names, types = def.names, def.types
		elseif typeKind == KIND.table then
			return true
		else
			return false
		end
		for index = 1, #names do
			local name = names[index]
			local number = name:match("^%d+$")
			if number and shift then
				local at = numeric + (tonumber(number) --[[@as integer]])
				fields[tostring(at)] = types[index]
				if at > numeric then numeric = at end
			else
				fields[name] = types[index]
				if number and (tonumber(number) --[[@as integer]]) > numeric then
					numeric = tonumber(number) --[[@as integer]]
				end
			end
		end
		return true
	end
	if not add(left, false) or not add(right, true) then return nil end
	return st:object(fields)
end

---@param st lye.types.Store
---@param op string
---@param left integer
---@param right integer
---@return integer
local function operation(st, op, left, right)
	-- An operand may be a deferred alias application: `Dec<M[At]>` reaches the operator before
	-- anything else has asked for its body. Fold it first, or a numeric argument stays an
	-- application row and the operator answers `unknown`.
	-- An application that still names a type variable waits for substitution: expanding a
	-- recursive one (`1 + Down<N - 1>`) in its own body would never reach a base case.
	if not substitute.isSymbolic(st, left) then left = store.Methods.resolveValue(st, left) end
	if right ~= 0 and not substitute.isSymbolic(st, right) then right = store.Methods.resolveValue(st, right) end
	if utility.isUtility(op) then
		local applied = utility.apply(st, op, left, right)
		if applied ~= nil then return applied end
		operationWords[1] = left
		operationWords[2] = right
		operationWords[3] = store.nameId(st, op)
		return intern(st, KIND.operation, 0, operationWords, 3)
	end
	if substitute.isSymbolic(st, left) or substitute.isSymbolic(st, right) then
		operationWords[1] = left
		operationWords[2] = right
		operationWords[3] = store.nameId(st, op)
		return intern(st, KIND.operation, 0, operationWords, 3)
	end
	if op == "..." then
		local merged = spreadMerge(st, left, right)
		return merged or st:mutableUnknown()
	end
	local leftNumber = kindOf(st, left) == KIND.numberLiteral and store.valueOf(st, left) or nil
	local rightNumber = kindOf(st, right) == KIND.numberLiteral and store.valueOf(st, right) or nil
	if op == ".." then
		local leftText, rightText = access.stringValueOf(st, left), access.stringValueOf(st, right)
		if leftNumber ~= nil then leftText = store.textOf(st, left) end
		if rightNumber ~= nil then rightText = store.textOf(st, right) end
		if leftText ~= nil and rightText ~= nil then return st:stringLiteral(leftText .. rightText) end
		if kindOf(st, left) == KIND.string or kindOf(st, right) == KIND.string
			or (kindOf(st, left) == KIND.number and kindOf(st, right) == KIND.number) then
			return st:stringType()
		end
		return st:mutableUnknown()
	end
	if op == "==" or op == "~=" then
		-- Two literals are equal exactly when they are the same literal type.
		if isLiteral(st, left) and isLiteral(st, right) then
			return st:booleanLiteral(st:equal(left, right) == (op == "=="))
		end
		return st:booleanType()
	end
	if ORDER_RESULT[op] then
		if leftNumber ~= nil and rightNumber ~= nil then
			return st:booleanLiteral(ORDER_RESULT[op](leftNumber, rightNumber))
		end
		return st:booleanType()
	end
	if leftNumber ~= nil and rightNumber ~= nil and ARITHMETIC_RESULT[op] then
		local folded = ARITHMETIC_RESULT[op](leftNumber, rightNumber)
		if isFiniteNumber(folded) then return st:numberLiteral(folded) end
	end
	local leftNumeric = kindOf(st, left) == KIND.number or kindOf(st, left) == KIND.integer
		or kindOf(st, left) == KIND.numberLiteral
	local rightNumeric = kindOf(st, right) == KIND.number or kindOf(st, right) == KIND.integer
		or kindOf(st, right) == KIND.numberLiteral
	if leftNumeric and rightNumeric then return st:numberType() end
	return st:mutableUnknown()
end

---@param st lye.types.Store
---@param op string
---@param left integer
---@param right integer
---@return integer
local function binaryResult(st, op, left, right)
	local leftKind, rightKind = kindOf(st, left), kindOf(st, right)
	if leftKind == KIND.alias then
		local base = opaqueBase(st, left)
		if base then left = base; leftKind = kindOf(st, left) end
	end
	if rightKind == KIND.alias then
		local base = opaqueBase(st, right)
		if base then right = base; rightKind = kindOf(st, right) end
	end
	if leftKind == KIND.unknown or rightKind == KIND.unknown then return st:mutableUnknown() end
	if op == ".." then
		if leftKind == KIND.string or rightKind == KIND.string
			or access.stringValueOf(st, left) or access.stringValueOf(st, right) then
			return st:stringType()
		end
		if (leftKind == KIND.number or leftKind == KIND.integer or leftKind == KIND.numberLiteral)
			and (rightKind == KIND.number or rightKind == KIND.integer or rightKind == KIND.numberLiteral) then
			return st:stringType()
		end
		return st:mutableUnknown()
	end
	if op == "==" or op == "~=" or op == "<" or op == ">" or op == "<=" or op == ">=" then
		return st:booleanType()
	end
	if op == "and" or op == "&&" or op == "or" or op == "||" then
		local isAnd = op == "and" or op == "&&"
		if leftKind == KIND.any then return left end
		local known = truthiness(st, left)
		if known ~= nil then
			if isAnd == known then return right end
			return left
		end
		if isAnd then
			local absent = narrowTruthiness(st, left, false)
			if not absent or st:isAssignable(absent, right) then return right end
			return combine(st, absent, right)
		end
		local present = excludeType(st, left, st:nilType())
		if present then present = excludeType(st, present, st:booleanLiteral(false)) end
		if not present then return right end
		return combine(st, present, right)
	end
	if op == "??" then
		local present = excludeType(st, left, st:nilType())
		if not present then return right end
		return combine(st, present, right)
	end
	local isArithmetic = op == "+" or op == "-" or op == "*" or op == "/" or op == "%"
		or op == "^" or op == "&" or op == "|" or op == "~" or op == "<<" or op == ">>" or op == "~>>"
	if isArithmetic then
		local pointerResult = op == "+" or op == "-"
		if pointerResult and isPointer(st, left) then
			if isCNum(st, right) or isArithmeticOperand(st, right) then return left end
			if op == "-" and isPointer(st, right) then
				return store.global:extern("ffi.ptrdiff_t")
			end
		end
		if op == "+" and isPointer(st, right)
			and (isCNum(st, left) or isArithmeticOperand(st, left)) then return right end
		if pointerResult and isCNum(st, left) and isArithmeticOperand(st, right) then return left end
		local leftValue = leftKind == KIND.numberLiteral and store.valueOf(st, left) or nil
		local rightValue = rightKind == KIND.numberLiteral and store.valueOf(st, right) or nil
		if leftValue and rightValue and ARITHMETIC_RESULT[op] then
			local folded = ARITHMETIC_RESULT[op](leftValue, rightValue)
			if isFiniteNumber(folded) then return st:numberLiteral(folded) end
		end
		if isArithmeticOperand(st, left) and isArithmeticOperand(st, right) then return st:numberType() end
		return st:mutableUnknown()
	end
	return st:mutableUnknown()
end

---@param st lye.types.Store
---@param op string
---@param operand integer
---@return integer
local function unaryResult(st, op, operand)
	if op == "not" or op == "!" then return st:booleanType() end
	local base = opaqueBase(st, operand)
	if base then operand = base end
	local operandKind = kindOf(st, operand)
	if operandKind == KIND.numberLiteral and op == "-" then
		return st:numberLiteral(-store.valueOf(st, operand))
	end
	if op == "#" then return st:numberType() end
	if operandKind == KIND.unknown then return st:mutableUnknown() end
	if op == "-" or op == "~" then
		return st:isAssignable(operand, st:numberType()) and st:numberType() or st:mutableUnknown()
	end
	return st:mutableUnknown()
end

---@param st lye.types.Store
---@param text string
---@return integer
local function stringValue(st, text)
	return st:stringLiteral(text)
end

---@param st lye.types.Store
---@param text string
---@return string?
local function literalKind(st, text)
	local trimmed = (text or ""):gsub("^%s+", ""):gsub("%s+$", "")
	if trimmed == "true" or trimmed == "false" then return "boolean" end
	if trimmed:sub(1, 1) == '"' or trimmed:sub(1, 1) == "'" then return "string" end
	return nil
end

local EXPRESSION_PRECEDENCE = {
	["=="] = 0, ["~="] = 0, ["<"] = 0, ["<="] = 0, [">"] = 0, [">="] = 0,
	[".."] = 1, ["+"] = 2, ["-"] = 2, ["*"] = 3, ["/"] = 3, ["%"] = 3, ["^"] = 4,
}

operate.operation = operation
operate.binaryResult = binaryResult
operate.unaryResult = unaryResult
operate.stringValue = stringValue
operate.isFiniteNumber = isFiniteNumber
operate.isArithmeticOperand = isArithmeticOperand
operate.literalKind = literalKind
operate.EXPRESSION_PRECEDENCE = EXPRESSION_PRECEDENCE

Methods.operation = operation
Methods.binaryResult = binaryResult
Methods.unaryResult = unaryResult
Methods.stringValue = stringValue

return operate
