require("lye-lexer.testing.setup")
local test = require("lde-test")
local sig = require("lye-signature")
local sigQuery = require("lye-signature.query")
local fields = require("lye-signature.fields")
local types = require("lye-types")
local util = require("tests.util")
---@param source string
---@return lye.sig.Workspace, lye.sig.File
local function workspace(source)
	local ws = util.workspace()
	local file = util.add(ws, "/tmp/sig-interface.lua", source)
	return ws, file
end
---@param ws lye.sig.Workspace
---@param file lye.sig.File
---@return lye.sig.Diagnostic[], string
local function diagnostics(ws, file)
	local out = sigQuery.diagnosticsOf(ws,  (file.index) --[[@as integer]] )
	local messages = {}
	for index = 1, #out do messages[#messages + 1] = out[index].message or "" end
	return out, table.concat(messages, "\n")
end
---@param fieldsTable table<string, integer>
---@return integer
local function object(fieldsTable)
	return types.global:object(fieldsTable)
end
test.it("reports missing and mismatched members at the interface parent", function()
	local ws, file = workspace([[
---@interface Shape
---@field a number
---@field b number
---@field c number
---@field d number
---@class Missing: Shape
local Missing = {}
---@class Wrong: Shape
---@field a string
---@field b number
---@field c number
---@field d number
local Wrong = {}
return Missing, Wrong
]])
	local out, messages = diagnostics(ws, file)
	test.equal(#out, 2, "each class declaration reports its own failure")
	test.truthy(messages:find("class `Missing` is missing fields `a`, `b`, `c` and 1 more required by interface `Shape`", 1, true) ~= nil, "the missing list is first-three plus the remainder")
	test.truthy(messages:find("class `Wrong` does not implement interface `Shape`: field `a`: expected `number`, found `string`", 1, true) ~= nil, "a mismatched field names both types")
end)
