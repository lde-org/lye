require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local harness = require("tests.harness")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local ROOT = SCRATCH .. "/feature-skipif"
---@param path string
---@param text string
local function write(path, text)
	harness.write(path, text)
end
---@param path string
---@param text string
---@return string
local function lspMessages(path, text)
	local uri = "file://" .. path
	local session = harness.session(ROOT)
	session.initialize({ rootUri = "file://" .. ROOT, capabilities = {} })
	session.open(uri, text)
	local results = session.request("textDocument/diagnostic", { textDocument = { uri = uri } })
	local out = {}
	for _, item in ipairs(results and results.items or {}) do
		out[#out + 1] = tostring(item.code or "") .. ": " .. tostring(item.message or "")
	end
	session.request("shutdown", {})
	return table.concat(out, "\n")
end
test.it("underlines the whole name a ---@type declaration does not fit", function()
	fs.rmdir(ROOT)
	fs.mkdirAll(ROOT)
	local path = ROOT .. "/span.lua"
	local source = "local args = { times = 1 }\n---@type string\nlocal count = args.times\nreturn count\n"
	write(path, source)
	local uri = "file://" .. path
	local session = harness.session(ROOT)
	session.initialize({ rootUri = "file://" .. ROOT, capabilities = {} })
	session.open(uri, source)
	local results = session.request("textDocument/diagnostic", { textDocument = { uri = uri } })
	session.request("shutdown", {})
	local item = assert(results and results.items and results.items[1], "the mismatch is reported")
	local range = assert(item.range)
	test.equal(range.start.line, 2)
	test.equal(range.start.character, 6, "it starts at `count`")
	test.equal(range["end"].character, 11, "and ends after it")
end)
test.it("keeps the OS gate on utf8's backend and skipIf feature requires", function()
	fs.rmdir(ROOT)
	fs.mkdirAll(ROOT .. "/src/raw")
	fs.mkdirAll(ROOT .. "/tests")
	fs.mkdirAll(ROOT .. "/target/lde-test")
	assert(fs.mklink(ROOT .. "/src", ROOT .. "/target/pkg"))
	write(ROOT .. "/lde.json", '{"name":"pkg","features":{"windows":["pkg.raw.windows"]}}\n')
	write(ROOT .. "/src/raw/windows.lua", "return { value = 1 }\n")
	write(ROOT .. "/target/lde-test/init.lua", table.concat({
		"---@class lde.test\n",
		"---@field equal fun(a: any, b: any, msg?: string)\n",
		"local test = {}\n",
		"---@param condition boolean\n",
		"---@return fun(name: string, fn: fun())\n",
		"---@guard condition false\n",
		"function test.skipIf(condition) end\n",
		"---@param condition boolean\n",
		"---@return fun(name: string, fn: fun())\n",
		"---@guard condition true\n",
		"function test.skipUnless(condition) end\n",
		"return test\n"
	}, ""))
	local source = table.concat({
		"local backend\n",
		'if jit.os == "Windows" then\n',
		'\tbackend = require("pkg.raw.windows")\n',
		"end\n",
		"return backend\n"
	}, "")
	write(ROOT .. "/src/init.lua", source)
	local testSource = table.concat({
		'local test = require("lde-test")\n',
		"---@param condition boolean\n",
		"---@return fun(name: string, fn: fun())\n",
		"---@guard condition false\n",
		"local function gate(condition) return test.skipIf(condition) end\n",
		'test.skipIf(jit.os ~= "Windows")("native wide buffers outlive the next conversion", function()\n',
		'\tlocal windows = require("pkg.raw.windows")\n',
		"\ttest.equal(windows.value, 1)\n",
		"end)\n",
		'test.skipUnless(jit.os == "Windows")("native wide buffers on Windows", function()\n',
		'\tlocal windows = require("pkg.raw.windows")\n',
		"\ttest.equal(windows.value, 1)\n",
		"end)\n",
		'gate(jit.os ~= "Windows")("local gate", function()\n',
		'\tlocal windows = require("pkg.raw.windows")\n',
		"\ttest.equal(windows.value, 1)\n",
		"end)\n"
	}, "")
	write(ROOT .. "/tests/init.test.lua", testSource)
	local editorSource = lspMessages(ROOT .. "/src/init.lua", source)
	test.equal(editorSource, "", "the module-level backend gate stays quiet: " .. editorSource)
	local editorTest = lspMessages(ROOT .. "/tests/init.test.lua", testSource)
	test.equal(editorTest, "", "the skipIf callback gate stays quiet: " .. editorTest)
	local check = require("lye-lsp.check")
	local report = require("lye-lsp.report")
	local collector = report.collect()
	local isOk = check.files({ ROOT .. "/src/init.lua", ROOT .. "/tests/init.test.lua" }, collector)
	local messages = {}
	for _, entry in ipairs(collector.collect) do
		messages[#messages + 1] = tostring(entry.code) .. ": " .. tostring(entry.message)
	end
	test.equal(isOk, true, "the CLI check stays quiet: " .. table.concat(messages, "\n"))
	test.equal(table.concat(messages, "\n"), "", "no CLI findings for the gated requires")
end)
