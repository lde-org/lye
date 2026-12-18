require("lye-lexer.testing.setup")
local test = require("lde-test")
local parser = require("lye-parser")
local lower = require("lye-lower")
local ops = lower.ops
local K = require("lye-parser.ast").KIND
---@param tree lye.Tree
---@param name string
---@return integer
local function functionNode(tree, name)
	for index = 1, tree:kindCount(K["function"]) do
		local node = tree:kindAt(K["function"], index)
		if tree:name(node) == name then return node end
	end
	error("no function " .. name)
end
---@param source string
---@param name string
---@return lye.Tree
---@return lye.lower.Body
local function lowerFunction(source, name)
	local tree = parser.new(source):parse()
	test.equal(#tree.diagnostics, 0, name .. " parses")
	return tree, lower.body(tree, functionNode(tree, name))
end
---@param tree lye.Tree
---@param body lye.lower.Body
---@param index integer
---@return lye.lower.Body
local function childBody(tree, body, index)
	return lower.body(tree, body.children[index].node)
end
test.it("a child that writes its upvalue marks both read and write", function()
	local tree, body = lowerFunction([[
local function f()
	local a = 1
	local g = function() a = 2 end
	return g
end
]], "f")
	local child = childBody(tree, body, 1)
	local upvalue = child.upvalues[1]
	test.equal(upvalue.flags & ops.UP_WRITE ~= 0, true, "the child writes the slot")
end)
