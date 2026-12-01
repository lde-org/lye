--[[
	The Wonderland vetting run's false positives that this model owns.

	Each snippet is the standalone repro from the vetting report, kept to the shape that made the
	analyzer report it: an empty table a later write grows, a captured name a closure writes, a
	cast written after a multi-line constructor, and a class declared above the local that defines
	its value. The assertions are what a reader sees: the diagnostics the analyzer reports.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/wonderland-fp.lua"

--- The handful of standard names these snippets use, declared the way the definitions do: the
--- `assert` returns what it was given and proves the value is not false or nil.
local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@return T\n",
		"---@return v is -false|nil\n",
		"function assert<T>(v?: T) end\n",
		"function print(...: any) end\n",
	}, ""),
})

---@param source string
---@return lye.analyzer.Result
local function analyze(source)
	local result = lye.analyze(source, PRELUDE, nil, nil, nil, nil, nil, nil, nil, nil, { uri = URI })
	local kept = {}
	for _, entry in ipairs(result.diagnostics) do
		if (entry.severity or 1) <= 2
			and not entry.message:match("^unused local")
			and not entry.message:match("^undefined global") then
			kept[#kept + 1] = entry
		end
	end
	result.diagnostics = kept
	return result
end

---@param result lye.analyzer.Result
---@return string
local function messages(result)
	local list = {}
	for _, entry in ipairs(result.diagnostics) do list[#list + 1] = entry.message end
	return table.concat(list, "\n")
end

test.it("keeps an empty table assigned to a typed list field when a later append grows it", function()
	-- The append writes through `self.pending`, and the literal `{}` is the value the assignment
	-- wrote: it says nothing yet, so it meets the declared `{ string, number? }[]` however the
	-- element write below grows the literal's own type.
	local result = analyze([[
---@class Font
---@field pending { string, number? }[]
local Font = {}

function Font:release()
	self.pending = {}
	self.pending[#self.pending + 1] = { "a", 1 }
end

return Font
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a captured local after the closure is called as what the closure writes", function()
	-- `rows` is declared without a value and written inside `set`, which runs before the read.
	-- The read sees the union of the closure's write and the outer value, never a definite nil.
	local source = [=[
local rows

local function set()
	rows = {}
	rows[1] = "x"
end

set()
print(rows[1])
]=]
	local result = analyze(source)
	for _, entry in ipairs(result.diagnostics) do
		test.falsy(entry.message:find("this value is nil", 1, true), entry.message)
	end
	local at = assert(source:find("print(rows[1])", 1, true)) + #"print("
	local variable = lye.lookupAt(result, "rows", at)
	test.truthy(variable ~= nil)
	local held = variable and types.display(lye.typeAt(result, variable, at))
	test.truthy(held ~= nil and held:find("string[]", 1, true) ~= nil, held)
end)

test.it("applies a cast written after a multi-line constructor to that constructor", function()
	-- The `--[[@as N]]` follows the closing line of the parenthesized constructor, so the node
	-- it describes is the constructor and not the `local` statement that holds it.
	local result = analyze([=[
---@class D
---@field x number
---@class N
---@field d D
---@param n N
local function f(n) end
local n = ({
	d = { x = "no" },
}) --[[@as N]]
f(n)
]=])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("applies a cast written after a one-line parenthesized constructor", function()
	local result = analyze([=[
---@class D
---@field x number
---@class N
---@field d D
---@param n N
local function f(n) end
local n = ({ d = { x = "no" } }) --[[@as N]]
f(n)
]=])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("treats a class declared above its defining local as a definition", function()
	-- `---@class Sub: Base` above `local x = make()` names the class the local is built into;
	-- `x.clicks = 1` below completes it. The constructor's result is not a contract check.
	local result = analyze([[
---@class Base
---@field title string
---@return Base
local function make() return { title = "x" } end

---@class Sub: Base
---@field clicks number
local x = make()
x.clicks = 1
return x
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads an inline return annotation after the function header", function()
	-- `function P:getContext(w) ---@return Ctx?` is the annotation LuaLS reads. The body's own
	-- inferred return already agrees, and the `assert` narrows the absent case away.
	local result = analyze([[
---@class Ctx
---@field surface number?
---@class P
---@field contexts table<any, Ctx>
local P = {}
function P:getContext(w) ---@return Ctx?
	return self.contexts[w]
end
---@param e { name: "map" }
function P:event(e)
	local ctx = assert(self:getContext(e))
	if ctx.surface == nil then
		ctx.surface = 1
	end
end
return P
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)
