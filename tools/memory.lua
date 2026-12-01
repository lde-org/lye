--[[
	Where the memory of one document goes, stage by stage, and what a node costs.

	Every number is a `collectgarbage("count")` reading taken after a collection, so what is reported
	is what is *held* rather than what was allocated. FFI memory counts too — a struct array reports
	what it occupies — which is what makes the lexer's arena and the parser's tables comparable, and
	it is why the answer to "does an FFI arena help?" is a number rather than an opinion.

	Beside the heap each stage reports the process's resident set from `/proc/self/status`, falling
	back to `ps`. The heap is what the collector can give back; RSS is what the editor's machine
	pays for, and an FFI arena or a fragmented heap shows up in one and not the other.

	The later stages are the caches the plan adds: the workspace index (its load when an entry for
	this root and version is already on disk, and the scan/parse a build costs), the analyses the
	language server keeps, and a module's export type as the module cache persists it. A stage whose
	subject has not landed yet says so and is skipped rather than guessed at.

		lde run -C packages/lye-lsp ../../tools/memory.lua
		FILE=another.lua lde run -C packages/lye-lsp ../../tools/memory.lua
		INDEX_MAX_FILES=500 lde run -C packages/lye-lsp ../../tools/memory.lua
		INDEX_SAVE=1 lde run -C packages/lye-lsp ../../tools/memory.lua   # keep the built index
		MODULE_FILE=path.lua ...                                            # another module's cache

	The fixture is the 2331-line file of another project that `compare.mjs --fixture` uses, so these
	are the memory numbers for the same work the timing numbers are about.
]]

local ffi = require("ffi")
local lexer = require("lye-lexer")
local parser = require("lye-parser")
local analyzer = require("lye-analyzer")
local serial = require("lye-doc.serial")

local SCRIPT = debug.getinfo(1, "S").source:sub(2)
local TOOLS = assert(SCRIPT:match("^(.*)/[^/]+$"))
local ROOT = os.getenv("LYE_ROOT") or assert(TOOLS:match("^(.*)/tools$"))
if ROOT:sub(1, 1) ~= "/" then
	local pipe = io.popen("cd " .. string.format("%q", ROOT) .. " && pwd -P")
	if pipe then
		local output = pipe:read("*a")
		if type(output) ~= "string" then output = ROOT end
		ROOT = output:gsub("%s+$", "")
		pipe:close()
	end
end

local PATH = os.getenv("FILE") or ROOT .. "/editors/vscode/tests/fixtures/benchmark-lde.lua.txt"

---@param path string
local function read(path)
	local handle = io.open(path, "rb")
	if not handle then return nil end
	local text = handle:read("*a")
	handle:close()
	return text
end

--- The process id, for the `ps` fallback. `cache.lua` reads it the same way.
local cdef = ffi.cdef
local C = ffi.C
pcall(cdef, [[int getpid(void);]])
local PID
do
	local ok, value = pcall(function()
		-- The cdef above runs at load time, so the checker cannot see the declaration and the
		-- namespace read is raw cdata: this is where one C function becomes a typed value.
		local getpid = C.getpid
		---@cast getpid fun(): integer
		return tonumber(getpid())
	end)
	if ok and value then PID = value end
end

--- The process's resident set in KiB: what the machine has to keep, rather than what the collector
--- is tracking. `/proc` is the answer on Linux; `ps` is the fallback elsewhere.
local function processRss()
	local status = io.open("/proc/self/status", "rb")
	if status then
		for line in status:lines() do
			local text = assert(line)
			local kib = text:match("^VmRSS:%s*(%d+)%s*kB")
			if kib then
				status:close()
				return tonumber(kib)
			end
		end
		status:close()
	end
	if not PID then
		local stat = io.open("/proc/self/stat", "rb")
		if stat then
			local text = stat:read("*a")
			stat:close()
			PID = tonumber(text and text:match("^(%d+)"))
		end
	end
	if not PID then return nil end
	local pipe = io.popen(string.format("ps -o rss= -p %d 2>/dev/null", PID))
	if not pipe then return nil end
	local text = pipe:read("*a")
	pipe:close()
	return tonumber(text and text:match("%d+"))
end

--- The heap in KiB, with everything unreachable collected first.
---@return number kib
local function heap()
	collectgarbage("collect")
	return collectgarbage("count")
end

---@param label string
---@param was number
---@param wasRss number?
---@return number heap
---@return number? rss
local function stage(label, was, wasRss)
	collectgarbage("collect")
	local now = collectgarbage("count")
	local rss = processRss()
	local delta = rss and wasRss and (rss - wasRss) / 1024 or nil
	print(string.format("%-22s %7.2f MiB  rss %s", label, (now - was) / 1024,
		delta and string.format("%7.2f MiB", delta) or "     n/a"))
	return now, rss
end

--- What dropping something frees, which is what it was holding.
---@param label string
---@param drop fun()
local function cost(label, drop)
	local was, wasRss = heap(), processRss()
	drop()
	collectgarbage("collect")
	local now, rss = collectgarbage("count"), processRss()
	local delta = rss and wasRss and (wasRss - rss) / 1024 or nil
	print(string.format("%-22s %7.2f MiB  rss %s", label, (was - now) / 1024,
		delta and string.format("%7.2f MiB", delta) or "     n/a"))
