require("lye-lexer.testing.setup")
local test = require("lde-test")
local types = require("lye-types")
local soft = require("lye-signature.soft")
local util = require("tests.util")
---@param ws lye.sig.Workspace
---@param file lye.sig.File
---@param name string
---@return integer
local function firstReturn(ws, file, name)
	local fn = assert(file.fnByName[name], "no function named " .. name)
	return soft.returnAtPosition(ws,  (file.index) --[[@as integer]],  fn,  1 )
end
test.it("keeps the kind a positive type() test names", function()
	local ws = util.workspace()
	local file = util.add(ws, "/tmp/sig-guard-positive.lua", [[
---@param value unknown
local function s1(value)
	if type(value) == "string" then return value .. "!" end
	return nil
end
return s1
]])
	test.equal(types.global:display(firstReturn(ws, file, "s1")), "string?")
end)
