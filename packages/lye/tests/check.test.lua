require("lye-lexer.testing.setup")
local test = require("lde-test")
local ffi = require("ffi")
local check = require("lye.check")
local report = require("lye.report")
local env = require("env")
local fs = require("fs")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local INPUT = SCRATCH .. "/check-input.lua"
local MAIN = PACKAGE_DIR .. "/src/main.lua"
local CACHE = SCRATCH .. "/check-entries"
require("lye.cache").setRoot(CACHE)
---@param source string
local function writeInput(source)
	local handle = assert(io.open(INPUT, "wb"))
	handle:write(source)
	handle:close()
end
pcall(ffi.cdef, "int setenv(const char*, const char*, int); int unsetenv(const char*); int _putenv_s(const char*, const char*);")
local WINDOWS = ffi.os == "Windows"
---@param name string
---@param value string?
local function setEnv(name, value)
	if WINDOWS then
		ffi.C._putenv_s(name, value or "")
	elseif value == nil then
		ffi.C.unsetenv(name)
	else
		ffi.C.setenv(name, value, 1)
	end
end
---@param args string[]
---@param forceColor boolean?
---@return string output
---@return integer exitCode
local function cli(args, forceColor)
	local outFile = assert(io.tmpfile())
	local errFile = assert(io.tmpfile())
	local oldArg, oldExit, oldOut, oldErr = arg, os.exit, io.stdout, io.stderr
	local oldAnsi = package.loaded["lye.ansi"]
	local oldReport = package.loaded["lye.report"]
	local oldColor = os.getenv("CLICOLOR_FORCE")
	if forceColor then setEnv("CLICOLOR_FORCE", "1") end
	local cliArg = { [0] = MAIN }
	for index, value in ipairs(args) do cliArg[index] = value end
	arg = cliArg
	os.exit = function(code) error("LYE_EXIT:" .. tostring(code or 0), 0) end
	io.stdout, io.stderr = outFile, errFile
	package.loaded["lye.ansi"] = nil
	package.loaded["lye.report"] = nil
	local ok, result = pcall(dofile, MAIN)
	local exitCode = 0
	if not ok and type(result) == "string" then
		local code = result:match("^LYE_EXIT:(%d+)$")
		if code then
			exitCode = tonumber(code) or 0
			ok = true
		end
	end
	arg, os.exit, io.stdout, io.stderr = oldArg, oldExit, oldOut, oldErr
	package.loaded["lye.ansi"] = oldAnsi
	package.loaded["lye.report"] = oldReport
	setEnv("CLICOLOR_FORCE", oldColor)
	outFile:seek("set")
	local output = outFile:read("*a") or ""
	errFile:seek("set")
	output = output .. (errFile:read("*a") or "")
	outFile:close()
	errFile:close()
	if not ok then error(result, 0) end
	return output, exitCode
end
---@param root string
---@param files table<string, string> by relative path
local function writeTree(root, files)
	local fs = require("fs")
	fs.rmdir(root)
	fs.mkdirAll(root)
	for path, source in pairs(files) do
		---@cast path string
		local dir = path:match("^(.*)/[^/]+$")
		if dir then fs.mkdirAll(root .. "/" .. dir) end
		fs.write(root .. "/" .. path, source)
	end
