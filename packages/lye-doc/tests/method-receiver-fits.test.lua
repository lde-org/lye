--[[
	A `:` method stored without its receiver fits a callable that spells `self`, and nothing else
	moves: a `fun()` that names no receiver is compared parameter for parameter. Taking that
	`fun()` for one written with `self` skipped a parameter it does not have, read past the start
	of its list, and crashed the check whenever that slot held no type.
]]

local test = require("lde-test")
local types = require("lye-doc.type")
local FLAG = types.FLAG

--- A method written `function C:m(x)`: its parameters leave the receiver out.
---@param params lye.Type[]
local function method(params)
	local held = types.fn(params, types.NIL_TYPE)
	held:setFlag(FLAG.IMPLICIT_SELF, true)
	return held
end

---@param text string
local function parse(text)
	local held = types.parse(text)
	---@cast held lye.Type
	return held
end

test.it("a method whose parameter takes nil fits a fun() that passes nothing", function()
	local optional = types.union({ types.NUMBER, types.NIL_TYPE })
	for _ = 1, 50 do
		test.truthy(types.satisfies(method({ optional }), parse("fun()")))
	end
end)

test.it("a method whose parameter needs a value does not fit a fun() that passes nothing", function()
	for _ = 1, 50 do
		test.falsy(types.satisfies(method({ types.NUMBER }), parse("fun()")))
	end
end)

test.it("a method fits the signature that spells its receiver", function()
	test.truthy(types.satisfies(method({ types.NUMBER }), parse("fun(self: table, x: number)")))
	test.falsy(types.satisfies(method({ types.STRING }), parse("fun(self: table, x: number)")))
end)
