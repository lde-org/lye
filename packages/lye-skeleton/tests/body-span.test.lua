require("lye-lexer.testing.setup")
local test = require("lde-test")
local skeleton = require("lye-skeleton")
local parser = require("lye-parser")
local info = assert(debug.getinfo(1, "S"))
local TESTS_DIR = assert((info.source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local corpus = PACKAGE_DIR .. "/corpus/analyzer_m.lua"
do
	local probe = io.open(corpus, "rb")
	if probe then
		probe:close()
	else
		corpus = PACKAGE_DIR .. "/../lye-parser/src/ast.lua"
	end
end
---@return string
local function readCorpus()
	local handle = assert(io.open(corpus, "rb"))
	local text = handle:read("*a")
	handle:close()
	return text
end
---@param tree lye.Tree
---@param built lye.skeleton.Skeleton
---@param label string
local function assertBodySpans(tree, built, label)
	for index = 1, #built.functions do
		local record = built.functions[index]
		if record.node == nil or record.node == 0 then goto continue end
		local start, stop = tree:functionInterior(record.node)
		if start ~= nil then
			test.equal(record.bodyStart, start, label .. ": body start of " .. tostring(record.id))
			test.equal(record.bodyStop, stop, label .. ": body stop of " .. tostring(record.id))
		end
		local count = tree:bodyCount(record.node)
		if count > 0 then
			test.truthy(
				record.bodyStart <= tree:start(tree:bodyAt(record.node, 1)),
				label .. ": first body statement is inside the hash span"
			)
			test.truthy(
				record.bodyStop >= tree:stop(tree:bodyAt(record.node, count)),
				label .. ": last body statement is inside the hash span"
			)
		end
		::continue::
	end
end
---@param left unknown
---@param right unknown
---@return boolean
local function deepEqual(left, right)
	if type(left) ~= type(right) then return false end
	if type(left) == "table" then
		local a = left --[[@as table<string, unknown> ]]
		local b = right --[[@as table<string, unknown> ]]
		if a.functions and b.functions then
			return skeleton.encode(left --[[@as lye.skeleton.Skeleton ]] ) == skeleton.encode(right --[[@as lye.skeleton.Skeleton ]] )
		end
		for key, value in pairs(a) do
			if not deepEqual(value, b[key]) then return false end
		end
		for key in pairs(b) do
			if a[key] == nil then return false end
		end
		return true
	end
	return left == right
end
test.it("keeps a patched body span equal to the range the lowering reads", function()
	local text = readCorpus()
	local tree = parser.new(text):parse()
	local built = skeleton.build(text, tree)
	assertBodySpans(tree, built, "cold")
	local random = 20261211
	local edits = 0
	for _ = 1, 12 do
		random = (random * 1103515245 + 12345) % 2 ^ 31
		local record = assert(built.functions[(random % #built.functions) + 1])
		local at = record.bodyStart
		if at < 1 or at > #text then goto continue end
		local inserted = "local z = 1\n"
		local edited = text:sub(1, at - 1) .. inserted .. text:sub(at)
		local newTree = parser.new(edited):parse()
		local updated = skeleton.update(built, newTree, at, at - 1, #inserted)
		assertBodySpans(newTree, updated, "edit " .. edits)
		text, built, tree = edited, updated, newTree
		edits = edits + 1
		::continue::
	end
	test.truthy(edits > 0, "the corpus offered bodies to edit")
end)
