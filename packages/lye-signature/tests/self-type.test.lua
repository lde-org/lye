require("lye-lexer.testing.setup")
local test = require("lde-test")
local types = require("lye-types")
local sig = require("lye-signature")
local util = require("tests.util")
test.it("binds Self as a generic constrained to the declaring class", function()
	local ws = util.workspace()
	local file = util.add(ws, "/tmp/sig-self-method.lua", [[
---@class Base
local Base = {}
---@return Self
function Base:clone()
	return self
end
]])
	local fn = assert((file.fnByName["Base.clone"]) --[[@as integer]] )
	local signature = sig.signatureOf(ws,  (file.index) --[[@as integer]],  fn )
	local names = types.global:genericNamesOf(signature)
	test.truthy(names and #names > 0, "the method signature declares Self")
	local constraints = types.global:constraintsOf(signature)
	test.truthy(constraints and constraints.Self ~= nil, "Self carries its class constraint")
	test.equal(types.global:display(constraints.Self), "Base")
	local shown = types.global:display(signature)
	test.truthy(shown:find("Self", 1, true) ~= nil, shown)
end)
