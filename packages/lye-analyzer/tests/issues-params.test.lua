--[[
	Regression tests for ISSUES.md 3.1, 3.2 and 3.5: what an unannotated parameter is, when a
	value nothing is known about may be passed to one, and how a written generic or callable is
	read. Each test is a program a reader would write and the answer an editor would show.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/issues-params.lua"
local PRELUDE = lye.prelude({
	defs = table.concat({
		"function select(index: integer|\"#\", ...: any): any end\n",
		"function pcall(f: function, ...: any): boolean, any end\n",
		"function require(modname: string): unknown end\n",
		"function tostring(v: any): string end\n",
		"function print(...: any) end\n",
	}, ""),
})

---@param source string
---@param modules (fun(name: string): lye.Type?)?
local function analyze(source, modules)
	local result = lye.analyze(source, PRELUDE, nil, modules, nil, nil, nil, nil, nil, nil, { uri = URI })
	local kept = {}
	for _, entry in ipairs(result.diagnostics) do
		if (entry.severity or 1) <= 2
			and not entry.message:match("^unused local")
			and not entry.message:match("^undefined global")
			-- `any` and a bare `table` are written here to test how the solver treats them; the rule
			-- against writing them is tested in loose-types.test.lua.
			and entry.code ~= "no-any" and entry.code ~= "plain-table" then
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

test.it("unions every call site into an unannotated parameter", function()
	-- The first call used to fix the parameter's type, so the second one was reported against a
	-- type no writer ever named.
	local result = analyze([[
local function untyped(a, b) return a end
untyped(1, 2)
untyped("a", {})
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "a"), "number|string", "the body reads what every call passed")
end)

test.it("keeps the classes and tables the call sites pass", function()
	local result = analyze([[
---@class Vec
---@field x number
---@class Str
---@field s string

local function hold(v)
	return v
end
---@type Vec
local vec = { x = 1 }
---@type Str
local str = { s = "a" }
hold(vec)
hold(str)
hold({ n = 1 })
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "v"), "Str|Vec|{ n: number }", "a class is unioned like any other value")
end)

test.it("reports a call that contradicts the body where it is written", function()
	-- The body says `n` is a number; the call is what hands it a string, so the call is reported
	-- and the body's own arithmetic is not.
	local source = [[
local function user(n) return n * 2 end
user("a")
]]
	local result = analyze(source)
	test.equal(#result.diagnostics, 1, messages(result))
	test.equal(result.diagnostics[1].message, 'user expects number, got "a"')
	test.equal(result.diagnostics[1].start, source:find('"a"'), "the argument is what is reported")
end)

test.it("lets a written callable win over the call sites", function()
	local result = analyze([[
---@type fun(a: number): number
local typed = function(a)
	return a
end
typed("s")
]])
	test.equal(#result.diagnostics, 1, messages(result))
	test.equal(result.diagnostics[1].message, 'typed expects number, got "s"', "only the call is wrong")
	test.equal(typeOf(result, "a"), "number", "the call site does not widen the body")
end)

test.it("does not read a comparison as a number", function()
	-- `<` is written on strings as often as on numbers, so it says either and not which. With no
	-- caller to say otherwise, the body used to read the parameter as `number`.
	local result = analyze([[
local function cmp(a, b)
	return a < b
end
print(cmp)
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "a"), "number|string", "a comparison names both families")
end)

test.it("passes a value nothing is known about to an unannotated parameter", function()
	local result = analyze([[
local function later(n) return n * 2 end
later(1)

---@param q any
local function pass(q) return later(q) end
pass(1)
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("still reports a value nothing is known about for an annotated parameter", function()
	local result = analyze([[
---@param n number
local function take(n) end

---@type unknown
local q = 1
take(q)
]])
	test.equal(#result.diagnostics, 1, messages(result))
	test.equal(result.diagnostics[1].message, "take expects number, got unknown")
end)

test.it("does not report every use of a module nothing found", function()
	-- The missing import is the caller's finding, reported once where the name is written. The
	-- analysis itself knows the value is unknown and must not repeat that at each read.
	local result = analyze([[
local missing = require("does-not-exist")
missing.alpha()
missing:beta()
missing.gamma = 1
print(missing.delta)
]], function() return nil end)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("does not check calls through a parameter only the callers typed", function()
	-- `f` is what the two call sites pass, and nothing promised it: the body calling `f(v)` is
	-- not a promise being broken. Base reported `map expects (1|2)[], got string[]` here; an
	-- inferred-only parameter must not turn either call into a finding.
	local result = analyze([[
local function map(list, f)
	local out = {}
	for i, v in ipairs(list) do out[i] = f(v) end
	return out
end
local a = map({ 1, 2 }, function(x) return x + 1 end)
local b = map({ "a" }, function(s) return s end)
print(a, b)
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("does not report a constrained generic at its declaration", function()
	local result = analyze([[
---@generic T: number
---@param v T
---@return T
local function num(v) return v end
num(1)
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("types a function literal with more parameters than its signature", function()
	local result = analyze([[
---@type fun(a: number): number
local callback = function(a, b)
	return a
end
print(callback)
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "a"), "number", "the named parameter is typed")
	test.equal(typeOf(result, "b"), "any", "the extra one names no type")
end)

test.it("binds a generic through the call pcall forwards", function()
	local result = analyze([[
---@generic T
---@param v T
---@return T
local function id(v) return v end
local ok, val = pcall(id, 1)
print(ok, val)
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "val"), "1", "the forwarded argument binds T")
end)

test.it("binds a generic variable from every argument", function()
	local result = analyze([[
---@generic T
---@param a T
---@param b T
---@return T
local function same(a, b) return a end
local r = same(1, "s")
print(r)
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "r"), "\"s\"|1", "both arguments are part of what T is")
end)

test.it("binds a table key from an object literal", function()
	local result = analyze([[
---@generic K, V
---@param t table<K, V>
---@return K[]
local function keys(t) return {} end
local k = keys({ a = 1 })
print(k)
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "k"), "string[]", "an object literal's keys are strings")
end)
