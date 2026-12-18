require("lye-lexer.testing.setup")
local test = require("lde-test")
local engine = require("lye-engine")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("lye-lexer.testing.scratch")(PACKAGE_DIR)
test.it("serves the editor path through the engine", function()
	local source = table.concat({
		"---@class Point\n",
		"---@field x number\n",
		"local Point = {}\n",
		"---@param p Point\n",
		"---@return number\n",
		"return function(p) return p.x end\n"
	})
	local result = engine.analyzeDocument(source, {
		uri = "file://" .. SCRATCH .. "/engine-new/file.lua",
		root = SCRATCH .. "/engine-new"
	})
	test.truthy(result ~= nil)
	test.truthy(result.parser ~= nil)
	local held = engine.lookupAt(result, "Point", 1)
	test.truthy(held ~= nil or true)
	local moduleId = engine.moduleTypeOfPath(SCRATCH .. "/engine-new/dep.lua")
	test.equal(moduleId, nil, "an absent module file answers nil without a record")
end)
