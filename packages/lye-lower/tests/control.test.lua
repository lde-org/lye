require("lye-lexer.testing.setup")
local test = require("lde-test")
local parser = require("lye-parser")
local lower = require("lye-lower")
local ast = require("lye-parser.ast")
local ops = lower.ops
local K = ast.KIND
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
---@param body lye.lower.Body
---@param kind integer
---@param node integer
---@return lye.lower.loop?
local function findLoop(body, kind, node)
	for index = 1, body.loopCount do
		local loop = body.loops[index]
		if loop.kind == kind and loop.node == node then return loop end
	end
	return nil
end
---@param body lye.lower.Body
---@param loop lye.lower.loop
---@return integer
local function latchCount(body, loop)
	return loop.latchLen
end
test.it("a nested structured loop keeps RPO, headers and latches", function()
	local _, body = lowerFunction([[
local function f(a, b)
	local n = 0
	while a do
		for i = 1, 3 do
			if b then break end
			n += i
			continue
		end
		if n > 3 then goto done end
	end
	::done::
	return n
end
]], "f")
	for index = 1, body.blockCount do
		test.equal(body.rpo[index], index, "block " .. index .. " is in RPO position")
	end
	test.equal(body.entry, 1, "entry block is first in RPO")
	local whileNode, forNode
	for index = 1, body.loopCount do
		local loop = body.loops[index]
		if loop.kind == 1 then whileNode = loop.node end
		if loop.kind == 2 then forNode = loop.node end
	end
	test.truthy(whileNode, "while loop recorded")
	test.truthy(forNode, "numeric loop recorded")
	---@cast whileNode integer
	---@cast forNode integer
	local whileLoop = findLoop(body, 1, whileNode)
	local forLoop = findLoop(body, 2, forNode)
	test.truthy(whileLoop, "while record found")
	test.truthy(forLoop, "numeric record found")
	---@cast whileLoop lye.lower.loop
	---@cast forLoop lye.lower.loop
	test.equal(body.blocks[whileLoop.header].flags & ops.BLOCK_LOOP_HEADER ~= 0, true, "while header marked")
	test.equal(body.blocks[forLoop.header].flags & ops.BLOCK_LOOP_HEADER ~= 0, true, "numeric header marked")
	test.equal(latchCount(body, whileLoop) >= 1, true, "while has a latch")
	test.equal(latchCount(body, forLoop) >= 1, true, "numeric loop has a latch")
	local backEdges = 0
	for index = 1, body.edgeCount do
		local edge = body.edges[index]
		if edge.kind == ops.EK_BACK and edge.to == whileLoop.header then backEdges = backEdges + 1 end
	end
	test.equal(backEdges >= 1, true, "header records a back edge")
	local env = {}
	for index = 1, body.envBlockCount do env[body.envBlocks[index]] = true end
	test.equal(env[whileLoop.header], true, "while header stores an environment")
	test.equal(env[forLoop.header], true, "numeric header stores an environment")
	local joins = 0
	for index = 1, body.blockCount do
		local block = body.blocks[index]
		if block.predLen >= 2 then
			joins = joins + 1
			test.equal(block.flags & ops.BLOCK_JOIN ~= 0, true, "block " .. index .. " is a join")
		end
	end
	test.equal(joins > 0, true, "the function has a join")
end)
