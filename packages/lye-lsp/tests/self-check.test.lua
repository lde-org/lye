require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local engine = require("lye-engine")
local cache = require("lye-lsp.cache")
local check = require("lye-lsp.check")
local report = require("lye-lsp.report")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local ROOT = assert(PACKAGE_DIR:match("^(.*)/packages/lye%-lsp$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)

---@param pkg string
---@return string[]
local function sourceFiles(pkg)
	local names = {}
	for relative in fs.scan(ROOT .. "/packages/" .. pkg, "**/src/*.lua", {
		ignore = function(name) return name == "target" or name == ".git" or name == ".lye" end,
	}) do
		names[#names + 1] = ROOT .. "/packages/" .. pkg .. "/" .. relative
	end
	table.sort(names)
	return names
end

test.it("checks the core checker sources and a few inferred types", function()
	local previousRoot, previousEnabled = cache.root(), cache.enabled()
	cache.setRoot(SCRATCH .. "/self-check-cache")
	cache.setEnabled(true)
	-- A package reads its dependencies through its own target/, which a fresh checkout has not
	-- made yet; `lye check` would sync it first, so the test does too.
	local autosync = require("lye-lsp.autosync")
	autosync.force(true)
	for _, pkg in ipairs({ "lye-types", "lye-check", "lye-skeleton" }) do
		autosync.ensure(ROOT .. "/packages/" .. pkg)
		local files = sourceFiles(pkg)
		test.greater(#files, 0, "sources found for " .. pkg)
		local collector = report.collect()
		local isOk = check.files(files, collector)
		local found = {}
		for _, entry in ipairs(collector.collect) do found[#found + 1] = tostring(entry.message or entry) end
		test.equal(#collector.collect, 0, pkg .. " has findings: " .. table.concat(found, "; "))
		test.equal(isOk, true, pkg .. " checks clean")
	end
	autosync.force(false)
	cache.setEnabled(previousEnabled)
	cache.setRoot(previousRoot)
	local source = "local count = 1\nlocal label = \"x\"\nlocal total = count + 1\nreturn label, total\n"
	local result = engine.analyzeDocument(source, {
		uri = "file://" .. SCRATCH .. "/self-check-spot.lua",
		root = SCRATCH .. "/self-check-spot",
	})
	---@param name string
	---@param needle string
	---@return string
	local function shown(name, needle)
		local offset = assert(source:find(needle, 1, true))
		local variable = assert(engine.lookupAt(result, name, offset))
		local id = assert(engine.typeAt(result, variable, offset))
		return engine.display(id)
	end
	test.equal(shown("count", "count + 1"), "1")
	test.equal(shown("label", "return label"), '"x"')
	test.equal(shown("total", "return label, total"), "number")
end)
return true
