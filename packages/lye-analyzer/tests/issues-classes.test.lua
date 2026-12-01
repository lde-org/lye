--[[
	The class-shaped Lua code the solver used to report: `self` in a method declared on a plain
	table, and a `---@class` that is built by its constructor instead of written as `---@field`s.

	Every snippet is a program whose errors are about types rather than about unused names, so the
	unused-local hint is filtered out. The assertions compare the message or the type a reader
	would see, not an internal table.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/issues-classes.lua"
local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@generic T: table\n",
		"---@param object T\n",
		"---@param metatable? any\n",
		"---@return T\n",
		"function setmetatable(object, metatable) end\n",
	}, ""),
})

---@param source string
local function analyze(source)
	local result = lye.analyze(source, PRELUDE, nil, nil, nil, nil, nil, nil, nil, nil, { uri = URI })
	local kept = {}
	for _, entry in ipairs(result.diagnostics) do
		if (entry.severity or 1) <= 2 and not entry.message:match("^unused local") then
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
local function byName(result)
	local found = {}
	for _, variable in ipairs(result.variables) do found[variable.name] = variable end
	return found
end

---@param result lye.analyzer.Result
---@param name string
---@return string? type
local function typeOf(result, name)
	local variable = byName(result)[name]
	return variable and types.display(lye.typeAt(result, variable, #result.parser.source))
end

---@param result lye.analyzer.Result
---@param name string
---@param field string
---@return string? type
local function fieldTypeOf(result, name, field)
	local variable = byName(result)[name]
	if not variable then return nil end
	local held = lye.typeAt(result, variable, #result.parser.source)
	local found = lye.fieldTypeAt(result, held, nil, field, #result.parser.source)
	return found and types.display(found)
end

test.it("types the self of a method declared on a plain table", function()
	local source = [[
local obj = { n = 1 }
function obj:inc() self.n = self.n + 1 end
local read = obj.n
]]
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	local at = assert(source:find("self.n", 1, true))
	local receiver = lye.lookupAt(result, "self", at)
	test.truthy(receiver, "the method's receiver is in scope")
	---@cast receiver lye.analyzer.Variable
	local shown = types.display(lye.typeAt(result, receiver, at))
	test.truthy(shown:find("n: number", 1, true), "the receiver is the table the method is written on: " .. shown)
	test.truthy(shown:find("inc:", 1, true), "with the method it declares: " .. shown)
	test.equal(typeOf(result, "obj"), "{ inc: fn(), n: number }")
end)

test.it("types a setmetatable instance by its class's fields and methods", function()
	local result = analyze([[
local Class = {}
Class.__index = Class
function Class.new(x)
	local self = setmetatable({}, Class)
	self.x = x
	return self
end
function Class:get() return self.x end
local inst = Class.new(5)
local bad = inst:nope()
]])
	local text = messages(result)
	test.equal(#result.diagnostics, 1, text)
	test.truthy(text:match("`nope` is not a field of"), "a method nothing answers is reported: " .. text)
	local shown = assert(typeOf(result, "inst"))
	test.truthy(shown:find("x", 1, true), "the constructor's field is on the instance: " .. shown)
	test.truthy(shown:find("get", 1, true), "and so is the method `__index` answers: " .. shown)
	test.equal(fieldTypeOf(result, "inst", "get"), "fn() -> any", "the method is read through the class")
end)

test.it("learns a class's fields from its constructor and its methods", function()
	local result = analyze([[
---@class Counter
local Counter = {}
Counter.__index = Counter
function Counter.new()
	local self = setmetatable({}, Counter)
	self.count = 0
	return self
end
function Counter:setX() self.x = 1 end
local c = Counter.new()
local count = c.count
local x = c.x
]])
	test.equal(#result.diagnostics, 0, messages(result))
	-- The constructor gives every instance it makes `count`, so a reader sees the value. A field
	-- a method assigns is there only once that method runs, so the read behind it is optional.
	test.equal(typeOf(result, "count"), "number", "the constructor gives every instance its field")
	test.equal(typeOf(result, "x"), "number?", "a field a method assigns stays optional")
	test.equal(typeOf(result, "c"), "Counter")
end)

test.it("keeps a declared field's type and reports an undeclared read", function()
	local result = analyze([[
---@class Counter
---@field total number
local Counter = {}
Counter.__index = Counter
function Counter.new()
	local self = setmetatable({}, Counter)
	self.count = 0
	return self
end
local c = Counter.new()
local total = c.total
c.total = "s"
local missing = c.zzz
c.count = 5
]])
	local text = messages(result)
	test.equal(#result.diagnostics, 2, text)
	test.truthy(text:find('total is declared as number but is assigned "s"', 1, true),
		"a declared field keeps what it declared: " .. text)
	test.truthy(text:match("`zzz` is not a field of Counter"),
		"a field nothing ever assigns is not there to read: " .. text)
	test.falsy(text:match("`count`"), "a field the constructor learns is not reported: " .. text)
	test.equal(typeOf(result, "total"), "number", "the declared field reads as its annotation says")
end)
