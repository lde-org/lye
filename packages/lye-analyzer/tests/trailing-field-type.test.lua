--[[
	A `---@type` written after the assignment is the type of what was written, exactly as the
	block above it is. A module's own tables are written that way, and leaving the field the
	inferred initializer let a later element write widen the literals the annotation promised:
	`M.docs = {} ---@type table<string, File|false>` became `table<string, boolean|File>`.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")

local HEAD = table.concat({
	"---@class C\n",
	"---@field amount number\n",
	"local C = {}\n",
	"local M = {}\n",
}, "")

local TAIL = table.concat({
	"---@param docs table<string, C|false>\n",
	"local function f(docs) end\n",
	"f(M.docs)\n",
	"return M\n",
}, "")

--- The diagnostics the call `f(M.docs)` gets, with the field written as `write`.
---@param write string
---@return string[]
local function callDiagnostics(write)
	local result = lye.analyze(HEAD .. write .. "\n" .. TAIL)
	local out = {}
	for _, entry in ipairs(result.diagnostics) do
		if entry.message:find("f expects", 1, true) then out[#out + 1] = entry.message end
	end
	return out
end

test.it("a trailing type annotation is the field's type", function()
	local found = callDiagnostics("M.docs = { n = 1 } ---@type table<string, C|false>")
	test.equal(#found, 0, #found > 0 and found[1] or "")
end)

test.it("the block above the field assignment still is", function()
	local found = callDiagnostics("---@type table<string, C|false>\nM.docs = { n = 1 }")
	test.equal(#found, 0, #found > 0 and found[1] or "")
end)
