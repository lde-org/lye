require("lye-lexer.testing.setup")
local test = require("lde-test")
local position = require("lye-framework.position")
local validity = require("lye-lsp.language.validity")
local engine = require("lye-engine")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("lye-lexer.testing.scratch")(PACKAGE_DIR)
local SOURCE = "local s = \"😀\"\nlocal t = 1\n"
local INDEX = position.buildLineIndex(SOURCE)
---@param answer unknown
---@param method string
---@return string[]
local function check(answer, method)
	return validity.check(answer, {
		method = method,
		text = SOURCE,
		index = INDEX,
		uri = "file:///tmp/validity.lua",
		encoding = "utf-16",
		tokenTypes = 14,
		tokenModifiers = 1,
		textOf = function(uri)
			if uri == "file:///tmp/validity-other.lua" then
				return "return 1\n", position.buildLineIndex("return 1\n")
			end
			return nil, nil
		end
	})
end
test.it("accepts a position on a code-point boundary and rejects one inside a surrogate pair", function()
	test.equal(#check({ { line = 0, character = 10 } }, "hover"), 0)
	local issues = check({ { line = 0, character = 12 } }, "hover")
	test.equal(#issues, 1)
	test.truthy(assert(issues[1]):find("splits a code point", 1, true))
end)
test.it("rejects a position past the line and a negative coordinate", function()
	test.truthy(#check({ { line = 0, character = 99 } }, "hover") > 0)
	test.truthy(#check({ { line = -1, character = 0 } }, "hover") > 0)
end)
test.it("reports a malformed range instead of throwing", function()
	local issues = check({ { start = { line = 0 }, ["end"] = { line = 1, character = 0 } } }, "definition")
	test.truthy(#issues > 0)
end)
test.it("rejects a semantic token past the line and accepts five-number tokens", function()
	local valid = { data = { 0, 0, 5, 0, 0 } }
	test.equal(#check(valid, "semanticTokens/full"), 0)
	local past = { data = { 0, 0, 60, 0, 0 } }
	test.truthy(#check(past, "semanticTokens/full") > 0)
	local ragged = { data = { 0, 0, 5, 0 } }
	test.truthy(#check(ragged, "semanticTokens/full") > 0)
end)
test.it("rejects a location whose file is missing", function()
	local issues = check({
		{
			uri = "file:///tmp/validity-missing.lua",
			range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } }
		}
	}, "definition")
	test.truthy(#issues > 0)
	local fine = check({
		{
			uri = "file:///tmp/validity-other.lua",
			range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 7 } }
		}
	}, "definition")
	test.equal(#fine, 0)
end)
test.it("rejects a folding range that starts after it ends", function()
	local issues = check({ { startLine = 2, endLine = 1 } }, "foldingRange")
	test.truthy(#issues > 0)
	test.truthy(assert(issues[1]):find("starts after it ends", 1, true))
end)
