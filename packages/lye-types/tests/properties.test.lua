require("lye-lexer.testing.setup")
local test = require("lde-test")
local types = require("lye-types")
---@param text string
---@param resolve (fun(text: string, argTypes: integer[]?): integer?)?
local function parse(text, resolve)
	return assert(types.global:parse(text, resolve))
end
---@param name string
---@param fields table<string, integer>?
---@param parents integer[]?
local function class(name, fields, parents)
	return types.global:classType(name, {}, fields or {}, parents or {})
end
local A = class("A")
local B = class("B", { breed = types.STRING }, { A })
local samples = {
	types.NIL,
	types.BOOLEAN,
	types.NUMBER,
	types.INTEGER,
	types.STRING,
	types.NEVER,
	parse("string?"),
	parse("{ a: number }"),
	parse("{ a: number, b?: string }"),
	parse("number[]"),
	parse("fn(a: number) -> string"),
	parse("fn(a: number) -> string?"),
	A,
	B
}
test.it("is transitive on the sample set", function()
	for left = 1, #samples do
		local a = samples[left] --[[@as integer]]
		for middle = 1, #samples do
			local b = samples[middle] --[[@as integer]]
			if types.global:isAssignable(a, b) then
				for right = 1, #samples do
					local c = samples[right] --[[@as integer]]
					if types.global:isAssignable(b, c) then
						test.truthy(types.global:isAssignable(a, c), string.format("%d <= %d <= %d", left, middle, right))
					end
				end
			end
		end
	end
end)
test.it("absorbs the tops and the bottom in a union", function()
	test.equal(types.global:union({ types.ANY, types.NUMBER }), types.ANY)
	test.equal(types.global:union({ types.UNKNOWN, types.NUMBER }), types.UNKNOWN)
	test.equal(types.global:union({ types.ERROR, types.NUMBER }), types.ERROR)
	test.equal(types.global:union({ types.NEVER, types.NUMBER }), types.NUMBER)
	test.equal(types.global:intersection({ types.ANY, types.NUMBER }), types.ANY)
	test.equal(types.global:intersection({ types.UNKNOWN, types.NUMBER }), types.NUMBER)
	test.equal(types.global:intersection({ types.NEVER, types.NUMBER }), types.NEVER)
end)
