--[[
	Narrowing a value nothing is known about keeps it unknown.

	A condition on an unknown used to replace it with the union of the families it might be —
	`number|string|table|function|true` for `if x then`, and the same minus `true` for
	`x ~= nil`. That union then flowed into stored values, returns and call checks, and every
	one of them reported a shape the code never wrote. The narrowing is a fact about a value
	whose type is unknown, so it is carried on the unknown itself and only nil tests act on it.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/round2-opaque.lua"
local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@class tablelib\n",
		"---@field insert fun(list: table, value: any)\n",
		"table = {}\n",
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
			and not entry.message:match("^undefined global")
			-- `any` and a bare `table` are written here to test how the solver treats them; the rule
			-- against writing them is tested in loose-types.test.lua.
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

test.it("passes a narrowed unknown to a typed parameter without claiming a shape", function()
	-- `main.lua` narrows `local dir = args[index]` after `if not dir then os.exit(2) end` and
	-- hands it to `cache.setRoot`, which takes a string. The guard said the value is there, not
	-- that it is one of five families, so the call has nothing to report.
	local result = analyze([[
local args = {}
---@param root string
local function setRoot(root) end

local function use()
	local dir = args[1]
	if not dir then return end
	setRoot(dir)
end
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("returns a narrowed unknown from a function that declares a type", function()
	-- The shape of the false report the old narrowing produced: the running value of a cache
	-- was `...|number|string|boolean|function` and the declared result of the function was
	-- `lye.Type`, which only an unknown satisfies.
	local result = analyze([[
---@class Cache
---@field types table
local cache = { types = {} }

---@param start string
---@return string
local function pick(start)
	local running = #cache.types > 0 and cache.types[#cache.types] or start
	return running
end
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps the read unknown under `if x then` and under `x ~= nil`", function()
	local result = analyze([[
local values = {}
local function read()
	local value = values[1]
	if value then
		local held = value
	end
	if value ~= nil then
		local present = value
	end
	return value
end
]])
	local source = result.parser.source
	test.equal(typeAt(result, "held", assert(source:find("local held", 1, true))), "unknown")
	test.equal(typeAt(result, "present", assert(source:find("local present", 1, true))), "unknown")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("does not write a table's element type from a narrowed unknown", function()
	-- `if row then kept[#kept + 1] = row end` is the write that used to record the truthy set
	-- as what the list holds.
	local result = analyze([[
local function collect(map)
	local kept = {}
	for _, row in pairs(map) do
		if row then kept[#kept + 1] = row end
	end
	return kept
end
]])
	local kept = typeAt(result, "kept", #result.parser.source)
	assert(kept, "kept was not typed")
	test.falsy(kept:match("function") or kept:match("number|string"), kept)
end)

test.it("still narrows a narrowed unknown by a type test and by a literal", function()
	local result = analyze([[
local values = {}
local function read(what)
	local value = values[1]
	if type(value) == "string" then
		local text = value
	end
	if value == "lit" then
		local exact = value
	end
	return value
end
]])
	local source = result.parser.source
	test.equal(typeAt(result, "text", assert(source:find("local text", 1, true))), "string")
	test.equal(typeAt(result, "exact", assert(source:find("local exact", 1, true))), "\"lit\"")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("carries the rank of the narrowing into the type algebra", function()
	local unknown = types.mutable()
	local truthy = types.narrowTruthiness(unknown, true)
	assert(truthy, "a truthy narrowing of an unknown has a type")
	test.equal(types.display(truthy), "unknown", "a narrowed unknown displays as unknown")
	test.truthy(types.isNarrowed(truthy), "the fact is on the type")
	test.equal(types.narrowTruthiness(truthy, false), nil, "a truthy value cannot be the falsy branch")
	test.equal(types.narrowNil(truthy, true), nil, "nor can it be nil")
	test.equal(types.narrowNil(truthy, false), truthy, "and `~= nil` says nothing more")

	local nonNil = types.narrowNil(unknown, false)
	assert(nonNil, "a `~= nil` narrowing of an unknown has a type")
	test.equal(types.display(nonNil), "unknown", "`x ~= nil` keeps the value unknown")
	test.truthy(types.isNarrowed(nonNil), "and records what it ruled out")
	local alsoTruthy = types.narrowTruthiness(nonNil, true)
	assert(alsoTruthy, "a non-nil unknown narrowed truthy still has a type")
	test.equal(types.display(alsoTruthy), "unknown")

	-- An unknown contributes nothing to a combination, the way it always did; a mutable one is a
	-- promise and keeps the other side from replacing it.
	local opaque = types.narrowTruthiness(types.UNKNOWN_TYPE, true)
	assert(opaque, "a truthy narrowing of the unknown type has a type")
	test.equal(types.display(types.combine(opaque, types.STRING)), "string")
	test.equal(types.display(types.combine(truthy, types.STRING)), "unknown")
	-- A union holding an unknown is the unknown, not a union that names its shapes.
	test.equal(types.display(types.union({ truthy, types.NUMBER })), "unknown")
	test.equal(types.display(types.union({ unknown, nonNil })), "unknown", "the least narrowed wins")
	-- A type test is information an unknown lacks, so it still names the type it tested.
	local restricted = types.narrowToType(truthy, types.STRING)
	assert(restricted, "a type test on a narrowed unknown keeps a type")
	test.equal(types.display(restricted), "string")
end)
