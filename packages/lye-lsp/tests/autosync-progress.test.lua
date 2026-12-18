require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local WORKSPACE = SCRATCH .. "/progress-workspace"
local BIN = SCRATCH .. "/progress-bin"
local INPUT = SCRATCH .. "/progress-input"
local ERROR = SCRATCH .. "/progress-error"
local CACHE = SCRATCH .. "/progress-cache"
---@param path string
---@param text string
local function write(path, text)
	fs.mkdirAll(assert(path:match("^(.*)/[^/]+$")))
	local handle = assert(io.open(path, "wb"))
	handle:write(text)
	handle:close()
end
test.afterAll(function()
	os.execute("rm -rf " .. WORKSPACE .. " " .. BIN .. " " .. INPUT .. " " .. ERROR .. " " .. CACHE)
end)
test.it("names a project relative to its workspace folder", function()
	local registration = require("lye-lsp.language.registration")
	local server = { rootPaths = { "/home/person/wonderland", "/home/person/wonderland/examples" } } --[[@as lye.framework.Server]]
	test.equal(registration.syncLabel(server, "/home/person/wonderland"), "wonderland")
	test.equal(registration.syncLabel(server, "/home/person/wonderland/examples/app"), "app")
	test.equal(registration.syncLabel(server, "/home/person/elsewhere/app"), "/home/person/elsewhere/app")
	local home = os.getenv("HOME")
	if home then
		test.equal(registration.syncLabel(server, home .. "/elsewhere/app"), "~/elsewhere/app")
	end
end)
