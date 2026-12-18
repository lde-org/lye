require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local document = require("lye-lsp.language.document")
local harness = require("tests.harness")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local ROOT = SCRATCH .. "/session-memory"
local URI = "file://" .. ROOT .. "/main.lua"
require("lye-rpc.stdio").readable = || -> false
local function source()
	local parts = {}
	for index = 1, 20 do
		parts[#parts + 1] = string.format([[
---@class SessionClass%d
---@field value number
---@field label string
local SessionClass%d = {}
---@return SessionClass%d
function SessionClass%d.new()
	local self = setmetatable({}, SessionClass%d)
	self.value = %d
	self.label = "label%d"
	return self
end
---@return number
function SessionClass%d:get()
	return self.value
end
]], index, index, index, index, index, index, index, index)
	end
	return table.concat(parts, "\n")
end
local SOURCE = source()
---@class lye.test.Session
---@field lye lye.Server
---@field server lye.framework.Server
---@field send fun(method: string, params: table<string, unknown>, id: integer?): nil
---@return lye.test.Session
local function session()
	local held = harness.session(ROOT)
	local requestId = 0
	---@param method string
	---@param params table<string, unknown>
	---@param id integer?
	local function send(method, params, id)
		requestId += 1
		local message = { jsonrpc = "2.0", method = method, params = params, id = id or requestId }
		if held.connection.onBefore then held.connection.onBefore(message) end
		held.server:handle(message)
		document.onIdle(held.lye, true, false)
	end
	return { lye = held.lye, server = held.server, send = send }
end
---@return number
local function heap()
	collectgarbage("collect")
	jit.flush()
	collectgarbage("collect")
	return collectgarbage("count")
end
---@param text string
local function newlineCount(text)
	local count = 0
	for _ in text:gmatch("\n") do count += 1 end
	return count
end
test.it("holds memory flat across a long editing session", function()
	fs.mkdirAll(ROOT)
	assert(fs.write(ROOT .. "/main.lua", SOURCE), "the workspace file is written")
	local current = session()
	current.send("initialize", { capabilities = {}, rootUri = "file://" .. ROOT })
	current.send("initialized", {})
	current.send("textDocument/didOpen", { textDocument = { uri = URI, languageId = "lua", version = 1, text = SOURCE } })
	local lye = current.lye
	local version = 1
	local inserted = false
	local appendLine = 0
	---@param edit integer
	local function apply(edit)
		version += 1
		if not inserted then
			local held = current.server.documents:get(URI)
			appendLine = newlineCount(assert(held, "the document is open").text)
			current.send("textDocument/didChange", {
				textDocument = { uri = URI, version = version },
				contentChanges = {
					{
						range = { start = { line = appendLine, character = 0 }, ["end"] = { line = appendLine, character = 0 } },
						text = string.format("local extra%d = \"text%d\"\n", edit, edit)
					}
				}
			})
			inserted = true
		else
			current.send("textDocument/didChange", {
				textDocument = { uri = URI, version = version },
				contentChanges = {
					{
						range = { start = { line = appendLine, character = 0 }, ["end"] = { line = appendLine + 1, character = 0 } },
						text = ""
					}
				}
			})
			inserted = false
		end
	end
	local function checkpoint()
		lye.lastMessageAt = 0
		lye:checkpoint()
	end
	for edit = 1, 20 do
		apply(edit)
		if edit % 5 == 0 then checkpoint() end
	end
	checkpoint()
	local warmHeap = heap()
	for edit = 21, 60 do
		apply(edit)
		current.send("textDocument/hover", { textDocument = { uri = URI }, position = { line = 3, character = 8 } })
		if edit % 10 == 0 then checkpoint() end
	end
	checkpoint()
	local settledHeap = heap()
	local weakAnalyses = 0
	for _ in pairs(lye.analysisDiagnostics) do weakAnalyses += 1 end
	test.truthy(weakAnalyses <= 3, "a checkpoint leaves at most the current analysis reachable: " .. weakAnalyses)
	test.truthy(settledHeap <= warmHeap + 4096, "the heap plateaus: " .. math.floor(warmHeap) .. " KiB -> " .. math.floor(settledHeap) .. " KiB")
end)
return true
