--[[
	A table constructor widens the values it holds for the writes that may follow, but the
	literals it was written with are still what a declared element union promises:
	`{ "dir", "file" }` is a list of those two strings, not of `string`.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")

--- The type errors a result reports.
---@param source string
---@return string[]
local function typeErrors(source)
	local messages = {}
	for _, entry in ipairs(lye.analyze(source).diagnostics) do
		if entry.code == "type" then messages[#messages + 1] = entry.message end
	end
	return messages
end

test.it("accepts literal elements that fit a declared element union", function()
	local source = table.concat({
		'---@alias Kind "dir"|"file"',
		"---@type Kind[]",
		'local t = { "dir", "file" }',
		"return t",
	}, "\n")
	test.equal(#typeErrors(source), 0, table.concat(typeErrors(source), "\n"))
end)

test.it("still refuses a literal element outside a declared element union", function()
	local source = table.concat({
		'---@alias Kind "dir"|"file"',
		"---@type Kind[]",
		'local t = { "dir", "other" }',
		"return t",
	}, "\n")
	local messages = typeErrors(source)
	test.equal(#messages, 1, table.concat(messages, "\n"))
	test.truthy(messages[1]:find("is declared as", 1, true), messages[1])
end)

test.it("accepts computed keys that fit a declared map value union", function()
	local source = table.concat({
		'---@alias Kind "dir"|"file"',
		"---@type table<number, Kind>",
		'local t = { [0] = "dir", [1] = "file" }',
		"return t",
	}, "\n")
	test.equal(#typeErrors(source), 0, table.concat(typeErrors(source), "\n"))
end)

test.it("still refuses a computed key value outside a declared map value union", function()
	local source = table.concat({
		'---@alias Kind "dir"|"file"',
		"---@type table<number, Kind>",
		'local t = { [0] = "dir", [1] = "other" }',
		"return t",
	}, "\n")
	local messages = typeErrors(source)
	test.equal(#messages, 1, table.concat(messages, "\n"))
	test.truthy(messages[1]:find("is declared as", 1, true), messages[1])
end)

