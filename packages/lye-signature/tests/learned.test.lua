require("lye-lexer.testing.setup")
local test = require("lde-test")
local sig = require("lye-signature")
local sigFields = require("lye-signature.fields")
local types = require("lye-types")
local util = require("tests.util")
---@param path string
---@param source string
---@return lye.sig.Workspace, lye.sig.File
local function fixture(path, source)
	local ws = util.workspace()
	local file = util.add(ws, path, source)
	sig.prepareBody(ws,  (file.index) --[[@as integer]] )
	return ws, file
end
---@param ws lye.sig.Workspace
---@param file lye.sig.File
---@param className string
---@param name string
---@return string
local function fieldText(ws, file, className, name)
	local field = sigFields.fieldOf(ws,  (file.index) --[[@as integer]],  sigFields.classOf(ws,  (file.index) --[[@as integer]],  className ),  name )
	if field == 0 then return "none" end
	return types.global:display(field)
end
test.it("answers an undeclared field from a write through a class-typed parameter", function()
	local ws, file = fixture("/tmp/sig-learned.lua", [[
---@class C
---@field declared number
local C = {}
---@param c C
local function fill(c) c.extra = "x" end
return C, fill
]])
	test.equal(fieldText(ws, file, "C", "extra"), "string?", "a write outside a constructor is optional")
	test.equal(fieldText(ws, file, "C", "missing"), "none")
	local names = sigFields.classFieldNames(ws,  (file.index) --[[@as integer]],  (file.classByName.C) --[[@as integer]] )
	local seen = false
	for index = 1, #names do if names[index] == "extra" then seen = true end end
	test.truthy(seen, "field enumeration sees the learned field")
end)
test.it("learns a class table built in a constructor local", function()
	local ws, file = fixture("/tmp/sig-learned-constructor-local.lua", [[
---@class Made
local Made = {}
function Made.new()
	local made = setmetatable({}, Made)
	made.size = 1
	return made
end
return Made
]])
	test.equal(fieldText(ws, file, "Made", "size"), "number", "a constructor's local is the class")
end)
