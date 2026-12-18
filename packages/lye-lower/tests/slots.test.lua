require("lye-lexer.testing.setup")
local test = require("lde-test")
local parser = require("lye-parser")
local lower = require("lye-lower")
local ops = lower.ops
---@param source string
---@return lye.Tree
---@return lye.lower.Body
local function lowerChunk(source)
	local tree = parser.new(source):parse()
	test.equal(#tree.diagnostics, 0, "source parses")
	return tree, lower.chunk(tree)
end
---@param body lye.lower.Body
---@param name string
---@return lye.lower.binding?
local function lastBinding(body, name)
	local found
	for index = 1, body.bindingCount do
		local binding = body.bindings[index]
		if body:string(binding.name) == name then found = binding end
	end
	return found
end
test.it("clears every local-table mark the previous body wrote", function()
	local state = require("lye-lower.state")
	state.setLocalTable(40, true)
	lowerChunk("local x = 1\n")
	test.equal(state.isLocalTable(40), false, "the next body starts with no marks")
end)
test.it("keeps a trailing @type on its own declaration", function()
	local _, body = lowerChunk([[
local chosen = {} ---@type table<string, unknown>
---@param value unknown
local function choose(value) return chosen[value] end
]])
	local choose = lastBinding(body, "choose")
	test.truthy(choose, "choose binding")
	---@cast choose lye.lower.binding
	test.equal(choose.annot, 0, "the trailing @type does not attach to the next declaration")
end)
test.it("re-lowering a body after another gives the same IR", function()
	---@param source string
	local function dump(source)
		local tree = parser.new(source):parse()
		test.equal(#tree.diagnostics, 0, "source parses")
		return lower.dump(lower.chunk(tree))
	end
	local first = dump("local function f(a, b, c)\n\tlocal x = a and b or c\n\treturn x\nend\n")
	dump("local function g(x)\n\tlocal y = x or (x and 1)\n\treturn y\nend\n")
	test.equal(dump("local function f(a, b, c)\n\tlocal x = a and b or c\n\treturn x\nend\n"), first, "the re-lowered body is byte-identical")
end)
