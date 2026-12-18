require("lye-lexer.testing.setup")
local test = require("lde-test")
local types = require("lye-types")
---@param text string
---@param resolve (fun(text: string, argTypes: integer[]?): integer?)?
local function parse(text, resolve)
	return assert(types.global:parse(text, resolve))
end
test.it("marks a noescape parameter only when it stands before a name", function()
	local signature = parse("fun(noescape body: fun(): T, x: number)")
	local first = types.global:vecAt(1, signature, 1)
	local second = types.global:vecAt(1, signature, 2)
	test.truthy(types.global:hasFlag(first, types.FLAG.NOESCAPE), "the named callback is noescape")
	test.falsy(types.global:hasFlag(second, types.FLAG.NOESCAPE), "the next parameter is not")
	test.equal(types.global:display(signature), "fn(fn() -> T, number)", "the type alone shows the callable, not the parameter's name")
	local named = parse("fun(noescape: number)")
	local parameter = types.global:vecAt(1, named, 1)
	test.falsy(types.global:hasFlag(parameter, types.FLAG.NOESCAPE), "noescape: number is a parameter whose name is noescape")
	test.equal(types.global:display(named), "fn(number)")
	local optional = parse("fun(noescape body?: fun())")
	local union = types.global:vecAt(1, optional, 1)
	local marked = false
	for index = 1, types.global:vecCount(1, union) do
		if types.global:hasFlag(types.global:vecAt(1, union, index), types.FLAG.NOESCAPE) then
			marked = true
		end
	end
	test.truthy(marked, "an optional callback keeps the flag on its callable member")
	local alias = parse("noescape fun()")
	test.truthy(types.global:kindOf(alias) ~= types.KIND.fn, "noescape is not a type-text prefix")
end)
test.it("reads every value a function type gives back", function()
	local signature = parse("fun<T>(f: fun(...): T): boolean, T")
	test.equal(types.global:valueCount(signature), 2, "both results are kept")
	test.equal(types.global:display(types.global:valueAt(signature, 1)), "boolean")
	test.equal(types.global:kindOf(types.global:valueAt(signature, 2)), types.KIND.generic, "the second result names the signature's own generic")
	test.equal(types.global:textOf(types.global:valueAt(signature, 2)), "T")
	local generics = types.global:genericsOf(signature) --[[@as table<string, boolean>]]
	test.truthy(generics.T, "the signature declares T")
	test.equal(types.global:display(signature), "fn<T>(fn(...) -> T) -> boolean, T", "the display names both results")
end)
test.it("reads the values a const table holds", function()
	local held = parse("{ 0, 1, 2 }")
	test.equal(types.global:display(held), "{ 1: 0, 2: 1, 3: 2 }")
	test.equal(types.global:display(types.global:length(held)), "3")
	test.equal(types.global:display(types.global:indexedAccess(held, types.global:numberLiteral(2))), "1")
	test.equal(types.global:display(types.global:indexedAccess(held, types.global:stringLiteral("length"))), "3")
	local spread = parse("{ ...{ 0, 1 }, 2 }")
	test.equal(types.global:display(types.global:length(spread)), "3")
	test.equal(types.global:display(types.global:indexedAccess(spread, types.global:numberLiteral(3))), "2")
end)
