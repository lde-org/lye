require("lye-lexer.testing.setup")
local test = require("lde-test")
local DocumentStore = require("lye-framework.document")
local position = require("lye-framework.position")
---@param index lye.framework.LineIndex
---@param rebuilt lye.framework.LineIndex
local function sameIndex(index, rebuilt)
	test.equal(index.length, rebuilt.length, "same text length")
	test.equal(#index.starts, #rebuilt.starts, "same line count")
	for line = 1, #rebuilt.starts do
		test.equal(index.starts[line], rebuilt.starts[line], "line " .. line .. " starts")
	end
	local wide, rebuiltWide = index.wide or {}, rebuilt.wide or {}
	for line in pairs(wide) do test.truthy(rebuiltWide[line], "line " .. line .. " stays wide") end
	for line in pairs(rebuiltWide) do test.truthy(wide[line], "line " .. line .. " is wide") end
end
---@param text string
---@param from integer
---@param to integer
---@param inserted string
---@return lye.framework.Document
---@return lye.framework.LineIndex before
local function apply(text, from, to, inserted)
	local store = DocumentStore.new()
	local document = store:open("file:///doc-" .. tostring(from) .. ".lua", text, 1)
	local before = document.lineIndex
	local index = document.lineIndex
	local startLine, startCharacter = position.toPosition(text, index, from, "utf-8")
	local endLine, endCharacter = position.toPosition(text, index, to, "utf-8")
	store:change(document.uri, 2, {
		{
			range = {
				start = { line = startLine, character = startCharacter },
				["end"] = { line = endLine, character = endCharacter }
			},
			text = inserted
		}
	}, "utf-8")
	local expected = position.buildLineIndex(document.text)
	sameIndex(document.lineIndex, expected)
	return document, before
end
test.it("moves later line starts by a same-line insert without going stale", function()
	local text = "first\nsecond\nthird\n"
	local at = assert(text:find("second", 1, true))
	local document, before = apply(text, at, at, "x")
	test.equal(document.text, "first\nxsecond\nthird\n")
	test.equal(document.lineIndex ~= before, true, "the index is a new table")
end)
test.it("re-reads the index when an edit meets a CRLF pair", function()
	local text = "a\r\nb"
	local document = apply(text, 3, 3, "x")
	test.equal(document.text, "ax\r\nb")
end)
