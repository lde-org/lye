require("lye-lexer.testing.setup")
local test = require("lde-test")
local types = require("lye-types")
local sig = require("lye-signature")
local sigFields = require("lye-signature.fields")
local util = require("tests.util")
test.it("marks a field cycle without poisoning a sibling field", function()
	local ws = util.workspace()
	local file = util.add(ws, "/tmp/sig-fields.lua", [[
---@class P
local P = {}
function P.new()
	self.a = self.b
	self.b = self.a
	self.c = 1
	return setmetatable({}, P)
end
]])
	local class = (file.classByName.P --[[@as integer]])
	test.equal(types.global:display(sigFields.fieldOf(ws,  (file.index) --[[@as integer]],  class,  "a" )), "error")
	test.equal(types.global:display(sigFields.fieldOf(ws,  (file.index) --[[@as integer]],  class,  "b" )), "error")
	test.equal(types.global:display(sigFields.fieldOf(ws,  (file.index) --[[@as integer]],  class,  "c" )), "number")
end)
test.it("settles a method-return cycle on one deterministic joined type", function()
	local ws = util.workspace()
	local file = util.add(ws, "/tmp/sig-fields.lua", [[
---@class P
local P = {}
function P:m() return self.x end
function P:read() self.x = self:m() end
]])
	local class = (file.classByName.P --[[@as integer]])
	test.equal(types.global:display(sigFields.fieldOf(ws,  (file.index) --[[@as integer]],  class,  "x" )), "any")
end)
