--[[
	The method index is what a file in another one reads a class's methods from. It names the
	parameters by the body's own list and types each with the `---@param` that carries its name, so
	the order of the annotation lines is not the order of the arguments. A method that spells its
	receiver as `self` also says so on the callable, which is what keeps a `:` call through a union
	or optional receiver from checking its first argument against `self`.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local doc = require("lye-doc")
local methodIndex = require("lye-lsp.method_index")

--- What the annotations of `source` declare, methods included, as another file would read them.
---@param source string
local function declaredOf(source)
	local file = doc.parse(source)
	local methods = methodIndex.scan(source, file.annotations)
	local declared = doc.classes.declare({ file })
	methodIndex.add(declared, methods)
	return declared
end

--- The messages the analysis reports for `source`, without the unused-local hint.
---@param source string
---@param elsewhere table<string, boolean|lye.Type>
---@return string[]
local function messages(source, elsewhere)
	local out = {}
	for _, entry in ipairs(lye.analyze(source, nil, elsewhere).diagnostics) do
		if not entry.message:match("^unused local") then out[#out + 1] = entry.message end
	end
	return out
end

local METHOD_FILE = table.concat({
	"---@class M\n",
	"local M = {}\n",
	"M.__index = M\n",
	"---@param index number\n",
	"---@param field string\n",
	"function M:focus(field, index) end\n",
	"return M\n",
}, "")

test.it("a cross-file method call types its arguments by name, not annotation order", function()
	local elsewhere = declaredOf(METHOD_FILE)
	local found = messages("---@type M\nlocal m\nm:focus('x', 1)\n", elsewhere)
	test.equal(#found, 0, table.concat(found, "; "))
	local wrong = messages("---@type M\nlocal m\nm:focus(1, 'x')\n", elsewhere)
	test.equal(#wrong, 1, table.concat(wrong, "; "))
	test.truthy(wrong[1]:find("expects string", 1, true), wrong[1])
end)

local DOT_METHOD_FILE = table.concat({
	"---@class A\n",
	"local A = {}\n",
	"A.__index = A\n",
	"---@param self A\n",
	"---@param value string\n",
	"function A.setName(self, value) end\n",
	"return A\n",
}, "")

for _, receiver in ipairs({ "A|B", "A?" }) do
	test.it("a colon call with an explicit self keeps its arguments through `" .. receiver .. "`", function()
		local elsewhere = declaredOf(DOT_METHOD_FILE)
		local source = table.concat({
			"---@class B\n",
			"local B = {}\n",
			"---@type " .. receiver .. "\n",
			"local v\n",
			-- The optional receiver is narrowed first: calling a method on a value that may be
			-- nil is its own report, and this test is about where the argument goes.
			"if v then v:setName('x') end\n",
			"return B\n",
		}, "")
		local found = messages(source, elsewhere)
		test.equal(#found, 0, table.concat(found, "; "))
	end)
end

test.it("the explicit receiver still has its argument checked", function()
	local elsewhere = declaredOf(DOT_METHOD_FILE)
	local found = messages("---@type A\nlocal v\nv:setName(1)\n", elsewhere)
	test.equal(#found, 1, table.concat(found, "; "))
	test.truthy(found[1]:find("expects string", 1, true), found[1])
end)
