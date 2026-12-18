---@param f (fun(value: unknown): number) | (fun(value: string): number)
---@param v unknown
local function unionCallbacks(f, v)
	return f(v)
end
---@return fun(a: number, b: number)
local function makePair()
	return function(a, b) return a + b end
end
---@param format fun(value: string, extra: number)
local function useFormat(format)
	format("x") --! warning[missing-argument]: missing argument `extra` in call to `format`
end
local function runMissingNames()
	local n = makePair()(1) --! warning[missing-argument]: missing argument `b` in call to `makePair()`
	useFormat(print)
	return n
end
---@param a number
---@param c string
local function badParamName(a, b) --! error[unknown-param]: no parameter named `c`
	return a, b
end
---@return string?
local function rawString()
	return nil
end
local function spans()
	local value = rawString()
	local found = value:find("x", 1, true) --! error[nil-read]
	return found, value
end
---@class SpanInner
---@field leaf number
---@class SpanBox
---@field inner SpanInner?
---@return SpanBox
local function makeBox()
	return {} --[[@as SpanBox]]
end
local function optionalChain()
	local b = makeBox()
	local x = b.inner.leaf --! error[nil-read]
	return x
end
local function multilineReceiver()
	local value = rawString()
	local found = value --! error[nil-read]
		:find("x")
	return found
end
---@return string?
local function text()
	return nil
end
local function callChain()
	local x = text()() --! error[call]: cannot call value of type `string` --! error[nil-read]: text()` is possibly nil
	return x
end
---@return unknown
local function unknownValue()
	return nil
end
local function unknownIndex()
	local x = unknownValue()
	return x.field --! error[unknown]: cannot index value of type `unknown`
end
local function unknownCall()
	local f = unknownValue()
	f() --! error[unknown]: cannot call value of type `unknown`
	return f
end
local function nonIndexable()
	local n = 1
	local x = n.field --! error[index]
	return x
end
---@class SpinView
---@field createView fun(self: SpinView, descriptor: number): number
local SpinView = {}
---@param t SpinView
local function useView(t)
	return t:createView() --! warning[missing-argument]: missing argument `descriptor` in call to `t:createView`
end
---@param text number
---@return number
function SpinFont:getRun(text) return text end
---@class SpinHolder
---@field direction number
---@field font SpinFont?
---@param node SpinHolder
local function methodReceiver(node)
	if node.direction ~= 0 then
		local font = node.font
		if font ~= nil then
			font:getRun("s") --! error[type]: argument to `node.font:getRun`: expected `number`
		end
	end
	local isRow = node.direction == 0
	return isRow
end
---@alias TrailColor "green"|"cyan"
local function trailingType(k)
	local m = { N = "green", C = "cyan" } ---@type table<string, TrailColor>
	local c = m[k]
	assert(c)
	---@type TrailColor
	local ok = c
	return ok
end
