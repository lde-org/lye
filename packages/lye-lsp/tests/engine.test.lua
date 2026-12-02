--[[
	The disposable engine thread.

	The engine is the language server's own state in a `threading` thread. These tests hold two of
	them — one in this process and one in the thread — feed both the same messages and compare the
	answers byte for byte, so what the server used to answer is what the engine answers. The last
	test measures the promise that matters for a session: a closed engine gives its memory back.
]]

local test = require("lde-test")
local fs = require("fs")
local framework = require("lye-framework")
local rpc = require("lye-rpc")
local language = require("lye-lsp.language")
local document = require("lye-lsp.language.document")
local cache = require("lye-lsp.cache")
local timing = require("lye-lsp.timing")
local json = require("lye-json")
local position = require("lye-framework.position")

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local ROOT = SCRATCH .. "/engine-workspace"
local CACHE = SCRATCH .. "/engine-cache"

-- The suite's own cache, and no persisted module interfaces: both states then do the same work
-- from the same inputs, and neither answers from an entry another test wrote.
cache.setRoot(CACHE)
cache.setEnabled(false)
fs.rmdir(ROOT)
fs.rmdir(CACHE)
fs.mkdirAll(ROOT)

local SOURCE = table.concat({
	"---@class Point\n",
	"---@field x number\n",
	"---@field y number\n",
	"local Point = {}\n",
	"Point.__index = Point\n",
	"---@param x number\n",
	"---@param y number\n",
	"---@return Point\n",
	"function Point.new(x, y)\n",
	"\treturn setmetatable({ x = x, y = y }, Point)\n",
	"end\n",
	"return Point\n",
}, "")

local PATH = ROOT .. "/subject.lua"
local URI = "file://" .. PATH

---@param path string
---@param text string
local function write(path, text)
	local handle = assert(io.open(path, "wb"))
	handle:write(text)
	handle:close()
end

write(PATH, SOURCE)
write(ROOT .. "/lye.json", "{}\n")

--- The position of a word in the source, in the protocol's coordinates.
---@param needle string
---@param occurrence integer?
local function at(needle, occurrence)
	local at_ = 1
	for _ = 1, occurrence or 1 do at_ = assert(SOURCE:find(needle, at_, true)) end
	local line, character = position.toPosition(SOURCE, position.buildLineIndex(SOURCE), at_, "utf-16")
	return { line = line, character = character }
end

