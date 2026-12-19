require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local resolve = require("lye-resolve")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
TESTS_DIR = TESTS_DIR:gsub("^(%a):", function(drive) return drive:lower() .. ":" end)
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("lye-lexer.testing.scratch")(PACKAGE_DIR)
local FIXTURES = TESTS_DIR .. "/fixtures"
local WORKSPACE = FIXTURES .. "/workspace"
local PLAIN = FIXTURES .. "/plain"
local BAD = FIXTURES .. "/bad"
local SELFPKG = FIXTURES .. "/selfpkg"
test.it("reads the workspace search paths without a strictness field", function()
	local config = resolve.config(WORKSPACE)
	test.equal(config.root, WORKSPACE)
	test.equal(rawget(config, "strict"), nil)
	test.equal(config.requirePaths[1], WORKSPACE .. "/lib/?.lua")
	test.equal(config.requirePaths[2], WORKSPACE .. "/lib/?/init.lua")
end)
test.it("requires absolute roots and fromFile values", function()
	test.errors(function() resolve.config("relative/root") end, "resolve.config expects an absolute root")
	test.errors(function() resolve.module(resolve.config(WORKSPACE), "x", "relative/file.lua") end, "resolve.module expects an absolute fromFile")
end)
test.it("resolves names in v2's order: workspace layouts before the owner target", function()
	local config = resolve.config(WORKSPACE)
	test.equal(resolve.module(config, "shadow", WORKSPACE .. "/src/main.lua"), WORKSPACE .. "/shadow.lua")
	test.equal(resolve.module(config, "dep", WORKSPACE .. "/src/main.lua"), WORKSPACE .. "/target/dep.lua")
	test.equal(resolve.module(config, "pkg"), WORKSPACE .. "/pkg/init.lua")
	test.equal(resolve.module(config, "pkg.sub"), WORKSPACE .. "/pkg/sub/init.lua")
end)
---@type { name: string, module: string, expected: string }[]
local pathCases = {
	{
		name = "uses the requiring package's requirePaths before the workspace's",
		module = "inside",
		expected = "local/inside.lua"
	},
	{ name = "tries the monorepo sibling before the owner target", module = "pkga.sibling", expected = "src/sibling.lua" }
}
---@param case { name: string, module: string, expected: string }
local function checkPathCase(case)
	test.it(case.name, function()
		local config = resolve.config(WORKSPACE)
		local path = resolve.module(config, case.module, WORKSPACE .. "/packages/pkga/src/main.lua")
		test.equal(path, WORKSPACE .. "/packages/pkga/" .. case.expected)
	end)
end
for _, case in ipairs(pathCases) do
	checkPathCase(case)
