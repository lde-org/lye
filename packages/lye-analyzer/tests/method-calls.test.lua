--[[
	A method is a field like any other, and a `:` call is a read of that field: `p:missing()` is
	the same mistake as `p.missing`, and a receiver that cannot be indexed fails before the call.
	The `:` form used to skip the field lookup entirely, so a misspelled method name and a call on
	a boolean were both silent.

	A signature may also spell its receiver as a bare `self` — `fun(self, mode: string)` — naming
	the position without a type for it. That word is not a class, and the call still fills the
	position with its receiver.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")

-- `setmetatable` is the standard library's, which a bare analysis does not carry.
local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@generic T: table\n",
		"---@param object T\n",
		"---@param metatable? any\n",
		"---@return T\n",
		"function setmetatable(object, metatable) end\n",
	}, ""),
})

--- The messages the analysis reports for `source`, without the hints every snippet here would
--- otherwise make.
---@param source string
---@return string[]
local function messages(source)
	local out = {}
	for _, entry in ipairs(lye.analyze(source, PRELUDE).diagnostics) do
		if not entry.message:match("^unused local")
		and entry.code ~= "plain-table" and entry.code ~= "no-any" then
			out[#out + 1] = entry.message
		end
	end
	return out
end

---@param source string
---@param wanted string
local function hasMessage(source, wanted)
	for _, message in ipairs(messages(source)) do
		if message:find(wanted, 1, true) then return true end
	end
	return false
end

local CLASS = table.concat({
	"---@class C\n",
	"---@field x number\n",
	"local C = {}\n",
	"function C:real() return 1 end\n",
	"---@param n number\n",
	"function C:set(n) self.x = n end\n",
	"local c = C\n",
}, "")

-- A class's own methods are learned from the file's writes, but a class type read from another
-- file may be missing methods the index has not seen, so a `:` call on one is not reported by a
-- plain check. The misspelling is still caught when a shape the document built answers it.
test.it("a colon call to a method the class answers is not reported", function()
	local found = messages(CLASS .. "c:real()\nc:set(2)\n")
	test.equal(#found, 0, table.concat(found, "; "))
end)

test.it("a colon call still checks the arguments against the method", function()
	local found = messages(CLASS .. "c:set('s')\n")
	test.equal(#found, 1, table.concat(found, "; "))
	test.truthy(found[1]:find("expects number", 1, true), found[1])
end)

test.it("a colon call to a missing shape field is reported", function()
	local found = messages("local t = { x = 1 }\nt:nope()\n")
	test.equal(#found, 1, table.concat(found, "; "))
	test.truthy(found[1]:find("`nope` is not a field of", 1, true), found[1])
end)

test.it("a colon call on a primitive says the receiver cannot be indexed", function()
	local found = messages("local b = true\nb:upper()\n")
	test.equal(#found, 1, table.concat(found, "; "))
	test.truthy(found[1]:find("cannot index a boolean", 1, true), found[1])
end)

-- A receiver that names its type only is a class from another file, and that file's copy may
-- omit a method declared elsewhere; the report above is kept to a class whose table is here.
test.it("a method read from an unknown class is left to the workspace index", function()
	local found = messages(table.concat({
		"---@class foreign.Name\n",
		"local foreign = require('nowhere')\n",
		"---@type foreign.Name\n",
		"local value\n",
		"value:missing()\n",
	}, ""))
	for _, message in ipairs(found) do
		test.falsy(message:find("`missing` is not a field", 1, true), message)
	end
end)

test.it("an untyped self in a signature is the receiver, not a type named self", function()
	local found = messages(table.concat({
		"---@class Mgr\n",
		'---@field setMode fun(self, mode: "poll"|"wait")\n',
		"---@param h Mgr\n",
		"local function on(h)\n",
		'\th:setMode("poll")\n',
		"end\n",
		"return on\n",
	}, ""))
	test.equal(#found, 0, table.concat(found, "; "))
end)

test.it("the untyped receiver does not hide a wrong argument", function()
	test.truthy(hasMessage(table.concat({
		"---@class Mgr\n",
		'---@field setMode fun(self, mode: "poll"|"wait")\n',
		"---@param h Mgr\n",
		"local function on(h)\n",
		'\th:setMode("nope")\n',
		"end\n",
		"return on\n",
	}, ""), 'expects "poll"|"wait"'), "a value outside the union is refused")
end)

--- The type a name has at the end of the source, as text.
---@param source string
---@param name string
---@return string?
local function typeOf(source, name)
	local result = lye.analyze(source, PRELUDE)
	for _, variable in ipairs(result.variables) do
		if variable.name == name then return require("lye-doc.type").display(lye.typeAt(result, variable, #source)) end
	end
end

test.it("a method read with `.` keeps every result after the first", function()
	-- The copy a `.` read makes carries a receiver parameter in front of the method's own. Its
	-- result list is settled by the body after that copy was made, and it used to freeze the
	-- empty list it saw, so the second result of `Btn.onClick(b, 1)` was `unknown`.
	local source = table.concat({
		"---@class Btn\n",
		"---@field label string\n",
		"local Btn = {}\n",
		"---@param x number\n",
		"function Btn:onClick(x) return self.label, x + 1 end\n",
		"---@type Btn\n",
		"local b = { label = 'a' }\n",
		"local s, n = Btn.onClick(b, 1)\n",
		"return n\n",
	}, "")
	test.equal(typeOf(source, "n"), "number")
end)

test.it("an overload on a function stored in a table is still an overload", function()
	local source = table.concat({
		"local M = {}\n",
		"---@overload fun(x: number): number\n",
		"---@param x string\n",
		"---@return string\n",
		"function M.f(x) return x end\n",
		"local one = M.f(1) + 1\n",
		"local two = M.f('a') .. 'x'\n",
		"return M, one, two\n",
	}, "")
	local found = messages(source)
	test.equal(#found, 0, table.concat(found, "; "))
end)

test.it("an argument fitting no overload is still reported", function()
	local found = messages(table.concat({
		"local M = {}\n",
		"---@overload fun(x: number): number\n",
		"---@param x string\n",
		"---@return string\n",
		"function M.f(x) return x end\n",
		"local bad = M.f(true)\n",
		"return M, bad\n",
	}, ""))
	test.truthy(#found > 0, "a boolean fits neither shape")
end)

-- The metatable check compares the value a metatable is set on with the metamethod's receiver.
-- A method written with `:` has no receiver to compare; one that spells the metatable's own class
-- is describing the values the constructor builds, not the literal before the fields are written.
local TOSTRING = table.concat({
	"---@class P\n",
	"---@field dir string\n",
	"---@field Config table\n",
	"local P = {}\n",
	"P.__index = P\n",
}, "")

test.it("a colon-declared metamethod and a dot-declared one agree", function()
	local colon = messages(TOSTRING .. "function P:__tostring() return self.dir end\n"
		.. "return setmetatable({ dir = 'x' }, P)\n")
	test.equal(#colon, 0, table.concat(colon, "; "))
	local dot = messages(TOSTRING .. "---@param self P\n"
		.. "function P.__tostring(self) return self.dir end\n"
		.. "return setmetatable({ dir = 'x' }, P)\n")
	test.equal(#dot, 0, table.concat(dot, "; "))
end)

test.it("a metamethod whose receiver is another class is still reported", function()
	local found = messages(table.concat({
		"---@class P\n",
		"---@field z number\n",
		"local P = {}\n",
		"---@class Other\n",
		"---@field y string\n",
		"---@param self Other\n",
		"function P.__tostring(self) return self.y .. 'x' end\n",
		"return setmetatable({ z = 1 }, P)\n",
	}, ""))
	test.truthy(#found > 0, "the value is not an Other")
end)

-- `fun(self: Btn, x: number)` writes no result, which is LuaLS's "gives nothing back". The method
-- body's own answers describe the body, and writing them onto the field made the field unfitted by
-- its own value: `{ label = 'a', onClick = Btn.onClick }` was refused for a class it builds.
test.it("a field signature that wrote no result keeps that silence", function()
	local found = messages(table.concat({
		"---@class Btn\n",
		"---@field label string\n",
		"---@field onClick fun(self: Btn, x: number)\n",
		"local Btn = {}\n",
		"---@param x number\n",
		"function Btn:onClick(x) return self.label, x + 1 end\n",
		"---@type Btn\n",
		"local b = { label = 'a', onClick = Btn.onClick }\n",
		"return b\n",
	}, ""))
	test.equal(#found, 0, table.concat(found, "; "))
end)

test.it("a method whose parameters do not fit the field is still refused", function()
	local found = messages(table.concat({
		"---@class Btn\n",
		"---@field label string\n",
		"---@field onClick fun(self: Btn, x: number)\n",
		"local Btn = {}\n",
		"---@param self Btn\n",
		"---@param x string\n",
		"local function wrong(self, x) return self.label, #x end\n",
		"---@type Btn\n",
		"local b = { label = 'a', onClick = wrong }\n",
		"return b\n",
	}, ""))
	test.truthy(#found > 0, "a string parameter cannot stand where a number is passed")
	test.truthy(found[1]:find("declared as Btn", 1, true), found[1])
end)
