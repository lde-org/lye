require("lye-lexer.testing.setup")
local test = require("lde-test")
local lye = require("lye-lsp")
local check = require("lye-lsp.check")
local report = require("lye-lsp.report")
local sourcePath = assert(debug.getinfo(1, "S").source):sub(2)
local TESTS_DIR = assert((sourcePath:gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local INPUT = SCRATCH .. "/library-input.lua"
---@param source string
local function writeInput(source)
	local handle = assert(io.open(INPUT, "wb"))
	handle:write(source)
	handle:close()
end
test.it("checks a file and keeps its findings instead of printing them", function()
	writeInput("local unused = 1\nreturn 1\n")
	local reporter = lye.report.collect()
	local isOk = lye.check.file(INPUT, reporter)
	test.equal(isOk, false, "a file with a finding does not pass")
	test.truthy(#reporter.collect > 0, "the reporter kept the finding")
	local finding = reporter.collect[1]
	test.equal(assert(finding).path, INPUT)
	test.equal(assert(finding).line, 1)
	test.truthy(assert(finding).message)
end)
return true
