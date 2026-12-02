--[[
Tests for headless checking.

The CLI has to work without an editor, so this drives the module and the real entry
point. Output goes to the C `io.stdout`, which cannot be intercepted from Lua, so the
observable contract is tested instead: the returned status and the process exit code.
]]

local test = require("lde-test")
local ffi = require("ffi")
local check = require("lye-lsp.check")
local report = require("lye-lsp.report")
local env = require("env")
local fs = require("fs")

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local INPUT = SCRATCH .. "/check-input.lua"
local MAIN = PACKAGE_DIR .. "/src/main.lua"
local CACHE = SCRATCH .. "/check-entries"

-- The checks this process runs itself keep their answers with the suite's, not in `./.lye`: that
-- is the package directory, which cache.test.lua asserts a `--cache` run leaves untouched.
require("lye-lsp.cache").setRoot(CACHE)

---@param source string
local function writeInput(source)
	local handle = assert(io.open(INPUT, "wb"))
	handle:write(source)
	handle:close()
end

--- A command with a cache of the test's own: a test that must start cold says where it starts.
---@param cacheDir string?
---@param command string
local function runWith(cacheDir, command)
	local env = cacheDir and ("LYE_CACHE_DIR=" .. string.format("%q", cacheDir) .. " ") or ""
	local pipe = assert(io.popen(env .. command))
	local output = pipe:read("*a")
	pipe:close()
	return output
end

--- Every command runs with the cache of this suite, so a test never reads or writes the one a
--- developer's own runs leave beside their project.
---@param command string
local function run(command)
	return runWith(CACHE, command)
end

-- A check in a process of its own, which is the only way to tell what came from the cache from
-- what this process still held: the counters are printed after `check.files`, and `seconds` is
-- the CPU the check itself took, without the command line's startup.
local PROBE = SCRATCH .. "/check-probe.lua"

local function writeProbe()
	local handle = assert(io.open(PROBE, "wb"))
	handle:write(table.concat({
		'local check = require("lye-lsp.check")\n',
		"local paths = {}\n",
		"for index = 1, #arg do paths[#paths + 1] = arg[index] end\n",
		"local started = os.clock()\n",
		"local ok = check.files(paths)\n",
		"local seconds = os.clock() - started\n",
		'local stats = check.stats()\n',
		'print(string.format("CHECK ok=%s analyses=%d hits=%d loaded=%d misses=%d stored=%d parseddocs=%d loadeddocs=%d seconds=%.4f",\n',
		"\ttostring(ok), stats.analyses, stats.interfaces.hits, stats.interfaces.loaded,\n",
		"\tstats.interfaces.misses, stats.interfaces.stored,\n",
		"\tstats.documents.parsed, stats.documents.loaded, seconds))\n",
	}))
	handle:close()
end

