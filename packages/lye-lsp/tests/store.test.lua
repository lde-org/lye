--[[
	The frozen store: a record survives a write and reads back section by section, and a record is
	only current for the text it was built for.
]]

local test = require("lde-test")
local fs = require("fs")
local files = require("lye-lsp.store.files")

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
local SCRATCH = require("tests.scratch")(assert(TESTS_DIR:match("^(.*)/tests$")))
local ROOT = SCRATCH .. "/store-" .. tostring(os.time()) .. "-" .. tostring(math.random(1, 1e9))

fs.mkdirAll(ROOT)

---@param left unknown
---@param right unknown
---@param seen table<unknown, boolean>?
local function equal(left, right, seen)
	if left == right then return true end
	if type(left) ~= type(right) then return false end
	if type(left) ~= "table" then return false end
	seen = seen or {}
	if seen[left] then return true end
	seen[left] = true
	local held = left --[[@as table<unknown, unknown>]]
	local other = right --[[@as table<unknown, unknown>]]
	for key, value in pairs(held) do
		if not equal(value, other[key], seen) then return false end
	end
	for key in pairs(other) do
		if held[key] == nil then return false end
	end
	return true
end

---@param path string
---@param source string
local function writeSource(path, source)
	fs.mkdirAll(path:match("^(.*)/[^/]+$") or ".")
	assert(fs.write(path, source))
end

local SOURCE = "local x = 1\nreturn x\n"
local MAIN = ROOT .. "/main.lua"
local DEP = ROOT .. "/dep.lua"
writeSource(MAIN, SOURCE)
writeSource(DEP, "return 2\n")

local DIAGNOSTICS = {
	{
		range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 5 } },
		severity = 1, code = "syntax", source = "lye", message = "an example",
	},
}
local SYMBOLS = {
	{ name = "x", kind = 13, range = DIAGNOSTICS[1].range, selectionRange = DIAGNOSTICS[1].range },
}
local FOLDING = { { startLine = 0, endLine = 1, kind = "region" } }
local FACTS = {
	spans = string.rep("\0", 24),
	strings = { "hover markdown" },
	locations = { { uri = "file://" .. DEP, range = DIAGNOSTICS[1].range } },
	inlay = { { position = { line = 0, character = 1 }, label = ": number", kind = 1 } },
	signatures = { { start = 1, stop = 5, help = { signatures = {} } } },
	lenses = {},
	calls = {},
	nodes = string.rep("\0", 8),
	classes = { { name = "Thing", parent = nil, start = 1, stop = 3 } },
}
local TOKENS = "\1\0\0\0\2\0\0\0\3\0\0\0\4\0\0\0\5\0\0\0"
local OCCURRENCES = "\76\79\67\67\1\0\0\0\0\0\0\0\0\0\0\0"

	test.it("writes a record and reads every kind back", function()
		local store = assert(files.open(ROOT))
		local entry = assert(store:write(MAIN, SOURCE, {
			diagnostics = DIAGNOSTICS, tokens = TOKENS, occurrences = OCCURRENCES,
			symbols = SYMBOLS, facts = FACTS, folding = FOLDING,
			interface = "abc", deps = { DEP },
		}))
		test.equal(type(entry.key), "string")
		test.equal(#entry.key, 16)
		test.equal(entry.hash, require("rapidhash").hex(SOURCE))
		test.equal(entry.interface, "abc")
		test.equal(entry.deps[1], DEP)

		-- A second store reads the manifest rather than the writes this one holds.
		local again = assert(files.open(ROOT))
		test.truthy(again:manifest()[MAIN])
		local record = assert(again:read(MAIN))
		test.equal(record:section("tokens"), TOKENS)
		test.equal(record:section("occurrences"), OCCURRENCES)
		test.truthy(equal(record:section("diagnostics"), DIAGNOSTICS))
		test.truthy(equal(record:section("symbols"), SYMBOLS))
		test.truthy(equal(record:section("facts"), FACTS))
		test.truthy(equal(record:section("folding"), FOLDING))
		test.equal(record:section("missing"), nil)
	end)

	test.it("does not read a record for other text", function()
		local store = assert(files.open(ROOT))
		test.equal(store:read(MAIN) ~= nil, true)
		test.equal(store:readText(MAIN, "return 3\n"), nil)
		writeSource(MAIN, "return 3\n")
		test.equal(store:read(MAIN), nil)
		writeSource(MAIN, SOURCE)
		test.truthy(store:read(MAIN))
	end)

	test.it("names dependents and replaces a stale record", function()
		local store = assert(files.open(ROOT))
		writeSource(DEP, "return 4\n")
		local entry = assert(store:write(DEP, "return 4\n", {
			diagnostics = {}, tokens = TOKENS, occurrences = OCCURRENCES,
			symbols = {}, facts = FACTS, folding = {}, interface = "dep", deps = {},
		}))
		test.equal(#store:dependents(DEP), 1) -- main.lua requires it
		store:merge({ [ROOT .. "/other.lua"] = {
			key = "0000000000000000", hash = "0", interface = "", deps = { DEP },
		} })
		local dependents = store:dependents(DEP)
		test.equal(#dependents, 2)
		test.equal(dependents[1], MAIN)
		test.equal(dependents[2], ROOT .. "/other.lua")

		-- A new text is a new record, and the old key's file is dropped.
		local oldKey = store:manifest()[MAIN].key
		local oldPath = store.dir .. "/" .. oldKey:sub(1, 2) .. "/" .. oldKey
		writeSource(MAIN, "return 5\n")
		test.equal(store:read(MAIN), nil)
		local again = assert(store:write(MAIN, "return 5\n", {
			diagnostics = {}, tokens = TOKENS, occurrences = OCCURRENCES,
			symbols = {}, facts = FACTS, folding = {}, deps = {},
		}))
		test.equal(again.key ~= oldKey, true)
		test.equal(fs.exists(oldPath), false)
		test.truthy(store:read(MAIN))
		test.truthy(entry.key)
	end)

