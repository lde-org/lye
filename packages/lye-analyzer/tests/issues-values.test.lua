--[[
	Section 4 (multiple values), the section 6 rows about keys, arrays, globals and recursion, and
	the names `assert`/`select` are only builtins where nothing local shadows them.

	The assertions compare the message or the inferred type a reader would see, not an internal
	table. The analyzer's unused-local and undefined-global hints are filtered out, as the other
	solver tests do, because every snippet is a fragment rather than a module.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/issues-values.lua"
local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@class tablelib\n",
		"---@field insert fun<T>(list: T[], value: T)\n",
		"table = {}\n",
		"---@class stringlib\n",
		"---@field upper fun(s: string): string\n",
		"string = {}\n",
		"function select(index: integer|\"#\", ...: any): any end\n",
		"function assert(v: any, message?: any, ...: any): any end\n",
		"---@return fun(table: V[], i?: integer):integer, V\n",
		"---@return T\n",
		"---@return integer i\n",
		"function ipairs<T: table, V>(t: T) end\n",
		"---@return fun(table: table<K, V>, index?: K):K, V\n",
		"---@return T\n",
		"function pairs<T: table, K, V>(t: T) end\n",
	}, ""),
})

---@param source string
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
---@param name string
---@return string? type
local function typeOf(result, name)
	---@type lye.analyzer.Variable?
	local found
	for _, variable in ipairs(result.variables) do
		if variable.name == name then found = variable end
	end
	return found and types.display(lye.typeAt(result, found, #result.parser.source))
end

---@param result lye.analyzer.Result
local function messages(result)
	local list = {}
	for _, entry in ipairs(result.diagnostics) do list[#list + 1] = entry.message end
	return table.concat(list, "\n")
end

test.it("forwards every value a return list gives, and cuts parentheses to one", function()
	local result = analyze([[
local function two() return 1, "a" end

local function fwd() return two() end
local x1, x2 = fwd()

local function fwd2() return 0, two() end
local y1, y2, y3 = fwd2()

local function vr(...) return ... end
local v1, v2 = vr(1, "a")

local whole = { two() }
local second = select(2, two())
local p1, p2 = (two())
]])
	test.equal(typeOf(result, "x1"), "1")
	test.equal(typeOf(result, "x2"), "\"a\"")
	test.equal(typeOf(result, "y2"), "1")
	test.equal(typeOf(result, "y3"), "\"a\"")
	test.equal(typeOf(result, "v1"), "any")
	test.equal(typeOf(result, "v2"), "any")
	-- Elements are widened the way an unannotated local is, so the two results are two families.
	test.equal(typeOf(result, "whole"), "(number|string)[]")
	test.equal(typeOf(result, "second"), "\"a\"")
	test.equal(typeOf(result, "p1"), "1")
	test.equal(typeOf(result, "p2"), "nil")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads select from the value list it indexes, more than once", function()
	local result = analyze([[
local function find() return 1, "x", true end
local function pick() return select(2, find()) end
local q1, q2 = pick()
local direct = select(3, find())
]])
	test.equal(typeOf(result, "q1"), "\"x\"")
	test.equal(typeOf(result, "q2"), "true")
	test.equal(typeOf(result, "direct"), "true")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("expands the last argument into the parameters it feeds", function()
	local result = analyze([[
local function two() return 1, "a" end
local function take(a, b) return b end
local passed = take(two())
]])
	test.equal(typeOf(result, "passed"), "string")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("adds nil to a return that can run off the end", function()
	local result = analyze([[
local function maybe(x)
	if x then return 1 end
end
local optional = maybe(true)

local function looped()
	for i = 1, 2 do return i end
end
local fromLoop = looped()

local function both(x)
	if x then return 1 else return 2 end
end
local total = both(true)
]])
	test.equal(typeOf(result, "optional"), "1?")
	test.equal(typeOf(result, "fromLoop"), "number?")
	test.equal(typeOf(result, "total"), "1|2")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a string key in brackets as the named field", function()
	local result = analyze([[
local m = { 1, "a", x = 2 }
local named = m["x"]
local indexed = m[1]
]])
	test.equal(typeOf(result, "named"), "number")
	test.equal(typeOf(result, "indexed"), "number|string")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps a map a map when string and integer keys are written", function()
	local result = analyze([[
local map = {}
map["a"] = 1
map[1] = "s"
local held = map
for pairKey in pairs(map) do
end
for _, pairValue in pairs(map) do
end
]])
	test.equal(typeOf(result, "held"), "table<string, number|string>")
	test.equal(typeOf(result, "pairKey"), "string")
	test.equal(typeOf(result, "pairValue"), "number|string")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("widens an array's elements, including writes and table.insert", function()
	local result = analyze([[
local arr = { 1, 2, 3 }
local list = { 1, 2 }
list[#list + 1] = "s"
local appended = list
local inserted = { 1, 2 }
table.insert(inserted, true)
local grown = inserted
]])
	test.equal(typeOf(result, "arr"), "number[]")
	test.equal(typeOf(result, "appended"), "(number|string)[]")
	test.equal(typeOf(result, "grown"), "(boolean|number)[]")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("types an assigned global", function()
	local result = analyze([[
G = 5
local read = G
]])
	test.equal(typeOf(result, "read"), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("resolves a recursive local function's return", function()
	local result = analyze([[
local function rec(n)
	if n <= 1 then return 1 end
	return n * rec(n - 1)
end
local value = rec(5)
]])
	test.equal(typeOf(result, "rec"), "fn(number) -> number")
	test.equal(typeOf(result, "value"), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("does not read a local assert or select as the builtin", function()
	local result = analyze([[
local function assert(x) return 5 end
local value = assert("s")

local function select(...) return 1 end
local picked = select(2, "x")
]])
	test.equal(typeOf(result, "value"), "5")
	test.equal(typeOf(result, "picked"), "1")
	test.equal(#result.diagnostics, 0, messages(result))
end)
