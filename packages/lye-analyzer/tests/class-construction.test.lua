--[[
	How a class gets its data. The constructor's table literal is where most Lua classes write
	`self`'s fields — `setmetatable({ x = x }, C)` — and a method reads them through `self`. A
	generic class used as the metatable without its arguments has no field types yet, so the
	literal is the instance. Class prose after the name is documentation, not part of the name.

	Each fix has a wrong twin: the check must still report a field nothing writes and a value that
	does not fit the field the class declared.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/class-construction.lua"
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
---@param name string
---@return string? type
local function typeOf(result, name)
	for _, variable in ipairs(result.variables) do
		if variable.name == name then
			return types.display(lye.typeAt(result, variable, #result.parser.source))
		end
	end
end

test.it("gives a class the fields its constructor's literal writes", function()
	local result = analyze([[
local C = {}
C.__index = C
function C.new(x) return setmetatable({ x = x }, C) end
function C:get() return self.x end
local made = C.new(1):get()
return made
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "made"), "any", "the getter gives the constructor's value")
end)

test.it("gives an annotated class the fields its constructor's literal writes", function()
	local result = analyze([[
---@class C
local C = {}
C.__index = C
function C.new(x) return setmetatable({ x = x }, C) end
function C:get() return self.x end
local made = C.new(1):get()
return made
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("still reports a field the class and the constructor never write", function()
	local result = analyze([[
---@class C
local C = {}
C.__index = C
function C.new(x) return setmetatable({ x = x }, C) end
function C:get() return self.nope end
return C
]])
	test.equal(#result.diagnostics, 1, messages(result))
	test.truthy(messages(result):match("`nope` is not a field of C"), messages(result))
end)

test.it("sees the instance's fields through an unannotated prototype's methods", function()
	local result = analyze([[
local sink = {}
function sink:write() end
local Inspector = {}
function Inspector:get() return 1 end
function Inspector:show()
	local buf = self.buf
	buf:write("x")
end
local inspector = setmetatable({ buf = sink }, { __index = Inspector })
inspector:show()
return inspector:get()
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("still reports a field the prototype's methods read and nothing writes", function()
	local result = analyze([[
local Inspector = {}
function Inspector:show()
	return self.nope
end
local inspector = setmetatable({ buf = 1 }, { __index = Inspector })
inspector:show()
]])
	test.equal(#result.diagnostics, 1, messages(result))
	test.truthy(messages(result):match("`nope` is not a field"), messages(result))
end)

test.it("keeps a generic constructor literal's own field types", function()
	local result = analyze([[
---@class Box<T>
---@field value T
local Box = {}
Box.__index = Box
---@generic T
---@param v T
---@return Box<T>
function Box.new(v)
	return setmetatable({ value = v }, Box)
end
local made = Box.new(1)
return made
]])
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeOf(result, "made"), "Box<1>", "the call binds what the literal holds")
end)

test.it("still reports a generic box whose result does not match its annotation", function()
	local result = analyze([[
---@class Box<T>
---@field value T
local Box = {}
Box.__index = Box
---@generic T
---@param v T
---@return Box<string>
function Box.new(v)
	return setmetatable({ value = v }, Box)
end
local made = Box.new(1)
return made
]])
	local text = messages(result)
	test.equal(#result.diagnostics, 1, text)
	test.truthy(text:match("declared as Box<string>"), text)
end)

test.it("checks a constructor write against a declared field, not a later write", function()
	local result = analyze([[
---@class C
local C = {}
---@return C
local function new()
	local self = setmetatable({}, C)
	self.n = 1
	return self
end
local c = new()
c.n = "s"
return c.n
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("still reports a constructor writing a value the class declared otherwise", function()
	local result = analyze([[
---@class C
---@field n number
local C = {}
---@return C
local function new()
	local self = setmetatable({}, C)
	self.n = "s"
	return self
end
return new
]])
	local text = messages(result)
	test.equal(#result.diagnostics, 1, text)
	test.truthy(text:match('n is declared as number but is assigned "s"'), text)
end)

test.it("reads prose after a class name as documentation", function()
	local result = analyze([[
---@class C a class description
---@field x number
---@return C
local function f()
	return { x = 1 }
end
return f
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("still checks the fields of a class that carries prose", function()
	local result = analyze([[
---@class C a class description
---@field x number
---@return C
local function f()
	return { x = "s" }
end
return f
]])
	local text = messages(result)
	test.equal(#result.diagnostics, 1, text)
	test.truthy(text:find("x: string", 1, true), text)
	test.truthy(text:find("declared as fn() -> C", 1, true), text)
end)
