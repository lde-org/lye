require("lye-lexer.testing.setup")
local test = require("lde-test")
local engine = require("lye-engine")
test.it("shows any, not nil, for a variadic parameter without a type", function()
	local store = require("lye-types").global
	local fn = store:fn({}, {}, { isVariadic = true }, 0)
	local signature = engine.definitionSignature(fn)
	test.truthy(signature, "a variadic function has a signature")
	local tail = signature.params[#signature.params]
	test.equal(assert(tail).name, "...")
	test.equal(assert(tail).type, "any")
end)
