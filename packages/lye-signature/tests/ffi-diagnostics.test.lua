require("lye-lexer.testing.setup")
local test = require("lde-test")
local sig = require("lye-signature")
local sigQuery = require("lye-signature.query")
local ffi = require("lye-signature.ffi")
local util = require("tests.util")
test.it("unescapes a quoted cdef block before parsing it", function()
	local ws = util.workspace()
	local dep = util.add(ws, "/tmp/ffi-diagnostics/quoted.lua", "ffi.cdef(\"struct t { int a; };\\nstruct u { int b; };\")\nreturn {}\n", "dependency")
	ffi.ensure(ws,  (dep.index) --[[@as integer]] )
	for _, diagnostic in ipairs(sigQuery.diagnosticsOf(ws,  (dep.index) --[[@as integer]] )) do
		test.falsy(diagnostic.message:find("unknown type `\\`", 1, true), diagnostic.message)
	end
end)
