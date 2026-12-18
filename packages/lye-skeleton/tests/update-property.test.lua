require("lye-lexer.testing.setup")
local test = require("lde-test")
local parser = require("lye-parser")
local skeleton = require("lye-skeleton")
local SOURCE = table.concat({
	"local ffi = require(\"ffi\")",
	"local function f()",
	"\tlocal a = 1",
	"\treturn a",
	"end",
	"---@alias Pair { a: number, b: number }",
	"---@class B",
	"---@field y number",
	"---@class A: B",
	"---@field x number",
	"local A = {}",
	"---@class C: A, B",
	"local C = {}",
	"A.x = 1",
	"A.y = 2",
	"G = 1",
	"ffi.cdef[[ struct s { int a; }; ]]",
	"local counter = 0",
	"local function g(v)",
	"\t---@cast v string",
	"\tlocal function inner(p)",
	"\t\treturn p",
	"\tend",
	"\tcounter = counter + 1",
	"\tlocal w = v --[[@as number]]",
	"\treturn w",
	"end",
	"---@param q number",
	"local function h(q) return q end",
	"return A, g, h",
	""
}, "\n")
---@param source string
---@param at integer
---@param inserted string
---@param oldTree lye.Tree
---@return lye.skeleton.Skeleton
local function insert(source, at, inserted, oldTree)
	local text = source:sub(1, at - 1) .. inserted .. source:sub(at)
	local tree = parser.new(text, parser.resumeAt(oldTree, at)):parse()
	return skeleton.update(skeleton.build(source), tree, at, at - 1, #inserted, nil, oldTree.tokens)
end
---@param source string
---@param at integer
---@param inserted string
---@param oldTree lye.Tree?
---@return lye.skeleton.Skeleton, lye.skeleton.Skeleton, lye.Tree, string
local function insertAt(source, at, inserted, oldTree)
	local text = source:sub(1, at - 1) .. inserted .. source:sub(at)
	local old = skeleton.build(source)
	local tree = oldTree and parser.new(text, parser.resumeAt(oldTree, at)):parse() or parser.new(text):parse()
	if oldTree ~= nil then
		return old, skeleton.update(old, tree, at, at - 1, #inserted, nil, oldTree.tokens), tree, text
	end
	return old, skeleton.update(old, tree, at, at - 1, #inserted), tree, text
end
---@param a lye.skeleton.Skeleton
---@param b lye.skeleton.Skeleton
---@param label string
local function equalSkeleton(a, b, label)
	test.equal(skeleton.encode(a), skeleton.encode(b), "encoded " .. label)
	for index = 1, math.max(#a.functions, #b.functions) do
		local left, right = a.functions[index], b.functions[index]
		test.truthy(left and right, "function " .. index .. " exists on both sides (" .. label .. ")")
		if left and right then
			test.equal(left.start, right.start, label .. " function " .. index .. " start")
			test.equal(left.stop, right.stop, label .. " function " .. index .. " stop")
			test.equal(left.bodyStart, right.bodyStart, label .. " function " .. index .. " bodyStart")
			test.equal(left.bodyStop, right.bodyStop, label .. " function " .. index .. " bodyStop")
		end
	end
	for index = 1, math.max(#a.classes, #b.classes) do
		local left, right = a.classes[index], b.classes[index]
		test.truthy(left and right, "class " .. index .. " exists on both sides (" .. label .. ")")
		if left and right then
			test.equal(left.start, right.start, label .. " class " .. left.name .. " start")
			test.equal(left.stop, right.stop, label .. " class " .. left.name .. " stop")
			local leftStarts, rightStarts = left.parentStarts or {}, right.parentStarts or {}
			for parent = 1, math.max(#leftStarts, #rightStarts) do
				test.equal(
					leftStarts[parent],
					rightStarts[parent],
					label .. " class " .. left.name .. " parent " .. parent .. " start"
				)
			end
		end
	end
	local aMap = a --[[@as table<string, unknown> ]]
	local bMap = b --[[@as table<string, unknown> ]]
	for _, key in ipairs({ "tables", "requires", "globals", "cdefs", "aliases", "captures" }) do
		local left = (aMap[key] or {}) --[[@as table<string, unknown>[] ]]
		local right = (bMap[key] or {}) --[[@as table<string, unknown>[] ]]
		for index = 1, math.max(#left, #right) do
			local leftRecord = left[index] --[[@as table<string, integer?>? ]]
			local rightRecord = right[index] --[[@as table<string, integer?>? ]]
			test.truthy(leftRecord and rightRecord, label .. " " .. key .. " " .. index)
			if leftRecord and rightRecord then
				test.equal(leftRecord.start, rightRecord.start, label .. " " .. key .. " " .. index .. " start")
				test.equal(leftRecord.stop, rightRecord.stop, label .. " " .. key .. " " .. index .. " stop")
				test.equal(leftRecord.declStart, rightRecord.declStart, label .. " " .. key .. " " .. index .. " declStart")
			end
		end
	end
end
test.it("keeps an import write added and removed inside a body equal to a cold build", function()
	local source = "local req = require(\"dep\")\nlocal function f()\n\tlocal a = 1\n\treturn a\nend\nreturn f\n"
	local at = assert(source:find("\tlocal a", 1, true)) + 1
	local inserted = "req.x = a\n\t"
	local oldTree = parser.new(source):parse()
	local _, up, tree, text = insertAt(source, at, inserted, oldTree)
	equalSkeleton(up, skeleton.build(text), "import write added")
	local backTree = parser.new(source, parser.resumeAt(tree, at)):parse()
	local back = skeleton.update(up, backTree, at, at + #inserted - 1, -#inserted, nil, tree.tokens)
	equalSkeleton(back, skeleton.build(source), "import write removed")
	local withFunction = "req.f = function() end\n\t"
	local _, functionUp, _, functionText = insertAt(source, at, withFunction, oldTree)
	equalSkeleton(functionUp, skeleton.build(functionText), "function import write added")
end)
test.it("does not leave an earlier-stamped new record stale when a later stamp compacts", function()
	local source = "local function f()\n\tffi.cdef[[ struct a { int x; }; ]]\n\treturn 1\nend\nreturn f\n"
	local at = assert(source:find("\tffi.cdef", 1, true)) + 1
	local inserted = "G = 1\n\t"
	local old, up, _, text = insertAt(source, at, inserted)
	test.equal(up, old, "the edit stays on the patch path")
	equalSkeleton(up, skeleton.build(text), "stamp before splice")
end)
