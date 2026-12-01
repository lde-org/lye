--[[
	Regressions found by lye's own check of its sources.

	Each test is a small program the checker read wrongly: the code and its annotations were right,
	and the solver answered with a type the program never had.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")

local URI = "file:///tmp/selfcheck-fixes.lua"

---@param source string
local function analyze(source)
	local result = lye.analyze(source, nil, nil, nil, nil, nil, nil, nil, nil, nil, { uri = URI })
	local kept = {}
	for _, entry in ipairs(result.diagnostics) do
		if (entry.severity or 1) <= 2
			and not entry.message:match("^unused local")
			and not entry.message:match("^undefined global")
			and entry.code ~= "no-any" and entry.code ~= "plain-table" then
			kept[#kept + 1] = entry
		end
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

test.it("reads a declared union's field as every member's value", function()
	-- `lye.Type` is a declared union whose members all carry `variant`. Reading the field
	-- answered with the first member that had it, so a comparison against another member's value
	-- looked impossible: a disjunction over `variant` was reported as one value the field can be.
	local doctype = require("lye-doc.type")
	local union = doctype.parse('{ type: "a", value: number } | { type: "b", value: string }')
	assert(union, "the union annotation parses")
	local typeField = doctype.fieldOf(union, "type")
	assert(typeField, "each member declares `type`")
	test.equal(doctype.display(typeField), '"a"|"b"')
	local valueField = doctype.fieldOf(union, "value")
	assert(valueField, "each member declares `value`")
	test.equal(doctype.display(valueField), "number|string")
end)

test.it("fills a definition method's subject parameter with the receiver", function()
	-- `function string.find(s, pattern, init, plain)` writes the receiver as its first
	-- parameter, so `text:find(pattern, init, plain)` fills it. Asking whether the receiver's
	-- type fits the parameter first shifted every argument one place left, and checked the third
	-- argument against the second parameter instead of the receiver against the first.
	local prelude = lye.prelude({
		basic = table.concat({
			"---@class stringlib\n",
			"string = {}\n",
			"function string.find(s: string|number, pattern: string|number, init?: integer, plain?: boolean) end\n",
		}, ""),
	})
	local source = [[
---@return string?
local function maybe() return "x" end
local text = maybe()
local at = text:find("\n", #text - 60, true)
return at
]]
	local result = lye.analyze(source, prelude)
	local mismatches = {}
	for _, entry in ipairs(result.diagnostics) do
		if entry.message:find("expects", 1, true) then mismatches[#mismatches + 1] = entry end
	end
	test.equal(#mismatches, 1, messages(result))
	test.truthy(mismatches[1].message:find("expects number|string, got string?", 1, true),
		mismatches[1].message)
end)

test.it("does not take a while true loop as a path that falls through", function()
	-- `while true do` with only `return` inside it cannot reach the statement after the loop, so a
	-- function ending in one gives back what its returns give and not that or nil.
	local result = analyze([[
---@param items string[]
---@return integer[]
local function indexes(items)
	---@type integer[]
	local out = {}
	local at = 1
	while true do
		if at > #items then return out end
		out[#out + 1] = at
		at += 1
	end
end
return indexes
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

return true
