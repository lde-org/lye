--[[
	The fields a class's own code writes.

	A Lua class is a table built by assignment: `Package.Config = ...` at the bottom of a module,
	`self.features = flags` in a method. Those writes are part of what the class is, so a reader of
	`pkg.Config` finds the field — and a write to a field the class declares with `---@field` is
	still checked against what that declaration said.

	The assertions compare the type a reader would see and the diagnostics the analyzer reports,
	not an internal table.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

--- The analyzer with the unused-local hint dropped, which every snippet here would otherwise make.
---@param source string
local function analyze(source)
	local result = lye.analyze(source)
	local kept = {}
	for _, entry in ipairs(result.diagnostics) do
		if (entry.severity or 1) <= 2 and not entry.message:match("^unused local") then
			kept[#kept + 1] = entry
		end
	end
	result.diagnostics = kept
	return result
end

--- The type a name has at the end of the source, as text.
---@param source string
---@param name string
---@return string?
local function typeOf(source, name)
	local result = analyze(source)
	for _, variable in ipairs(result.variables) do
		if variable.name == name then return types.display(lye.typeAt(result, variable, #source)) end
	end
end

test.it("adds the fields a class table is given by assignment", function()
	-- `Package.Config = ...` and `Package.init = function` are how a module's class gets its
	-- fields and its functions; neither is a `function Package.name()` declaration, so the field
	-- set the old reader built from `---@field` alone left every later read missing.
	local source = table.concat({
		"---@class pkg.Thing\n",
		"---@field name string\n",
		"local Thing = {}\n",
		"Thing.Config = { loud = false }\n",
		"Thing.version = \"1.0\"\n",
		"Thing.init = function(self) return self end\n",
		"---@param t pkg.Thing\n",
		"local function use(t)\n",
		"\tlocal a = t.Config\n",
		"\tlocal b = t.version\n",
		"\tt:init()\n",
		"\treturn a, b\n",
		"end\n",
		"local alias = Thing\n",
		"local held = alias.version\n",
		"return Thing, use\n",
	}, "")
	test.equal(#analyze(source).diagnostics, 0, "every field the table is given is read back")
	test.equal(typeOf(source, "held"), "string", "a top-level write on the class table is definite")
end)

test.it("adds a field a method writes through self", function()
	-- `Package:setFeatures(flags) self.features = flags end` is how a field that only exists at
	-- runtime is declared. The write is learned before the checks read the class, so both the
	-- method that writes it and a later reader agree about it.
	local source = table.concat({
		"---@class pkg.Package\n",
		"local Package = {}\n",
		"---@param flags string[]\n",
		"function Package:setFeatures(flags) self.features = flags end\n",
		"---@param pkg pkg.Package\n",
		"local function use(pkg) return pkg.features end\n",
		"local held = Package.features\n",
		"return Package, use\n",
	}, "")
	test.equal(#analyze(source).diagnostics, 0, "the field self writes is part of the class")
	test.equal(typeOf(source, "held"), "string[]?", "typed by the value the write stores")
end)

test.it("joins the writes several methods make to one field", function()
	local source = table.concat({
		"---@class Counter\n",
		"local Counter = {}\n",
		"function Counter:setNumber() self.value = 1 end\n",
		"function Counter:setString() self.value = \"many\" end\n",
		"local held = Counter.value\n",
		"return Counter\n",
	}, "")
	test.equal(#analyze(source).diagnostics, 0)
	test.equal(typeOf(source, "held"), "nil|number|string", "two writes are two possible values")
end)

test.it("lets a value of the class be given a field", function()
	-- A value of the class that attaches state to itself is describing the class, the same way
	-- `self.extra` in a method does.
	local source = table.concat({
		"---@class Box\n",
		"---@field n number\n",
		"local Box = {}\n",
		"local one = Box\n",
		"one.extra = 2\n",
		"local alias = Box\n",
		"local held = alias.extra\n",
		"return Box, held\n",
	}, "")
	test.equal(#analyze(source).diagnostics, 0, "the write adds the field to the class")
	test.equal(typeOf(source, "held"), "number?", "typed by the written value")
end)

test.it("keeps a declared field's type and checks the write against it", function()
	-- `---@field count number` is a promise; a write to it does not get to change it, and the
	-- write that breaks it is reported where it is written.
	local source = table.concat({
		"---@class Bag\n",
		"---@field count number\n",
		"local Bag = {}\n",
		"Bag.count = 1\n",
		"Bag.count = \"not a number\"\n",
		"local alias = Bag\n",
		"local held = alias.count\n",
		"return Bag\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 1, "only the write that breaks the promise")
	test.truthy(result.diagnostics[1].message:match("declared as number"),
		result.diagnostics[1].message)
	test.equal(typeOf(source, "held"), "number", "and the declaration is still the type")
end)

test.it("learns a field read before the write that adds it", function()
	-- A class is a declaration, not a sequence of statements: an earlier function that reads the
	-- field still finds it when a later statement writes it.
	local source = table.concat({
		"---@class Thing\n",
		"local Thing = {}\n",
		"---@param t Thing\n",
		"local function read(t) return t.later end\n",
		"Thing.later = \"a value\"\n",
		"return Thing, read\n",
	}, "")
	test.equal(#analyze(source).diagnostics, 0)
end)

test.it("does not grow a struct the C declarations did not give a field", function()
	-- A cdef's struct is a promise about a C layout, not a Lua table the program builds: a write
	-- to a member the header never declared is a mistake, not a field.
	local source = table.concat({
		"local ffi = require(\"ffi\")\n",
		"ffi.cdef[[ typedef struct { double x; } Vec; ]]\n",
		"local made = ffi.new(\"Vec\")\n",
		"made.x = 1\n",
		"made.nope = 2\n",
		"return made\n",
	}, "")
	local said = {}
	for _, entry in ipairs(analyze(source).diagnostics) do said[#said + 1] = entry.message end
	test.truthy(table.concat(said, "; "):match("`nope` is not a field of Vec"),
		"the undeclared member is reported: " .. table.concat(said, "; "))
end)

test.it("keeps a learned field optional for values built before the write", function()
	-- A class's field is assigned after the object exists, so an object literal written before
	-- the field is set is still a value of the class. Only `---@field` makes a field required:
	-- `Shape` here has `name` and `next` declared, and `done` learned from a later assignment.
	-- Every `add({ name = "a" })` must fit without it.
	local source = table.concat({
		"---@class Shape\n",
		"---@field name string\n",
		"---@field next Shape?\n",
		"---@param shape Shape\n",
		"local function add(shape) return shape end\n",
		"local first = add({ name = \"a\" })\n",
		"first.next = add({ name = \"b\" })\n",
		"first.done = true\n",
		"local done = first.done\n",
		"return first, done\n",
	}, "")
	test.equal(#analyze(source).diagnostics, 0, "the literal without the learned field is the class")
	test.equal(typeOf(source, "done"), "true", "a read the write dominates is the value written")
end)
