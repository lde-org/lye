--[[
	What a reader of an `ffi.metatype` instance sees: the class its `__index` table declares, the
	C fields, the operators, and the method check the analyzer makes from them.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

---@param source string
local function analyze(source)
	-- The workspace's method index is what lets the analyzer say a class is complete. An editor
	-- has one; a test says so with an empty table.
	return lye.analyze(source, nil, nil, nil, nil, nil, nil, nil, nil, nil, { methods = {} })
end

---@param result lye.analyzer.Result
---@param source string
---@param name string
---@return string?
local function typeOf(result, source, name)
	for _, variable in ipairs(result.variables) do
		if variable.name == name then
			return types.display(assert(lye.typeAt(result, variable, #source)))
		end
	end
end

local SOURCE = table.concat({
	'local ffi = require("ffi")\n',
	"ffi.cdef[[\n",
	"\tstruct lye_type_ref { int x; int y; };\n",
	"]]\n",
	"---@class lye.Type\n",
	"---@field id integer\n",
	"local Methods = {}\n",
	"---@param self lye.Type\n",
	"---@param n integer\n",
	"---@return number\n",
	"function Methods:kind(n) return n end\n",
	'local Ref = ffi.metatype("struct lye_type_ref", {\n',
	"\t__index = Methods,\n",
	"\t---@return number\n",
	"\t__add = function(a, b) return 1 end,\n",
	"\t__eq = function(a, b) return true end,\n",
	"})\n",
	"local held = Ref()\n",
	"local id = held.id\n",
	"local kinded = held:kind(1)\n",
	"local added = held + held\n",
	"local equal = held == held\n",
	'local made = ffi.new("struct lye_type_ref")\n',
	'local pointer = ffi.cast("struct lye_type_ref *", nil)\n',
	'local ctype = ffi.typeof("struct lye_type_ref")\n',
	"local viaTypeof = ctype()\n",
	"local bad = held:nope()\n",
	"---@param value lye.Type\n",
	"local function take(value) return value:kind(2) end\n",
	"local taken = take(held)\n",
}, "")

test.it("reads a metatype instance as the class its __index table declares", function()
	local result = analyze(SOURCE)
	test.equal(typeOf(result, SOURCE, "held"), "lye.Type", "the class name is the instance's identity")
	test.equal(typeOf(result, SOURCE, "id"), "number", "a C field is still readable")
	test.equal(typeOf(result, SOURCE, "kinded"), "number", "a method returns what its annotation says")
	test.equal(typeOf(result, SOURCE, "added"), "number", "and the metatable's __add types the operator")
	test.equal(typeOf(result, SOURCE, "equal"), "boolean", "__eq does not change a comparison's answer")
	test.equal(typeOf(result, SOURCE, "made"), "lye.Type",
		"every later instance of the C type carries the metatype")
	test.equal(typeOf(result, SOURCE, "pointer"), "lye.Type", "a cast to a pointer of it is the instance")
	test.equal(typeOf(result, SOURCE, "viaTypeof"), "lye.Type", "a ctype from ffi.typeof makes it too")
	test.equal(typeOf(result, SOURCE, "taken"), "number", "an annotated parameter accepts the instance")

	local missing
	for _, entry in ipairs(result.diagnostics) do
		if entry.message:find("nope", 1, true) then missing = entry end
	end
	test.truthy(missing, "a method the class does not declare is reported")
	test.equal(missing and missing.message, "`nope` is not a field of lye.Type")
end)

test.it("types a computed C type string from the overload's return", function()
	-- A ctype named at run time is not a string node the ffi plugin can read, so `ffi.new` falls
	-- back to the definition's signatures. An overload that names no return made the value `any`,
	-- and every later use of the array a use of an any; the overload says what a made value is.
	local prelude = lye.prelude({
		ffi = table.concat({
			"---@meta ffi\n",
			"---@class ffi.cdata*: userdata\n",
			"---@class ffi.ctype*: userdata\n",
			"---@class ffi.cdecl*: string\n",
			"---@alias ffi.ct* ffi.ctype*|ffi.cdecl*|ffi.cdata*\n",
			"ffi = {}\n",
			"---@overload fun(ct: ffi.ct*, init: unknown, ...: unknown): ffi.cdata*\n",
			"function ffi.new(ct: ffi.ct*, nelem?: integer, init?: unknown, ...: unknown): ffi.cdata* end\n",
		}, ""),
	})
	local source = table.concat({
		"---@param elementType string\n",
		"---@param count integer\n",
		"local function grow(elementType, count)\n",
		'\tlocal array = ffi.new(elementType .. "[?]", count)\n',
		"\treturn array\n",
		"end\n",
		'local made = grow("int", 4)\n',
		"return made\n",
	}, "")
	local result = lye.analyze(source, prelude)
	test.equal(typeOf(result, source, "array"), "ffi.cdata*",
		"the overload's return types the value the definition makes")
	test.equal(typeOf(result, source, "made"), "ffi.cdata*", "and the function that hands it back")
	test.equal(#result.diagnostics, 0)
end)

return true
