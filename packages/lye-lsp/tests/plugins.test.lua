--[[
	What a workspace plugin declares for the root, and a plugin that faults while a module is
	analysed.

	Each drives a real session over a root written in the scratch directory, with the plugin named
	by a `lye.json` beside it: the workspace index reads a class the plugin declares, and the module
	cache reports a provider that raises on the server's log rather than raising into the lookup.
]]

local test = require("lde-test")
local fs = require("fs")
local rpc = require("lye-rpc")
local framework = require("lye-framework")
local cache = require("lye-lsp.cache")
local Lye = require("lye-lsp.language")

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local ROOT = SCRATCH .. "/plugins-fixture"
local CACHE = SCRATCH .. "/plugins-cache"

---@param path string
---@param content string
local function write(path, content)
	local dir = path:match("^(.*)/[^/]+$")
	fs.mkdirAll(dir)
	local handle = assert(io.open(path, "wb"))
	handle:write(content)
	handle:close()
end

--- A root of its own, and a module cache from no earlier test.
---@param files table<string, string> by relative path under the fixture root
local function fixture(files)
	fs.rmdir(ROOT)
	fs.rmdir(CACHE)
	fs.mkdirAll(ROOT)
	fs.mkdirAll(CACHE)
	cache.setRoot(CACHE)
	cache.setEnabled(false)
	for relative, content in pairs(files) do
		---@cast relative string
		write(ROOT .. "/" .. relative, content)
	end
end

--- A real session on a connection that goes nowhere, so a plugin fault has a log to reach.
---@return lye.Server
---@return string[] the messages the server logged
local function session()
	local logged = {}
	local connection = rpc.Connection.new()
	connection.respond = function() end
	connection.respondError = function() end
	---@param self lye.rpc.Connection
	---@param method string
	---@param params unknown
	connection.notify = function(_, method, params)
		if method ~= framework.METHOD.logMessage then return end
		if type(params) == "table" and type(params.message) == "string" then
			logged[#logged + 1] = params.message
		end
	end
	---@param self lye.rpc.Connection
	connection.request = function(self)
		self.nextId += 1
		return self.nextId
	end
	local server = framework.Server.new(connection, { name = "lye", version = "test" })
	server.rootPath = ROOT
	return Lye.attachServer(server), logged
end

--- A plugin that answers for the whole root: the tree it is handed has to be there, and the name a
--- call is written with comes from the analyzer, so an index that cannot build one is seen here.
local DECLARING = table.concat({
	"local doc = require(\"lye-doc\")\n",
	"return {\n",
	"\ttypes = function(context)\n",
	"\t\tif context.parsed:nodeCount() > 0 then context.callName(context.parsed:node(1)) end\n",
	"\t\treturn { annotations = { doc.parse(\"---@class Widget\\n---@field size integer\\n\") } }\n",
	"\tend,\n",
	"}\n",
})

test.it("a class a plugin declares is a workspace declaration", function()
	fixture({
		["lye.json"] = "{\"plugins\": [\"./plugin.lua\"]}\n",
		["plugin.lua"] = DECLARING,
		["src/held.lua"] = "return {}\n",
	})
	local lye = session()
	local view = lye.declarations:view("file://" .. ROOT .. "/src/held.lua")
	test.truthy(view.Widget, "another file names the type the plugin declared")
end)

test.it("plugin declarations are read from a source alone", function()
	fixture({
		["lye.json"] = "{\"plugins\": [\"./plugin.lua\"]}\n",
		["plugin.lua"] = DECLARING,
	})
	local lye = session()
	local path = ROOT .. "/held.lua"
	write(path, "return {}\n")
	-- No annotations are handed over, so the reading parses the source itself, as a caller that has
	-- not read the file's `---@` comments yet does.
	local files = assert(lye.declarations:pluginDeclarations(path, "return {}\n", nil),
		"the plugin answered for a source it was not given annotations for")
	test.equal(#files, 1, "one file of declarations")
	local annotations = files[1].annotations
	local classes = {}
	for index = 1, #annotations do
		local annotation = annotations[index]
		if annotation.tag == "class" then classes[#classes + 1] = annotation.name end
	end
	test.equal(classes[1], "Widget", "the class the plugin declares is in it")
end)

test.it("a provider that raises while a module is analysed is logged, not raised", function()
	fixture({
		["lye.json"] = "{\"plugins\": [\"./broken.lua\"]}\n",
		["broken.lua"] = table.concat({
			"return {\n",
			"\ttypes = function()\n",
			"\t\treturn { attach = function() error(\"the provider is broken\") end }\n",
			"\tend,\n",
			"}\n",
		}),
		["pony.lua"] = table.concat({
			"---@class Pony\n",
			"---@field speed number\n",
			"local Pony = {}\n",
			"Pony.speed = 1\n",
			"return Pony\n",
		}),
	})
	local lye, logged = session()
	local held = lye.modules:type("pony")
	test.truthy(held, "the module still answers what it exports")
	test.equal(#logged, 1, "the fault is reported once")
	test.truthy(logged[1]:find("attach", 1, true), "and says which hook was broken")
end)
