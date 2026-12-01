--[[
	Regression tests for ISSUES.md section 1.4: a string literal expression is the string it
	spells, the way a number literal is its number, and `string` no longer fits a literal.

	Every assertion is the message or the type a reader sees.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/issues-literals.lua"
local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@class stringlib\n",
		"---@field gsub fun(s: string|number, pattern: string|number, ",
		"repl: string|number|fun(...: string|number): string|number|false|nil, n?: integer): string, integer\n",
		"---@field upper fun(s: string): string\n",
		"string = {}\n",
		"function select(index: integer|\"#\", ...: any): any end\n",
		"function ipairs<T: table, V>(t: T) end\n",
		"function pairs<T: table, K, V>(t: T) end\n",
		"function tostring(v: any): string end\n",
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

test.it("refuses a string where a literal union is the promise", function()
	-- `string` says any of them is possible; `"r"|"w"` says only those two are.
	local result = analyze([[
---@alias Mode "r"|"w"
---@param m Mode
local function open(m) end

---@param s string
local function wrap(s)
	open(s)
	---@type Mode
	local m = s
	return m
end

---@type Mode
local m3 = "w"
m3 = "q"
]])
	local report = messages(result)
	test.truthy(report:find("open expects", 1, true), report)
	test.truthy(report:find("m is declared as \"r\"|\"w\" but is assigned string", 1, true), report)
	test.truthy(report:find("m3 is declared as \"r\"|\"w\" but is assigned \"q\"", 1, true), report)
	test.equal(#result.diagnostics, 3, report)
end)

test.it("accepts the literal the union names, written or stored", function()
	local result = analyze([[
---@alias Mode "r"|"w"
---@param m Mode
local function open(m) end

open("w")
---@type Mode
local m: Mode = "r"
local written = "w"
open(written)
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps one literal on a name that is written once and widens on a write", function()
	local result = analyze("local one = \"x\"\nlocal two = \"x\"\ntwo = \"y\"\n")
	test.equal(typeOf(result, "one"), "\"x\"", "one value, so the value is the type")
	test.equal(typeOf(result, "two"), "string", "a name written again is any string")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("pairs a number and a string the same way", function()
	local result = analyze("local a, b = 1, \"two\"\n")
	test.equal(typeOf(result, "a"), "1")
	test.equal(typeOf(result, "b"), "\"two\"", "both keep their initializer's value")
end)

test.it("widens array elements and call-site parameters, keeping a table field's value", function()
	local result = analyze([[
local list = { "a", "b" }
local tagged = { kind = "open" }
---@param value string
local function use(value) end
use("x")
]])
	test.equal(typeOf(result, "list"), "string[]", "an element is any string")
	test.equal(typeOf(result, "tagged"), "{ kind: string }", "an inferred field is the family it belongs to")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("still narrows a discriminant and is exhausted by it", function()
	local result = analyze([[
---@alias Mode "a"|"b"

---@param m Mode
local function read(m)
	if m == "a" then
		return 1
	elseif m == "b" then
		return 2
	else
		local z = m
		return z
	end
end
]])
	test.equal(#result.diagnostics, 0, messages(result))
	local z
	for _, variable in ipairs(result.variables) do
		if variable.name == "z" then z = variable end
	end
	test.truthy(z, "the last branch is reachable")
	test.equal(types.display(lye.typeAt(result, z --[[@as lye.analyzer.Variable]], #result.parser.source)),
		"never")
end)

test.it("narrows a plain string by a comparison without emptying it", function()
	local result = analyze([[
---@param s string
local function check(s)
	if s == "x" then
		local inside = s
		return inside
	end
	if s == "a" or s == "b" then
		local either = s
		return either
	end
end
]])
	test.equal(typeOf(result, "inside"), "string", "a string may be that literal")
	test.equal(typeOf(result, "either"), "string", "an or-chain keeps the family too")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("binds a const generic to the literal argument", function()
	local result = analyze([[
---@generic A: string
---@param a A
---@return A
local function same(a) return a end
local held = same("x")
]])
	test.equal(typeOf(result, "held"), "\"x\"")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a select count and a string method on a literal", function()
	local result = analyze([[
local count = select("#", 1, 2)
local cut = ("a b"):gsub(" ", "-"):upper()
local first = ("abc")[1]
]])
	test.equal(typeOf(result, "count"), "number")
	test.equal(typeOf(result, "cut"), "string")
	test.equal(typeOf(result, "first"), "string")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("gives a table constructor with computed keys an index signature", function()
	-- `{ [KIND.union] = { SLOT.members }, ... }` is a map keyed by the key expressions, not an
	-- empty table: the constructor's index signature is the union of the keys and the union of the
	-- values. Reading it with `pairs` gives a key and a `number[]`, and `ipairs` walks that list.
	local result = analyze([[
local KIND = { fn = 24, class = 23, union = 14 }
local SLOT = { members = 1, args = 5, parents = 6 }
local KS = {
	[KIND.union] = { SLOT.members },
	[KIND.fn] = { SLOT.args },
	[KIND.class] = { SLOT.args, SLOT.parents },
}
local B = {}
for kind, slots in pairs(KS) do
	B[kind] = #slots
	for i, s in ipairs(slots) do B[kind * 8 + s] = i end
end
return B
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)
