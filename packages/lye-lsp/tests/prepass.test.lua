--[[
	The pre-pass a check runs before it analyses anything: every file is lowered, its annotations are
	read, its methods are scanned and its plugins are asked what it declares. That work is kept
	between runs by content, plugins and code version, so a warm run reads an entry instead of
	paying for it again.

	These drive `check.files` in this process for the counters — a fixture small enough to stay in
	one worker — except the plugin change, which has to be a process of its own: a plugin's hooks
	are loaded once per package and their digest is kept against that load.
]]

local test = require("lde-test")
local fs = require("fs")
local serial = require("lye-doc.serial")
local cache = require("lye-lsp.cache")
local check = require("lye-lsp.check")

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
local SCRATCH = require("tests.scratch")(PACKAGE_DIR)
local CACHE = SCRATCH .. "/prepass-entries"
local PLUGIN_CACHE = SCRATCH .. "/prepass-plugin-entries"
local ROOT = SCRATCH .. "/prepass-fixture"
local LOWERING_ROOT = SCRATCH .. "/prepass-lowering-fixture"

cache.setRoot(CACHE)

---@param path string
---@param content string
local function write(path, content)
	local dir = path:match("^(.*)/[^/]+$")
	fs.mkdirAll(dir)
	local handle = assert(io.open(path, "wb"))
	handle:write(content)
	handle:close()
end

--- A package the way lde lays one out, wiped first so a test starts from nothing. A test that
--- needs another package says so: the plugins of a package are loaded once per root, so two
--- fixtures at one path would share the spec list the first one loaded.
---@param files table<string, string> by relative path under the package
---@param root string?
local function fixture(files, root)
	root = root or ROOT
	---@cast root string
	fs.rmdir(root)
	fs.rmdir(CACHE)
	cache.setRoot(CACHE)
	write(root .. "/lde.json", '{ "name": "prepass-fixture", "version": "0.1.0" }\n')
	for relative, content in pairs(files) do
		---@cast relative string
		write(root .. "/" .. relative, content)
	end
end

--- What the pre-pass did in one call, apart from what earlier calls already counted.
local function documents()
	local stats = check.stats().documents
	return { parsed = stats.parsed, loaded = stats.loaded }
end

---@param before { parsed: integer, loaded: integer }
local function since(before)
	local now = documents()
	return { parsed = now.parsed - before.parsed, loaded = now.loaded - before.loaded }
end

