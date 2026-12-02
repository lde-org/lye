--[[
	Two files must not change each other's diagnostics.

	An analysis is handed what the batch declares through `elsewhere`, and every analysis of a
	batch reads the same class handles. A write in one file that grows a class is that file's own
	inference, so it is learned while the file is analysed and put back at the end — another file
	then reads the declaration as written, whichever file the batch happened to analyse first.

	The assertions compare the diagnostics as a whole: the bug was that the same source reported
	different findings depending on an unrelated file in the batch and on the order.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local doc = require("lye-doc")

local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@generic T: table\n",
		"---@param object T\n",
		"---@param metatable? any\n",
		"---@return T\n",
		"function setmetatable(object, metatable) end\n",
	}, ""),
})

--- The analyzer with the unused-local hint dropped, taking what an analysis is given.
---@param source string
---@param elsewhere table<string, boolean|lye.Type>?
local function analyze(source, elsewhere)
	local result = lye.analyze(source, PRELUDE, elsewhere)
	local kept = {}
	for _, entry in ipairs(result.diagnostics) do
		if not entry.message:match("^unused local") then kept[#kept + 1] = entry end
	end
	result.diagnostics = kept
	return result
end

---@param result lye.analyzer.Result
local function messages(result)
	local list = {}
	for _, entry in ipairs(result.diagnostics) do list[#list + 1] = entry.message end
	return table.concat(list, "\n")
end

--- The declarations another file makes, as `elsewhere` holds them.
---@param sources string[]
local function declare(sources)
	local files = {}
	for index, source in ipairs(sources) do files[index] = doc.parse(source) end
	return doc.classes.declare(files)
end

local CLASS_C = table.concat({
	"local C = {}\n",
	"C.__index = C\n",
	"function C.new(x) return setmetatable({ x = x }, C) end\n",
	"function C:get() return self.x end\n",
	"print(C.new(1):get())\n",
}, "")

test.it("keeps a local table's methods away from a same-named class in another file", function()
	-- `local C = {}` here is a plain table. A `---@class C` in another file names a different
	-- value in a different scope, and the receiver of `function C:get` is this table, so the
	-- findings are the ones the file has on its own.
	local alone = analyze(CLASS_C)
	local withClass = analyze(CLASS_C, declare({ "---@class C\n---@field x number\n" }))
	test.equal(messages(withClass), messages(alone),
		"another file's class of the same spelling does not retype this table")
	test.truthy(#alone.diagnostics > 0, "the read the local table cannot answer is still reported")
end)

test.it("still resolves an annotation that names a class from another file", function()
	-- The receiver's own name is the only lookup this test removes from `elsewhere`. A written
	-- annotation is the other file's class on purpose, and its fields are the promise.
	local elsewhere = declare({ "---@class pkg.C\n---@field x number\n" })
	local good = analyze("---@param c pkg.C\nlocal function f(c) return c.x end\nreturn f\n", elsewhere)
	test.equal(#good.diagnostics, 0, "a declared field reads")
	local bad = analyze("---@param c pkg.C\nlocal function f(c) return c.nope end\nreturn f\n", elsewhere)
	test.equal(messages(bad), "`nope` is not a field of pkg.C", "a field it does not declare is refused")
end)

local INSTANCE = {
	"---@class beat.PageState\n",
	"---@class beat.PageInstance<S: beat.PageState = beat.PageState>\n",
	"---@field state S\n",
}

local READER = table.concat({
	"--- Some prose, then the annotation block in the order a formatter may leave it.\n",
	"---@return number\n",
	"---@param page beat.PageInstance\n",
	"local function view(page)\n",
	"\treturn page.state.step\n",
	"end\n",
	"return view\n",
}, "")

local WRITER = table.concat({
	"---@param page beat.PageInstance\n",
	"local function save(page)\n",
	"\tpage.state.tagEditId = 1\n",
	"\treturn page.state.tagEditId\n",
	"end\n",
	"return save\n",
}, "")

test.it("gives a class another file grows back the fields it had", function()
	-- `beat.PageState` declares no fields: it is the marker a page module's own state class
	-- extends, so a read of any field is left open. The writer below gives it one while it runs;
	-- if that stayed, the reader after it would see a class with a field and refuse `step`.
	local elsewhere = declare({ table.concat(INSTANCE) })
	local first = analyze(READER, elsewhere)
	local wrote = analyze(WRITER, elsewhere)
	test.equal(#wrote.diagnostics, 0, "the write is this file's inference")
	local second = analyze(READER, elsewhere)
	test.equal(messages(second), messages(first),
		"analysing another file first does not change the reader")
	test.equal(#first.diagnostics, 0, "the marker class leaves the read open")
end)

test.it("still refuses a field a declared class does not name, whatever ran before", function()
	local elsewhere = declare({ "---@class Strict\n---@field x number\n" })
	local reader = "---@param s Strict\nlocal function f(s) return s.nope end\nreturn f\n"
	local first = analyze(reader, elsewhere)
	test.equal(messages(first), "`nope` is not a field of Strict")
	analyze(WRITER, elsewhere)
	local second = analyze(reader, elsewhere)
	test.equal(messages(second), "`nope` is not a field of Strict",
		"the refusal does not depend on what ran in between")
end)
