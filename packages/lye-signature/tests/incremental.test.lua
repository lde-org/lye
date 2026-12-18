require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local types = require("lye-types")
local sig = require("lye-signature")
local sigWorkspace = require("lye-signature.workspace")
local sigModule = require("lye-signature.module")
local sigQuery = require("lye-signature.query")
local util = require("tests.util")
test.it("turns a removed dependency into an unresolved module", function()
	local root = util.SCRATCH .. "/incremental-remove"
	fs.mkdirAll(root)
	local source = "return { value = 1 }\n"
	util.write(root .. "/b.lua", source)
	local ws = util.workspace(nil, root)
	local a = util.add(ws, root .. "/a.lua", "local b = require(\"b\")\nreturn b\n")
	local b = util.add(ws, root .. "/b.lua", source, "dependency")
	test.truthy(types.global:kindOf(sigModule.moduleType(ws,  (a.index) --[[@as integer]],  "b" )) ~= types.KIND.error)
	sigWorkspace.removeFile(ws, b.path)
	local result = sigModule.moduleType(ws,  (a.index) --[[@as integer]],  "b" )
	test.equal(types.global:kindOf(result), types.KIND.any)
	local found = false
	for _, diagnostic in ipairs(sigQuery.diagnosticsOf(ws,  (a.index) --[[@as integer]] )) do
		if diagnostic.code == "unresolved-module" then found = true end
	end
	test.truthy(found)
end)
