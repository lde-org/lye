--[[
	Correlated multiple results without a tuple type: a name destructured from a call's several
	results keeps its position tied to its siblings, so a condition on one says which answer the
	others hold. The answers are a body's several `return`s or same-shaped overloads; the type a
	plain read sees is still the position-wise union it always was.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/round2-returns.lua"
local PRELUDE = lye.prelude({
	defs = table.concat({
		"function print(...: any) end\n",
		"function select(index: integer|\"#\", ...: any): any end\n",
		"function pcall(f: function, ...: any): boolean, any end\n",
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
---@param offset integer?
---@return string? type
local function typeOf(result, name, offset)
	---@type lye.analyzer.Variable?
	local found
	for _, variable in ipairs(result.variables) do
		if variable.name == name then found = variable end
	end
	return found and types.display(lye.typeAt(result, found, offset or #result.parser.source))
end

---@param result lye.analyzer.Result
local function messages(result)
	local list = {}
	for _, entry in ipairs(result.diagnostics) do list[#list + 1] = entry.message end
	return table.concat(list, "\n")
end

--- Two answers that differ in every position: the failure one gives two nils, the success one
--- gives a number and its double.
local TWO_SHAPES = [[
local function pair(x)
	if x then return 1, 2 end
	return nil, nil
end
]]

test.it("keeps a destructured value correlated with its sibling", function()
	local source = TWO_SHAPES .. [[
local at, to = pair(true)
if at then
	local next_ = to + 1
	print(next_)
else
	local missing = to
	print(missing)
end
]]
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	local branch = assert(source:find("local next_ = to + 1", 1, true))
	test.equal(typeOf(result, "at", branch), "1", "the branch holds the success answer")
	test.equal(typeOf(result, "to", branch), "2", "and the sibling reads that answer's position")
	-- The falsy answer is the one that gives nothing, so the position is nil there.
	test.equal(typeOf(result, "to", assert(source:find("local missing = to", 1, true))), "nil")
	-- Outside the branch the name is the position-wise union, exactly as before.
	test.equal(typeOf(result, "at"), "1?")
	test.equal(typeOf(result, "to"), "2?")
end)

test.it("expands the last expression of a return into its positions", function()
	local source = [[
local function two() return 1, 2 end
local function pair(x)
	if x then return two() end
	return nil, nil
end
local at, to = pair(true)
if at then
	local next_ = to + 1
	print(next_)
end
]]
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "to", assert(source:find("to + 1", 1, true))), "2")
end)

test.it("drops the answers an early return, a type() test or a comparison rules out", function()
	local early = analyze(TWO_SHAPES .. [[
local at, to = pair(true)
if not at then return end
local next_ = to + 1
print(next_)
]])
	test.equal(#early.diagnostics, 0, messages(early))
	test.equal(typeOf(early, "to", assert(early.parser.source:find("to + 1", 1, true))), "2")

	local typed = analyze(TWO_SHAPES .. [[
local at, to = pair(true)
if type(at) == "number" then
	local next_ = to + 1
	print(next_)
end
]])
	test.equal(#typed.diagnostics, 0, messages(typed))
	test.equal(typeOf(typed, "to", assert(typed.parser.source:find("to + 1", 1, true))), "2")

	local compared = analyze(TWO_SHAPES .. [[
local at, to = pair(true)
if at == 1 then
	local next_ = to + 1
	print(next_)
end
]])
	test.equal(#compared.diagnostics, 0, messages(compared))
	test.equal(typeOf(compared, "to", assert(compared.parser.source:find("to + 1", 1, true))), "2")

	local absent = analyze(TWO_SHAPES .. [[
local at, to = pair(true)
if at ~= nil then
	local next_ = to + 1
	print(next_)
end
]])
	test.equal(#absent.diagnostics, 0, messages(absent))
	test.equal(typeOf(absent, "to", assert(absent.parser.source:find("to + 1", 1, true))), "2")
end)

test.it("stops correlating a name once that name is written", function()
	local source = TWO_SHAPES .. [[
local at, to = pair(true)
at = 1
if at then
	local next_ = to + 1
	print(next_)
end
]]
	local result = analyze(source)
	-- The write makes `at` a number of its own, so its condition says nothing about `to` and the
	-- name falls back to the position-wise answer, which may be nil.
	test.equal(typeOf(result, "to", assert(source:find("to + 1", 1, true))), "2?")
end)

test.it("reads same-shaped overloads as the answers a call can give", function()
	local source = [[
---@class Ok
---@class Err
---@param flag boolean
---@return true, Ok
---@overload fun(flag: boolean): false, Err
local function make(flag) return true, {} end
local ok, value = make(true)
if ok then
	local held = value
	print(held)
end
]]
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	local branch = assert(source:find("local held = value", 1, true))
	-- The overloads share a parameter list, so their results are alternatives rather than one
	-- winning: the truthy status keeps the `Ok` answer only.
	test.equal(typeOf(result, "ok", branch), "true")
	test.equal(typeOf(result, "value", branch), "Ok")
	-- The position-wise answer is still the one the primary signature's own shape gives, which is
	-- the first matching overload here.
	test.equal(typeOf(result, "ok"), "false")
	test.equal(typeOf(result, "value"), "Err")
end)

test.it("leaves a read that does not destructure position-wise", function()
	local source = TWO_SHAPES .. [[
local whole = pair(true)
]]
	local result = analyze(source)
	test.equal(typeOf(result, "whole"), "1?", "the single read keeps the first value's union")
	test.equal(typeOf(result, "pair"), "fn(any) -> 1?, 2?",
		"and the callable is still shown as its position-wise results")
end)

test.it("correlates the names a multi-value assignment fills", function()
	local source = TWO_SHAPES .. [[
local at, to
at, to = pair(true)
if at then
	local next_ = to + 1
	print(next_)
end
]]
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "to", assert(source:find("to + 1", 1, true))), "2")
end)

test.it("reads the status and value of a pcall from the same answer", function()
	local source = [[
local ok, value = pcall(function() return "x" end)
if ok then
	local upper = value:upper()
	print(upper)
end
]]
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	local branch = assert(source:find("value:upper", 1, true))
	test.equal(typeOf(result, "value", branch), "\"x\"")
	test.equal(typeOf(result, "value"), "\"x\"", "and the plain read is the success value as before")
end)
