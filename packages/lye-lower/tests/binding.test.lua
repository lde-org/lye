require("lye-lexer.testing.setup")
local test = require("lde-test")
local parser = require("lye-parser")
local binder = require("lye-lower.binder")
local lower = require("lye-lower")
local ops = lower.ops
---@param source string
---@return lye.Tree
local function parse(source)
	local tree = parser.new(source):parse()
	test.equal(#tree.diagnostics, 0, "source parses")
	return tree
end
test.it("derives first rows when a spliced tree's predecessor index is missing", function()
	local parts = {
		"local pre = 1\n",
		"local seed = 0\n",
		"local function one() return 1 end\n",
		"local function two() return 2 end\n",
		"local function three() return 3 end\n"
	}
	for index = 1, 40 do
		parts[#parts + 1] = string.format("local function fill%d() local a = 1 local b = 2 local c = 3 return a + b + c end\n", index)
	end
	local text0 = table.concat(parts)
	local tree0 = parse(text0)
	local edit1 = assert(text0:find("seed = 0", 1, true)) + #"seed = "
	local text1 = text0:sub(1, edit1 - 1) .. "10" .. text0:sub(edit1 + 1)
	local resume1 = assert(parser.resumeAt(tree0, edit1))
	local tree1 = parser.new(text1, resume1):parse()
	tree1.binderDeclPrefix = resume1.declarationCount
	tree1.binderTokenIndex = resume1.tokenIndex
	test.equal(#tree1.diagnostics, 0, "the first resume parses")
	test.truthy(tree1.resumeSplicedAt ~= nil, "the top-level edit carries the function tail")
	local edit2 = assert(text1:find("return 2", 1, true)) + #"return "
	local text2 = text1:sub(1, edit2 - 1) .. "22" .. text1:sub(edit2 + 1)
	local resume2 = assert(parser.resumeAt(tree1, edit2))
	local tree2 = parser.new(text2, resume2):parse()
	tree2.binderDeclPrefix = resume2.declarationCount
	tree2.binderTokenIndex = resume2.tokenIndex
	test.equal(#tree2.diagnostics, 0, "the second resume parses")
	tree2.binderFrom = tree1
	local index = binder.new(tree2)
	local kept = tree2.resumeStats.nodes
	local checked = 0
	for position = 1, tree2:nodeCount() do
		if position <= kept then
			test.truthy(index.first[position] ~= 0, "kept node " .. position .. " has a first row")
			checked = checked + 1
		end
	end
	test.truthy(checked > 0, "the second resume kept nodes")
end)
