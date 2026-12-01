--[[
	One analysed file becomes a record: every section is produced, the position answers are real,
	and the record reads back through the store. Then the indexer freezes a small workspace and
	reuses what it wrote.
]]

local test = require("lde-test")
local fs = require("fs")
local files = require("lye-lsp.store.files")
local facts = require("lye-lsp.store.facts")
local indexer = require("lye-lsp.store.indexer")
local records = require("lye-lsp.language.records")

local TESTS_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")
local SCRATCH = require("tests.scratch")(assert(TESTS_DIR:match("^(.*)/tests$")))
local ROOT = SCRATCH .. "/facts-" .. tostring(os.time()) .. "-" .. tostring(math.random(1, 1e9))

local MAIN = ROOT .. "/main.lua"
local DEP = ROOT .. "/dep.lua"
local SOURCE = [[
---@class Thing
---@field value number
local Thing = {}

---@param value number
---@return Thing
function Thing.new(value)
	local self = setmetatable({}, { __index = Thing })
	self.value = value
	return self
end

local other = require("dep")
return Thing.new(other)
]]
local DEP_SOURCE = "return 2\n"

fs.rmdir(ROOT)
fs.mkdirAll(ROOT)
assert(fs.write(MAIN, SOURCE))
assert(fs.write(DEP, DEP_SOURCE))

---@param path string
---@param text string
local function readBack(path, text)
	local store = assert(files.open(ROOT))
	local record = assert(store:readText(path, text))
	return record
end

test.it("produces every section for one analysed file", function()
	local session = facts.open(ROOT)
	local _, uri, analysis = session:analyze(MAIN)
	test.truthy(uri)
	test.truthy(analysis)
	local entry, err = facts.writeFile(ROOT, MAIN, session)
	test.truthy(entry, err)
	local store = assert(files.open(ROOT))
	store:merge({ [MAIN] = assert(entry) })
	local record = readBack(MAIN, SOURCE)
	for _, kind in ipairs({ "diagnostics", "tokens", "occurrences", "symbols", "facts", "folding" }) do
		test.truthy(record:section(kind) ~= nil, "the record holds " .. kind)
	end
	test.truthy(#(record:section("tokens") --[[@as string ]]) > 0, "tokens are packed bytes")
	test.truthy(#(record:section("occurrences") --[[@as string ]]) > 0, "occurrences are packed")
	local section = record:section("facts")
	--[[@as { spans: string, strings: string[], locations: table<integer, unknown>, signatures: table<integer, unknown>, classes: table<integer, unknown>, inlay: table<integer, unknown> } ]]
	test.truthy(type(section) == "table")
	test.truthy(#section.spans > 0, "position answers are stored")
	local spans = assert(records.spans(section.spans))
	test.truthy(spans.count > 0)
	local foundHover
	for index = 1, spans.count do
		local span = assert(spans:span(index))
		if span.hover ~= 0 then
			foundHover = records.hover(section, span.hover)
			break
		end
	end
	test.truthy(foundHover, "a name carries its hover")
	test.truthy(#section.locations > 0, "a definition is stored")
	test.truthy(type(section.classes) == "table" and #section.classes >= 1, "the class is listed")
	test.truthy(#section.signatures > 0, "a call region is stored")
	test.truthy(#(record:section("symbols") --[[@as table<integer, unknown> ]]) > 0, "the outline is stored")
	test.truthy(#(record:section("folding") --[[@as table<integer, unknown> ]]) > 0, "a folding range is stored")
	session:release(uri)
end)

test.it("freezes a workspace and reuses the records", function()
	indexer.reset()
	local session = facts.open(ROOT)
	test.equal(indexer.start(session.lye, ROOT), true, "the first start has work")
	local deadline = os.time() + 60
	while indexer.active() and os.time() < deadline do indexer.idle() end
	test.equal(indexer.active(), false, "the index finished")
	local store = assert(files.open(ROOT))
	test.equal(store:read(MAIN) ~= nil, true)
	test.equal(store:read(DEP) ~= nil, true)
	test.equal(store:manifest()[MAIN].deps[1] ~= nil, true)
	test.equal(indexer.start(session.lye, ROOT), false, "a second start reuses every record")
	indexer.reset()
	session:release("file://" .. MAIN)
end)
