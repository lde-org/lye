--[[
	A generic parameter written optional (`---@param t T[]?`) binds its variable from the argument
	like a required one. The union's `T[]` member accepts any list while T is unbound, which was
	taken for an answer, so the call's result was a list of unknown: `json.array(list)` lost what
	the list held.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")

local HEAD = table.concat({
	"---@generic T\n",
	"---@param t T[]?\n",
	"---@return T[]\n",
	"local function arr(t) return t or {} end\n",
}, "")

--- The messages the analysis reports for `body` after the generic function.
---@param body string
---@return string[]
local function messages(body)
	local out = {}
	for _, entry in ipairs(lye.analyze(HEAD .. body).diagnostics) do out[#out + 1] = entry.message end
	return out
end

test.it("an optional list parameter binds its element", function()
	local found = messages(table.concat({
		"---@type integer[]\n",
		"local declared = {}\n",
		"local plain = arr(declared)\n",
		"local n = plain[1] + 1\n",
		"---@type { data: integer[] }\n",
		"local wrapped = { data = arr(declared) }\n",
		"return n, wrapped\n",
	}, ""))
	test.equal(#found, 0, table.concat(found, "; "))
end)

test.it("the bound element is still checked", function()
	local found = messages(table.concat({
		"---@type string[]\n",
		"local names = {}\n",
		"local n = arr(names)[1] + 1\n",
		"return n\n",
	}, ""))
	test.truthy(#found > 0, "a string element added to a number is refused")
end)

test.it("an optional callback does not bind from its unannotated parameters", function()
	local found = messages(table.concat({
		"---@generic T\n",
		"---@param list T[]\n",
		"---@param less? fun(a: T, b: T): boolean\n",
		"local function sorted(list, less) if less then less(list[1], list[2]) end return list end\n",
		"---@type integer[]\n",
		"local ids = {}\n",
		"sorted(ids, function(a, b) return a < b end)\n",
		"local first = sorted(ids)[1] + 1\n",
		"return first, arr\n",
	}, ""))
	test.equal(#found, 0, table.concat(found, "; "))
end)
