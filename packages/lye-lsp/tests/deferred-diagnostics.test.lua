require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local framework = require("lye-framework")
local rpc = require("lye-rpc")
local language = require("lye-lsp.language")
local document = require("lye-lsp.language.document")
local views = require("lye-lsp.language.views")
local engineSelect = require("lye-engine")
local cache = require("lye-lsp.cache")
local TESTS_DIR = assert(debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local ROOT = SCRATCH .. "/deferred"
local DEP = ROOT .. "/dep.lua"
local USE = ROOT .. "/use.lua"
local DEP_URI, USE_URI = "file://" .. DEP, "file://" .. USE
local DEP_NUMBER = table.concat({
	"---@class Dep",
	"local Dep = {}",
	"---@type number",
	"Dep.value = 1",
	"return Dep",
	""
}, "\n")
local DEP_STRING = DEP_NUMBER:gsub("---@type number", "---@type string")
local USE_TEXT = table.concat({
	'local dep = require("dep")',
	"---@type string",
	"local name = dep.value",
	"return name",
	""
}, "\n")
---@param path string
---@param text string
local function write(path, text)
	local handle = assert(io.open(path, "wb"))
	handle:write(text)
	handle:close()
end
fs.mkdirAll(ROOT)
write(ROOT .. "/lye.json", "{}\n")
cache.setRoot(SCRATCH .. "/deferred-cache")
cache.setEnabled(false)
local function session()
	local connection = rpc.Connection.new()
	connection.respond = function() end
	connection.respondError = function() end
	connection.notify = function() end
	connection.request = || -> nil
	connection.setIdleHandler = function() end
	connection.setBeforeHandler = function() end
	local server = framework.Server.new(connection, { name = "lye", version = "test" })
	server.rootPath, server.rootPaths, server.encoding = ROOT, { ROOT }, "utf-16"
	server.clientCapabilities = {}
	server:installDefaults()
	return language.attachServer(server)
end
---@param lye lye.Server
---@param method string
---@param params unknown
local function call(lye, method, params)
	local handler = assert(lye.server.handlers[method], method)
	return handler(lye.server, params, 1)
end
---@param lye lye.Server
---@param uri string
---@param text string
local function open(lye, uri, text)
	call(lye, "textDocument/didOpen", { textDocument = { uri = uri, languageId = "lua", version = 1, text = text } })
end
---@param lye lye.Server
---@param uri string
local function pull(lye, uri)
	local answer = call(lye, "textDocument/diagnostic", { textDocument = { uri = uri } })
	local items = {}
	for index = 1, #answer.items do items[index] = answer.items[index].message end
	table.sort(items)
	return table.concat(items, "|")
end
---@param lye lye.Server
local function drain(lye)
	document.onIdle(lye, true)
	while engineSelect.stepCheck() do end
end
test.it("a same-tree deferred layout does not keep the previous findings", function()
	write(DEP, DEP_NUMBER)
	write(USE, USE_TEXT)
	local lye = session()
	open(lye, DEP_URI, DEP_NUMBER)
	open(lye, USE_URI, USE_TEXT)
	drain(lye)
	local before = pull(lye, USE_URI)
	test.includes(before, "number", "the dependent reports the number it is assigned: " .. before)
	write(DEP, DEP_STRING)
	local names = assert(lye.names[USE_URI])
	names.diagnostics = { { code = "type", severity = 1, start = 1, stop = 5, message = "dep.value is string now" } }
	views.analyze(lye, USE_URI, nil, true)
	local after = pull(lye, USE_URI)
	test.includes(after, "dep.value is string now", "the pull reads the tree's current findings: " .. after)
	local fresh = views.combinedDiagnostics(lye, USE_URI, names.parser, names)
	local direct = {}
	for index = 1, #fresh do direct[index] = fresh[index].message end
	table.sort(direct)
	test.equal(after, table.concat(direct, "|"), "the deferred pull equals a non-deferred read")
end)
