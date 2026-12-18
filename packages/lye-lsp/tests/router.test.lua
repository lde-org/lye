require("lye-lexer.testing.setup")
local test = require("lde-test")
local it = test.it
local fs = require("fs")
local framework = require("lye-framework")
local rpc = require("lye-rpc")
local language = require("lye-lsp.language")
local engine = require("lye-lsp.engine")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local SCRATCH = require("tests.scratch")(assert(TESTS_DIR:match("^(.*)/tests$")))
local ROOT = SCRATCH .. "/router-" .. tostring(os.time()) .. "-" .. tostring(math.random(1, 1e9))
local MAIN = ROOT .. "/main.lua"
local SOURCE = [[
---@class Point
---@field x number
local Point = {}
---@param x number
---@return Point
function Point.new(x)
	local self = setmetatable({}, { __index = Point })
	self.x = x
	return self
end
local p = Point.new(1)
return p.x
]]
fs.rmdir(ROOT)
fs.mkdirAll(ROOT)
assert(fs.write(MAIN, SOURCE))
require("lye-rpc.stdio").readable = || -> false
---@param thin boolean
local function session(thin)
	local connection = rpc.Connection.new()
	connection.respond = function() end
	connection.respondError = function() end
	connection.notify = function() end
	---@param self { nextId: integer }
	connection.request = function(self)
		self.nextId += 1
		return self.nextId
	end
	local server = framework.Server.new(connection, { name = "lye", version = "test" })
	server:installDefaults()
	local state = language.attach(server, { thin = thin })
	local rootUri = "file://" .. ROOT
	server:handle({
		jsonrpc = "2.0",
		id = 1,
		method = "initialize",
		params = { capabilities = {}, rootUri = rootUri, workspaceFolders = { { uri = rootUri, name = "root" } } }
	})
	return server, state
end
local nextId = 10
---@param server lye.framework.Server
---@param method string
---@param params table<string, unknown>
local function ask(server, method, params)
	nextId += 1
	---@type unknown
	local answer
	local connection = server.connection
	---@param result unknown
	connection.respond = function(_, _, result) answer = result end
	server:handle({ jsonrpc = "2.0", id = nextId, method = method, params = params })
	return answer
end
---@param path string
---@param source string
local function compare(path, source)
	local uri = "file://" .. path
	local opened = { textDocument = { uri = uri, languageId = "lua", version = 1, text = source } }
	local host = session(true)
	host:handle({ jsonrpc = "2.0", method = "textDocument/didOpen", params = opened })
	local live = session(false)
	live:handle({ jsonrpc = "2.0", method = "textDocument/didOpen", params = opened })
	test.equal(engine.isDirty(uri), false, "the saved buffer is clean")
	local json = require("lye-json")
	---@param value unknown
	---@return unknown
	local function wire(value)
		return json.decode(json.encode(value))
	end
	local line = 0
	for text in (source .. "\n"):gmatch("([^\n]*)\n") do
		for character = 0, #text do
			local position = { textDocument = { uri = uri }, position = { line = line, character = character } }
			for _, method in ipairs({ "textDocument/hover", "textDocument/definition", "textDocument/typeDefinition" }) do
				test.deepEqual(
					wire(ask(host, method, position)),
					wire(ask(live, method, position)),
					method .. " at " .. line .. ":" .. character
				)
			end
		end
		line += 1
	end
	local whole = { textDocument = { uri = uri } }
	for _, method in ipairs({ "textDocument/documentSymbol", "textDocument/foldingRange" }) do
		test.deepEqual(wire(ask(host, method, whole)), wire(ask(live, method, whole)), method)
	end
	local range = {
		textDocument = { uri = uri },
		range = { start = { line = 0, character = 0 }, ["end"] = { line = line, character = 0 } }
	}
	test.deepEqual(
		wire(ask(host, "textDocument/inlayHint", range)),
		wire(ask(live, "textDocument/inlayHint", range)),
		"inlay hints"
	)
	engine.close()
end
it("answers a request through the router as the in-process state does", function()
	compare(MAIN, SOURCE)
end)
it("answers a real file through the router as the in-process state does", function()
	local real = assert(fs.read(TESTS_DIR .. "/../src/language/positions.lua"))
	local path = ROOT .. "/positions.lua"
	assert(fs.write(path, real))
	compare(path, real)
end)
