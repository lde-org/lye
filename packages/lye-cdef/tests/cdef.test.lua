require("lye-lexer.testing.setup")
local test = require("lde-test")
local cdef = require("lye-cdef")
---@param text string
local function parse(text)
	return cdef.parse(text)
end
---@param namespace lye.cdef.Namespace
---@param type string
---@param field string
local function memberType(namespace, type, field)
	local found = cdef.resolve(namespace, type)
	---@type { name: string, type: lye.cdef.Type, bits: integer? }[]
	local members = found and found.fields or {}
	for _, member in ipairs(members) do
		if member.name == field then return cdef.notation(namespace, member.type) end
	end
end
test.it("keeps callback types through typedefs and arrays of function pointers", function()
	local namespace = parse([[
typedef int32_t (*count_fn)(void *);
typedef int32_t (*counts_fn[2])(void *);
struct Ops {
	count_fn Count;
	count_fn Counts[2];
	int32_t (*Inline[2])(void *);
	counts_fn InlineArray;
};
]])
	local text = cdef.annotations(namespace)
	test.truthy(text:match("---@field Count count_fn"), text)
	test.truthy(text:match("---@field Counts ffi%.array<count_fn, 2>"), text)
	test.falsy(text:match("---@field Inline ffi%.array<ffi%.cb%*, 2>"), text)
	local callbackClass = text:match("---@field Inline ffi%.array<([%w_%.]+), 2>")
	test.truthy(callbackClass, text)
	local escaped = callbackClass:gsub("%.", "%%.")
	test.truthy(text:match("---@class " .. escaped .. ": ffi%.cb%*"), text)
	test.truthy(text:match("---@field __call fun%(self: " .. escaped .. ", p1: ffi%.ptr<unknown>%): number"), text)
	test.falsy(text:match("---@alias counts_fn ffi%.array<ffi%.cb%*, 2>"), text)
	local arrayClass = text:match("---@alias counts_fn ffi%.array<([%w_%.]+), 2>")
	test.truthy(arrayClass, text)
	test.truthy(text:match("---@class " .. arrayClass:gsub("%.", "%%.") .. ": ffi%.cb%*"), text)
end)
test.it("evaluates the expressions a header writes down", function()
	local namespace = parse("enum Flags { A = 1 << 3, B = A | 4, C = (2 + 2) * 2 };")
	test.equal(namespace.constants.A, 8)
	test.equal(namespace.constants.B, 12)
	test.equal(namespace.constants.C, 8)
end)
test.it("reads bitfields, qualifiers and unnamed members", function()
	local namespace = parse("struct Bits { unsigned int a : 3; const char *name; };")
	test.equal(assert(assert(assert(cdef.resolve(namespace, "Bits")).fields)[1]).bits, 3)
	test.equal(memberType(namespace, "Bits", "name"), "ffi.ptr<ffi.char>")
	local nested = parse("struct Outer { struct { int x; } inner; };")
	test.equal(memberType(nested, "Outer", "inner"), "{ x: number }")
end)
test.it("reads a plain char with the target ABI's signedness", function()
	-- 0xFF in a plain `char` is -1 where `char` is signed (x86, Apple) and 255 where it is
	-- unsigned (ARM and PowerPC Linux): an array of that size is an error only on the first.
	---@param sample string
	---@param unsignedChar boolean
	---@return string
	local function strictError(sample, unsignedChar)
		local namespace = cdef.parse(sample, nil, { strict = true, unsignedChar = unsignedChar })
		return namespace.error and namespace.error.message or ""
	end
	local plain = "static const char c = 0xFF; int x[c];"
	test.equal(strictError(plain, false), "size of C type is unknown or too large")
	test.equal(strictError(plain, true), "")
	test.equal(strictError("static const signed char c = 0xFF; int x[c];", true),
		"size of C type is unknown or too large", "`signed char` is signed on every target")
end)
test.it("reads a type written as a string", function()
	local namespace = parse("typedef struct { double x, y; } Vec;")
	local vecType = cdef.typeOf(namespace, "Vec")
	---@cast vecType lye.cdef.Type
	test.equal(cdef.className(vecType), "Vec")
	local pointer = cdef.typeOf(namespace, "Vec *")
	---@cast pointer lye.cdef.Type
	test.equal(pointer.kind, "pointer")
	test.equal(cdef.className(pointer), "Vec")
	local constPointer = cdef.typeOf(namespace, "const Vec *")
	---@cast constPointer lye.cdef.Type
	test.equal(cdef.className(constPointer), "Vec")
	local array = cdef.typeOf(namespace, "unsigned char[4]")
	---@cast array lye.cdef.Type
	test.equal(array.kind, "array")
	test.equal(array.length, 4)
	local vla = cdef.typeOf(namespace, "unsigned char[?]")
	---@cast vla lye.cdef.Type
	test.equal(vla.kind, "array", "LuaJIT's variable-length array is an array too")
	test.equal(vla.length, nil, "its length comes from the constructor")
	test.equal(cdef.notation(namespace, vla), "ffi.array<ffi.uint8_t>")
	test.equal(cdef.typeOf(namespace, "never_declared"), nil, "a name the block never declared")
	test.equal(cdef.typeOf(namespace, ""), nil)
end)
return true
