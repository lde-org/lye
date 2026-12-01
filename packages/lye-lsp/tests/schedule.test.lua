--[[
	The order a batch check is arranged in: which modules a file reaches, which of them form a
	require cycle one process has to take whole, and which unit is worth starting first. The last
	tests run a real batch in several processes and compare what its counters say.
]]

local test = require("lde-test")
local schedule = require("lye-lsp.schedule")
local fs = require("fs")

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)

---@param id string
---@param weight integer
---@param source string
---@param extra table<string, unknown>?
---@return lye.schedule.Node
local function node(id, weight, source, extra)
	local held = { id = id, kind = "module", weight = weight, source = source, written = source }
	for key, value in pairs(extra or {}) do held[key] = value end
	return held
end

---@param modules table<string, lye.schedule.Node?>
---@return fun(owner: string?, name: string): lye.schedule.Node?
local function resolver(modules)
	return function(_, name) return modules[name] end
end

test.it("reads the literal names a source requires, once each", function()
	local found = schedule.requiresOf(table.concat({
		'local a = require("pkg.one")\n',
		"local b = require 'pkg.two'\n",
		'local c = require("pkg.one")\n',
		"local dynamic = require(name)\n",
		"-- require(\"commented.out\")\n",
	}))
	test.equal(found[1], "pkg.one")
	test.equal(found[2], "pkg.two")
	test.equal(#found, 2, "a repeated name and a computed one are not edges")
end)

test.it("does not add a module whose interface is ready", function()
	local ready = node("shared", 10, "return {}", { isReady = true })
	local root = node("file", 5, 'local s = require("shared")\nreturn s', { kind = "file" })
	local graph = schedule.graph({ root }, resolver({ shared = ready }))
	test.equal(#graph.nodes, 1)
	test.equal(next(graph.deps.file), nil, "a cached answer needs no edge")
end)

test.it("puts a require cycle in one unit and lets it go before its dependents", function()
	local a = node("a", 10, 'local b = require("b")\nreturn b')
	local b = node("b", 10, 'local a = require("a")\nreturn a')
	local use = node("use", 5, 'local a = require("a")\nreturn a', { kind = "file" })
	local graph = schedule.graph({ use }, resolver({ a = a, b = b }))
	local units = schedule.units(graph)
	test.equal(#units, 2, "the two modules are one unit and the file another")
	local cycle = units[1].members[1].id == "a" and units[1] or units[2]
	local useUnit = cycle == units[1] and units[2] or units[1]
	test.equal(#cycle.members, 2, "both sides of the cycle are in the same unit")
	test.truthy(cycle.dependents[useUnit.id], "the file waits for the cycle")
	test.equal(cycle.rank, cycle.weight + useUnit.weight,
		"the cycle is worth its own bytes and the file that waits for it")

	local plan = schedule.plan(units)
	local first = assert(plan:next())
	test.equal(first, cycle, "the cycle is handed out before the file that requires it")
	test.equal(plan:next(), nil, "the file is not ready until the cycle is done")
	plan:done(cycle.id)
	local released = assert(plan:next())
	test.equal(released.members[1].id, "use")
end)

test.it("starts the shared library before the files waiting on it", function()
	local shared = node("shared", 100, 'local M = {}\nreturn M')
	local one = node("one", 5, 'local s = require("shared")\nreturn s', { kind = "file" })
	local two = node("two", 5, 'local s = require("shared")\nreturn s', { kind = "file" })
	local alone = node("alone", 50, "return 1", { kind = "file" })
	local graph = schedule.graph({ one, two, alone }, resolver({ shared = shared }))
	local plan = schedule.plan(schedule.units(graph))
	local sharedUnit = assert(plan:next())
	test.equal(sharedUnit.members[1].id, "shared",
		"the library both files wait for is the longest chain")
	plan:done(sharedUnit.id)
	local nextUnit = assert(plan:next())
	test.equal(nextUnit.members[1].id, "alone", "the heaviest independent unit comes next")
end)

test.it("hands a dependent out when its dependency's interface is in hand", function()
	local shared = node("shared", 100, 'local M = {}\nreturn M')
	local use = node("use", 5, 'local s = require("shared")\nreturn s', { kind = "file" })
	local plan = schedule.plan(schedule.units(schedule.graph({ use }, resolver({ shared = shared }))))
	local sharedUnit = assert(plan:next())
	test.equal(sharedUnit.members[1].id, "shared")
	test.equal(plan:next(), nil, "the file waits for the library")
	plan:interfaceReady(sharedUnit.id)
	local released = assert(plan:next())
	test.equal(released.members[1].id, "use", "the interface is all the file needed")
	test.equal(plan:next(), nil)
	plan:done(sharedUnit.id)
	test.equal(plan:next(), nil, "finishing does not hand the same unit out twice")
	plan:done(released.id)
	test.equal(plan:left(), 0, "and every unit is accounted for")
end)

test.it("releases a dependent only when every dependency's interface is in hand", function()
	local one = node("one", 10, "return 1")
	local two = node("two", 10, "return 2")
	local use = node("use", 5, 'local a = require("one")\nlocal b = require("two")\nreturn a',
		{ kind = "file" })
	local plan = schedule.plan(schedule.units(schedule.graph({ use }, resolver({ one = one, two = two }))))
	local first = assert(plan:next())
	local second = assert(plan:next())
	test.truthy(first and second, "both libraries are ready at the start")
	plan:interfaceReady(first.id)
	test.equal(plan:next(), nil, "one answer is not both")
	plan:interfaceReady(second.id)
	local released = assert(plan:next())
	test.equal(released.members[1].id, "use")
end)

---------------------------------------------------------------------------------------------------
-- A batch across processes.

local ROOT = SCRATCH .. "/schedule-fixture"
local CACHE = SCRATCH .. "/schedule-entries"
local PROBE = SCRATCH .. "/schedule-probe.lua"

local function write(path, content)
	local dir = path:match("^(.*)/[^/]+$")
	fs.mkdirAll(dir)
	local handle = assert(io.open(path, "wb"))
	handle:write(content)
	handle:close()
end

--- A package with one module every file requires: the work that must be worked out once however
--- many processes run.
---@param files integer
local function fixture(files)
	fs.rmdir(ROOT)
	fs.rmdir(CACHE)
	write(ROOT .. "/lde.json", '{ "name": "schedule-fixture", "version": "0.1.0" }\n')
	write(ROOT .. "/target/shared.lua", table.concat({
		"local shared = {}\n",
		"---@param value number\n",
		"---@return number\n",
		"function shared.double(value) return value * 2 end\n",
		"return shared\n",
	}))
	for index = 1, files do
		write(string.format("%s/src/f%02d.lua", ROOT, index), table.concat({
			'local shared = require("shared")\n',
			string.format("local value = shared.double(%d)\n", index),
			"return value\n",
		}))
	end
end

local function writeProbe()
	write(PROBE, table.concat({
		'local check = require("lye-lsp.check")\n',
		"local paths = check.expand({ arg[1] })\n",
		"local ok = check.files(paths)\n",
		"local stats = check.stats()\n",
		"local max, duplicates = 0, 0\n",
		"for _, count in pairs(stats.schedule.computations) do\n",
		"\tif count > max then max = count end\n",
		"\tif count > 1 then duplicates += 1 end\n",
		"end\n",
		'print(string.format("SCHED ok=%s analyses=%d duplicates=%d max=%d forked=%d units=%d",\n',
		"\ttostring(ok), stats.analyses, duplicates, max, stats.schedule.forked, stats.schedule.units))\n",
	}))
end

---@param workers integer
---@param cacheDir string
---@return table<string, string> counters
local function probe(workers, cacheDir)
	local command = string.format("cd %q && LYE_CACHE_DIR=%q LYE_WORKERS=%d lde run %q -- %q 2>&1",
		PACKAGE_DIR, cacheDir, workers, PROBE, ROOT)
	local pipe = assert(io.popen(command))
	local output = pipe:read("*a")
	pipe:close()
	local line = output:match("SCHED ([^\n]+)")
	assert(line, "the probe should report what it did: " .. output)
	local counters = {}
	for key, value in line:gmatch("(%a+)=(%S+)") do counters[key] = value end
	counters.output = output
	return counters
end

test.it("works a shared module out once across eight threads", function()
	fixture(10)
	writeProbe()
	local cold = probe(8, CACHE)
	test.equal(cold.ok, "true", "the batch passes: " .. cold.output)
	test.equal(cold.analyses, "11", "ten files and their one module are analysed: " .. cold.output)
	test.equal(cold.duplicates, "0", "no interface is worked out twice: " .. cold.output)
	test.equal(cold.max, "1", "every analysis key is computed once: " .. cold.output)
	test.equal(cold.forked, "0", "and forked nobody: " .. cold.output)
end)

test.it("starts no thread when every answer is already kept", function()
	fixture(10)
	writeProbe()
	probe(8, CACHE)
	local warm = probe(8, CACHE)
	test.equal(warm.ok, "true", "the batch still passes: " .. warm.output)
	test.equal(warm.analyses, "0", "a warm run analyses nothing: " .. warm.output)
	test.equal(warm.forked, "0", "and starts nobody: " .. warm.output)
	test.equal(warm.units, "0", "because no unit is left to run: " .. warm.output)
end)

test.it("shows the schedule, with a shared module printed once and back-referenced", function()
	fixture(6)
	writeProbe()
	local function debug(workers, cacheDir)
		local command = string.format(
			"cd %q && LYE_SCHEDULE=1 LYE_CACHE_DIR=%q LYE_WORKERS=%d lde run %q -- %q 2>&1",
			PACKAGE_DIR, cacheDir, workers, PROBE, ROOT)
		local pipe = assert(io.popen(command))
		local output = pipe:read("*a")
		pipe:close()
		return output
	end
	fs.rmdir(CACHE)
	local cold = debug(2, CACHE)
	test.truthy(cold:match("shared%.lua %[main%]"), "the shared module is this process's: " .. cold)
	test.truthy(cold:match("↑ [^\n]*shared%.lua"), "and printed once, then back-referenced: " .. cold)
	test.includes(cold, "duplicates: 0", "nothing is worked out twice: " .. cold)
	test.includes(cold, "on demand: none", "no module left the static graph: " .. cold)

	local warm = debug(2, CACHE)
	test.truthy(warm:match("shared%.lua %[cached%]"), "a warm run shows it cached: " .. warm)
	test.includes(warm, "duplicates: 0", "and still duplicates nothing: " .. warm)
end)

test.it("finds the same thing however many threads run it", function()
	fixture(10)
	write(ROOT .. "/src/f03.lua", "local unused = 1\nreturn 2\n")
	writeProbe()
	local oneCache = SCRATCH .. "/schedule-one"
	local manyCache = SCRATCH .. "/schedule-many"
	fs.rmdir(oneCache)
	fs.rmdir(manyCache)
	local one = probe(1, oneCache)
	local many = probe(8, manyCache)
	test.equal((many.output:gsub("SCHED [^\n]+", "")), (one.output:gsub("SCHED [^\n]+", "")),
		"the findings must not depend on the worker count")
	test.equal(one.ok, many.ok)
end)
