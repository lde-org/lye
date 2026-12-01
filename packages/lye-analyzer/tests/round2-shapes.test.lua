--[[
	Field reads on a union of table shapes the solver inferred from table constructors.

	A list built by appending object literals is a normal Lua pattern, and the members need not
	all carry the same fields. A read of a field only some of them have is the field's type or
	nil, which is how TypeScript normalizes an object literal; a declared union stays strict,
	because its members are written down as the alternatives and reading across them is a branch
	mistake the checks report.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/round2-shapes.lua"
local PRELUDE = lye.prelude({ defs = "" })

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

local LIST = [[
---@class Scope
---@field stop integer
local Scope = {}

local list = {}
list[#list + 1] = { at = 1, valueIdx = 2 }
list[#list + 1] = { at = 3, valueIdx = 4, scope = Scope }
]]

test.it("reads a field only some inferred list members carry as optional", function()
	local result = analyze(LIST .. [[
for _, entry in ipairs(list) do
	---@type Scope?
	local scope = entry.scope
	---@type number
	local at = entry.at
end
]])
	test.falsy(messages(result):match("is not a field"), messages(result))
	test.equal(typeOf(result, "scope"), "Scope?", messages(result))
	test.equal(typeOf(result, "at"), "number", messages(result))
end)

test.it("narrows an inferred union after the optional field is tested", function()
	local result = analyze(LIST .. [[
for _, entry in ipairs(list) do
	if entry.scope then
		---@type Scope
		local scope = entry.scope
	end
end
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "scope"), "Scope", messages(result))
end)

test.it("keeps a declared union strict", function()
	local result = analyze([[
---@type { a: number } | { b: string }
local u
local y = u.a
]])
	test.truthy(messages(result):match("`a` is not a field of every member"), messages(result))
end)

test.it("still reports a field a single inferred shape does not carry", function()
	local result = analyze([[
local t = { a = 1 }
local x = t.b
]])
	test.truthy(messages(result):match("`b` is not a field of { a: number }"), messages(result))
end)
