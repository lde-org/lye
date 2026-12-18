--[[
	The first require of every `lde-test` file that exercises a lye pipeline.

	Each test file runs in a fresh Lua state, so rule 11's shared module has to be required again
	before the test loads a parser, skeleton or engine. This is the one name tests remember for it;
	it also asserts the flag the engine checks.
]]

require("lye-lexer.jit")

-- The kernel reads this explicit option; it does not discover the test harness itself.
return { checkIds = true, checkTrees = true }
