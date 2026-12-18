require("lye-lexer.testing.setup")
local test = require("lde-test")
local types = require("lye-types")
local sig = require("lye-signature")
local util = require("tests.util")
---@param source string
---@return lye.sig.Workspace
---@return lye.sig.File
local function fixture(source)
	local ws = util.workspace()
	return ws, util.add(ws, "/tmp/sig-fieldmethod.lua", source)
end
test.it("keeps the methods of a function-local table a later assignment builds", function()
	local ws, file = fixture([==[
local function make()
	local T = nil
	if jit.os == "Linux" then
		T = {}
		function T.go() return 1 end
	end
	return T
end
return make
]==])
	local fn
	for index = 1, #file.skeleton.functions do
		if file.skeleton.functions[index].name == "make" then fn = index end
	end
	test.truthy(fn ~= nil)
	test.equal(types.global:display(sig.returnOf(ws,  (file.index) --[[@as integer]],  fn,  1 )), "{ go: fn() -> 1 }?")
end)