---@param files table<string, string>
---@return string[]
local function pathsOf(files)
	local named = {}
	for relative in pairs(files) do
		---@cast relative string
		-- Only what a check is pointed at: the plugin file is Lua too, but it is read as a plugin
		-- rather than checked.
		if relative:sub(1, 4) == "src/" and relative:sub(-4) == ".lua" then
			named[#named + 1] = ROOT .. "/" .. relative
		end
	end
	table.sort(named)
	return named
end

--- Every entry a run kept findings in, by path, so two runs can be compared without their
--- printed output — which a module cannot intercept.
---@return { path: string, diagnostics: lye.DiagnosticEntry[] }[]
local function keptFindings()
	local found = {}
	for path in fs.scan(CACHE, "**/*.entry", {
		absolute = true, followSymlinks = false, ignore = function() return false end,
	}) do
		---@cast path string
		local body = cache.verified(fs.read(path) or "")
		local isOk, value = pcall(serial.read, body)
		if isOk and type(value) == "table" and type(value.diagnostics) == "table" then
			found[#found + 1] = { path = path, diagnostics = value.diagnostics }
		end
	end
	return found
end

---@param diagnostics lye.DiagnosticEntry[]
local function canonical(diagnostics)
	local parts = {}
	for _, entry in ipairs(diagnostics) do
		parts[#parts + 1] = table.concat({
			tostring(entry.start), tostring(entry.stop), tostring(entry.severity), tostring(entry.message),
		}, "\0")
	end
	return table.concat(parts, "\1")
end

--- The counters a check of these files reports, run in its own process so a plugin's hooks and
--- digest are loaded from the file as it is now. The answer is printed, then the counters.
local PROBE = SCRATCH .. "/prepass-probe.lua"

local function writeProbe()
	local handle = assert(io.open(PROBE, "wb"))
	handle:write(table.concat({
		'local check = require("lye-lsp.check")\n',
		"local paths = {}\n",
		"for index = 1, #arg do paths[#paths + 1] = arg[index] end\n",
		"local ok = check.files(paths)\n",
		"local stats = check.stats()\n",
		'print(string.format("PREP ok=%s parsed=%d loaded=%d analyses=%d",\n',
		"\ttostring(ok), stats.documents.parsed, stats.documents.loaded, stats.analyses))\n",
	}))
	handle:close()
end

---@param paths string[]
---@param cacheDir string
---@return table<string, string>
local function probe(paths, cacheDir)
	writeProbe()
	local named = {}
	for _, path in ipairs(paths) do named[#named + 1] = string.format("%q", path) end
	local command = string.format("cd %q && LYE_CACHE_DIR=%q LYE_WORKERS=1 lde run %q -- %s 2>&1",
		PACKAGE_DIR, cacheDir, PROBE, table.concat(named, " "))
	local pipe = assert(io.popen(command))
	local output = pipe:read("*a")
	pipe:close()
	local line = output:match("PREP ([^\n]+)")
	assert(line, "the probe should report what it did: " .. output)
	local counters = {}
	for key, value in line:gmatch("(%a+)=(%S+)") do counters[key] = value end
	counters.output = output
	return counters
end

test.it("a warm run loads every file's pre-pass instead of working it out", function()
	local files = {
		["src/one.lua"] = "---@class PrepassOne\n---@field x number\nreturn {}\n",
		["src/two.lua"] = "local value = 1\nreturn value\n",
	}
	fixture(files)
	local paths = pathsOf(files)

	local before = documents()
	test.equal(check.files(paths), true, "the first run checks the files")
	local cold = since(before)
	test.equal(cold.parsed, 2, "and works every file out")
	test.equal(cold.loaded, 0, "reading nothing back")

	local warmBefore = documents()
	test.equal(check.files(paths), true, "the second run checks them too")
	local warm = since(warmBefore)
	test.equal(warm.parsed, 0, "without parsing a file's annotations again")
	test.equal(warm.loaded, 2, "because every file's pre-pass came back")
end)

test.it("an edited file misses, and only it", function()
	local files = {
		["src/one.lua"] = "---@class PrepassEdited\n---@field x number\nreturn {}\n",
		["src/two.lua"] = "local value = 1\nreturn value\n",
	}
	fixture(files)
	local paths = pathsOf(files)
	check.files(paths)

	-- The same text, with one annotation changed: its file is a different input and the other is
	-- not, so only one of them is worked out again.
	write(ROOT .. "/src/one.lua",
		"---@class PrepassEdited\n---@field y string\nreturn {}\n")
	local before = documents()
	check.files(paths)
	local counters = since(before)
	test.equal(counters.parsed, 1, "the edited file is read again")
	test.equal(counters.loaded, 1, "and the unchanged one is not")
end)

test.it("a changed workspace plugin file misses every file it reads", function()
	local files = {
		["lye.json"] = '{ "plugins": ["./tools/hooks.lua"] }\n',
		["tools/hooks.lua"] = "return {}\n",
		["src/one.lua"] = "local value = 1\nreturn value\n",
		["src/two.lua"] = "return 2\n",
	}
	fixture(files)
	local paths = pathsOf(files)
	local cacheDir = PLUGIN_CACHE
	fs.rmdir(cacheDir)

	local first = probe(paths, cacheDir)
	test.equal(first.parsed, "2", "the first run works both files out: " .. first.output)

	local second = probe(paths, cacheDir)
	test.equal(second.parsed, "0", "an unchanged run reads both back: " .. second.output)
	test.equal(second.loaded, "2", "as pre-pass answers: " .. second.output)

	-- The plugin's text is part of every key the files it reads are kept under: a different hook
	-- table is a different answer even when the file it was asked about did not change.
	write(ROOT .. "/tools/hooks.lua", "-- one more line of the plugin\nreturn {}\n")
	local third = probe(paths, cacheDir)
	test.equal(third.parsed, "2", "the changed plugin makes both files miss: " .. third.output)
	test.equal(third.loaded, "0", "and nothing is read back: " .. third.output)

	-- The set of plugins is part of the key too: a file read with none of the workspace's is not
	-- the same file read with its hooks.
	write(ROOT .. "/lye.json", '{ "plugins": [] }\n')
	local fourth = probe(paths, cacheDir)
	test.equal(fourth.parsed, "2", "a different plugin set is a different key: " .. fourth.output)
end)

test.it("a lowered file's map is rebuilt from the entry, and its findings land where they were", function()
	local plugin = table.concat({
		"local toy = {}",
		"toy.extensions = { \"toy\" }",
		"function toy.lower(context)",
		"\tlocal edits = {}",
		"\tlocal at = 1",
		"\tfor line in (context.source .. \"\\n\"):gmatch(\"([^\\n]*)\\n\") do",
		"\t\tlocal name, kind = line:match(\"^let%s+([%a_][%w_]*)%s*:%s*([%a_][%w_]*)%s*=\")",
		"\t\tlocal equal = line:find(\"=\", 1, true)",
		"\t\tif name and equal then",
		"\t\t\tedits[#edits + 1] = {",
		"\t\t\t\tfrom = at, to = at + #line,",
		"\t\t\t\ttext = string.format(\"---@type %s\\nlocal %s =%s\", kind, name, line:sub(equal + 1)),",
		"\t\t\t}",
		"\t\tend",
		"\t\tat += #line + 1",
		"\tend",
		"\treturn edits",
		"end",
		"return toy",
	}, "\n")
	local files = {
		["lye.json"] = '{ "plugins": ["./tools/toy.lua", "!patterns", "!formats", "!ffi"] }\n',
		["tools/toy.lua"] = plugin,
		["src/one.toy"] = 'let holding: number = "not a number"\n',
	}
	fixture(files, LOWERING_ROOT)
	local toy = LOWERING_ROOT .. "/src/one.toy"

	local before = documents()
	test.equal(check.files({ toy }), false, "the lowering plugin makes the fault visible")
	local cold = since(before)
	test.equal(cold.parsed, 1, "the file's lowered text is worked out")

	local first = keptFindings()
	test.truthy(#first > 0, "the run kept findings for the file")
	local written = canonical(first[1].diagnostics)
	test.truthy(written:find("holding is declared as number", 1, true),
		"the fault is in what the entry holds: " .. written)
	-- The analysis entries go, so the next run has to analyse the lowered text again; the pre-pass
	-- entry stays, so the lowered text and its way back come from the cache.
	for _, entry in ipairs(first) do fs.delete(entry.path) end

	local warmBefore = documents()
	test.equal(check.files({ toy }), false, "the run still reports the fault")
	local warm = since(warmBefore)
	test.equal(warm.parsed, 0, "the annotations come from the pre-pass entry")
	test.equal(warm.loaded, 1, "which is the only answer read")

	local second = keptFindings()
	test.truthy(#second > 0, "and the analysis was kept again")
	test.equal(canonical(second[1].diagnostics), written,
		"with the finding carried back to the line it was written on")
end)

test.it("the pre-pass entries count toward the cache budget and are evicted", function()
	local dir = SCRATCH .. "/prepass-budget"
	fs.rmdir(dir)
	cache.setRoot(dir)
	cache.setEnabled(true)

	test.equal(cache.savePrepared("alpha = 1\n", "plugin-a", { value = "alpha" }), true)
	test.equal(cache.savePrepared("beta = 2\n", "plugin-b", { value = "beta" }), true)
	test.equal(cache.save("analysis", { value = "analysis" }), true)

	local entries = cache.entries()
	test.equal(#entries, 3, "the pre-pass entries are entries like any other")

	local swept = assert(cache.sweep(1), "a budget of one byte leaves nothing")
	test.equal(swept.removed, 3, "and the pre-pass entries are removed with the rest")
	test.equal(#cache.entries(), 0, "nothing is left behind")
	test.equal(cache.loadPrepared("alpha = 1\n", "plugin-a"), nil, "the pre-pass answer is gone")
end)

return true
