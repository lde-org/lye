require("lye-lexer.testing.setup")
local test = require("lde-test")
local skeleton = require("lye-skeleton")
local SOURCE = table.concat({
	"local M = {}",
	"---@param x number",
	"---@return number",
	"function M.f(x) return x end",
	"G = {}",
	"function G.g() end",
	"return M"
}, "\n")
test.it("keeps a function's owner base through encode and decode", function()
	local built = skeleton.build(SOURCE)
	local decoded = skeleton.decode(skeleton.encode(built))
	test.equal(#decoded.functions, #built.functions)
	local sawLocal, sawGlobal = false, false
	for index = 1, #built.functions do
		local cold = assert(built.functions[index])
		local packed = assert(decoded.functions[index])
		test.equal(packed.ownerExecution, cold.ownerExecution, "ownerExecution " .. index)
		test.equal(packed.ownerLocal, cold.ownerLocal, "ownerLocal " .. index)
		test.equal(packed.ownerGlobal, cold.ownerGlobal, "ownerGlobal " .. index)
		if cold.ownerLocal ~= nil then sawLocal = true end
		if cold.ownerGlobal ~= nil then sawGlobal = true end
	end
	test.truthy(sawLocal, "the table-local function has a local owner")
	test.truthy(sawGlobal, "the global-table function has a global owner")
end)
