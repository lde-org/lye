--[[
	A method written with `:` and a signature that spells `self` are the same callable. Assigning a
	class's own method to a table of that class was refused, because the method's parameters leave
	the receiver out and the comparison lined them up against the spelled `self`.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")

--- The messages the analysis reports for `source`.
---@param source string
---@return string[]
local function messages(source)
	local out = {}
	for _, entry in ipairs(lye.analyze(source).diagnostics) do out[#out + 1] = entry.message end
	return out
end

local CLASS = table.concat({
	"---@class Btn\n",
	"---@field onClick fun(self: Btn, x: number)\n",
	"---@field label string\n",
	"---@field count number\n",
	"local Btn = {}\n",
	"---@param x number\n",
	"function Btn:onClick(x) self.count = x + 1 end\n",
}, "")

test.it("a class's own method fits a table of that class", function()
	local found = messages(CLASS .. "---@type Btn\nlocal b = { label = 'a', count = 0, onClick = Btn.onClick }\nreturn b\n")
	test.equal(#found, 0, table.concat(found, "; "))
end)

test.it("a value typed with the spelled receiver fits the method", function()
	local found = messages(CLASS .. table.concat({
		"---@type fun(self: Btn, x: number)\n",
		"local f = Btn.onClick\n",
		"---@type Btn\n",
		"local b = { label = 'a', count = 0, onClick = f }\n",
		"return b\n",
	}, ""))
	test.equal(#found, 0, table.concat(found, "; "))
end)

test.it("a callable whose parameter does not fit is still refused", function()
	local found = messages(CLASS .. table.concat({
		"---@param self Btn\n",
		"---@param x string\n",
		"local function wrong(self, x) self.count = #x end\n",
		"---@type Btn\n",
		"local b = { label = 'a', count = 0, onClick = wrong }\n",
		"return b\n",
	}, ""))
	test.truthy(#found > 0, "a string parameter where a number is passed is refused")
end)