end
test.it("resolves an owned sibling through a target symlink to its real path and tier", function()
	local config = resolve.config(WORKSPACE)
	local path, tier = resolve.module(config, "b", WORKSPACE .. "/packages/pkga/src/main.lua")
	test.equal(path, WORKSPACE .. "/packages/b/src/init.lua")
	test.equal(tier, "owned")
end)
test.it("resolves a package's own name to its src, not the stale target copy", function()
	local config = resolve.config(SELFPKG)
	test.equal(resolve.module(config, "pkg.a", SELFPKG .. "/src/b.lua"), SELFPKG .. "/src/a.lua")
	test.equal(resolve.module(config, "pkg", SELFPKG .. "/src/b.lua"), SELFPKG .. "/src/init.lua")
	local path, tier = resolve.module(config, "other.a", SELFPKG .. "/src/b.lua")
	test.equal(path, SELFPKG .. "/target/other/a.lua")
	test.equal(tier, "dependency")
	test.equal(resolve.sourceOfCopy(config, SELFPKG .. "/target/pkg/a.lua"), SELFPKG .. "/src/a.lua")
	test.equal(resolve.sourceOfCopy(config, SELFPKG .. "/target/other/a.lua"), nil)
	test.equal(resolve.sourceOfCopy(config, SELFPKG .. "/target/tests/x.lua"), SELFPKG .. "/tests/x.lua")
end)
test.it("resolves a nested package's copy of the workspace package to the workspace source", function()
	local config = resolve.config(SELFPKG)
	local from = SELFPKG .. "/examples/lupa/src/init.lua"
	test.equal(resolve.module(config, "pkg.a", from), SELFPKG .. "/src/a.lua")
	test.equal(resolve.sourceOfCopy(config, SELFPKG .. "/examples/lupa/target/pkg/a.lua"), SELFPKG .. "/src/a.lua")
end)
test.it("does not let one nested package's owner answer for the workspace", function()
	local config = resolve.config(SELFPKG)
	resolve.module(config, "pkg.a", SELFPKG .. "/nested/src/x.lua")
	test.equal(resolve.classify(config, SELFPKG .. "/target/pkg/a.lua").kind, "copy")
	test.equal(resolve.sourceOfCopy(config, SELFPKG .. "/target/pkg/a.lua"), SELFPKG .. "/src/a.lua")
end)
test.it("finds a nested package whose lde.json arrived after a resolve", function()
	local dir = SCRATCH .. "/invalidate-owner"
	fs.rmdir(dir)
	fs.mkdirAll(dir .. "/nested/src")
	---@param path string
	---@param text string
	local function write(path, text)
		local handle = assert(io.open(path, "wb"))
		handle:write(text)
		handle:close()
	end
	write(dir .. "/lde.json", '{ "name": "root" }')
	write(dir .. "/nested/src/b.lua", "return 2\n")
	local config = resolve.config(dir)
	test.equal(resolve.classify(config, dir .. "/nested/src/b.lua").owner, dir)
	write(dir .. "/nested/lde.json", '{ "name": "nested" }')
	resolve.invalidate(config, dir .. "/nested/lde.json")
	test.equal(resolve.classify(config, dir .. "/nested/src/b.lua").owner, dir .. "/nested")
	fs.rmdir(dir)
end)
test.it("does not see another package's target", function()
	local config = resolve.config(WORKSPACE)
	test.equal(resolve.module(config, "secret", WORKSPACE .. "/packages/pkga/src/main.lua"), nil)
end)
test.it("answers nil for a missing module and a relative require", function()
	local config = resolve.config(WORKSPACE)
	test.equal(resolve.module(config, "does.not.exist"), nil)
	test.equal(resolve.module(config, "./alpha"), nil)
end)
test.it("reports malformed lye.json instead of silently ignoring it", function()
	local config = resolve.config(BAD)
	test.truthy(config.error and config.error:find("invalid JSON"), tostring(config.error))
end)
test.it("invalidates a path and its answer", function()
	local scratch = SCRATCH .. "/invalidate"
	fs.rmdir(scratch)
	fs.mkdirAll(scratch)
	local config = resolve.config(scratch)
	local path = scratch .. "/later.lua"
	test.equal(resolve.module(config, "later"), nil)
	fs.write(path, "return {}\n")
	fs.write(scratch .. "/lde.json", "{ \"name\": \"scratch\" }\n")
	resolve.invalidate(config, path)
	test.equal(resolve.module(config, "later"), path)
	fs.delete(scratch .. "/lde.json")
	fs.delete(path)
	fs.rmdir(scratch)
end)
test.it("owns the files under a root reached through a link", function()
	-- macOS's `/tmp` and `/var` are links into `/private`; Windows CI's temp dir is spelled with a
	-- short name. The files lye answers are canonical, so the root they live under must be too.
	local real = SCRATCH .. "/linked-real"
	local link = SCRATCH .. "/linked-alias"
	fs.rmdir(real)
	fs.mkdirAll(real)
	fs.write(real .. "/lde.json", "{ \"name\": \"linked\" }\n")
	fs.write(real .. "/mod.lua", "return {}\n")
	if jit.os == "Windows" then
		-- A junction needs no privilege, where a symbolic link does.
		os.execute('mklink /J "' .. link:gsub("/", "\\") .. '" "' .. real:gsub("/", "\\") .. '" >nul')
	else
		os.execute("ln -s '" .. real .. "' '" .. link .. "'")
	end
	test.truthy(fs.exists(link .. "/mod.lua"), "the link names the directory")
	local config = resolve.config(link)
	test.equal(config.root, real)
	test.equal(resolve.module(config, "mod"), real .. "/mod.lua")
	-- `rmdir` takes a junction away without entering it; `remove` cannot delete a directory.
	if jit.os == "Windows" then
		os.execute('rmdir "' .. link:gsub("/", "\\") .. '"')
	else
		os.remove(link)
	end
	fs.rmdir(real)
end)
local ffi = require("ffi")
ffi.cdef([[
	int lye_resolve_test_setenv(const char *name, const char *value, int overwrite) __asm__("setenv");
	int lye_resolve_test_putenv_s(const char *name, const char *value) __asm__("_putenv_s");
]])
--- Set a variable `os.getenv` reads; the empty string stands for unset, which is how both
--- `HOME=` and a Windows shell without one read.
---@param name string
---@param value string
local function setEnv(name, value)
	if jit.os == "Windows" then
		ffi.C.lye_resolve_test_putenv_s(name, value)
	else
		ffi.C.lye_resolve_test_setenv(name, value, 1)
	end
