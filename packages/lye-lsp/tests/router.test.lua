--[[
	The main thread answers a saved file from its frozen record, and the answer is the one the
	live analysis gives. A request that reaches the router's record path and an analysis of the
	same text must agree on every position the record stores; a router that passes the wrong
	argument, or a record built from the wrong offsets, fails here and nowhere else.
]]

local test = require("lde-test")
local fs = require("fs")
local framework = require("lye-framework")
local rpc = require("lye-rpc")
local language = require("lye-lsp.language")
local facts = require("lye-lsp.store.facts")
local files = require("lye-lsp.store.files")
local engine = require("lye-lsp.engine")

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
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
require("lye-rpc.stdio").readable = function() return false end

--- A session on a connection that answers nothing back, as an editor's other end would.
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
	server:handle({ jsonrpc = "2.0", id = 1, method = "initialize", params = {
		capabilities = {}, rootUri = rootUri, workspaceFolders = { { uri = rootUri, name = "root" } },
	} })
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

--- Freeze one file and compare every stored answer with the live analysis of the same text.
---@param path string
---@param source string
local function compare(path, source)
	-- Freeze the file, as the indexer would.
	local indexing = facts.open(ROOT)
	local entry, err = facts.writeFile(ROOT, path, indexing)
	test.truthy(entry, err)
	local store = assert(files.open(ROOT))
	store:merge({ [path] = assert(entry) })
	store:save()

	local uri = "file://" .. path
	local opened = { textDocument = { uri = uri, languageId = "lua", version = 1, text = source } }
	local host = session(true)
	host:handle({ jsonrpc = "2.0", method = "textDocument/didOpen", params = opened })

	local live = session(false)
	live:handle({ jsonrpc = "2.0", method = "textDocument/didOpen", params = opened })

	-- The record path answers without the engine: the file is clean and its record is current.
	test.equal(engine.isDirty(uri), false, "the saved buffer is clean")
	local json = require("lye-json")
	local line = 0
	for text in (source .. "\n"):gmatch("([^\n]*)\n") do
		for character = 0, #text do
			local position = { textDocument = { uri = uri }, position = { line = line, character = character } }
			for _, method in ipairs({ "textDocument/hover", "textDocument/definition", "textDocument/typeDefinition" }) do
				local fromRecord = json.encode(ask(host, method, position))
				local fromAnalysis = json.encode(ask(live, method, position))
				test.equal(fromRecord, fromAnalysis, method .. " at " .. line .. ":" .. character)
			end
		end
		line += 1
	end
	local whole = { textDocument = { uri = uri } }
	for _, method in ipairs({ "textDocument/documentSymbol", "textDocument/foldingRange" }) do
		test.equal(json.encode(ask(host, method, whole)), json.encode(ask(live, method, whole)), method)
	end
	local range = { textDocument = { uri = uri },
		range = { start = { line = 0, character = 0 }, ["end"] = { line = line, character = 0 } } }
	test.equal(json.encode(ask(host, "textDocument/inlayHint", range)),
		json.encode(ask(live, "textDocument/inlayHint", range)), "inlay hints")
	engine.close()
end

test.it("answers a saved file from its record as the live analysis does", function()
	compare(MAIN, SOURCE)
end)

test.it("answers a real lye file from its record as the live analysis does", function()
	-- A real source has what a fixture leaves out: requires, prose comments, builtin calls whose
	-- definitions live in more than one file, and annotations the plugins read.
	local real = assert(fs.read(TESTS_DIR .. "/../src/language/positions.lua"))
	local path = ROOT .. "/positions.lua"
	assert(fs.write(path, real))
	compare(path, real)
end)
