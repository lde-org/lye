require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local cache = require("lye-lsp.cache")
local definitions = require("lye-lsp.definitions")
local check = require("lye-lsp.check")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
---@param path string
---@param text string
local function write(path, text)
	local dir = path:match("^(.*)/[^/]+$")
	if dir then fs.mkdirAll(dir) end
	local handle = assert(io.open(path, "wb"))
	handle:write(text)
	handle:close()
end
---@param fn fun(root: string)
local function withCache(fn)
	local previousRoot, previousEnabled = cache.root(), cache.enabled()
	local root = SCRATCH .. "/definitions-cache"
	fs.rmdir(root)
	fs.mkdirAll(root)
	cache.setRoot(root)
	cache.setEnabled(true)
	local ok, err = pcall(fn, root)
	cache.setEnabled(previousEnabled)
	cache.setRoot(previousRoot)
	if not ok then error(err, 0) end
end
test.it("a check refreshes the generated definitions", function()
	withCache(function(root)
		local dir = root .. "/defs"
		write(dir .. "/math.lua", "-- previous release\nreturn {}\n")
		write(dir .. "/" .. definitions.MARKER, "lye-defs-1:stale\n")
		write(root .. "/src/main.lua", "return 1\n")
		test.truthy(check.files({ root .. "/src/main.lua" }), "the trivial file checks clean")
		test.equal(fs.read(dir .. "/math.lua"), require("lye-defs").math, "the check regenerated the definitions")
		test.equal(fs.read(dir .. "/" .. definitions.MARKER), definitions.version(require("lye-defs")))
	end)
end)
