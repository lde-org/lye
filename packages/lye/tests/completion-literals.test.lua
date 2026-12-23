require("lye-lexer.testing.setup")
local test = require("lde-test")
local harness = require("tests.harness")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local SCRATCH = require("tests.scratch")(assert(TESTS_DIR:match("^(.*)/tests$")))

local PRELUDE = [[
---@alias Mode "foo" | "bar" | "qux"
---@class Options
---@field mode Mode
---@param count number
---@param mode Mode?
local function pick(count, mode) end
---@param mode "foo" | "bar" | "qux"
local function only(mode) end
---@param level 1 | 2
local function level(level) end
---@param options Options
local function configure(options) end
---@param callback fun()|Mode
local function run(callback) end
---@param text "say \"hi\""
local function speak(text) end
---@param kind "a"
---@param value "a1"
---@overload fun(kind: "b", value: "b1")
local function pair(kind, value) end
local t = {}
---@param mode Mode
function t.field(mode) end
---@param mode Mode
function t:method(mode) end
]]

local session = harness.session(SCRATCH .. "/completion-literals")
session.initialize({ rootUri = "file://" .. session.root, capabilities = {} })
local opened = 0

--- The literal items offered at the `|` of `code`, and the text choosing the first one leaves on
--- that line.
---@param code string
---@param trigger string?
---@return string labels
---@return string applied
---@return integer total
local function complete(code, trigger)
	opened = opened + 1
	local at = assert(code:find("|", 1, true), "no cursor in " .. code)
	local before, after = code:sub(1, at - 1), code:sub(at + 1)
	local uri = session.uri("case" .. opened .. ".lua")
	session.open(uri, PRELUDE .. before .. after)
	local _, line = (PRELUDE .. before):gsub("\n", "")
	local head = before:match("[^\n]*$") or ""
	local lineText = head .. (after:match("^[^\n]*") or "")
	local result = session.request("textDocument/completion", {
		textDocument = { uri = uri },
		position = { line = line, character = #head },
		context = { triggerKind = trigger and 2 or 1, triggerCharacter = trigger },
	})
	local items = assert(result and result.items) --[[@as lye.lsp.Item[] ]]
	---@type string[]
	local labels = {}
	local applied = ""
	for _, item in ipairs(items) do
		if item.kind == 20 then
			labels[#labels + 1] = item.label
			if #labels == 1 then
				local edit = assert(item.textEdit)
				applied = lineText:sub(1, edit.range.start.character) .. edit.newText
					.. lineText:sub(edit.range["end"].character + 1)
			end
		end
	end
	return table.concat(labels, " "), applied, #items
end

local QUOTED = '"bar" "foo" "qux"'

---@type string[][]
local OFFERED = {
	{ "an empty argument", "only(|)", QUOTED, 'only("bar")' },
	{ "an unclosed call", "only(|", QUOTED, 'only("bar"' },
	{ "a later argument through an optional alias", "pick(1, |)", QUOTED, 'pick(1, "bar")' },
	{ "a later argument of an unclosed call", "pick(1,|\nlocal after = 1", QUOTED, 'pick(1,"bar"' },
	{ "an argument after a call", "pick(tonumber(1),|)", QUOTED, 'pick(tonumber(1),"bar")' },
	{ "a half-written name", "only(fo|)", QUOTED, 'only("bar")' },
	{ "an empty string", 'only("|")', "bar foo qux", 'only("bar")' },
	{ "a single-quoted string", "only('f|o')", "bar foo qux", "only('bar')" },
	{ "a string argument without parentheses", 'only"|"', "bar foo qux", 'only"bar"' },
	{ "a string opened at the end of the file", 'only("|', "bar foo qux", 'only("bar"' },
	{ "a string opened above other strings", 'only("|\nprint("x")', "bar foo qux", 'only("bar"' },
	{ "a function field", "t.field(|)", QUOTED, 't.field("bar")' },
	{ "a string given to a function field", 't.field("|")', "bar foo qux", 't.field("bar")' },
	{ "a method", "t:method(|)", QUOTED, 't:method("bar")' },
	{ "a string given to a method", 't:method("|")', "bar foo qux", 't:method("bar")' },
	{ "a field of a table argument", 'configure({ mode = "|" })', "bar foo qux", 'configure({ mode = "bar" })' },
	{ "numbers", "level(|)", "1 2", "level(1)" },
	{ "a value holding quotes", "speak(|)", [["say \"hi\""]], [[speak("say \"hi\"")]] },
	{ "the overload the arguments select", 'pair("b", "|")', "b1", 'pair("b", "b1")' },
}
for _, case in ipairs(OFFERED) do
	local name, code, expected, chosen = assert(case[1]), assert(case[2]), case[3], case[4]
	test.it("offers the union members for " .. name, function()
		local labels, applied = complete(code)
		test.equal(labels, expected, code)
		test.equal(applied, chosen, code)
	end)
end

---@type string[]
local REFUSED = {
	"only|(1)", 'only("foo")|', 'only("foo"|)', "run(function() | end)", "run(function(|) end)",
	"run(function() local a,| end)", "only({ 1, | })", "only(1 + |)", "only(-- (|\n)",
	'print("only(|")', "pick(|, nil)", "local a = (|)",
}
for _, code in ipairs(REFUSED) do
	---@cast code string
	test.it("offers no union members at " .. code:gsub("\n", " "), function()
		local labels = complete(code)
		test.equal(labels, "")
	end)
end

test.it("keeps the visible names beside the members of an argument", function()
	local _, _, total = complete("only(|)")
	test.greater(total, 3)
end)

test.it("opens a list of only the members when a parenthesis or comma is typed", function()
	local labels, _, total = complete("pick(1,|)", ",")
	test.equal(labels, QUOTED)
	test.equal(total, 3)
end)

test.it("opens no list for a parenthesis or comma without members to offer", function()
	local _, _, total = complete("print(|)", "(")
	test.equal(total, 0)
end)