end
test.it("shows what a computed alias evaluates to, and how it was written in a note", function()
	writeInput(table.concat({
		"---@alias Push<S, V> { V, S }\n",
		"---@alias Add<A: number, B: number> A + B\n",
		"---@alias Run<P, S> P extends \"\" ? { S[1] } : P extends `add ${infer R}` ? Run<R, Push<S[2][2], Add<S[2][1], S[1]>>> : P extends `one ${infer R}` ? Run<R, Push<S, 1>> : never\n",
		"---@type Run<\"one one add \", {}>\n",
		"local result\n",
		"---@type { 3 }\n",
		"local wrong = result\n",
		"return wrong\n",
	}, ""))
	local output = cli({ "check", INPUT, "--cold", "--no-color" })
	test.includes(output, "expected `{ 1: 3 }`, found `{ 1: 2 }`")
	test.includes(output, "note: the found type as written: `{ 1: Add<1, 1> }`")
end)
test.it("resolves a module the definitions ship", function()
	writeInput('local test = require("lde-test")\ntest.it("works", function() end)\n')
	test.equal(check.files({ INPUT }), true)
end)
test.it("types what web.define declares by its kinds", function()
	writeInput(table.concat({
		'local web = require("web")\n',
		'local add = web.define("(a, b) => a.b + b", { "int", "double" }, "double")\n',
		'local sum = add(1, 2) + 1\n',
		'local getContext = web.define(".getContext", { "string" }, "object")\n',
		'local context = getContext(web.window, "2d") ---@type web.Object?\n',
		'add("a", 2)\n',
		'add(1)\n',
		'getContext("2d", "2d")\n',
		'getContext(web.window, 5)\n',
		'local wrong = add(1, 2) ---@type string\n',
		'web.define("x", { "integer" }, "int")\n',
		'return sum, context, wrong\n',
	}, ""))
	local output = cli({ "check", INPUT, "--cold", "--no-color" })
	for line = 1, 5 do test.falsy(output:find("lua:" .. line .. ":", 1, true), output) end
	test.includes(output, 'argument to `add`: expected `number`, found `"a"`')
	test.includes(output, "missing argument `argument 2` in call to `add`")
	test.includes(output, 'argument to `getContext`: expected `function|nil|table|web.Object`, found `"2d"`')
	test.includes(output, "argument to `getContext`: expected `string?`, found `5`")
	test.includes(output, "expected `string`, found `number`")
	test.includes(output, "argument to `web.define`: expected `web.Kind[]`")
end)
test.it("resolves a feature dependency installed in the target", function()
	local dir = SCRATCH .. "/feature-dependency"
	-- The flag guarding the dependency must be one the host does not turn on by itself.
	local flag = "windows"
	for _, hostFlag in ipairs(require("lye.features").platformFlags(jit.os)) do
		if hostFlag == "windows" then flag = "linux" end
	end
	writeTree(dir, {
		["lde.json"] = table.concat({
			'{"name":"pkg","features":{',
			'"' .. flag .. '":["winapi"],',
			'"unix":["pkg.raw.posix"],',
			'"windows2":["pkg.raw.windows"]}}\n'
		}),
		["src/use.lua"] = 'local winapi = require("winapi")\nreturn winapi\n',
		["target/winapi.lua"] = "return {}\n"
	})
	---@param path string
	---@return boolean? isOk
	---@return string messages
	local function findings(path)
		local collector = report.collect()
		local isOk = check.files({ path }, collector)
		local messages = {}
		for _, entry in ipairs(collector.collect) do messages[#messages + 1] = entry.message end
		return isOk, table.concat(messages, "\n")
	end
	local disabledCollector = report.collect()
	local isDisabled = check.files({ dir .. "/src/use.lua" }, disabledCollector)
	local disabledMessages = {}
	local moduleCode
	for _, entry in ipairs(disabledCollector.collect) do
		local message = entry.message
		if message ~= nil then
			disabledMessages[#disabledMessages + 1] = message
			if message:find("requires feature", 1, true) then moduleCode = entry.code end
		end
	end
	test.equal(isDisabled, false, "the disabled feature is reported: " .. table.concat(disabledMessages, "\n"))
	test.truthy(table.concat(disabledMessages, "\n"):find("requires feature `" .. flag .. "`", 1, true), "the flag that opens the dependency is named: " .. table.concat(disabledMessages, "\n"))
	test.equal(moduleCode, "unresolved-module", "the same module code the editor publishes")
	fs.write(dir .. "/lye.json", '{"features":["' .. flag .. '"]}\n')
	local isEnabled, enabledMessages = findings(dir .. "/src/use.lua")
	test.equal(isEnabled, true, enabledMessages)
end)
test.it("reads the Android target by lde's rule", function()
	local dir = SCRATCH .. "/feature-android"
	writeTree(dir, {
		["lde.json"] = table.concat({
			'{"name":"pkg","features":{',
			'"linux":["pkg.raw.posix"],',
			'"android":["pkg.raw.android"]}}\n'
		}),
		["lye.json"] = '{"target":{"os":"Android"}}\n',
		["src/raw/posix.lua"] = 'local held = "text" + 1\nreturn held\n',
		["src/raw/android.lua"] = 'local held = "text" + 1\nreturn held\n'
	})
	local collector = report.collect()
	check.files({ dir .. "/src/raw/posix.lua", dir .. "/src/raw/android.lua" }, collector)
	---@type table<string, boolean>
	local reported = {}
	for _, entry in ipairs(collector.collect) do
		if entry.path then
			local filename = entry.path:match("([^/]+)$")
			if filename ~= nil then reported[filename] = true end
		end
	end
	test.truthy(reported["android.lua"], "the Android module is part of an Android build")
	test.equal(reported["posix.lua"], nil, "the Linux-only module is not")
	fs.write(dir .. "/lde.json", '{"name":"pkg","features":{"linux":["pkg.raw.posix"]}}\n')
	local fallback = report.collect()
	check.files({ dir .. "/src/raw/posix.lua" }, fallback)
	local sawPosix = false
	for _, entry in ipairs(fallback.collect) do
		if (entry.path or ""):match("posix%.lua$") then sawPosix = true end
	end
	test.equal(sawPosix, true, "a package that only knows linux gets that flag on Android")
end)
test.it("rejects a file with a syntax error", function()
	writeInput("local x = 1\nlocal = 2\n")
	-- Collected, not printed: the findings are the test's to read, not the test log's.
	local collector = report.collect()
	test.equal(check.file(INPUT, collector), false)
	test.greater(#collector.collect, 0, "the syntax error is reported")
end)
test.it("fails on a file it cannot read", function()
	local isOk, err = check.file(SCRATCH .. "/does-not-exist.lua", report.collect())
	test.equal(isOk, nil, "a missing file must not be reported as clean")
	test.truthy(err)
end)
test.it("checks a file of a language a plugin reads, and reports it where it is written", function()
	local workspace = TESTS_DIR .. "/fixtures/syntax"
	local toy = workspace .. "/main.toy"
	local discovered = {}
	for _, path in ipairs(check.discover(workspace)) do discovered[path] = true end
	test.truthy(discovered[toy], "the walk finds the file its plugin claims: " .. table.concat(check.discover(workspace), " "))
	local target = workspace .. "/target"
	fs.mkdirAll(target)
	local faulty = target .. "/faulty.toy"
	local handle = assert(io.open(faulty, "wb"))
	handle:write("let holding: number = \"not a number\"\nlet plain: number = 1\n")
	handle:close()
	local output = cli({ "--check", faulty })
	test.includes(output, "expected `number`, found `\"not a number\"`", "the fault the plugin's own line has: " .. output)
	test.includes(output, "faulty.toy:1:", "reported on the first line of the file, where it was written")
	local again = cli({ "--check", faulty, faulty })
	test.equal(again, output, "a file named twice is checked once, and reported the same way")
	local previous = env.cwd()
	env.chdir(PACKAGE_DIR)
	local relative = cli({ "--check", "tests/fixtures/syntax/target/faulty.toy" })
	env.chdir(previous)
	test.includes(relative, "expected `number`, found `\"not a number\"`", "and a path relative to the run finds the plugin beside it: " .. relative)
end)
test.it("reads a package's linked class whatever another package declares", function()
	local root = SCRATCH .. "/batch-methods"
	fs.rmdir(root)
	fs.mkdirAll(root .. "/stub/src")
	fs.mkdirAll(root .. "/user/src")
	fs.mkdirAll(root .. "/user/target")
	fs.write(root .. "/stub/lde.json", '{ "name": "stub", "version": "0.1.0" }\n')
	fs.write(root .. "/stub/src/stub.lua", table.concat({
		"---@class lua.Chunk\n",
		"---@field pcall fun(self: lua.Chunk, ...: any): unknown\n",
		"---@class lua.State\n",
		"---@field pcall fun(self: lua.State): unknown\n",
		"local Model = {}\n",
		"return Model\n"
	}, ""))
	fs.write(root .. "/user/lde.json", '{ "name": "user", "version": "0.1.0" }\n')
	fs.write(root .. "/user/target/lua-sys.lua", table.concat({
		"---@class lua.ValueType\n",
		"---@field get fun(self: lua.ValueType, key: string): any\n",
		"---@class lua.Chunk\n",
		"local Chunk = {}\n",
		"---@return lua.ValueType\n",
		"function Chunk:pcall(...) end\n",
		"---@class lua.State\n",
		"---@field L number?\n",
		"local State = {}\n",
		"return State\n"
	}, ""))
	fs.write(root .. "/user/src/use.lua", table.concat({
		"---@param chunk lua.Chunk\n",
		"local function f(chunk)\n",
		"\tlocal value = chunk:pcall()\n",
		"\treturn value:get(\"x\")\n",
		"end\n",
		"return f\n"
	}, ""))
	local batched = check.files({ root .. "/stub/src/stub.lua", root .. "/user/src/use.lua" })
	test.equal(batched, true, "another package's stub in the batch does not answer for the user file")
	local alone = check.files({ root .. "/user/src/use.lua" })
	test.equal(alone, true, "the linked class answers when the file is checked alone")
end)
test.it("names the classes of a package a project's search paths point into", function()
	-- A plugin runs inside the program it extends without depending on it: its `lye.json` points
	-- `requirePaths` into the program's `target/`, and the program's classes are its types too.
	-- The control's text differs so no answer is shared between the two packages.
	local root = SCRATCH .. "/pointed"
	local use = "---@param api HostApi\nlocal function f(api)\n\treturn api.count + %d\nend\n\nreturn f\n"
	writeTree(root, {
		["host/lde.json"] = '{ "name": "host", "version": "0.1.0" }\n',
		["host/target/host/api.lua"] = "---@class HostApi\n---@field count integer\n"
			.. "---@class Shared\n---@field theirs integer\nreturn {}\n",
		["plugin/lde.json"] = '{ "name": "plugin", "version": "0.1.0" }\n',
		["plugin/lye.json"] = '{ "requirePaths": ["../host/target/?.lua"] }\n',
		["plugin/src/use.lua"] = use:format(1),
		["plugin/src/own.lua"] = "---@class Shared\n---@field mine boolean\nlocal Shared = {}\n"
			.. "---@param s Shared\nlocal function g(s) return s.mine end\nreturn g\n",
		["alone/lde.json"] = '{ "name": "alone", "version": "0.1.0" }\n',
		["alone/src/use.lua"] = use:format(2),
	})
	local output = cli({ "check", root .. "/plugin", root .. "/alone", "--cold", "--no-color" })
	test.falsy(output:find("plugin/src/use.lua", 1, true), "the host's class is named:\n" .. output)
	test.falsy(output:find("plugin/src/own.lua", 1, true), "the plugin's own class wins:\n" .. output)
	test.truthy(output:find("alone/src/use.lua:1:15: error: cannot find type `HostApi`", 1, true),
		"a package pointing nowhere does not see it:\n" .. output)
end)
test.it("reads a project's own lye.json when checked from another directory", function()
	local root = SCRATCH .. "/policy-foreign"
	fs.rmdir(root)
	fs.mkdirAll(root .. "/src")
	fs.write(root .. "/lye.json", '{ "diagnostics": { "severity": { "unsafe-any": "error" } } }\n')
	fs.write(root .. "/src/any.lua", "---@param v any\nlocal function f(v)\n\treturn v.field\nend\nreturn f\n")
	local collector = report.collect()
	local previous = env.cwd()
	env.chdir(SCRATCH)
	local ok = check.file(root .. "/src/any.lua", collector)
	env.chdir(previous)
	test.equal(ok, false, "the project's severity makes the run fail")
	local found
	for _, entry in ipairs(collector.collect) do
		if entry.code == "unsafe-any" then found = entry end
	end
	test.truthy(found, "the project's severity override is applied from another cwd")
	test.equal(found.severity, 1, "the project asked for an error")
	local bare = SCRATCH .. "/policy-foreign-bare"
	fs.rmdir(bare)
	fs.mkdirAll(bare .. "/src")
	fs.write(bare .. "/src/any.lua", "---@param v any\nlocal function f(v)\n\treturn v.field\nend\nreturn f\n")
	local quiet = report.collect()
	env.chdir(root)
	check.file(bare .. "/src/any.lua", quiet)
	env.chdir(previous)
	for _, entry in ipairs(quiet.collect) do
		test.truthy(entry.code ~= "unsafe-any", "no policy above the file means the code stays off")
	end
end)
test.it("still accepts an existing file path without a subcommand", function()
	writeInput("local x = 1\nreturn x\n")
	local out, code = cli({ INPUT })
	test.equal(code, 0, "an existing file is checked: " .. out)
end)
test.it("reports a missing check path as an error and does not count it as checked", function()
	local missing = SCRATCH .. "/cli-missing-file.lua"
	os.remove(missing)
	local out = cli({ "check", missing })
	local expected = (missing:gsub("^(%a):", function(drive) return drive:lower() .. ":" end))
	test.includes(out, "error: cannot read `" .. expected .. "`: no such file", out)
	test.includes(out, "lye: 0 files checked, 1 error", out)
	test.truthy(not out:find("1 file checked", 1, true), "the unreadable path is not counted: " .. out)
end)
test.it("reports a path under a directory that does not exist as missing", function()
	local missing = SCRATCH .. "/cli-missing-dir/x.lua"
	local out = cli({ "check", missing })
	local expected = (missing:gsub("^(%a):", function(drive) return drive:lower() .. ":" end))
	test.includes(out, "error: cannot read `" .. expected .. "`: no such file", out)
	test.includes(out, "lye: 0 files checked, 1 error", out)
end)
test.it("colours diagnostics, summary, help and unknown commands when colour is forced", function()
	writeInput("local x = 1\nlocal = 2\n")
	local out = cli({ "--check", "--pretty", INPUT }, true)
	test.truthy(out:find("\27[", 1, true) ~= nil, "forced colour emits escapes: " .. out)
	local help = cli({ "--help" }, true)
	test.truthy(help:find("\27[", 1, true) ~= nil, "help text is coloured: " .. help)
	local unknown = cli({ "chekc" }, true)
	test.truthy(unknown:find("\27[", 1, true) ~= nil, "unknown-command message is coloured: " .. unknown)
end)
test.it("keeps output byte-for-byte plain with --no-color even when colour is forced", function()
	writeInput("local x = 1\nlocal = 2\n")
	local plain = cli({ "--check", "--pretty", INPUT })
	local noColor = cli({ "--no-color", "--check", "--pretty", INPUT }, true)
	test.equal(noColor, plain)
	local plainHelp = cli({ "--help" })
	local noColorHelp = cli({ "--no-color", "--help" }, true)
	test.equal(noColorHelp, plainHelp)
	local plainUnknown = cli({ "chekc" })
	local noColorUnknown = cli({ "--no-color", "chekc" }, true)
	test.equal(noColorUnknown, plainUnknown)
end)
test.it("applies an ancestor lye.json's excludes to a subdirectory check", function()
	local dir = SCRATCH .. "/ancestor-excludes-subdir"
	writeTree(dir, {
		["lye.json"] = '{"exclude":["src/gen/**"]}\n',
		["src/main.lua"] = "return 1\n",
		["src/gen/bad.lua"] = "local = 2\n",
	})
	local project = cli({ "check", dir, "--no-color" })
	local subdirectory = cli({ "check", dir .. "/src", "--no-color" })
	test.equal(subdirectory, project, "the subdirectory check skips the ancestor's excluded file: " .. subdirectory)
	test.includes(subdirectory, "1 file checked", subdirectory)
	fs.rmdir(dir)
end)
test.it("does not check a single file under an excluded directory", function()
	local dir = SCRATCH .. "/ancestor-excludes-file"
	writeTree(dir, {
		["lye.json"] = '{"exclude":["src/gen/**"]}\n',
		["src/main.lua"] = "return 1\n",
		["src/gen/bad.lua"] = "local = 2\n",
	})
	local out = cli({ "check", dir .. "/src/gen/bad.lua", "--no-color" })
	test.includes(out, "no Lua files to check", out)
	fs.rmdir(dir)
end)
test.it("normalises a relative path with .. before checking it", function()
	local dir = SCRATCH .. "/relative-dotdot"
	writeTree(dir, {
		["lye.json"] = '{"requirePaths":["lib/?.lua"]}\n',
		["lib/mod.lua"] = "return 1\n",
		["tools/main.lua"] = 'local m = require("mod")\nreturn m\n',
		["packages/pkg/lde.json"] = '{"name":"pkg","version":"0.1.0"}\n',
	})
	local absolute, absoluteCode = cli({ "check", dir .. "/tools", "--no-color" })
	local previous = env.cwd()
	env.chdir(dir .. "/packages/pkg")
	local relative, relativeCode = cli({ "check", "../../tools", "--no-color" })
	env.chdir(previous)
	test.equal(relative, absolute, "the .. path resolves the same files as the absolute path: " .. relative)
	test.equal(relativeCode, absoluteCode, "and exits the same way")
	test.includes(relative, "1 file checked, nothing to report", relative)
	fs.rmdir(dir)
end)
return true
