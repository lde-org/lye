--[[
	Regression tests for the solver defects in ISSUES.md sections 1, 6 and 7.3, seen through the
	analyzer: the messages and displayed types a user gets. The algebra itself is pinned in
	`packages/lye-doc/tests/issues-algebra.test.lua`.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/issues-algebra.lua"
local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@class tablelib\n",
		"---@field sort fun<T>(list: T[], comp?: fun(a: T, b: T):boolean)\n",
		"table = {}\n",
		"---@class stringlib\n",
		"---@field upper fun(s: string): string\n",
		"string = {}\n",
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

test.it("reports a class that is not what a union asks for because it was asked before", function()
	local result = analyze([[
---@class Vec
---@field x number
---@class Str
---@field s string

---@param v { a: Vec } | { b: Vec }
local function g(v) end
---@param v Vec[] | table<string, Vec>
local function f(v) end

---@type Str
local s = { s = "x" }
---@type Str[]
local list = {}

g({ a = s, b = s })
f(list)
]])
	local said = messages(result)
	test.truthy(said:match("g expects"), said)
	test.truthy(said:match("f expects"), said)
end)

test.it("does not let a class value fit a subclass or a sibling", function()
	local result = analyze([[
---@class Animal
---@class Dog: Animal
---@field breed string
---@class Cat: Animal

---@param d Dog
local function takeDog(d) return d.breed end

---@param c Cat
---@param a Animal
local function f(c, a)
	takeDog(c)
	takeDog(a)
	---@type Dog
	local down = a
end
]])
	local said = messages(result)
	test.truthy(said:match("takeDog expects Dog, got Cat"), said)
	test.truthy(said:match("takeDog expects Dog, got Animal"), said)
	test.truthy(said:match("down is declared as Dog"), said)
end)

test.it("keeps a builtin parent as what the class is", function()
	local result = analyze([[
---@class ffi.cdecl*: string
---@param v ffi.cdecl*
local function takes(v) end
---@type string
local s = "x"
takes(s)
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("accepts a file handle where userdata is wanted", function()
	local result = analyze([[
---@class file*
local file = {}
---@param u userdata
local function takes(u) end
---@type file*
local handle
takes(handle)
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("types nil-coalescing as the left side without nil", function()
	local result = analyze([[
local a = nil ?? 5
---@type number?
local opt = 1
local b = opt ?? 0
]])
	test.equal(typeOf(result, "a"), "5", "the nil is gone from the left side")
	test.equal(typeOf(result, "b"), "number", "an optional number is a number after the fallback")
end)

test.it("keeps a non-finite constant a number", function()
	local result = analyze([[
local a = 1 / 0
local b = 0 / 0
local c = 1e308 * 10
local d = 4 / 2
]])
	test.equal(typeOf(result, "a"), "number")
	test.equal(typeOf(result, "b"), "number")
	test.equal(typeOf(result, "c"), "number")
	test.equal(typeOf(result, "d"), "2", "a finite fold is still the number it is")
end)

test.it("shows the key type of a table written through a union key", function()
	local source = table.concat({
		"local cache = {}\n",
		"---@param k string|number\n",
		"local function fill(k)\n",
		"\tcache[k] = k .. \"!\"\n",
		"end\n",
		"fill(\"a\")\n",
		"fill(1)\n",
	})
	local result = analyze(source)
	test.equal(typeOf(result, "cache"), "table<number|string, string>")
end)
