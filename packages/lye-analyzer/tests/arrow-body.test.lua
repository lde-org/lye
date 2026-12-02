--[[
	The body of an arrow lambda is its result, not a statement of the enclosing block. A
	call written there returns its value to the arrow, so a `---@nodiscard` callee is used.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")

--- The discard warnings a result reports.
---@param source string
---@return string[]
local function discarded(source)
	local messages = {}
	for _, entry in ipairs(lye.analyze(source).diagnostics) do
		if entry.code == "discard" then messages[#messages + 1] = entry.message end
	end
	return messages
end

test.it("does not discard a call that is an arrow lambda's body", function()
	local source = table.concat({
		"---@nodiscard",
		"---@param value string",
		"---@return string",
		"local function format(value) return value end",
		"---@param cb fun(value: string): string",
		"---@return string",
		"local function apply(cb) return cb('x') end",
		"local function shown(value)",
		"	return apply(v -> format(v))",
		"end",
		"return shown('x')",
	}, "\n")
	local messages = discarded(source)
	test.equal(#messages, 0, table.concat(messages, "\n"))
end)

test.it("still reports a nodiscard call written as a statement", function()
	local source = table.concat({
		"---@nodiscard",
		"---@param value string",
		"---@return string",
		"local function format(value) return value end",
		"local function shown(value)",
		"	format(value)",
		"	return value",
		"end",
		"return shown('x')",
	}, "\n")
	local messages = discarded(source)
	test.equal(#messages, 1, table.concat(messages, "\n"))
	test.truthy(messages[1]:find("format", 1, true), messages[1])
end)
