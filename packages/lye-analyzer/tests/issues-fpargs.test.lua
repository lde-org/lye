--[[
	False positives the stricter call and assignment checks exposed: the solver answers they
	read were imprecise rather than the code being wrong.

	Each test is a program that runs as written. The assertions are about the type a reader
	sees, because that is the answer the checks compare against.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/issues-fpargs.lua"
local PRELUDE = lye.prelude({
	defs = table.concat({
		"function select(index: integer|\"#\", ...: any): any end\n",
		"function pcall(f: function, ...: any): boolean, any end\n",
		"function tostring(v: any): string end\n",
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
---@return string? type
local function typeOf(result, name)
	---@type lye.analyzer.Variable?
	local found
	for _, variable in ipairs(result.variables) do
		if variable.name == name then found = variable end
	end
	return found and types.display(lye.typeAt(result, found, #result.parser.source))
end

test.it("types a field read off a loop name the iterator had not settled yet", function()
	-- The loop name was read before `ipairs` had been typed, and the old answer was `nil`
	-- (a declaration with no initializer holds nothing yet) promoted into the read's cache for
	-- good: every later `statement.children` was a field read off nil.
	local result = analyze([[
---@class Node
---@field children integer[]?

---@param count number
local function take(count) return count end

---@param returnsOf table<integer, Node[]>
---@param index integer
local function firstChild(returnsOf, index)
	local statements = returnsOf[index]
	for _, statement in ipairs(statements) do
		local list = statement.children or {}
		take(list[1])
	end
end
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("does not store a condition's narrowing of an unknown as a table's element", function()
	-- `if held then roots[#roots + 1] = held end` recorded the truthy set — number, string,
	-- table, function, true — as what the list holds, because the guard was applied to a value
	-- nothing had typed yet. A narrowed unknown says what is ruled out, not what the value is.
	local result = analyze([[
local function collect(map)
	local kept = {}
	for _, row in pairs(map) do
		if row then kept[#kept + 1] = row end
	end
	return kept
end
]])
	local shown = typeOf(result, "kept")
	assert(shown, "kept was not typed")
	test.falsy(shown:match("%|function") or shown:match("number%|string"), shown)
end)

test.it("does not write through a local into the annotated table it holds", function()
	-- `local names = config.names` is the annotation's table, one type shared by every reader.
	-- Adding the local's writes to it made `config.names` a string map after a string value was
	-- written through the local, and every later read of the field was the union.
	local result = analyze([[
---@class Config
---@field names table<string, integer>

---@param config Config
---@param key string
---@param value integer
local function add(config, key, value)
	local names = config.names or {}
	names[key] = value
end

---@param config Config
local function read(config)
	return config.names["x"] + 1
end
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "config"), "Config")
end)
