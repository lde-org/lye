--- workspace: m3
--- file: main.lua
---@class Callable
---@field pcall fun(self: Callable, ...: unknown): boolean, unknown
---@operator call(...: unknown): unknown
---@type Callable
local c
local ok = pcall(c)
---@class Adder
---@operator call(n: number): string
---@alias AdderFn fun(n: number): string
---@param add AdderFn
---@param obj Adder
local function operatorCall(add, obj)
	local first = add(1) --? first: string
	local second = obj(2) --? second: string
	return first, second
end
---@class VecAdd
---@field x number
---@operator add(VecAdd): VecAdd
local VecAdd = {}
---@param a VecAdd
---@param b VecAdd
local function vecAdd(a, b)
	return a + b
end
---@class VecUnm
---@operator unm(): VecUnm
local VecUnm = {}
---@param a VecUnm
local function vecUnm(a)
	return -a
end
local function plainTableArithmetic()
	local a = 1 + {} --! error[operator]: `+`
	local b = {} + 1 --! error[operator]: `+`
	local c2 = 1 + { 2 } --! error[operator]: `+`
	local d = { key = 1 } + 1 --! error[operator]: `+`
	---@type table<string, number>
	local map = {}
	local e = map + 1 --! error[operator]: `+`
	---@type number[]
	local list = {}
	local f = list + 1 --! error[operator]: `+`
	return a, b, c2, d, e, f
end
local function plainTableCompareConcat()
	local a = {} < {} --! error[operator]: `<`
	local b = {} .. {} --! error[operator]: `..`
	return a, b
end
---@class Additive
---@field __add fun(left: Additive, right: any): Additive
---@type Additive
local additive = {}
local function additiveClass()
	local sum = additive + 1
	return sum
end
local function setmetatableOperators()
	local value = setmetatable({}, {
		__add = function(left, right) return left end,
		__lt = function(left, right) return true end,
		__concat = function(left, right) return left end,
	})
	local sum = value + 1
	local less = value < value
	local joined = value .. value
	return sum, less, joined
end
local function intersectionNumbers()
	---@type number & integer
	local c2
	if c2 >= 48 and c2 <= 57 then return true end
	return false
end
local function intersectionArithmetic()
	---@type number & integer
	local n
	return n + 1
end
local function intersectionUnary()
	---@type number & integer
	local n
	return -n, ~n
end
local function intersectionStrings()
	---@type string & "a"
	local s
	if s < "z" then return true end
	return false
end
local function intersectionConcat()
	---@type string & "a"
	local s
	return s .. "x"
end
local function tableOperand()
	---@type table
	local t
	if t >= 1 then return true end --! error[operator]
	return false
end
return { c, ok, operatorCall, VecAdd, vecAdd, VecUnm, vecUnm, plainTableArithmetic,
	plainTableCompareConcat, additive, additiveClass, setmetatableOperators,
	intersectionNumbers, intersectionArithmetic, intersectionUnary, intersectionStrings,
	intersectionConcat, tableOperand }
