--# strict
--# severity untyped-param=error
---@class jobject
local jobject = {}
---@overload fun(object: jobject?, className: string, name: string, signature: string, ret: "object", ...: unknown): jobject?
---@overload fun(object: jobject?, className: string, name: string, signature: string, ret: "boolean", ...: unknown): boolean
---@overload fun(object: jobject?, className: string, name: string, signature: string, ret: "int", ...: unknown): number
---@overload fun(object: jobject?, className: string, name: string, signature: string, ret: "float", ...: unknown): number
---@overload fun(object: jobject?, className: string, name: string, signature: string, ret: "void", ...: unknown): nil
local function call(object, className, name, signature, ret, ...)
	if ret == "object" then
		return object
	elseif ret == "boolean" then
		return true
	elseif ret == "int" then
		return 1
	elseif ret == "float" then
		return 1.5
	end
end
local objectRet = call(nil, "c", "n", "s", "object") --? objectRet: jobject?
local boolRet = call(nil, "c", "n", "s", "boolean") --? boolRet: boolean
local intRet = call(nil, "c", "n", "s", "int") --? intRet: number
local floatRet = call(nil, "c", "n", "s", "float") --? floatRet: number
local voidRet = call(nil, "c", "n", "s", "void") --? voidRet: nil
---@overload fun(value: string): string
---@overload fun(value: number): number
local function pick(value)
	if type(value) == "string" then
		return value:upper()
	end
	return value + 1
end
local pickString = pick("x") --? pickString: string
local pickNumber = pick(1) --? pickNumber: number
---@overload fun(first: string, second: number, third: boolean): string
---@overload fun(first: string, second: number): number
---@param first string
local function mixed(first, second, third)
	if third then
		return first
	end
	return second + 1
end
local mixedString = mixed("x", 1, true) --? mixedString: string
local mixedNumber = mixed("x", 1) --? mixedNumber: number
---@overload fun(second: number, first: string): string # --! error[overload-mismatch]: overload parameter `second`
local function ordered(first, second)
	local firstParam = first --? firstParam: string
	local secondParam = second --? secondParam: number
	return firstParam:upper() .. tostring(secondParam + 1)
end
local orderedResult = ordered("x", 1)
---@overload fun(x: string): number # --! error[overload-mismatch]: overload parameter
---@param x number
---@return number
local function badParam(x) return x end
---@overload fun(x: number): string # --! error[overload-mismatch]: overload return
---@param x number
---@return number
local function badReturn(x) return x end
---@overload fun(x: string): string
---@overload fun(x: number): number
local function noOverload(x)
	if type(x) == "string" then return x end
	return x + 1
end
local bad = noOverload(true) --! error[type]: no overload of `noOverload` matches the arguments
---@overload fun(x: string): string
---@overload fun(x: string, y: number): string
local function arity(x, y)
	if y == nil then return x end
	return x .. tostring(y)
end
local badArity = arity("ok", true) --! error[type]: argument to `arity`
---@overload fun(x: string, ...: number): string
local function withVararg(x, ...)
	return x
end
---@overload fun(x: string): string
local function withoutVararg(x, ...)
	return x
end
local wv = withVararg("x", 1, 2)
local wov = withoutVararg("x")