end

---@param path string
local function exists(path)
	local handle = io.open(path, "rb")
	if handle then handle:close() end
	return handle ~= nil
end

local startHeap = heap()
local startRss = processRss()
local source = assert(read(PATH), "cannot read " .. PATH)
print(string.format("%s: %d lines, %.2f MiB of text",
	PATH:gsub(".*/", ""), select(2, source:gsub("\n", "\n")), #source / 1048576))
print(string.format("%-22s %7.2f MiB  rss %s", "start", startHeap / 1024,
	startRss and string.format("%7.2f MiB", startRss / 1024) or "     n/a"))

local tokens = lexer.tokenize(source)
local afterLex, rssLex = stage("lex", startHeap, startRss)
print(string.format("%-22s %7d", "  tokens", tokens.count))

-- The parser scans the source itself, so this stage includes a second pass of the lexer.
local parsed = parser.new(source):parse()
local afterParse, rssParse = stage("parse", afterLex, rssLex)
print(string.format("%-22s %7d", "  nodes", parsed:nodeCount()))

local PRELUDE = analyzer.prelude(require("lye-defs"))
local afterPrelude, rssPrelude = stage("definitions", afterParse, rssParse)

local names = analyzer.analyze(source, PRELUDE)
stage("analyse", afterPrelude, rssPrelude)
print(string.format("%-22s %7d variables, %d diagnostics", "  ", #names.variables, #names.diagnostics))

-- The workspace index: an entry for this root and this code version is a load; building one is a
-- scan, a read, a comment parse and a declaration collection per file. The stage uses
-- `lye-lsp.index` when it is there, and says so when it is not — the module is the lane's own, and
-- a benchmark that guessed at its methods would measure the guess.
local indexFile = ROOT .. "/packages/lye-lsp/src/index.lua"
local hasIndex, rawIndex = pcall(require, "lye-lsp.index")
-- The entry's file work moved into `lye-lsp.index.lifecycle` when the index was split; the
-- class table no longer carries `load` and `save` as its own fields.
local hasLifecycle, lifecycle = pcall(require, "lye-lsp.index.lifecycle")
if not exists(indexFile) then
	print(string.format("%-22s %s", "index load",
		"skipped (packages/lye-lsp/src/index.lua is absent; A2 has not landed)"))
	print(string.format("%-22s %s", "index build", "skipped (same)"))
elseif not hasIndex or type(rawIndex) ~= "table" then
	print(string.format("%-22s %s", "index load", "skipped (lye-lsp.index did not load: " .. tostring(rawIndex) .. ")"))
	print(string.format("%-22s %s", "index build", "skipped (same)"))
elseif not hasLifecycle or type(lifecycle) ~= "table" then
	print(string.format("%-22s %s", "index load",
		"skipped (lye-lsp.index.lifecycle did not load: " .. tostring(lifecycle) .. ")"))
	print(string.format("%-22s %s", "index build", "skipped (same)"))
else
	---@type lye.lsp.Index
	local IndexClass = rawIndex
	local okNew, rawNew = pcall(IndexClass.new, {
		log = function(message) print(string.format("%-22s %s", "  index", message)) end,
	})
	if not okNew or type(rawNew) ~= "table" then
		print(string.format("%-22s %s", "index load", "skipped (Index.new failed: " .. tostring(rawNew) .. ")"))
		print(string.format("%-22s %s", "index build", "skipped (same)"))
	else
		---@type lye.lsp.Index
		local instance = rawNew
		local was, wasRss = heap(), processRss()
		local started = os.clock()
		local okLoad, rawLoaded = pcall(lifecycle.load, instance, ROOT)
		local loadMs = (os.clock() - started) * 1000
		if not okLoad then
			print(string.format("%-22s %s", "index load", "skipped (load failed: " .. tostring(rawLoaded) .. ")"))
		elseif type(rawLoaded) ~= "table" then
			print(string.format("%-22s %s", "index load",
				"miss (no usable entry for this root and version; the build below is what a first run pays)"))
		else
			---@type lye.lsp.IndexEntry
			local loaded = rawLoaded
			local files = 0
			for _ in pairs(loaded.files or {}) do files = files + 1 end
			local afterLoad = stage("index load", was, wasRss)
			print(string.format("%-22s %7.1f ms, %d files, %.2f MiB held", "  ", loadMs, files,
				(afterLoad - was) / 1024))
		end

		local buildWas, buildRss = heap(), processRss()
		local buildStarted = os.clock()
		local okBuild, rawBuilt = pcall(instance.build, instance, ROOT)
		local buildMs = (os.clock() - buildStarted) * 1000
		if not okBuild or type(rawBuilt) ~= "table" then
			print(string.format("%-22s %s", "index build", "skipped (build failed: " .. tostring(rawBuilt) .. ")"))
		else
			---@type lye.lsp.IndexEntry
			local built = rawBuilt
			local afterBuild = stage("index build", buildWas, buildRss)
			local files = 0
			for _ in pairs(built.files or {}) do files = files + 1 end
			print(string.format("%-22s %7.1f ms, %d files, %.2f MiB held", "  ", buildMs, files,
				(afterBuild - buildWas) / 1024))
			if os.getenv("INDEX_SAVE") == "1" then
				local okSaved, saved = pcall(lifecycle.save, instance, built)
				print(string.format("%-22s %s", "  index saved", okSaved and saved and "yes" or "no"))
			end
		end
		cost("  index dropped", function()
			rawNew = nil
		end)
	end
end

-- The analyses an editor keeps open. The budget in the plan is a byte estimate — 96 bytes of
-- analysis for each byte of source, four documents — so both the measured hold and the estimate
-- are reported against it.
local MAX_ANALYSIS_BYTES = tonumber(os.getenv("MAX_ANALYSIS_BYTES")) or 32 * 1024 * 1024
local MAX_ANALYSIS_COUNT = tonumber(os.getenv("MAX_ANALYSIS_COUNT")) or 4
do
	local was, wasRss = heap(), processRss()
	local held = {}
	for index = 1, MAX_ANALYSIS_COUNT do held[index] = analyzer.analyze(source, PRELUDE) end
	local afterCache = stage("analysis cache", was, wasRss)
	local bytes = (afterCache - was) * 1024
	local estimate = #source * 96 * MAX_ANALYSIS_COUNT
	print(string.format("%-22s %7.2f MiB held, %.2f MiB estimated (#source*96*%d), cap %.1f MiB: %s",
		"  ", bytes / 1048576, estimate / 1048576, MAX_ANALYSIS_COUNT, MAX_ANALYSIS_BYTES / 1048576,
		bytes <= MAX_ANALYSIS_BYTES and "within budget" or "OVER BUDGET"))
	cost("  analyses dropped", function() held = nil end)
end

-- The module cache: what a required file's export type costs to work out and to keep serialized.
-- `isModuleOnly` is the path `require` takes, and the bytes are what the cache would persist.
local MODULE = os.getenv("MODULE_FILE") or ROOT .. "/packages/lye-doc/src/serial.lua"
do
	local text = read(MODULE)
	if not text then
		print(string.format("%-22s %s", "module cache", "skipped (no module file: " .. MODULE .. ")"))
	else
		local was, wasRss = heap(), processRss()
		local started = os.clock()
		local module = analyzer.analyze(text, PRELUDE, nil, nil, nil, nil, true)
		local moduleMs = (os.clock() - started) * 1000
		local afterModule = stage("module cache", was, wasRss)
		if module.module == nil then
			print(string.format("%-22s %s", "  ", "skipped (the file exports no type)"))
		else
			local bytes = serial.write(module.module)
			local roundTrip = bytes and serial.read(bytes)
			print(string.format("%-22s %7.1f ms, export %.1f KiB, round-trip %s, %.2f MiB held", "  ",
				moduleMs, bytes and #bytes / 1024 or 0, roundTrip and "ok" or "failed",
				(afterModule - was) / 1024))
		end
		cost("  module dropped", function() module = nil end)
	end
end

-- What the tree holds, measured as the arena it is. A tree is columns of C values, not one Lua
-- table per node, so the number worth reporting is the FFI bytes it occupies; the collector's
-- count does not see those at all, and the resident set only sees them once they are touched.
-- Done last, since dropping it releases the arena.
---@param tree lye.Tree
local function arenaBytes(tree)
	return ffi.sizeof(tree.columns) + ffi.sizeof(tree.values) + ffi.sizeof(tree.ids)
		+ ffi.sizeof(tree.sliceHeads) + ffi.sizeof(tree.sliceLengths)
		+ ffi.sizeof(tree.kindNodes) + ffi.sizeof(tree.statements)
		+ ffi.sizeof(tree.spans) + ffi.sizeof(tree.inlines) + ffi.sizeof(tree.elseIfs)
		+ ffi.sizeof(tree.fields) + ffi.sizeof(tree.mapEntries)
		+ ffi.sizeof(tree.declarations) + ffi.sizeof(tree.scopes)
end
local nodes = parsed:nodeCount()
local arena = arenaBytes(parsed) + parsed.stringCount * 24
print(string.format("%-22s %7d", "  nodes", nodes))
print(string.format("%-22s %7d names, %d declarations, %d scopes", "  ", parsed.stringCount,
	parsed:declarationCount(), parsed:scopeCount()))
print(string.format("%-22s %7.2f MiB, %7.0f bytes each", "  arena", arena / 1048576,
	nodes > 0 and arena / nodes or 0))
cost("  tree dropped", function() parsed = nil end)

local total, totalRss = heap(), processRss()
print(string.format("%-22s %7.2f MiB  rss %s", "total", total / 1024,
	totalRss and string.format("%7.2f MiB", totalRss / 1024) or "     n/a"))
-- LuaJIT's collector reports bytes held, not how many times it ran: there is no counter to read.
print(string.format("%-22s %s", "gc collections", "unavailable (LuaJIT exposes no collection counter)"))
