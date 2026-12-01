--[[
	Answers the stricter checks exposed as imprecise, and the annotation defects they found.

	The type algebra is asked directly where the rule is about two types.
]]

local test = require("lde-test")
local types = require("lye-doc.type")

test.it("treats two resolutions of the same named alias as one type", function()
	-- A resolver builds a type per spelling, so `lye.Type` read in two places is two tables
	-- holding the same recursive union. Walking that union against itself reaches the depth cap,
	-- where the answer has to be "no"; the name is what the two spellings agree on.
	local left = types.union({
		types.NUMBER, types.STRING, types.TABLE, types.FUNCTION, types.booleanValue(true),
	})
	left:setAliasName("lye.test.Wide")
	local right = types.union({
		types.NUMBER, types.STRING, types.TABLE, types.FUNCTION, types.NIL_TYPE,
	})
	right:setAliasName("lye.test.Wide")
	test.truthy(types.satisfies(left, right), "two resolutions of one alias did not fit")
	test.truthy(types.satisfies(right, left), "the answer depended on the direction")

	-- The name includes the arguments a generic alias was read with: `Foo<number>` and
	-- `Foo<string>` are different spellings and must not be one type by name.
	local other = types.union({ types.NUMBER, types.STRING, types.TABLE, types.FUNCTION, types.NIL_TYPE })
	other:setAliasName("lye.test.Wide<number>")
	test.falsy(types.satisfies(left, other), "different spellings were accepted as one alias")
end)

test.it("reads a function type's return list as one value", function()
	-- `---@return fun(): table, integer` names one value: a function that returns two. The
	-- comma after the parameters separates values only when the signature writes no returns.
	test.equal(#types.splitValues("fun(): table, integer"), 1)
	test.equal(#types.splitValues("fun(a: number, b: string) -> nil"), 1)
	test.equal(#types.splitValues("fun(), number"), 2)
	test.equal(#types.splitValues("string, integer"), 2)
end)
