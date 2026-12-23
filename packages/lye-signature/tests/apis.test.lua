require("lye-lexer.testing.setup")
local test = require("lde-test")
local types = require("lye-types")
local sig = require("lye-signature")
local sigFields = require("lye-signature.fields")
local sigOperators = require("lye-signature.operators")
local util = require("tests.util")
test.it("parses function and class operator annotations", function()
	local ws = util.workspace()
	local file = util.add(ws, "/tmp/sig-apis-operators.lua", [[
---@operator add(number): number
local function add(a, b) return a + b end
---@class C
---@operator add(C): C
---@operator unm(): C
local C = {}
]])
	local fn = (file.fnByName.add --[[@as integer]])
	test.truthy(fn ~= nil, "the function is indexed")
	test.equal(types.global:display(sig.functionOperatorOf(ws,  (file.index) --[[@as integer]],  fn,  "add" )), "number")
	test.equal(sig.functionOperatorOf(ws,  (file.index) --[[@as integer]],  fn,  "unm" ), 0)
	local class = sigFields.classOf(ws, file.index, "C")
	test.truthy(class ~= 0, "the class is indexed")
	test.equal(types.global:display(sigOperators.resolve(ws, ws.store, class, "add", class)), "C")
	test.equal(types.global:display(sigOperators.resolve(ws, ws.store, class, "unm", 0)), "C")
	local result, expected = sigOperators.resolve(ws, ws.store, class, "add", types.NUMBER)
	test.equal(types.global:display(result), "C")
	test.equal(types.global:display(expected), "C", "a number is no operand of the class's `+`")
	test.equal(sigOperators.resolve(ws, ws.store, class, "mul", class), 0)
end)
test.it("answers the generic constraint and return-list queries", function()
	local ws = util.workspace()
	local file = util.add(ws, "/tmp/sig-apis-queries.lua", [[
---@generic T: number
---@param value T
---@return T, string
local function mapped(value) return value, "s" end
]])
	local fn = (file.fnByName.mapped --[[@as integer]])
	local signature = sig.signatureOf(ws,  (file.index) --[[@as integer]],  fn )
	local constraints = types.global:constraintsOf(signature) --[[@as table<string, integer>]]
	test.equal(types.global:display(constraints.T --[[@as integer]] ), "number")
	test.equal(types.global:display(sig.yieldsOf(ws,  (file.index) --[[@as integer]],  fn,  2 )), "string")
end)
test.it("exposes only the definite class fields", function()
	local ws = util.workspace()
	local file = util.add(ws, "/tmp/sig-apis-classfields.lua", [[
---@class Definite
---@field required number
---@field optional string?
local Definite = {}
]])
	local class = sigFields.classOf(ws,  (file.index) --[[@as integer]],  "Definite" )
	local fields = sig.classFieldsOf(ws,  (file.index) --[[@as integer]],  class )
	test.equal(types.global:display(fields.required --[[@as integer]] ), "number")
	test.equal(fields.optional, nil)
	test.equal(types.global:display(sig.classFieldPredicate(ws,  (file.index) --[[@as integer]],  class,  "required" )), "number")
	test.equal(sig.classFieldPredicate(ws,  (file.index) --[[@as integer]],  class,  "missing" ), 0)
end)
test.it("parses a declared return outside a signature query", function()
	local ws = util.workspace()
	util.add(ws, "/tmp/sig-apis-declared-return-class.lua", "---@class sig.Ann\n---@field kind string")
	local file = util.add(ws, "/tmp/sig-apis-declared-return.lua", [[
---@return sig.Ann? opaque the value that has no type
---@return string? at where it is
local function f() end
return f
]])
	local annotate = require("lye-signature.annotate")
	test.equal(types.global:display(annotate.declaredReturn(ws,  (file.index) --[[@as integer]],  (file.fnByName.f) --[[@as integer]] )), "sig.Ann?")
end)