---@param paths string[]
---@param cacheDir string|false
---@return table<string, string> counters
local function probe(paths, cacheDir)
	writeProbe()
	local named = {}
	for _, path in ipairs(paths) do named[#named + 1] = string.format("%q", path) end
	local command = string.format("LYE_WORKERS=1 lde run %q -- %s 2>&1",
	PROBE, table.concat(named, " "))
	local output
	if cacheDir == false then
		output = runWith(nil, "LYE_CACHE=off " .. command)
	else
		output = runWith(cacheDir, command)
	end
	local line = output:match("CHECK ([^\n]+)")
	assert(line, "the probe should report what it did: " .. output)
	local counters = {}
	for key, value in line:gmatch("(%a+)=(%S+)") do counters[key] = value end
	counters.output = output
	return counters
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

--- A path the index and the check both name the same way. A persisted entry is keyed by its root,
--- so a test that builds one has to spell the root as the run under test will.
---@param path string
local function absolutePath(path)
	if path:sub(1, 1) == "/" then return path end
	return env.cwd() .. "/" .. (path:gsub("^%./", ""))
end

--- An index entry written by this process, under the cache directory the probe will read it from.
--- The check never builds one; this is the earlier run it is supposed to find.
---@param root string
---@param cacheDir string
---@return boolean
local function buildIndex(root, cacheDir)
	local cache = require("lye-lsp.cache")
	local Index = require("lye-lsp.index")
	local wasEnabled, wasNamed, wasRoot = cache.enabled(), cache.named(), cache.root()
	cache.setEnabled(true)
	cache.setRoot(cacheDir)
	local index = Index.new()
	local saved = index:save(index:build(root, { kind = "workspace" }))
	cache.setEnabled(wasEnabled)
	cache.setRoot(wasNamed and wasRoot or nil --[[@as string]])
	return saved
end

--- The findings of a probe run, without its counters: two runs that found the same thing say the
--- same thing.
---@param output string
local function findingsOf(output)
	return (output:match("^(.-)CHECK ") or output)
end

test.it("accepts a file that parses", function()
	writeInput("local x = 1\nreturn x\n")
	test.equal(check.file(INPUT), true)
end)

test.it("types a builtin C array and pointer without a cdef", function()
	-- `ffi.new("uint8_t[?]")` and `ffi.cast("float*", ...)` name types the engine has always had,
	-- so indexing them is a number rather than a use of an unknown.
	writeInput(table.concat({
		'local ffi = require("ffi")\n',
		'local bytes = ffi.new("uint8_t[?]", 4)\n',
		'bytes[0] = 1\n',
		'local floats = ffi.cast("float*", 0)\n',
		'local value = floats[0]\n',
		'return bytes[0], value\n',
	}))
	test.equal(check.file(INPUT), true)
end)

test.it("accepts LuaJIT's bare file read formats", function()
	-- The engine reads `"a"`, `"l"` and `"n"` as well as the `*` spellings; the definitions
	-- have to name all of them or every LuaJIT script reads as a wrong argument.
	writeInput(table.concat({
		'local f = assert(io.open("x.txt", "r"))\n',
		'return f:read("a"), f:read("l"), f:read("L"), f:read("n")\n',
	}))
	test.equal(check.file(INPUT), true)
end)

test.it("still refuses a file read format the engine does not have", function()
	writeInput(table.concat({
		'local f = assert(io.open("x.txt", "r"))\n',
		'local line = f:read("q")\n',
		"return line\n",
	}))
	test.equal(check.files({ INPUT }), false)
end)

test.it("calls an ffi.typeof constructor through a written callable type", function()
	-- `ffi.typeof` hands back a ctype whose `__call` builds the instance. A callable written
	-- over the name is the shape its calls have, so its variadic is not the initializer's
	-- `__call` metatable and the constructor's arguments are checked against it.
	writeInput(table.concat({
		'local ffi = require("ffi")\n',
		"ffi.cdef[[ typedef struct { int sig; } ZipLocal; ]]\n",
		"---@class ZipLocal: ffi.cdata*\n",
		"---@field sig number\n",
		"---@type fun(...): ZipLocal\n",
		'local ZipLocalT = ffi.typeof("ZipLocal")\n',
		"local lh = ZipLocalT(0x04034b50, 20)\n",
		"return lh.sig\n",
	}))
	test.equal(check.file(INPUT), true)
end)

test.it("checks the arguments of a written ffi constructor callable", function()
	writeInput(table.concat({
		'local ffi = require("ffi")\n',
		"ffi.cdef[[ typedef struct { int sig; } ZipLocal; ]]\n",
		"---@class ZipLocal: ffi.cdata*\n",
		"---@field sig number\n",
		"---@type fun(sig: number): ZipLocal\n",
		'local ZipLocalT = ffi.typeof("ZipLocal")\n',
		'local lh = ZipLocalT("wrong")\n',
		"return lh.sig\n",
	}))
	local collector = report.collect()
	test.equal(check.files({ INPUT }, collector), false)
	local messages = {}
	for _, entry in ipairs(collector.collect) do messages[#messages + 1] = entry.message end
	local all = table.concat(messages, "\n")
	test.truthy(all:find("expects number, got", 1, true), all)
end)

test.it("reports a string key on an integer-indexed C array", function()
	-- `ffi.new("int[2]")` is indexed by an integer; a string key is the runtime error the type
	-- already rules out, and the written key is what says so.
	writeInput(table.concat({
		'local ffi = require("ffi")\n',
		'local ints = ffi.new("int[2]")\n',
		"ints[0] = 1\n",
		"return ints[0]\n",
	}))
	test.equal(check.file(INPUT), true)
	writeInput(table.concat({
		'local ffi = require("ffi")\n',
		'local ints = ffi.new("int[2]")\n',
		'ints["0"] = 1\n',
		'return ints["0"]\n',
	}))
	local collector = report.collect()
	test.equal(check.files({ INPUT }, collector), false)
	local messages = {}
	for _, entry in ipairs(collector.collect) do messages[#messages + 1] = entry.message end
	local all = table.concat(messages, "\n")
	test.truthy(all:find("cannot index ffi.array", 1, true), all)
	test.truthy(all:find("with a string", 1, true), all)
end)

test.it("resolves a module the definitions ship", function()
	-- `lde-test` is injected by the runner and has no file in `target/`; the definitions carry
	-- its type, so a test file is checked like any other module.
	writeInput('local test = require("lde-test")\ntest.it("works", function() end)\n')
	test.equal(check.files({ INPUT }), true)
end)

test.it("reports a require that names no module", function()
	writeInput('local missing = require("no.such.module")\nmissing.run()\n')
	test.equal(check.files({ INPUT }), false)
end)

test.it("reads the platform target from lye.json", function()
	-- The branch the target cannot run is not part of the program: its missing `require` is not a
	-- fault, whether the gate is written directly or through a constant. `pcall` catches the
	-- failure, so it is not a fault either — but using the value it gave is an `unknown` use. A
	-- plain missing `require` stays the error it always was.
	local dir = SCRATCH .. "/platform-target"
	writeTree(dir, {
		["lye.json"] = '{"target":{"os":"Windows"}}\n',
		["active.lua"] = table.concat({
			'if jit.os == "Windows" then\n',
			'\treturn require("ffi")\n',
			"else\n",
			'\treturn require("no.such.module")\n',
			"end\n",
		}),
		["alias.lua"] = table.concat({
			'local isWindows = jit.os == "Windows"\n',
			"if isWindows then\n",
			'\treturn require("ffi")\n',
			"else\n",
			'\treturn require("no.such.module")\n',
			"end\n",
		}),
		["guarded.lua"] = table.concat({
			'local ok, mod = pcall(require, "no.such.module")\n',
			"mod.run()\n",
		}),
		["closure.lua"] = table.concat({
			'local ok, mod = pcall(function() return require("no.such.module") end)\n',
			"if ok then mod.run() end\n",
		}),
		["plain.lua"] = 'return require("no.such.module")\n',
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

	local isActive, activeMessages = findings(dir .. "/active.lua")
	test.equal(isActive, true, activeMessages)
	local isAlias, aliasMessages = findings(dir .. "/alias.lua")
	test.equal(isAlias, true, aliasMessages)

	local isGuarded, guardedMessages = findings(dir .. "/guarded.lua")
	test.equal(isGuarded, false, "using the guarded value is an unknown use")
	test.truthy(guardedMessages:match("unknown"), guardedMessages)
	test.equal(guardedMessages:match("is not found"), nil, guardedMessages)

	local isClosure, closureMessages = findings(dir .. "/closure.lua")
	test.equal(isClosure, false, "using the closure's value is an unknown use")
	test.truthy(closureMessages:match("unknown"), closureMessages)
	test.equal(closureMessages:match("is not found"), nil, closureMessages)

	local isPlain, plainMessages = findings(dir .. "/plain.lua")
	test.equal(isPlain, false, "a plain missing require is still an error")
	test.truthy(plainMessages:match("is not found"), plainMessages)
end)

test.it("resolves only the require the platform expression's active arm names", function()
	-- A `?:` or the `cond and a or b` idiom is a platform decision too: the arm this target cannot
	-- pick is not part of the program, so its `require` is not resolved and not reported. The arm it
	-- does pick is resolved as any other require.
	local dir = SCRATCH .. "/platform-expression"
	writeTree(dir, {
		["ternary.lua"] = table.concat({
			'local raw = jit.os == "Windows"\n',
			'\t? require("no.windows")\n',
			'\t: require("no.posix")\n',
			"return raw\n",
		}),
		["conjunction.lua"] = 'local raw = jit.os == "Windows" and require("no.windows")'
			.. ' or require("no.posix")\nreturn raw\n',
	})

	---@param path string
	---@return string messages
	local function findings(path)
		local collector = report.collect()
		check.files({ path }, collector)
		local messages = {}
		for _, entry in ipairs(collector.collect) do messages[#messages + 1] = entry.message end
		return table.concat(messages, "\n")
	end

	for _, name in ipairs({ "ternary.lua", "conjunction.lua" }) do
		local messages = findings(dir .. "/" .. name)
		test.truthy(messages:find("`no.posix` is not found", 1, true), name .. ": " .. messages)
		test.equal(messages:find("no.windows", 1, true), nil,
			name .. " reports nothing from the arm this target cannot pick: " .. messages)
	end
end)

test.it("gates a dependency behind the feature flag that names it", function()
	-- A flag names a dependency alias lde installs only when the flag is on. The file may still
	-- be in `target/` from another target's build; for this target the module is not there, and the
	-- report says which flag would put it there rather than calling it a typo.
	local dir = SCRATCH .. "/feature-dependency"
	writeTree(dir, {
		["lde.json"] = table.concat({
			'{"name":"pkg","features":{',
			'"windows":["winapi"],',
			'"unix":["pkg.raw.posix"],',
			'"windows2":["pkg.raw.windows"]}}\n',
		}),
		["src/use.lua"] = 'local winapi = require("winapi")\nreturn winapi\n',
		["target/winapi.lua"] = "return {}\n",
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

	local isDisabled, disabledMessages = findings(dir .. "/src/use.lua")
	test.equal(isDisabled, false, "the module is not there for this target")
	test.truthy(disabledMessages:find('only available with feature "windows"', 1, true),
		"the flag that would turn it on is named: " .. disabledMessages)
	test.equal(disabledMessages:find("is not found", 1, true), nil,
		"and it is not called a typo: " .. disabledMessages)

	-- The same require, with the flag asked for in `lye.json`: the module the package installed
	-- is what it resolves to, and the project checks.
	fs.write(dir .. "/lye.json", '{"features":["windows"]}\n')
	local isEnabled, enabledMessages = findings(dir .. "/src/use.lua")
	test.equal(isEnabled, true, enabledMessages)
end)

test.it("reports nothing from a module no active flag claims", function()
	-- `features.unix` claims `pkg.raw.posix` and `features.windows2` claims `pkg.raw.windows`.
	-- Linux turns on `unix`, so the posix file is part of the program and its fault is reported;
	-- the windows file is not shipped for this target, so nothing in it is reported at all.
	local dir = SCRATCH .. "/feature-modules"
	writeTree(dir, {
		["lde.json"] = table.concat({
			'{"name":"pkg","features":{',
			'"unix":["pkg.raw.posix"],',
			'"windows2":["pkg.raw.windows"]}}\n',
		}),
		["src/raw/posix.lua"] = 'local held = "text" + 1\nreturn held\n',
		["src/raw/windows.lua"] = 'local broken = "text" + 1\nreturn broken\n',
	})

	local collector = report.collect()
	local isOk = check.files({ dir .. "/src/raw/windows.lua", dir .. "/src/raw/posix.lua" },
		collector)
	local messages, fromWindows = {}, false
	for _, entry in ipairs(collector.collect) do
		messages[#messages + 1] = entry.message
		if (entry.path or ""):match("windows%.lua$") then fromWindows = true end
	end
	test.equal(isOk, false, "the active module's fault fails the check")
	test.truthy(table.concat(messages, "\n"):find("'%+' needs numbers"), table.concat(messages, "\n"))
	test.equal(fromWindows, false, "an inactive module reports nothing")

	-- Turning its flag on in `lye.json` makes the file part of the program, and its fault shows.
	fs.write(dir .. "/lye.json", '{"features":["windows2"]}\n')
	local again = report.collect()
	test.equal(check.files({ dir .. "/src/raw/windows.lua" }, again), false,
		"a flag in lye.json turns the module on")
end)

test.it("reads the Android target by lde's rule", function()
	-- Android is Linux, but a package that knows an `android` flag chooses its Android modules
	-- there. A package that only knows `linux` gets the Linux flag, because that is the kernel
	-- the code runs on; neither gets a flag it never declared.
	local dir = SCRATCH .. "/feature-android"
	writeTree(dir, {
		["lde.json"] = table.concat({
			'{"name":"pkg","features":{',
			'"linux":["pkg.raw.posix"],',
			'"android":["pkg.raw.android"]}}\n',
		}),
		["lye.json"] = '{"target":{"os":"Android"}}\n',
		["src/raw/posix.lua"] = 'local held = "text" + 1\nreturn held\n',
		["src/raw/android.lua"] = 'local held = "text" + 1\nreturn held\n',
	})

	local collector = report.collect()
	check.files({ dir .. "/src/raw/posix.lua", dir .. "/src/raw/android.lua" }, collector)
	local reported = {}
	for _, entry in ipairs(collector.collect) do
		if entry.path then reported[entry.path:match("([^/]+)$")] = true end
	end
	test.truthy(reported["android.lua"], "the Android module is part of an Android build")
	test.equal(reported["posix.lua"], nil, "the Linux-only module is not")

	-- The same target, on a package that declares no `android` flag: lde gives it `linux`.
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
	test.equal(check.file(INPUT), false)
end)

test.it("fails on a file it cannot read", function()
	local isOk, err = check.file(SCRATCH .. "/does-not-exist.lua")
	test.equal(isOk, nil, "a missing file must not be reported as clean")
	test.truthy(err)
end)

test.it("fails the whole batch when one file is bad", function()
	writeInput("local x = 1\nreturn x\n")
	test.equal(check.files({ INPUT }), true)

	writeInput("local = 1\n")
	test.equal(check.files({ INPUT }), false)
end)

-- The exit code is the whole contract for a build step, so it is checked through the real
-- entry point rather than the module.
---@param source string
---@param flag string
local function exitCode(source, flag)
	writeInput(source)
	local out = run(string.format(
	"lde run %q -- %s %q >/dev/null 2>&1; echo $?", MAIN, flag, INPUT
	))
	return tonumber(out) or -1
end

test.it("prints the extensions the workspace's plugins claim", function()
	-- This is what an editor wrapper asks before it can map a `.toy` buffer to a filetype: the
	-- same loader a check uses, without checking a file.
	local workspace = TESTS_DIR .. "/fixtures/syntax"
	local output = run(string.format("lde run %q -- extensions %q 2>&1", MAIN, workspace))
	test.equal((output:gsub("%s+$", "")), "toy")
end)

test.it("checks a file of a language a plugin reads, and reports it where it is written", function()
	-- The fixture plugin compiles `let name: type = value` to a `---@type` annotation over a
	-- `local`. Handed the file as it stands, a check would report a syntax error on the first
	-- word; what it reports instead is the fault lye found inside the line the plugin wrote, at
	-- the line of the file whose reader wrote it.
	local workspace = TESTS_DIR .. "/fixtures/syntax"
	local toy = workspace .. "/main.toy"

	local discovered = {}
	for _, path in ipairs(check.discover(workspace)) do discovered[path] = true end
	test.truthy(discovered[toy], "the walk finds the file its plugin claims: "
	.. table.concat(check.discover(workspace), " "))

	-- A walk of the workspace checks what is committed, so the fixture it keeps reads cleanly.
	-- The fault is written under `target/`, which no walk of the workspace visits, and the
	-- plugin beside the fixture still lowers it: a check named the file reads it as the language
	-- its package says it is written in.
	local target = workspace .. "/target"
	os.execute("mkdir -p " .. string.format("%q", target))
	local faulty = target .. "/faulty.toy"
	local handle = assert(io.open(faulty, "wb"))
	handle:write("let holding: number = \"not a number\"\nlet plain: number = 1\n")
	handle:close()

	local output = run("lde run " .. string.format("%q", MAIN) .. " --check " .. string.format("%q", faulty)
	.. " 2>&1")
	test.includes(output, "holding is declared as number but is assigned \"not a number\"",
		"the fault the plugin's own line has: " .. output)
	test.includes(output, "faulty.toy:1:", "reported on the first line of the file, where it was written")

	-- The same file a second time, and the same file named the way a run in a directory names it:
	-- what is held between the two is the analysis of the lowered text, and a finding of it has to
	-- travel back once per report rather than once per analysis.
	local again = run("lde run " .. string.format("%q", MAIN) .. " --check " .. string.format("%q", faulty)
	.. " " .. string.format("%q", faulty) .. " 2>&1")
	test.equal(again, output, "a file named twice is checked once, and reported the same way")

	local relative = run("lde run " .. string.format("%q", MAIN)
	.. " --check tests/fixtures/syntax/target/faulty.toy 2>&1")
	test.includes(relative, "holding is declared as number but is assigned \"not a number\"",
	"and a path relative to the run finds the plugin beside it: " .. relative)
end)

test.it("finds the package of a file named relatively", function()
	-- A file named on the command line keeps the spelling it was given, and `src/x.lua` has a
	-- package above it that a walk over that spelling never reaches: the run's own directory is
	-- where the walk has to end. What the package links into `target/` is only known once it is
	-- found, so a file using it says so when it is not.
	local root = SCRATCH .. "/relative-package"
	fs.rmdir(root)
	fs.mkdirAll(root .. "/src")
	fs.mkdirAll(root .. "/target")
	fs.write(root .. "/lde.json", '{ "name": "relative-package", "version": "0.1.0" }\n')
	fs.write(root .. "/target/relative-dep.lua",
		"---@class RelativeDep\n---@field amount integer\nreturn {}\n")
	fs.write(root .. "/src/input.lua",
		"---@param d RelativeDep\nlocal function f(d)\n\treturn d.amount\nend\n"
		.. "f({ amount = 1 })\n")

	local previous = env.cwd()
	env.chdir(root)
	local isOk = check.file("src/input.lua")
	env.chdir(previous)
	test.equal(isOk, true, "the package's own link answers for a relatively named file")
end)

test.it("reads a written method result across two definition files", function()
	-- The class is declared in one linked file and the method in another; the class's file has
	-- no table for the method's owner, so the method is attached to the class by its name. Its
	-- written `---@return integer?` is the summary — the body returns nil on one path and an
	-- integer on another, and a guess from that would be nil.
	local root = SCRATCH .. "/cross-method"
	fs.rmdir(root)
	fs.mkdirAll(root .. "/src")
	fs.mkdirAll(root .. "/target/dep")
	fs.write(root .. "/lde.json", '{ "name": "cross-method", "version": "0.1.0" }\n')
	fs.write(root .. "/target/dep/model.lua", table.concat({
		"---@class dep.Model\n",
		"local Model = {}\n",
		"return Model\n",
	}, ""))
	fs.write(root .. "/target/dep/methods.lua", table.concat({
		"---@param id integer\n",
		"---@return integer?\n",
		"function Model:value(id)\n",
		"\tif id == 0 then return nil end\n",
		"\treturn id\n",
		"end\n",
	}, ""))
	fs.write(root .. "/src/use.lua", table.concat({
		"---@param m dep.Model\n",
		"local function f(m)\n",
		"\tlocal n = m:value(1)\n",
		"\tif n == nil then return 0 end\n",
		"\treturn #string.rep(\"x\", n)\n",
		"end\n",
		"return f\n",
	}, ""))
	test.equal(check.file(root .. "/src/use.lua"), true,
		"the written result is the method's contract across the two files")
end)

test.it("merges a batch class with the class another package links", function()
	-- A package that writes only the `lua.State` surface it uses declares the same class name a
	-- dependency's full file does. That batch declaration must not replace the linked class for
	-- a package that links the full one: the stub's fields win, the link's fill the rest.
	local root = SCRATCH .. "/batch-classes"
	fs.rmdir(root)
	fs.mkdirAll(root .. "/stub/src")
	fs.mkdirAll(root .. "/user/src")
	fs.mkdirAll(root .. "/user/target")
	local full = table.concat({
		"---@class lua.State\n",
		"---@field L number?\n",
		"local State = {}\n",
		"function State:heapSnapshot(opts) end\n",
		"return State\n",
	}, "")
	fs.write(root .. "/stub/lde.json", '{ "name": "stub", "version": "0.1.0" }\n')
	fs.write(root .. "/stub/src/build.lua", table.concat({
		"---@class lua.State\n",
		"---@field load fun(self: lua.State, code: string): lua.Chunk\n",
		"---@class lua.Chunk\n",
		"---@field call fun(self: lua.Chunk, ...: any): any\n",
		"local X = {}\n",
		"return X\n",
	}, ""))
	fs.write(root .. "/user/lde.json", '{ "name": "user", "version": "0.1.0" }\n')
	fs.write(root .. "/user/target/lua-sys.lua", full)
	fs.write(root .. "/user/src/heap.lua", table.concat({
		"---@param state lua.State\n",
		"local function f(state)\n",
		"\tlocal L = state.L\n",
		"\tlocal ok = pcall(state.heapSnapshot, state)\n",
		"\treturn L, ok\n",
		"end\n",
		"return f\n",
	}, ""))
	local isOk = check.files({ root .. "/stub/src/build.lua", root .. "/user/src/heap.lua" })
	test.equal(isOk, true, "the linked class keeps its fields beside the batch's declaration")
end)

test.it("passes one class through a module's target copy", function()
	-- The same file is read twice: once as the batch's `src/app.lua` and once as the module
	-- `require("app")` finds in `target/`. The event class its method takes and the class the
	-- caller writes must be one identity even when the two reads built separate handles.
	local root = SCRATCH .. "/module-class-identity"
	fs.rmdir(root)
	fs.mkdirAll(root .. "/src")
	fs.mkdirAll(root .. "/target")
	fs.write(root .. "/lde.json", '{ "name": "identity", "version": "0.1.0" }\n')
	local app = table.concat({
		'---@class wonderland.App\n',
		'local App = {}\n',
		'---@param event winit.Event\n',
		'function App:dispatch(event) end\n',
		'return App\n',
	}, "")
	fs.write(root .. "/src/app.lua", app)
	fs.write(root .. "/target/app.lua", app)
	fs.write(root .. "/target/winit.lua", table.concat({
		'---@class winit.Event\n',
		'---@field name string\n',
		'return {}\n',
	}, ""))
	fs.write(root .. "/src/use.lua", table.concat({
		'local app = require("app")\n',
		'---@type winit.Event\n',
		'local e = { name = "aboutToWait" }\n',
		'app:dispatch(e)\n',
		'return app\n',
	}, ""))
	local collector = report.collect()
	local isOk = check.files({ root .. "/src/app.lua", root .. "/src/use.lua" }, collector)
	local messages = {}
	for _, entry in ipairs(collector.collect) do messages[#messages + 1] = entry.message end
	test.equal(isOk, true, table.concat(messages, "\n"))
end)

test.it("reads a package's linked class whatever another package declares", function()
	-- A stub class in one package of the batch must not answer for a package that links the full
	-- one: the method's result and the class it uses have to come from the reading package's own
	-- `target/`, exactly as when the file is checked alone.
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
		"return Model\n",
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
		"return State\n",
	}, ""))
	fs.write(root .. "/user/src/use.lua", table.concat({
		"---@param chunk lua.Chunk\n",
		"local function f(chunk)\n",
		"\tlocal value = chunk:pcall()\n",
		"\treturn value:get(\"x\")\n",
		"end\n",
		"return f\n",
	}, ""))
	-- The batch goes first: its analysis of the user file is the one that must be right, and a
	-- later single-file read is allowed to reuse it.
	local batched = check.files({ root .. "/stub/src/stub.lua", root .. "/user/src/use.lua" })
	test.equal(batched, true, "another package's stub in the batch does not answer for the user file")
	local alone = check.files({ root .. "/user/src/use.lua" })
	test.equal(alone, true, "the linked class answers when the file is checked alone")
end)

test.it("matches a dependency class parameter written on a batch root's method", function()
	-- The method lives in a file this run checks, but its parameter names a class the package's
	-- `target/` links. The summary has to resolve that name against the declaring package's links;
	-- an unresolved extern refuses the record literal that is exactly the class.
	local root = SCRATCH .. "/cross-param"
	fs.rmdir(root)
	fs.mkdirAll(root .. "/target/treble")
	fs.write(root .. "/lde.json", '{ "name": "cross-param", "version": "0.1.0" }\n')
	fs.write(root .. "/target/treble/audio.lua", table.concat({
		"---@class treble.audio.Inspect\n",
		"---@field format string\n",
		"---@field sampleRate integer\n",
		"---@field channels integer\n",
		"---@field hasPicture boolean\n",
		"---@field duration number\n",
		"local Inspect = {}\n",
		"return Inspect\n",
	}, ""))
	fs.write(root .. "/a.lua", table.concat({
		"---@class probe.Holder\n",
		"local H = {}\n",
		"---@param info treble.audio.Inspect\n",
		"function H:take(info) return info end\n",
		"return H\n",
	}, ""))
	fs.write(root .. "/b.lua", table.concat({
		"---@param h probe.Holder\n",
		"local function use(h)\n",
		"\th:take({ format = \"FLAC\", sampleRate = 44100, channels = 2, hasPicture = false, duration = 100 })\n",
		"end\n",
		"return use\n",
	}, ""))
	test.equal(check.files({ root .. "/a.lua", root .. "/b.lua" }), true,
		"the linked class is the parameter's type")
end)

test.it("keeps the fields a value grew when an intersection cast augments it", function()
	-- `---@cast a a & b` written beside a declaration adds b to the value. The class's own `f`
	-- was learned from `a.f = C.f` on the module table, not written as `---@field`, so the cast's
	-- `a` (the declaration alone) must not replace the value and lose it.
	local root = SCRATCH .. "/cross-cast"
	fs.rmdir(root)
	fs.mkdirAll(root)
	fs.write(root .. "/defs.lua", table.concat({
		"---@class b\n",
		"---@field z number\n",
		"return {}\n",
	}, ""))
	fs.write(root .. "/a.lua", table.concat({
		"---@class a\n",
		"local a = {}\n",
		"local C = {}\n",
		"---@type table<string, function>\n",
		"C = { f = function(x) end }\n",
		"a.f = C.f\n",
		"function a.h(x) end\n",
		"return a\n",
	}, ""))
	fs.write(root .. "/main.lua", table.concat({
		"local a = require(\"a\") ---@cast a a & b\n",
		"a.f(1)\n",
		"a.h(1)\n",
	}, ""))
	test.equal(check.files({ root .. "/main.lua", root .. "/a.lua", root .. "/defs.lua" }), true,
		"the augmented value keeps its learned field")
end)

test.it("resolves the harness lde test preloads as lde-test", function()
	-- `lde test` puts its harness in `package.preload`; the package does not list it as a
	-- dependency and has no `target/` link for it. The checker reads it from the lde
	-- installation (LDE_HOME here, ~/.lde normally).
	local root = SCRATCH .. "/lde-test-home"
	fs.rmdir(root)
	fs.mkdirAll(root .. "/git/lde-test-current/packages/lde-test/src")
	fs.mkdirAll(root .. "/project/tests")
	fs.write(root .. "/git/lde-test-current/packages/lde-test/src/init.lua", table.concat({
		"---@class lde.test\n",
		"---@field it fun(name: string, fn: fun())\n",
		"---@field truthy fun(value: unknown, msg?: string)\n",
		"local test = {}\n",
		"return test\n",
	}, ""))
	fs.write(root .. "/project/lde.json", '{ "name": "project", "version": "0.1.0" }\n')
	fs.write(root .. "/project/tests/x.test.lua", table.concat({
		'local test = require("lde-test")\n',
		'return test.it("works", function() test.truthy(true) end)\n',
	}, ""))
	pcall(ffi.cdef, "int setenv(const char*, const char*, int); int unsetenv(const char*);")
	local saved = os.getenv("LDE_HOME")
	ffi.C.setenv("LDE_HOME", root, 1)
	local isOk = check.files({ root .. "/project/tests/x.test.lua" })
	if saved then
		ffi.C.setenv("LDE_HOME", saved, 1)
	else
		ffi.C.unsetenv("LDE_HOME")
	end
	test.equal(isOk, true, "the harness is found where lde keeps it")
end)

test.it("reads a fixed array against a method that takes one of unknown length", function()
	-- `ffi.array<T>` is a length this file does not know, not a different class: a fixed
	-- `ffi.array<T, 16>` fits it. The method signature comes from the package's linked module.
	local root = SCRATCH .. "/ffi-package"
	fs.rmdir(root)
	fs.mkdirAll(root .. "/src")
	fs.mkdirAll(root .. "/target")
	fs.write(root .. "/lde.json", '{ "name": "ffi-package", "version": "0.1.0" }\n')
	fs.write(root .. "/target/ffi-dep.lua", table.concat({
		"---@class FfiDep\n",
		"local FfiDep = {}\n",
		"---@type fun(self: FfiDep, pixels: ffi.array<ffi.uint8_t>): number\n",
		"function FfiDep:take(pixels) return pixels[0] end\n",
		"return FfiDep\n",
	}))
	fs.write(root .. "/src/input.lua", table.concat({
		'local ffi = require("ffi")\n',
		'local dep = require("ffi-dep")\n',
		'dep:take(ffi.new("uint8_t[16]"))\n',
	}))
	test.equal(check.file(root .. "/src/input.lua"), true)
end)

test.it("writes a configuration where there is none, and never over one", function()
	-- A workspace says what it wants in a file beside it: `lye init` writes the shape of that file
	-- and nothing else, since what goes in it is the workspace's own answer.
	local dir = SCRATCH .. "/init-fixture"
	fs.rmdir(dir)
	fs.mkdirAll(dir)
	local command = "lde run " .. string.format("%q", MAIN) .. " init " .. string.format("%q", dir)

	local first = run(command .. " 2>&1")
	test.includes(first, "init-fixture/lye.json", "the file is written: " .. first)
	---@type string?
	local written
		do
		local handle = io.open(dir .. "/lye.json", "rb")
		if handle then
			written = handle:read("*a") --[[@as string? ]]
			handle:close()
		end
	end
	test.truthy(written, "lye.json is there")
	local ok, config = pcall(require("lye-json").decode, written or "")
	---@cast config { plugins: table[], requirePaths: table[] }
	test.equal(ok, true, "and it parses")
	test.equal(#config.plugins, 0, "with the keys lye reads, and nothing said yet")
	test.equal(#config.requirePaths, 0)

	local second = run(command .. " 2>&1; echo EXIT:$?")
	test.includes(second, "already here", "a second run leaves the file alone: " .. second)
	test.equal(tonumber(second:match("EXIT:(%d+)")), 1, "and refuses with a failure, since it did not do it")
end)

test.it("exits 1 for a file with an error and 0 for a clean one", function()
	test.equal(exitCode("local = 2\n", "--check"), 1)
	test.equal(exitCode("local x = 2\nreturn x\n", "--check"), 0)
end)

test.it("treats a bare path as a check", function()
	-- Running the server over a file argument would make no sense.
	test.equal(exitCode("local = 2\n", ""), 1)
	test.equal(exitCode("local x = 2\nreturn x\n", ""), 0)
end)

test.it("fails on a warning, since that is the level the check reports at", function()
	-- An unread local is a warning: a build step fails on it, and a name written with a leading
	-- underscore is how a writer says the name is deliberate.
	test.equal(exitCode("local x = 2\n", "--check"), 1)
	test.equal(exitCode("local _x = 2\n", "--check"), 0)
end)

test.it("fails a file whose annotation contradicts its value", function()
	-- `---@type string` on a number is an error in the code, so the check must fail.
	writeInput("---@type string\nlocal x = 5\n")
	local out = run(string.format("lde run %q -- %q >/dev/null 2>&1; echo $?", MAIN, INPUT))
	test.equal(tonumber(out), 1)

	writeInput("---@type number\nlocal x = 5\nreturn x\n")
	local ok = run(string.format("lde run %q -- %q >/dev/null 2>&1; echo $?", MAIN, INPUT))
	test.equal(tonumber(ok), 0)
end)

test.it("honours a diagnostic directive in a checked file", function()
	local fault = "local x = 1 + \"s\"\nreturn x\n"
	test.equal(exitCode(fault, "--check"), 1, "the arithmetic fault is an error")
	local quiet = "---@diagnostic disable-next-line\n" .. fault
	test.equal(exitCode(quiet, "--check"), 0, "and the next line's directive keeps it out")
end)

test.it("rejects an unknown option instead of checking a file named after it", function()
	-- A stray flag used to be treated as a path, so an editor that passes its own conventions
	-- got a usage error dressed as a failed file check.
	local out = run(string.format("lde run %q -- --bogus >/dev/null 2>&1; echo $?", MAIN))
	test.equal(tonumber(out), 2)
	local message = run(string.format("lde run %q -- --bogus 2>&1 >/dev/null", MAIN))
	test.truthy(message:match("unknown option '%-%-bogus'"), "got: " .. message)
	test.truthy(message:match("usage: lye"), "the usage line belongs in the message")
end)

test.it("refuses --cache without a directory", function()
	local out = run(string.format("lde run %q -- --cache >/dev/null 2>&1; echo $?", MAIN))
	test.equal(tonumber(out), 2)
	local message = run(string.format("lde run %q -- --cache 2>&1 >/dev/null", MAIN))
	test.truthy(message:match("%-%-cache needs a directory"), "got: " .. message)
end)

test.it("serves the protocol when an editor passes its own flags", function()
	-- `vscode-languageclient` appends exactly these, so this is the command line an editor runs.
	local frame = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}'
	local out = run(string.format(
	"printf 'Content-Length: %d\\r\\n\\r\\n%s' | lde run %q -- --stdio --clientProcessId=1234 2>/dev/null",
	#frame, frame, MAIN
	))
	test.truthy(out:match("Content%-Length:%s*%d+"), "the server should answer, got: " .. out)
	test.truthy(out:match('"capabilities"'), "and the answer should carry capabilities")
end)

test.it("exits quietly when the editor closes the pipe", function()
	-- A client that has gone away closes the pipe rather than sending `exit`. Reporting a
	-- failure here would read as a crash, and a client that restarts on a failed exit would
	-- bring the server back up as it shuts down.
	local out = run(string.format("lde run %q -- --stdio </dev/null >/dev/null 2>&1; echo $?", MAIN))
	test.equal(tonumber(out), 0)
end)

test.it("prints its version and exits 0", function()
	local out = run(string.format("lde run %q -- --version 2>/dev/null; echo $?", MAIN))
	test.truthy(out:match("^lye %d+%.%d+%.%d+"), "got: " .. out)
	test.truthy(out:match("0%s*$"))
end)

test.it("checks a batch across processes the way one process does", function()
	-- A batch runs as several processes when the machine has cores to spare, and a package is
	-- handed over whole so the files of one are read in the order one process would read them.
	-- What comes back has to be what one process came back with — a check that answered
	-- differently depending on how many cores the machine had would fail a build on some of them
	-- and pass it on others. The fixture is two packages: one whose files require each other in a
	-- circle, and one that requires a copy of the other through its own `target/`, which is what a
	-- dependency looks like and where the two reads meet.
	local fs = require("fs")
	local root = SCRATCH .. "/batch-fixture"
	local manifest = '{\n\t"name": "%s",\n\t"version": "0.1.0"\n}\n'
	local mainSource = table.concat({
		'local ring = require("ring")\n',
		'\n',
		'---@return integer\n',
		'local function go(round)\n',
		'\treturn ring.go(round)\n',
		'end\n',
		'\n',
		'return { go = go }\n',
	})
	local ringSource = table.concat({
		'local main = require("main")\n',
		'local marker = 1\n',
		'\n',
		'---@return integer\n',
		'local function go(round)\n',
		'\tif round > 0 then return main.go(round - 1) end\n',
		'\treturn 0\n',
		'end\n',
		'\n',
		'return { go = go }\n',
	})
	local sources = {
		["alpha/lde.json"] = manifest:format("fixture-alpha"),
		["alpha/src/main.lua"] = mainSource,
		["alpha/src/ring.lua"] = ringSource,
		-- `require("ring")` resolves through `<package>/target/ring.lua`, which is where lde links
		-- what a package depends on — its own files among them.
		["alpha/target/main.lua"] = mainSource,
		["alpha/target/ring.lua"] = ringSource,
		["beta/lde.json"] = manifest:format("fixture-beta"),
		["beta/src/use.lua"] = table.concat({
			'local helper = require("helper")\n',
			'\n',
			'return helper.go(3)\n',
		}),
		["beta/src/tool.lua"] = table.concat({
			'local helper = require("helper")\n',
			'\n',
			'---@param text string\n',
			'---@return string\n',
			'local function shout(text)\n',
			'\treturn text:upper()\n',
			'end\n',
			'\n',
			'return { shout = shout, go = helper.go }\n',
		}),
		-- A dependency is the same text under another package's `target/`, which is the case the
		-- order of two processes could tell apart.
		["beta/target/helper.lua"] = ringSource,
	}
	fs.mkdirAll(root)
	for path in pairs(sources) do
		---@cast path string
		local dir = path:match("^(.*)/[^/]+$")
		if dir then fs.mkdirAll(root .. "/" .. dir) end
	end
	for path, source in pairs(sources) do
		---@cast path string
		fs.write(root .. "/" .. path, source)
	end

	local function checkIn(workers)
		return run(string.format("LYE_WORKERS=%d lde run %q -- --check %q 2>/dev/null",
		workers, MAIN, root))
	end
	local one = checkIn(1)
	test.truthy(one:match(": warning: "), "the fixture has something to compare, got: " .. one)
	test.equal(checkIn(2), one, "two processes must say what one said")
	test.equal(checkIn(4), one, "and so must four")
end)

test.it("reads an unchanged tree back without analysing it", function()
	-- A warm check is the cache's whole point: every file's findings are reported as they were
	-- found, and no analysis runs at all. `seconds` is the check's own CPU time, so the command
	-- line's startup — the same in both runs — does not decide the comparison.
	local root = SCRATCH .. "/warm-fixture"
	local cacheDir = SCRATCH .. "/warm-entries"
	fs.rmdir(cacheDir)
	local files = {}
	for index = 1, 16 do
		files[string.format("src/file%02d.lua", index)] = table.concat({
			string.format("local seed = %d\n", index),
			"---@param value number\n",
			"local function bump(value)\n",
			"\tlocal total = value + seed\n",
			"\tfor _ = 1, 2 do total = total + 1 end\n",
			"\treturn total\n",
			"end\n",
			"return bump\n",
		})
	end
	files["lde.json"] = '{ "name": "warm-fixture", "version": "0.1.0" }\n'
	writeTree(root, files)
	local named = {}
	for relative in pairs(files) do
		---@cast relative string
		if relative:sub(-4) == ".lua" then named[#named + 1] = root .. "/" .. relative end
	end
	table.sort(named)

	local cold = probe(named, cacheDir)
	test.equal(cold.analyses, "16", "a cold run analyses every file: " .. cold.output)
	local warm = probe(named, cacheDir)
	test.equal(warm.analyses, "0", "a warm run analyses nothing: " .. warm.output)
	test.equal(warm.ok, "true", "and finds what the cold run found: " .. warm.output)
	local warmSeconds = assert(tonumber(warm.seconds), "the warm run reports its seconds")
	local coldSeconds = assert(tonumber(cold.seconds), "the cold run reports its seconds")
	test.truthy(warmSeconds < coldSeconds,
	"and takes less CPU than the cold run: " .. warm.seconds .. " vs " .. cold.seconds)
end)

test.it("re-checks only the files whose text changed", function()
	-- A file whose findings were kept is reported from the entry; the one that changed is read
	-- again. The fixture is one package of three independent files, so the reachable slice of a
	-- change is the file itself.
	local root = SCRATCH .. "/slice-fixture"
	local cacheDir = SCRATCH .. "/slice-entries"
	fs.rmdir(cacheDir)
	local files = {
		["lde.json"] = '{ "name": "slice-fixture", "version": "0.1.0" }\n',
		["src/a.lua"] = "local a = 1\nreturn a\n",
		["src/b.lua"] = "local b = 2\nreturn b\n",
		["src/c.lua"] = "local c = 3\nreturn c\n",
	}
	writeTree(root, files)
	local named = {}
	for relative in pairs(files) do
		---@cast relative string
		if relative:sub(-4) == ".lua" then named[#named + 1] = root .. "/" .. relative end
	end
	table.sort(named)

	local cold = probe(named, cacheDir)
	test.equal(cold.analyses, "3", "a cold run analyses the three files: " .. cold.output)

	local fs = require("fs")
	fs.write(root .. "/src/b.lua", "local b = 4\nreturn b\n")
	local warm = probe(named, cacheDir)
	test.equal(warm.analyses, "1", "only the changed file is analysed: " .. warm.output)
	test.equal(warm.ok, "true", "and the batch still passes: " .. warm.output)
end)

--- A package whose files annotate each other, which is what a batch pre-parse is for: one file
--- declares a class, another uses it in a signature, and one writes a `---@type` whose diagnostic
--- sits on the type's own span rather than on the annotation's.
---@param root string
---@return table<string, string> files
local function indexFixture(root, name)
	local files = {
		["lde.json"] = string.format('{ "name": "%s", "version": "0.1.0" }\n', name),
		["src/declares.lua"] = table.concat({
			"---@class IndexedPoint\n",
			"---@field x number\n",
			"---@field y number\n",
			"return {}\n",
		}),
		["src/uses.lua"] = table.concat({
			"---@param point IndexedPoint\n",
			"---@return number\n",
			"local function total(point)\n",
			"\treturn point.x + point.y\n",
			"end\n",
			"return total\n",
		}),
		["src/typed.lua"] = "---@type string\nlocal x = 5\nreturn x\n",
		["src/warns.lua"] = "local unused = 1\nreturn 2\n",
	}
	writeTree(root, files)
	return files
end

---@param root string
---@param files table<string, string>
---@return string[] sorted absolute paths of the Lua files
local function luaPaths(root, files)
	local named = {}
	for relative in pairs(files) do
		---@cast relative string
		if relative:sub(-4) == ".lua" then named[#named + 1] = root .. "/" .. relative end
	end
	table.sort(named)
	return named
end

test.it("reads the batch's annotations from the declaration index instead of parsing them", function()
	-- The parent reads every checked file before it forks so that a name one declares is not a typo
	-- in another. That comment-lex is what the persisted index already holds: a record whose hash
	-- is the text read here answers for the file, and only a file the index does not describe is
	-- parsed. The fixture has an annotation type error, whose span has to survive the round trip.
	local root = absolutePath(SCRATCH .. "/index-annotations-fixture")
	local cacheDir = absolutePath(SCRATCH .. "/index-annotations-entries")
	fs.rmdir(cacheDir)
	local files = indexFixture(root, "index-annotations-fixture")
	local named = luaPaths(root, files)
	test.equal(buildIndex(root, cacheDir), true, "the earlier run wrote an index entry")

	local cold = probe(named, false)
	test.equal(cold.parseddocs, tostring(#named), "an uncached run parses every file: " .. cold.output)
	test.equal(cold.loadeddocs, "0", "and reads no index: " .. cold.output)

	local warm = probe(named, cacheDir)
	test.equal(warm.parseddocs, "0", "no checked file is comment-lexed: " .. warm.output)
	test.equal(warm.loadeddocs, tostring(#named), "every file comes from the index: " .. warm.output)
	test.equal(warm.ok, cold.ok, "and the batch passes as it did: " .. warm.output)
	test.equal(findingsOf(warm.output), findingsOf(cold.output),
	"the findings are byte-for-byte what an uncached run found")
end)

test.it("parses only the file whose text the index does not hold", function()
	local root = absolutePath(SCRATCH .. "/index-changed-fixture")
	local cacheDir = absolutePath(SCRATCH .. "/index-changed-entries")
	fs.rmdir(cacheDir)
	local files = indexFixture(root, "index-changed-fixture")
	local named = luaPaths(root, files)
	test.equal(buildIndex(root, cacheDir), true, "the earlier run wrote an index entry")

	-- The first run fills the diagnostic cache too; the edit then makes exactly one file's record
	-- a miss. What the index still holds answers for the other three.
	probe(named, cacheDir)
	local written = "local unused = 2\nreturn 2\n"
	local fs = require("fs")
	fs.write(root .. "/src/warns.lua", written)

	local cold = probe(named, false)
	local warm = probe(named, cacheDir)
	test.equal(warm.parseddocs, "1", "only the changed file is comment-lexed: " .. warm.output)
	test.equal(warm.loadeddocs, tostring(#named - 1), "the rest come from the index: " .. warm.output)
	test.equal(warm.analyses, "1", "and only the changed file is analysed: " .. warm.output)
	test.equal(findingsOf(warm.output), findingsOf(cold.output),
	"the findings are what an uncached run finds for the new text")
end)

test.it("an index that cannot be read is parsed as it always was", function()
	local root = absolutePath(SCRATCH .. "/index-corrupt-fixture")
	local cacheDir = absolutePath(SCRATCH .. "/index-corrupt-entries")
	fs.rmdir(cacheDir)
	local files = indexFixture(root, "index-corrupt-fixture")
	local named = luaPaths(root, files)
	test.equal(buildIndex(root, cacheDir), true, "the earlier run wrote an index entry")

	-- Half an entry is what a crash between the write and the rename leaves; a reader refuses it
	-- rather than trusting the part that happens to parse.
	local cache = require("lye-lsp.cache")
	local Index = require("lye-lsp.index")
	local entryPath = cacheDir .. "/" .. cache.codeVersion() .. "/" .. Index.new():key(root) .. ".entry"
	local fs = require("fs")
	local written = assert(fs.read(entryPath), "the entry is where its key says")
	fs.write(entryPath, written:sub(1, math.floor(#written / 2)))

	local cold = probe(named, false)
	local warm = probe(named, cacheDir)
	test.equal(warm.parseddocs, tostring(#named), "a corrupt index leaves every file to the parser: " .. warm.output)
	test.equal(warm.loadeddocs, "0", "and nothing is read from it: " .. warm.output)
	test.equal(findingsOf(warm.output), findingsOf(cold.output), "the findings are the same either way")
end)

test.it("reads a plugin's types across files", function()
	-- A type a plugin contributes belongs to the workspace, exactly like a `---@class` written in
	-- the source. `Foo` is declared by one file's cdef and named by another file's annotation; the
	-- second file never requires the first and has no cdef of its own.
	local root = SCRATCH .. "/plugin-types-fixture"
	writeTree(root, {
		["lde.json"] = '{ "name": "plugin-types-fixture", "version": "0.1.0" }\n',
		["src/declares.lua"] = table.concat({
			'local ffi = require("ffi")\n',
			'ffi.cdef[[typedef struct { int x; } Foo;]]\n',
			'return ffi.new("Foo")\n',
		}),
		["src/uses.lua"] = table.concat({
			'---@param f Foo\n',
			'local function use(f) return f.x end\n',
			'return use\n',
		}),
	})
	local command = string.format("LYE_CACHE=off lde run %q -- check %q", MAIN, root .. "/src")
	local output = run(command .. " 2>&1")
	test.includes(output, "nothing to report", "the cdef type is the workspace's: " .. output)
	test.falsy(output:find("unknown type", 1, true), "and is not unknown in the other file: " .. output)
end)

test.it("reads a method another checked file declares", function()
	-- `function Thing:double` is part of the class for a reader in another file: an annotation at
	-- the top of a batch carries the fields written as `---@field`, not the methods, and a check
	-- that read only those refused a call the file makes.
	local root = SCRATCH .. "/batch-methods-fixture"
	writeTree(root, {
		["lde.json"] = '{ "name": "batch-methods-fixture", "version": "0.1.0" }\n',
		["src/declares.lua"] = table.concat({
			"---@class Thing\n",
			"---@field n number\n",
			"local Thing = {}\n",
			"---@return number\n",
			"function Thing:double() return self.n * 2 end\n",
			"return Thing\n",
		}),
		["src/uses.lua"] = table.concat({
			"---@param t Thing\n",
			"local function uses(t) return t:double() end\n",
			"return uses\n",
		}),
	})
	local command = string.format("LYE_CACHE=off lde run %q -- check %q", MAIN, root .. "/src")
	local output = run(command .. " 2>&1")
	test.includes(output, "nothing to report", "the method is the class's: " .. output)
	test.falsy(output:find("is not a field", 1, true), "and is not missing: " .. output)
end)

test.it("summarises an unannotated method's result through self for another file", function()
	-- `function Thing:getDependencies() return self.deps end` writes no `---@return`, so the
	-- declaration index is all another file reads. `self` there is the class, and the field is the
	-- one `---@field` declares: a reader iterating its keys gets strings, not unknown. The dot and
	-- assignment spellings of a method are the same method.
	local root = SCRATCH .. "/batch-self-returns-fixture"
	writeTree(root, {
		["lde.json"] = '{ "name": "batch-self-returns-fixture", "version": "0.1.0" }\n',
		["src/declares.lua"] = table.concat({
			"---@class Thing\n",
			"---@field deps table<string, boolean>\n",
			"local Thing = {}\n",
			"function Thing:getDependencies()\n",
			"\treturn self.deps\n",
			"end\n",
			"function Thing.getExplicit(self)\n",
			"\treturn self.deps\n",
			"end\n",
			"Thing.getAssigned = function(self)\n",
			"\treturn self.deps\n",
			"end\n",
			"return Thing\n",
		}),
		["src/uses.lua"] = table.concat({
			"---@param t Thing\n",
			"local function uses(t)\n",
			"\tfor alias in pairs(t:getDependencies()) do print(alias:upper()) end\n",
			"\tfor alias in pairs(t.getExplicit(t)) do print(alias:upper()) end\n",
			"\tfor alias in pairs(t.getAssigned(t)) do print(alias:upper()) end\n",
			"\tfor alias in pairs(t:getAssigned()) do print(alias:upper()) end\n",
			"end\n",
			"return uses\n",
		}),
	})
	local command = string.format("LYE_CACHE=off lde run %q -- check %q", MAIN, root .. "/src")
	local output = run(command .. " 2>&1")
	test.includes(output, "nothing to report", "the method's self is the class: " .. output)
	test.falsy(output:find("unknown type", 1, true), "and its field is not unknown: " .. output)
	test.falsy(output:find("may be nil", 1, true), "and an assigned method is always there: " .. output)
end)

test.it("summarises a method result handed back by a written local helper", function()
	-- `function Thing:getDependencies() return merged(self, self.deps) end` returns no field
	-- directly: the type a reader in another file gets is the helper's written `---@return`.
	-- This is the shape lde's own package methods use.
	local root = SCRATCH .. "/batch-helper-return-fixture"
	writeTree(root, {
		["lde.json"] = '{ "name": "batch-helper-return-fixture", "version": "0.1.0" }\n',
		["src/declares.lua"] = table.concat({
			"---@class Thing\n",
			"---@field deps table<string, boolean>\n",
			"local Thing = {}\n",
			"---@param self Thing\n",
			"---@param deps table<string, boolean>\n",
			"---@return table<string, boolean>\n",
			"local function merged(self, deps)\n",
			"\tif self then return deps end\n",
			"\treturn {}\n",
			"end\n",
			"function Thing:getDependencies()\n",
			"\treturn merged(self, self.deps)\n",
			"end\n",
			"Thing.getAssigned = function(self)\n",
			"\treturn merged(self, self.deps)\n",
			"end\n",
			"return Thing\n",
		}),
		["src/uses.lua"] = table.concat({
			"---@param t Thing\n",
			"local function uses(t)\n",
			"\tfor alias in pairs(t:getDependencies()) do print(alias:upper()) end\n",
			"\tfor alias in pairs(t.getAssigned(t)) do print(alias:upper()) end\n",
			"end\n",
			"return uses\n",
		}),
	})
	local command = string.format("LYE_CACHE=off lde run %q -- check %q", MAIN, root .. "/src")
	local output = run(command .. " 2>&1")
	test.includes(output, "nothing to report", "the helper's written result is the method's: " .. output)
	test.falsy(output:find("unknown type", 1, true), "and is not unknown: " .. output)
end)

test.it("reads another module's whole result list outside an lde package", function()
	-- A project with a `lye.json` and no `lde.json` is still a project: `require` resolves its
	-- sibling files, and the result list a module's functions declare or infer travels with it.
	-- Every position is read, not only the first: `local ok, err = lib.f()` makes `err` the
	-- declared `string?`, and a value inferred from the body is the body's type.
	local root = SCRATCH .. "/result-list-fixture"
	writeTree(root, {
		["lye.json"] = '{ "requirePaths": ["?.lua"] }\n',
		["lib.lua"] = table.concat({
			"local lib = {}\n",
			"---@return boolean\n",
			"---@return string? err\n",
			"function lib.a() return true end\n",
			"function lib.b()\n",
			"\tif math.random() > 1 then return true end\n",
			"\treturn false, \"x\"\n",
			"end\n",
			"return lib\n",
		}),
		["lib2.lua"] = table.concat({
			"local function c()\n",
			"\tif math.random() > 1 then return true end\n",
			"\treturn 1, \"y\"\n",
			"end\n",
			"return { c = c }\n",
		}),
		["use.lua"] = table.concat({
			"local lib = require(\"lib\")\n",
			"local mod = require(\"lib2\")\n",
			"local ok, err = lib.a()\n",
			"local okb, errb = lib.b()\n",
			"local okc, errc = mod.c()\n",
			"---@param n number\n",
			"local function num(n) return n end\n",
			"---@param s string?\n",
			"local function take(s) return s end\n",
			"take(err)\n",
			"take(errb)\n",
			"take(errc)\n",
			"num(ok)\n",
			"num(okb)\n",
			"num(okc)\n",
			"return { num = num, take = take }\n",
		}),
	})
	local command = string.format("LYE_CACHE=off lde run %q -- check %q", MAIN, root)
	local output = run(command .. " 2>&1")
	test.includes(output, "num expects number, got boolean", "the declared first result: " .. output)
	test.includes(output, "num expects number, got false|true", "the inferred first result: " .. output)
	test.includes(output, "num expects number, got 1|true", "an exported local function's first result: " .. output)
	test.falsy(output:find("got unknown", 1, true), "no result position is unknown: " .. output)
	test.falsy(output:find("take expects", 1, true), "every second result is a string: " .. output)
end)

test.it("reads a field another checked file writes by assignment", function()
	-- `Thing.Config = { loud = false }` and `self.features = flags` are how a Lua class gets its
	-- data fields. The batch's annotations carry what the file declares, and a reader in another
	-- file has to find those fields there too, typed by the value the write stores.
	local root = SCRATCH .. "/batch-fields-fixture"
	writeTree(root, {
		["lde.json"] = '{ "name": "batch-fields-fixture", "version": "0.1.0" }\n',
		["src/declares.lua"] = table.concat({
			"---@class Thing\n",
			"---@field n number\n",
			"local Thing = {}\n",
			"Thing.Config = { loud = false }\n",
			"Thing.version = \"1.0\"\n",
			"---@param flags string[]\n",
			"function Thing:setFeatures(flags) self.features = flags end\n",
			"return Thing\n",
		}),
		["src/uses.lua"] = table.concat({
			"---@param t Thing\n",
			"local function uses(t)\n",
			"\tlocal config = t.Config\n",
			"\tlocal version = t.version\n",
			"\tlocal features = t.features\n",
			"\treturn config, version, features, t.n\n",
			"end\n",
			"return uses\n",
		}),
	})
	local command = string.format("LYE_CACHE=off lde run %q -- check %q", MAIN, root .. "/src")
	local output = run(command .. " 2>&1")
	test.includes(output, "nothing to report", "the written fields are the class's: " .. output)
	test.falsy(output:find("is not a field", 1, true), "and are not missing: " .. output)
end)

test.it("checks a method another file declares with its receiver written out", function()
	-- `---@param self Thing` above `function Thing:open(params)` names the receiver the colon already
	-- supplies. Read as a parameter too, it pushed every argument one position over: a correct call
	-- from another file was refused, and a wrong one was checked against the receiver's type.
	local root = SCRATCH .. "/batch-receiver-fixture"
	writeTree(root, {
		["lde.json"] = '{ "name": "batch-receiver-fixture", "version": "0.1.0" }\n',
		["src/declares.lua"] = table.concat({
			"---@class Thing\n",
			"---@field n number\n",
			"local Thing = {}\n",
			"---@param self Thing\n",
			"---@param params { uri: string }\n",
			"function Thing:open(params) return params.uri end\n",
			"return Thing\n",
		}),
		["src/uses.lua"] = table.concat({
			"---@param t Thing\n",
			"local function uses(t)\n",
			"\tt:open({ uri = \"a\" })\n",
			"\treturn t:open(5)\n",
			"end\n",
			"return uses\n",
		}),
	})
	local command = string.format("LYE_CACHE=off lde run %q -- check %q", MAIN, root .. "/src")
	local output = run(command .. " 2>&1")
	test.includes(output, "uses.lua:4:", "only the wrong call is reported: " .. output)
	test.includes(output, "t:open expects { uri: string }, got 5", "against the parameter it names: " .. output)
	test.includes(output, "1 error", "and the right call is not: " .. output)
end)

test.it("narrows a value a predicate another file exports proves", function()
	-- A predicate travels with the callable a module exports. The facts it proves must reach a
	-- name initialised from the narrowed read and the receiver of a method call, both of which a
	-- one-file check sees only after the module's interface exists.
	local dir = SCRATCH .. "/predicate-project"
	fs.rmdir(dir)
	fs.mkdirAll(dir)
	---@param name string
	---@param text string
	local function write(name, text)
		local handle = assert(io.open(dir .. "/" .. name, "wb"))
		handle:write(text)
		handle:close()
	end
	write("lde.json", '{"name":"predicate-project","version":"0.0.0"}\n')
	write("lye.json", '{"requirePaths":["?.lua"]}\n')
	write("t.lua", table.concat({
		"---@class T\n",
		"local test = {}\n",
		"---@param value unknown\n",
		"---@param msg string?\n",
		"---@return value is -false|nil\n",
		"function test.truthy(value, msg) end\n",
		"return test\n",
	}, ""))
	write("use.lua", table.concat({
		'local test = require("t")\n',
		"---@class R\n",
		"---@field portfile { name: string }?\n",
		"---@return R\n",
		"local function get() return { portfile = nil } end\n",
		"local result = get()\n",
		"test.truthy(result.portfile)\n",
		"local built = result.portfile\n",
		"print(built.name)\n",
		"---@return string?\n",
		"local function s() return nil end\n",
		"local x = s()\n",
		"test.truthy(x)\n",
		"print(x:upper())\n",
		"local y = s()\n",
		"test.truthy(y ~= nil)\n",
		"print(y:upper())\n",
		"return x\n",
	}, ""))
	local collector = report.collect()
	local isOk = check.files({ dir .. "/t.lua", dir .. "/use.lua" }, collector)
	local messages = {}
	for _, entry in ipairs(collector.collect) do
		messages[#messages + 1] = entry.message
	end
	test.equal(isOk, true, table.concat(messages, "\n"))
end)

test.it("works a builtin out from its definition when a worker was sent only its path", function()
	-- A worker is handed its units without their texts, so a builtin unit arrives as a path and a
	-- flag. `<builtin>/bit` names no file, and reading it as one gave the empty string: the empty
	-- analysis published "this module comes to nothing" under the definition's own key, and a
	-- dependent in another worker could read that instead of the module, so its findings depended
	-- on which worker answered first.
	local plugins = require("lye-lsp.check.plugins")
	local analyze = require("lye-lsp.check.analyze")
	local types = require("lye-doc.type")
	local source = assert(plugins.builtinModule("bit"))
	local path = "<builtin>/bit"
	local written = plugins.lowered(path, source)
	local node = {
		id = "test:builtin-bit", kind = "module", path = path,
		isBuiltin = true, weight = #written, text = require("lye-lsp.check.shared").textKey(written),
	}
	analyze.forget(node.id)
	local held = analyze.ensureInterface(node, analyze.newState(), {}, nil, nil, false)
	test.truthy(types.isType(held), "the definition is the module, not nothing")
	test.equal(assert(held):kind(), types.KIND.class)
end)

return true
