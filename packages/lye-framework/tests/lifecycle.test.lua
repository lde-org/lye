require("lye-lexer.testing.setup")
local test = require("lde-test")
local json = require("lye-json")
local TESTS_DIR = assert(debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local FIXTURE = TESTS_DIR .. "/fixtures/server.lua"
local INPUT = SCRATCH .. "/framework-test-input.bin"
local INITIALIZE = { jsonrpc = "2.0", id = 1, method = "initialize", params = { processId = nil, capabilities = {} } }
---@class lye.TestMessage
---@field [string] lye.TestMessage|string|number|boolean|lye.json.null|nil
---@field id integer|string
---@field jsonrpc string
---@field method string
---@field params lye.TestMessage
---@field result lye.TestMessage
---@field error lye.TestMessage
---@field capabilities lye.TestMessage
---@field textDocumentSync lye.TestMessage
---@field serverInfo lye.TestMessage
---@field positionEncoding string
---@field code integer
---@field change integer
---@field openClose boolean
---@field name string
---@field text string?
---@field version integer?
---@field uri string
---@field type integer|string?
---@field message string
---@param value unknown
local function frame(value)
	local body = json.encode(value)
	return "Content-Length: " .. #body .. "\r\n\r\n" .. body
end
---@param messages unknown[]
---@param isRaw boolean? skip the automatic initialize
---@return lye.TestMessage[] responses Decoded messages, one per response the server wrote.
---@return integer exitCode
local function run(messages, isRaw)
	local handle = assert(io.open(INPUT, "wb"))
	if not isRaw then handle:write(frame(INITIALIZE)) end
	for _, message in ipairs(messages) do
		handle:write(frame(message))
	end
	handle:close()
	local pipe = assert(io.popen(string.format("cat %q | lde run %q 2>/dev/null; echo \"EXIT:$?\"", INPUT, FIXTURE)))
	local output = pipe:read("*a")
	pipe:close()
	local code = tonumber(output:match("EXIT:(%d+)%s*$")) or 0
	output = output:gsub("EXIT:%d+%s*$", "")
	---@type lye.TestMessage[]
	local responses = {}
	local i = 1
	while true do
		local _, stop = output:find("\r\n\r\n", i, true)
		if not stop then break end
		local length = tonumber(output:sub(i, stop - 4):match("[Cc]ontent%-[Ll]ength:%s*(%d+)"))
		if not length then break end
		local message = json.decode(output:sub(stop + 1, stop + length))
		---@cast message lye.TestMessage
		responses[#responses + 1] = message
		i = stop + 1 + length
	end
	return responses, code
end
---@param id integer|string
---@return unknown[]
local function shutdownThenExit(id)
	return { { jsonrpc = "2.0", id = id, method = "shutdown" }, { jsonrpc = "2.0", method = "exit" } }
end
test.it("answers initialize with a capabilities object", function()
	local responses = run({})
	test.equal(#responses, 1)
	test.truthy(assert(responses[1]).result.capabilities, "capabilities is required by every client")
	test.equal(assert(responses[1]).result.capabilities.textDocumentSync.change, 2)
	test.equal(assert(responses[1]).result.capabilities.textDocumentSync.openClose, true)
	test.equal(assert(responses[1]).result.serverInfo.name, "lye-test")
end)
test.it("considers utf-8 only when the client ranks it first", function()
	local first = run({
		{
			jsonrpc = "2.0",
			id = 2,
			method = "initialize",
			params = { capabilities = { general = { positionEncodings = { "utf-8", "utf-16" } } } }
		}
	}, true)
	test.equal(assert(first[1]).result.capabilities.positionEncoding, "utf-8")
	local second = run({
		{
			jsonrpc = "2.0",
			id = 2,
			method = "initialize",
			params = { capabilities = { general = { positionEncodings = { "utf-16", "utf-8" } } } }
		}
	}, true)
	test.equal(assert(second[1]).result.capabilities.positionEncoding, "utf-16")
end)
test.it("errors on a request sent before initialize", function()
	local responses = run({ { jsonrpc = "2.0", id = 9, method = "textDocument/hover", params = {} } }, true)
	test.equal(#responses, 1)
	test.equal(assert(responses[1]).id, 9)
	test.equal(assert(responses[1]).error.code, -32002)
end)
test.it("drops notifications sent before initialize", function()
	local responses = run({ { jsonrpc = "2.0", method = "textDocument/didOpen", params = {} } }, true)
	test.equal(#responses, 0)
end)
test.it("answers shutdown with a null result", function()
	local responses = run(shutdownThenExit(4))
	test.equal(#responses, 2)
	test.equal(assert(responses[2]).id, 4)
	test.equal(assert(responses[2]).result, json.null)
end)
test.it("exits 0 when exit follows shutdown", function()
	local _, code = run(shutdownThenExit(1))
	test.equal(code, 0)
end)
---@param startLine integer
---@param startChar integer
---@param endLine integer
---@param endChar integer
---@param text string
---@return unknown
local function range(startLine, startChar, endLine, endChar, text)
	return {
		range = { start = { line = startLine, character = startChar }, ["end"] = { line = endLine, character = endChar } },
		text = text
	}
end
return true
