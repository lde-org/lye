--[[
	Regressions for the false positives the condition-alias narrowing and the comparison check
	left behind. Each test is a program that is correct where it runs.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/fpflow2.lua"
local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@class stringlib\n",
		"---@field upper fun(s: string): string\n",
		"string = {}\n",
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
local function messages(result)
	local list = {}
	for _, entry in ipairs(result.diagnostics) do list[#list + 1] = entry.message end
	return table.concat(list, "\n")
end

---@param result lye.analyzer.Result
---@param name string
---@param offset integer
---@return string? type
local function typeAt(result, name, offset)
	---@type lye.analyzer.Variable?
	local found
	for _, variable in ipairs(result.variables) do
		if variable.name == name then found = variable end
	end
	return found and types.display(lye.typeAt(result, found, offset))
end

test.it("does not narrow the value an alias is assigned from", function()
	-- `first = first or last` makes `first` a condition name, but the expression that defines it
	-- must not be read under it: its own right operand would run with `last` falsy, and the value
	-- stored was a boolean instead of the position. The name is a number after the write.
	local source = table.concat({
		"---@class P\n---@field last integer?\n",
		"---@param self P\n---@param count integer\n---@param offset integer\n",
		"---@return integer?\n",
		"function P:run(count, offset)\n",
		"\tlocal first, n = nil, 0\n",
		"\trepeat\n",
		"\t\tfirst = first or self.last\n",
		"\t\tn += 1\n",
		"\tuntil n > count\n",
		"\tif first then\n",
		"\t\treturn first + offset\n",
		"\tend\n",
		"\treturn nil\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	local at = assert(source:find("first + offset", 1, true))
	local held = typeAt(result, "first", at)
	test.truthy(held == "number" or held == "integer", "a position is a number: " .. tostring(held))
end)

test.it("accepts a discriminant value the declared field can be", function()
	-- A guard narrows `v` to one member, so the narrowed `variant` no longer names the others.
	-- Comparing against one of them is dead code at worst: what the comparison allows is what the
	-- declared discriminant can be, not what this branch left of it.
	local source = table.concat({
		"---@alias V\n",
		'---| { variant: "number" }\n',
		'---| { variant: "table" }\n',
		'---| { variant: "class" }\n',
		"---@param v V\n",
		"---@return boolean\n",
		"local function f(v)\n",
		'\tif v.variant == "number" then\n',
		'\t\treturn v.variant == "table"\n',
		"\tend\n",
		'\treturn v.variant == "class"\n',
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a field under a nil test of its base in the same chain", function()
	-- `cache ~= nil and cache.field == x` is evaluated after the nil test, whatever expression
	-- sits between them: the guard is on the base, not on the whole field expression.
	local source = table.concat({
		"---@class Meta\n---@field digest string?\n",
		"---@class Item\n---@field cache Meta?\n",
		"---@param old Item?\n",
		"---@param signature string\n",
		"---@return boolean\n",
		"local function f(old, signature)\n",
		"\tlocal cache = old and old.cache\n",
		"\tlocal same = old ~= nil and cache ~= nil and cache.digest == signature\n",
		"\treturn same\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
end)
