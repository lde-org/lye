--[[
	Predicates on calls written through a field or a method.

	`---@return v is T` and `---@return v is -T` say what a call proves about one of its
	arguments, and that promise is about the callable rather than about the name it is written
	under: `test.truthy(v)` narrows `v` the way `assert(v)` does, and `obj:check(v)` maps its
	arguments the way it passes them.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/field-predicates.lua"

---@param source string
---@param prepared lye.analyzer.Prelude?
---@param modules (fun(name: string): lye.Type?)?
local function analyze(source, prepared, modules)
	local result = lye.analyze(source, prepared, nil, modules, nil, nil, nil, nil, nil, nil, { uri = URI })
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

--- The type a name has where it is written, which is which declaration is in scope there.
---@param result lye.analyzer.Result
---@param name string
---@param offset integer
---@return string? type
local function typeAt(result, name, offset)
	local variable = lye.lookupAt(result, name, offset)
	return variable and types.display(lye.typeAt(result, variable, offset))
end

---@param result lye.analyzer.Result
local function messages(result)
	local list = {}
	for _, entry in ipairs(result.diagnostics) do list[#list + 1] = entry.message end
	return table.concat(list, "\n")
end

test.it("narrows a parameter after a call through a field", function()
	local source = table.concat({
		"local t = {}\n",
		"---@param value unknown\n",
		"---@param msg string?\n",
		"---@return value is -false|nil\n",
		"function t.truthy(value, msg) end\n",
		"---@param v number?\n",
		"local function use(v)\n",
		"\tt.truthy(v, \"msg\")\n",
		"\tlocal after = v + 1\n",
		"\treturn after\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeAt(result, "v", assert(source:find("local after", 1, true))), "number")

	-- The same program without the call: the narrowing is the call's doing, not the annotation's.
	local without = analyze(table.concat({
		"local t = {}\n",
		"---@param value unknown\n",
		"---@param msg string?\n",
		"---@return value is -false|nil\n",
		"function t.truthy(value, msg) end\n",
		"---@param v number?\n",
		"local function use(v)\n",
		"\treturn v + 1\n",
		"end\n",
	}, ""))
	test.truthy(messages(without):match("this value may be nil"), messages(without))
end)

test.it("narrows the parameter a method call passes, not its receiver", function()
	-- The predicate names the second parameter: a reader that treated the receiver as argument one
	-- would look at `"k"`, which is not a name and narrows nothing.
	local source = table.concat({
		"local obj = {}\n",
		"---@param kind string\n",
		"---@param v number?\n",
		"---@return v is -nil\n",
		"function obj:check(kind, v) end\n",
		"---@param v number?\n",
		"local function use(v)\n",
		"\tobj:check(\"k\", v)\n",
		"\tlocal after = v + 1\n",
		"\treturn after\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeAt(result, "v", assert(source:find("local after", 1, true))), "number")
end)

test.it("narrows a parameter after a function assigned to a field", function()
	-- `t.truthy = function(value)` is a declaration like any other, and its annotations are the
	-- contract a caller reads through the field.
	local source = table.concat({
		"local t = {}\n",
		"---@param value unknown\n",
		"---@return value is -false|nil\n",
		"t.truthy = function(value) end\n",
		"---@param v number?\n",
		"local function use(v)\n",
		"\tt.truthy(v)\n",
		"\tlocal after = v + 1\n",
		"\treturn after\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeAt(result, "v", assert(source:find("local after", 1, true))), "number")
end)

test.it("narrows both branches of a condition through a field", function()
	local source = table.concat({
		"local t = {}\n",
		"---@param value string|number\n",
		"---@return value is string\n",
		"function t.isString(value) end\n",
		"---@param v string|number\n",
		"local function describe(v)\n",
		"\tif t.isString(v) then\n",
		"\t\tlocal held = v\n",
		"\telse\n",
		"\t\tlocal other = v\n",
		"\tend\n",
		"\tif not t.isString(v) then\n",
		"\t\tlocal inverted = v\n",
		"\tend\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeAt(result, "v", assert(source:find("local held", 1, true))), "string")
	test.equal(typeAt(result, "v", assert(source:find("local other", 1, true))), "number",
		"the else of a predicate is what the type leaves")
	test.equal(typeAt(result, "v", assert(source:find("local inverted", 1, true))), "number",
		"`not` swaps which branch the predicate holds in")
end)

test.it("reads a predicate from a function another file exports", function()
	local moduleText = table.concat({
		"local test = {}\n",
		"---@param value unknown\n",
		"---@param msg string?\n",
		"---@return value is -false|nil\n",
		"function test.truthy(value, msg) end\n",
		"---@param value string|number\n",
		"---@return value is string\n",
		"function test.isString(value) end\n",
		"return test\n",
	}, "")
	local moduleType = assert(lye.analyze(moduleText, nil, nil, nil, nil, nil, true).module)
	local modules = { ["fake-test"] = moduleType }
	local source = table.concat({
		"local test = require(\"fake-test\")\n",
		"---@param v number?\n",
		"local function f(v)\n",
		"\ttest.truthy(v, \"msg\")\n",
		"\tlocal after = v + 1\n",
		"\treturn after\n",
		"end\n",
		"---@param v string|number\n",
		"local function g(v)\n",
		"\tif test.isString(v) then\n",
		"\t\tlocal held = v\n",
		"\telse\n",
		"\t\tlocal other = v\n",
		"\tend\n",
		"end\n",
	}, "")
	local result = analyze(source, nil, function(name) return modules[name] end)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeAt(result, "v", assert(source:find("local after", 1, true))), "number")
	test.equal(typeAt(result, "v", assert(source:find("local held", 1, true))), "string")
	test.equal(typeAt(result, "v", assert(source:find("local other", 1, true))), "number")
end)

test.it("reads a predicate a definition declares for a field", function()
	-- A `---@meta` file is how a library's callables are described, and its class fields are the
	-- types a document reaches by name.
	local prelude = lye.prelude({
		faketest = table.concat({
			"---@meta faketest\n",
			"---@class faketestlib\n",
			"local test = {}\n",
			"---@param value unknown\n",
			"---@return value is -false|nil\n",
			"function test.truthy(value) end\n",
			"return test\n",
		}, ""),
	})
	local source = table.concat({
		"---@type faketestlib\n",
		"local test\n",
		"---@param v number?\n",
		"local function f(v)\n",
		"\ttest.truthy(v)\n",
		"\tlocal after = v + 1\n",
		"\treturn after\n",
		"end\n",
	}, "")
	local result = analyze(source, prelude)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeAt(result, "v", assert(source:find("local after", 1, true))), "number")
end)

test.it("reads a definition method's predicate past its receiver", function()
	-- A definition writes a library method as a plain function whose first parameter is the
	-- subject, so `f:check(v)` fills `self` and `v` is the second parameter the predicate names.
	local prelude = lye.prelude({
		fakelib = table.concat({
			"---@meta fakelib\n",
			"---@class fakelib\n",
			"local f = {}\n",
			"---@param self fakelib\n",
			"---@param v number?\n",
			"---@return v is -nil\n",
			"function f.check(self, v) end\n",
			"return f\n",
		}, ""),
	})
	local source = table.concat({
		"---@type fakelib\n",
		"local f\n",
		"---@param v number?\n",
		"local function use(v)\n",
		"\tf:check(v)\n",
		"\tlocal after = v + 1\n",
		"\treturn after\n",
		"end\n",
	}, "")
	local result = analyze(source, prelude)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeAt(result, "v", assert(source:find("local after", 1, true))), "number")
end)

test.it("takes false and nil out of a type", function()
	local source = table.concat({
		"local t = {}\n",
		"---@param value unknown\n",
		"---@return value is -false|nil\n",
		"function t.truthy(value) end\n",
		"---@param a number?\n",
		"---@param b boolean?\n",
		"---@param c unknown\n",
		"---@param d string|false|nil\n",
		"local function exclusions(a, b, c, d)\n",
		"\tt.truthy(a)\n",
		"\tt.truthy(b)\n",
		"\tt.truthy(c)\n",
		"\tt.truthy(d)\n",
		"\tlocal ra = a\n",
		"\tlocal rb = b\n",
		"\tlocal rc = c\n",
		"\tlocal rd = d\n",
		"\treturn ra, rb, rc, rd\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	local at = assert(source:find("local ra", 1, true))
	test.equal(typeAt(result, "a", at), "number")
	test.equal(typeAt(result, "b", at), "true", "a boolean without false is true")
	test.equal(typeAt(result, "c", at), "unknown", "nothing else about an unknown can be written down")
	test.equal(typeAt(result, "d", at), "string")

	-- What the unknown gained is the fact that it is truthy: it still renders and checks as
	-- `unknown`, but a falsy value is ruled out.
	local variable = assert(lye.lookupAt(result, "c", at))
	local held = lye.typeAt(result, variable, at)
	test.truthy(types.isNarrowed(held), "the unknown remembers what was ruled out")
	test.equal(held:isTruthy(), true)
end)

test.it("narrows the receiver of a method call after a field predicate", function()
	-- The predicate's facts are added once typing settled, so a method call's receiver is read
	-- through the flow those facts reach: the value `x:upper()` is written on is a string.
	local prelude = lye.prelude({
		defs = table.concat({
			"---@class stringlib\n",
			"---@field upper fun(s: string): string\n",
			"string = {}\n",
		}, ""),
	})
	local source = table.concat({
		"local t = {}\n",
		"---@param value unknown\n",
		"---@return value is -false|nil\n",
		"function t.truthy(value) end\n",
		"---@return string?\n",
		"local function s() return nil end\n",
		"local x = s()\n",
		"t.truthy(x ~= nil)\n",
		"local upper = x:upper()\n",
		"return upper\n",
	}, "")
	local result = analyze(source, prelude)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeAt(result, "upper", #source), "string")
end)

test.it("narrows a local built from a field a field predicate proves", function()
	-- `built` stores the read at its declaration, which typing worked out before the fact was
	-- added. The name is typed again against the fact, so `built.name` is a string.
	local source = table.concat({
		"local t = {}\n",
		"---@param value unknown\n",
		"---@return value is -false|nil\n",
		"function t.truthy(value) end\n",
		"---@class R\n",
		"---@field portfile { name: string }?\n",
		"---@type R\n",
		"local result = { portfile = nil }\n",
		"t.truthy(result.portfile)\n",
		"local built = result.portfile\n",
		"local name = built.name\n",
		"return name\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeAt(result, "name", #source), "string")
end)