--- A language session in this process, built the way the server builds one: a framework server
--- with a connection that keeps what it is told.
local function inProcess()
	local published = {}
	local connection = rpc.Connection.new()
	connection.respond = function() end
	connection.respondError = function() end
	connection.notify = function(_, method, params)
		published[#published + 1] = { method = method, params = params }
	end
	connection.request = function() return nil end
	connection.setIdleHandler = function() end
	connection.setBeforeHandler = function() end
	local server = framework.Server.new(connection, { name = "lye", version = "test" })
	server.rootPath, server.rootPaths, server.encoding = ROOT, { ROOT }, "utf-16"
	server.clientCapabilities = {}
	server:installDefaults()
	local lye = language.attachServer(server)
	lye.published = published
	return lye
end

--- The handler a session would run for a message, called the way the server dispatches it.
---@param lye lye.Server
---@param method string
---@param params unknown
local function call(lye, method, params)
	local handler = assert(lye.server.handlers[method], method)
	return handler(lye.server, params, 1)
end

--- Whether two answers carry the same data, as the client reads them: both are written as JSON
--- and read back, and decoding tags a list and an object apart, so an empty list and an empty
--- object differ the way they do on the wire. `json.encode` visits a table in `pairs` order, which
--- is not stable across states, so the decoded structures are compared rather than the bytes.
---@param left unknown
---@param right unknown
---@return boolean
local function same(left, right)
	---@param a unknown
	---@param b unknown
	local function equal(a, b)
		if type(a) ~= type(b) then return false end
		if type(a) ~= "table" then return a == b end
		---@cast a table<unknown, unknown>
		---@cast b table<unknown, unknown>
		if getmetatable(a) ~= getmetatable(b) then return false end
		for key, value in pairs(a) do
			if not equal(value, b[key]) then return false end
		end
		for key in pairs(b) do
			if a[key] == nil then return false end
		end
		return true
	end
	return equal(json.decode(json.encode(left)), json.decode(json.encode(right)))
end

---@class lye.test.Main
---@field server lye.framework.Server
---@field published { method: string, params: unknown }[]

--- The main-thread server shape the engine delivers notifications to.
---@return lye.test.Main
local function mainState()
	local published = {}
	local connection = rpc.Connection.new()
	connection.respond = function() end
	connection.respondError = function() end
	connection.notify = function(_, method, params)
		published[#published + 1] = { method = method, params = params }
	end
	connection.request = function() return nil end
	connection.setIdleHandler = function() end
	connection.setBeforeHandler = function() end
	local server = framework.Server.new(connection, { name = "lye", version = "test" })
	server.rootPath, server.rootPaths, server.encoding = ROOT, { ROOT }, "utf-16"
	server.clientCapabilities = {}
	return { server = server, published = published }
end

---@return table<string, unknown>
local function openParams(text)
	return { textDocument = { uri = URI, languageId = "lua", version = 1, text = text } }
end

--- Open the same document in both states and return them.
local function opened()
	local engine = require("lye-lsp.engine")
	local main = mainState()
	engine.configure(main)
	local localState = inProcess()
	local params = openParams(SOURCE)
	call(localState, "textDocument/didOpen", params)
	engine.notify("textDocument/didOpen", params)
	return localState, main, engine
end

local HOVER = { textDocument = { uri = URI }, position = at("number") }
local TOKENS = { textDocument = { uri = URI } }
local DIAGNOSTIC = { textDocument = { uri = URI } }

test.it("answers hover exactly as the in-process state", function()
	local localState, _, engine = opened()
	local localAnswer = call(localState, "textDocument/hover", HOVER)
	local engineAnswer = engine.request("textDocument/hover", HOVER)
	test.truthy(same(engineAnswer, localAnswer), "the same hover")
	engine.close()
end)

test.it("answers semantic tokens exactly as the in-process state", function()
	local localState, _, engine = opened()
	local localAnswer = call(localState, "textDocument/semanticTokens/full", TOKENS)
	local engineAnswer = engine.request("textDocument/semanticTokens/full", TOKENS)
	test.truthy(same(engineAnswer, localAnswer), "the same tokens")
	engine.close()
end)

test.it("answers diagnostics exactly as the in-process state after an edit", function()
	local localState, main, engine = opened()
	local edited = SOURCE .. '\nlocal missing = require("definitely-not-a-module")\n'
	local changes = { { text = edited } }
	call(localState, "textDocument/didChange", { textDocument = { uri = URI, version = 2 }, contentChanges = changes })
	document.onIdle(localState, true, false)
	engine.notify("textDocument/didChange", { textDocument = { uri = URI, version = 2 }, contentChanges = changes })

	test.truthy(engine.isDirty(URI), "the engine knows the document is dirty")
	local localAnswer = call(localState, "textDocument/diagnostic", DIAGNOSTIC)
	local engineAnswer = engine.request("textDocument/diagnostic", DIAGNOSTIC)
	test.truthy(same(engineAnswer, localAnswer), "the same diagnostics")
	local decoded = json.decode(json.encode(engineAnswer)) --[[@as { items: unknown[] }]]
	test.truthy(#decoded.items > 0, "the edit is worth a diagnostic")

	-- The change's diagnostics were published through the engine's connection, like the server
	-- publishing in its own thread; the main thread only forwards them.
	engine.poll()
	local published = false
	for _, entry in ipairs(main.published) do
		if entry.method == framework.METHOD.publishDiagnostics then published = true end
	end
	test.truthy(published, "diagnostics are published for the dirty document")

	engine.notify("textDocument/didSave", { textDocument = { uri = URI } })
	test.falsy(engine.isDirty(URI), "saving clears the dirty document")
	engine.close()
end)

test.it("writes an empty list from the engine as a list", function()
	local localState, main, engine = opened()
	-- A position with nothing to act on: every answer here is an empty list, which a client like
	-- Zed refuses as `{}`.
	local nowhere = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } }
	local requests = {
		{ "textDocument/codeAction", { textDocument = { uri = URI }, range = nowhere, context = { diagnostics = {} } } },
		{ "textDocument/documentColor", { textDocument = { uri = URI } } },
		{ "textDocument/documentLink", { textDocument = { uri = URI } } },
		{ "textDocument/documentHighlight", { textDocument = { uri = URI }, position = { line = 0, character = 0 } } },
	}
	for _, entry in ipairs(requests) do
		local answer = engine.request(entry[1], entry[2])
		test.equal(json.encode(answer), "[]", entry[1] .. " answers an empty list")
		test.truthy(same(answer, call(localState, entry[1], entry[2])), entry[1] .. " is the in-process answer")
	end
	-- A clean document's diagnostics are an empty list too, and the notification that carries them
	-- is what clears an editor's earlier errors.
	local changes = { { text = SOURCE .. "\n" } }
	engine.notify("textDocument/didChange", { textDocument = { uri = URI, version = 2 }, contentChanges = changes })
	engine.flush()
	engine.poll()
	local seen = false
	for _, entry in ipairs(main.published) do
		if entry.method == framework.METHOD.publishDiagnostics then
			seen = true
			test.truthy(json.encode(entry.params):find('"diagnostics":[]', 1, true) ~= nil,
				"an empty diagnostics list is written as a list: " .. json.encode(entry.params))
		end
	end
	test.truthy(seen, "the clean document's diagnostics were published")
	engine.notify("textDocument/didSave", { textDocument = { uri = URI } })
	engine.close()
end)

test.it("gives its memory back when it closes", function()
	local engine = require("lye-lsp.engine")
	local main = mainState()
	engine.configure(main)
	local baseline = assert(timing.rss())
	engine.notify("textDocument/didOpen", openParams(SOURCE))
	engine.request("textDocument/semanticTokens/full", TOKENS)
	engine.IDLE_CLOSE_MS = 0
	engine.idle()
	test.falsy(engine.stats().running, "the thread is joined")
	collectgarbage("collect")
	collectgarbage("collect")
	local after = assert(timing.rss())
	test.truthy(after - baseline < 15 * 1024,
		string.format("resident set returns to the baseline (%d KiB over)", after - baseline))
end)

test.afterAll(function()
	require("lye-lsp.engine").close()
	fs.rmdir(ROOT)
	fs.rmdir(CACHE)
end)

return true
