require("lye-lexer.testing.setup")
local test = require("lde-test")
local types = require("lye-types")
local sig = require("lye-signature")
local util = require("tests.util")
test.it("does not cycle on a recursive tail return", function()
	local ws = util.workspace()
	local file = util.add(ws, "/tmp/sig-returns-recursive-tail.lua", [[
local function f(n)
	if n > 0 then return f(n - 1) end
end
]])
	test.equal(sig.returnCount(ws,  (file.index) --[[@as integer]],  1 ), -1)
	test.equal(types.global:display(sig.returnOf(ws,  (file.index) --[[@as integer]],  1,  2 )), "never")
end)