end
test.it("finds lde's installs under USERPROFILE when HOME is not set", function()
	-- GitHub's Windows runners and a plain `cmd.exe` set no HOME; lde then lives in
	-- `%USERPROFILE%\.lde`, and the test harness is installed there.
	local profile = SCRATCH .. "/profile"
	local harness = profile .. "/.lde/git/lde-abc/packages/lde-test/src/init.lua"
	fs.rmdir(profile)
	fs.mkdirAll(assert(harness:match("^(.*)/[^/]+$")))
	fs.write(harness, "return {}\n")
	fs.mkdirAll(profile .. "/project")
	local saved = { LDE_HOME = os.getenv("LDE_HOME") or "", HOME = os.getenv("HOME") or "", USERPROFILE = os.getenv("USERPROFILE") or "" }
	setEnv("LDE_HOME", "")
	setEnv("HOME", "")
	setEnv("USERPROFILE", profile)
	local home = resolve.ldeHome()
	local found = resolve.module(resolve.config(profile .. "/project"), "lde-test")
	for name, value in pairs(saved) do setEnv(name, value) end
	test.equal(home, profile .. "/.lde")
	test.equal(found, harness)
	fs.rmdir(profile)
end)
test.it("reloads lye.json when it is invalidated", function()
	local scratch = SCRATCH .. "/settings"
	fs.rmdir(scratch)
	fs.mkdirAll(scratch .. "/one")
	fs.mkdirAll(scratch .. "/two")
	fs.write(scratch .. "/one/first.lua", "return {}\n")
	fs.write(scratch .. "/two/second.lua", "return {}\n")
	fs.write(scratch .. "/lye.json", '{ "requirePaths": ["./one/?.lua"] }\n')
	local config = resolve.config(scratch)
	test.equal(resolve.module(config, "first"), scratch .. "/one/first.lua")
	test.equal(resolve.module(config, "second"), nil)
	fs.write(scratch .. "/lye.json", '{ "requirePaths": ["./two/?.lua"] }\n')
	resolve.invalidate(config, scratch .. "/lye.json")
	test.equal(resolve.module(config, "second"), scratch .. "/two/second.lua")
	test.equal(resolve.module(config, "first"), nil)
	fs.rmdir(scratch)
end)
test.it("increments the generation on every invalidation", function()
	local config = resolve.config(PLAIN)
	test.equal(config.generation, 0)
	resolve.invalidate(config, PLAIN .. "/root.lua")
	test.equal(config.generation, 1)
	resolve.invalidate(config, PLAIN .. "/lye.json")
	test.equal(config.generation, 2)
end)
test.it("accepts prelude pseudo paths without touching the file system", function()
	local config = resolve.config(PLAIN)
	local realExists, realIsdir, realRead = fs.exists, fs.isdir, fs.read
	fs.exists = function() error("filesystem touched") end
	fs.isdir = function() error("filesystem touched") end
	fs.read = function() error("filesystem touched") end
	local ok, path = pcall(resolve.module, config, "pl.path", "lye-defs:string")
	fs.exists, fs.isdir, fs.read = realExists, realIsdir, realRead
	test.truthy(ok, tostring(path))
	test.equal(path, nil)
	test.equal(next(config.answers), nil, "no answer cached for a pseudo file")
end)
test.it("reads a plain directory with no lde or lye configuration", function()
	local config = resolve.config(PLAIN)
	test.equal(config.error, nil)
	test.equal(resolve.module(config, "root"), PLAIN .. "/root.lua")
	test.equal(resolve.module(config, "nested"), PLAIN .. "/nested/init.lua")
end)
test.it("knows the engine's own modules from the definition bundle", function()
	for _, name in ipairs({ "ffi", "bit", "jit", "jit.profile", "string.buffer", "table.new", "table.clear" }) do
		test.truthy(resolve.builtin(name), name .. " is a module")
	end
	test.falsy(resolve.builtin("basic"))
	test.falsy(resolve.builtin("builtin"))
	test.falsy(resolve.builtin("pl.utils"))
end)
test.it("prefers the owner's target over the host module callback", function()
	local config = resolve.config(WORKSPACE)
	config.modules = function(name)
		if name == "dep" then return "return { fromCallback = true }\n" end
		if name == "hostonly" then return "return { host = true }\n" end
	end
	test.equal(resolve.module(config, "dep", WORKSPACE .. "/src/main.lua"), WORKSPACE .. "/target/dep.lua")
	test.equal(resolve.module(config, "hostonly", WORKSPACE .. "/src/main.lua"), WORKSPACE .. "/.lye-module/hostonly.lua")
end)
test.it("answers a host module with the real file its callback read", function()
	local config = resolve.config(WORKSPACE)
	local real = SCRATCH .. "/host-file.lua"
	local handle = assert(io.open(real, "wb"))
	handle:write("return { host = true }\n")
	handle:close()
	config.modules = function(name)
		if name == "hostfile" then return fs.read(real), real end
		if name == "hosttext" then return "return { host = true }\n" end
	end
	local path, tier = resolve.module(config, "hostfile", WORKSPACE .. "/src/main.lua")
	test.equal(path, resolve.canonical(real), "the real path is the answer")
	test.equal(tier, "dependency")
	local modulePaths = assert(config.modulePaths)
	test.equal(modulePaths[path], "hostfile", "and it is recorded by the path the editor sees")
	local virtual = resolve.module(config, "hosttext", WORKSPACE .. "/src/main.lua")
	test.equal(virtual, WORKSPACE .. "/.lye-module/hosttext.lua", "a text-only callback still gets the virtual path")
end)
test.it("finds a dependency's owner when its package name is shorter than the root", function()
	local base = SCRATCH .. "/owner-length"
	local root = base .. "/longer-package-name"
	local dep = base .. "/pkg"
	for _, dir in ipairs({ root, dep, dep .. "/src" }) do fs.mkdirAll(dir) end
	---@param path string
	---@param text string
	local function write(path, text)
		local handle = assert(io.open(path, "wb"))
		handle:write(text)
		handle:close()
	end
	write(root .. "/lde.json", "{}\n")
	write(dep .. "/lde.json", '{"name":"pkg"}\n')
	write(dep .. "/src/store.lua", "local M = {}\nreturn M\n")
	local config = resolve.config(root)
	test.equal(resolve.module(config, "pkg.store", dep .. "/src/relation.lua"), dep .. "/src/store.lua")
	local shortRoot = base .. "/pkg"
	write(shortRoot .. "/lde.json", '{"name":"pkg"}\n')
	write(dep .. "/lde.json", '{"name":"other-package"}\n')
	test.equal(resolve.module(resolve.config(shortRoot), "other-package.store", dep .. "/src/relation.lua"), dep .. "/src/store.lua")
end)
test.it("resolves a path dependency's sources when target/ was never installed", function()
	local pathdep = FIXTURES .. "/pathdep"
	local config = resolve.config(pathdep)
	local from = pathdep .. "/src/main.lua"
	test.equal(resolve.module(config, "wonderland", from), FIXTURES .. "/libpkg/src/init.lua")
	test.equal(resolve.module(config, "wonderland.font.scan", from), FIXTURES .. "/libpkg/src/font/scan.lua")
end)
