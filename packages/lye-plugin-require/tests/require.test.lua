require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local SOURCE = debug.getinfo(1, "S").source or ""
local TESTS_DIR = assert((SOURCE:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local ROOT = SCRATCH .. "/require-fixture"
local PKG = ROOT .. "/pkg"
---@param path string
---@param content string
local function write(path, content)
	local dir = assert(path:match("^(.*)/[^/]+$"))
	fs.mkdirAll(dir)
	local handle = assert(io.open(path, "wb"))
	handle:write(content)
	handle:close()
end
---@param withLde boolean? write an lde manifest and its target links
local function fixture(withLde)
	fs.rmdir(ROOT)
	write(ROOT .. "/lye.json", '{ "requirePaths": ["./lib/?.lua"] }\n')
	write(ROOT .. "/lib/thing.lua", "return {}\n")
	write(ROOT .. "/lib/nested/init.lua", "return {}\n")
	write(PKG .. "/lye.json", '{ "name": "pkg", "requirePaths": ["./mods/?.lua"] }\n')
	write(PKG .. "/mods/helper.lua", "return {}\n")
	if withLde then
		write(PKG .. "/lde.json", '{ "name": "pkg" }\n')
		write(PKG .. "/target/dep/init.lua", "return {}\n")
		write(PKG .. "/target/plain.lua", "return {}\n")
	end
end
local requirePlugin = require("lye-plugin-require") --[[@as lye.plugin.Hooks]]
---@param prefix string
local function complete(prefix)
	---@type table<string, lye.plugin.Completion>
	local found = {}
	local completeHook = assert(requirePlugin.complete)
	for _, entry in ipairs(completeHook({
		uri = "file://" .. PKG .. "/main.lua",
		source = "local x = require(\"" .. prefix .. "\")",
		text = "local x = require(\"" .. prefix .. "\")",
		offset = 1,
		prefix = prefix,
		workspace = ROOT,
		packageRoot = PKG
	}) or {}) do
		found[entry.name] = entry
	end
	return found
end
test.it("offers the engine's modules and relative search paths without lde", function()
	fixture(false)
	local all = complete("")
	for _, name in ipairs({ "bit", "ffi", "math", "string.buffer" }) do
		test.truthy(all[name], "the engine ships " .. name)
		test.equal(all[name] and all[name].detail, "LuaJIT")
	end
	test.truthy(all["thing"], "a file a lye.json requirePaths names")
	test.equal(all["thing"] and all["thing"].detail, "require path")
	test.truthy(all["nested.init"], "a nested file under the same pattern keeps its whole name")
	test.truthy(all["helper"], "a package's own requirePaths is read too")
	test.falsy(all["dep"], "a layout lde did not make is not invented")
end)
test.it("uses only lde's target when lde is detected", function()
	fixture(true)
	local all = complete("")
	test.truthy(all["bit"], "the engine's modules are still there")
	test.truthy(all["dep"], "a module lde linked into target")
	test.equal((tostring(all["dep"] and all["dep"].path):gsub("\\", "/")), PKG .. "/target/dep/init.lua")
	test.truthy(all["plain"], "and a plain file there")
	test.falsy(all["thing"], "a relative search path is not listed beside lde's layout")
	test.falsy(all["helper"], "nor is a package's own relative search path")
end)
return true
