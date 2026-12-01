--[[
	Regression tests for the solver defects in ISSUES.md sections 1, 6 and 7.3: `fits` recursion,
	class parents, side-effect-free comparison, index-signature keys, the depth cap, `??`, constant
	folding and the display of a computed key. Each pins the algebra the analyzer builds on.
]]

local test = require("lde-test")
local doctype = require("lye-doc.type")

---@param name string
---@param fields table<string, lye.Type>?
---@param parents lye.Type[]?
local function class(name, fields, parents)
	return doctype.classType(name, {}, fields or {}, parents or {})
end

---@param text string
local function parse(text)
	local held = doctype.parse(text)
	---@cast held lye.Type
	return held
end

test.it("compares a pair again after its first answer was false", function()
	-- The pair was recorded when the constraint was first asked and never cleared, so the same
	-- class in a second union member was accepted without a comparison: `{ a: Str, b: Str }` fits
	-- `{ a: Vec } | { b: Vec }`, and a `Str[]` fits a `Vec[] | table<string, Vec>`.
	local Vec = class("Vec", { x = doctype.NUMBER })
	local Str = class("Str", { s = doctype.STRING })

	local shape = doctype.union({ doctype.object({ a = Vec }), doctype.object({ b = Vec }) })
	test.equal(doctype.satisfies(doctype.object({ a = Str, b = Str }), shape), false,
		"the second member is compared, not assumed to fit")

	local map = doctype.union({
		doctype.array(Vec),
		doctype.object({}, { key = "any", type = Vec }),
	})
	test.equal(doctype.satisfies(doctype.array(Str), map), false,
		"and so is the value of the second union member")
end)

test.it("fits a value to a builtin parent but not to a parent class", function()
	local Animal = class("Animal")
	local Dog = class("Dog", { breed = doctype.STRING }, { Animal })
	local Cat = class("Cat", {}, { Animal })
	test.equal(doctype.satisfies(Dog, Animal), true, "a subclass still fits its parent")
	test.equal(doctype.satisfies(Cat, Dog), false, "a sibling does not fit")
	test.equal(doctype.satisfies(Animal, Dog), false, "nor does the parent")

	-- `---@class ffi.cdecl*: string` is a string, so a string is what it takes; this is the rule
	-- the parent walk was written for.
	local cdecl = class("ffi.cdecl*", {}, { class("string") })
	test.equal(doctype.satisfies(doctype.STRING, cdecl), true)
	test.equal(doctype.satisfies(doctype.NUMBER, cdecl), false)
end)

test.it("fits a runtime handle class to userdata", function()
	local file = class("file*")
	test.equal(doctype.satisfies(file, parse("userdata")), true)
	test.equal(doctype.satisfies(file, parse("string")), false)
end)

test.it("does not promote a placeholder a failed comparison probed", function()
	local probe = doctype.mutable()
	local have = doctype.fn({ probe }, doctype.STRING)
	local wanted = doctype.fn({ doctype.STRING }, doctype.NUMBER)
	test.equal(doctype.satisfies(have, wanted), false)
	test.equal(probe:kind(), doctype.KIND.unknown, "the answer rejected the comparison, so nothing was learned")
	test.equal(doctype.isMutable(probe), true)
end)

test.it("leaves a mutable constraint unpromoted by satisfies", function()
	-- A comparison is a question. The caller that means to commit the answer calls `promote`
	-- itself, so which question reached the placeholder first cannot fix it.
	local probe = doctype.mutable()
	test.equal(doctype.satisfies(doctype.STRING, probe), true)
	test.equal(probe:kind(), doctype.KIND.unknown)
	test.equal(doctype.satisfies(doctype.NUMBER, probe), true, "an unknown fits either type")
	test.equal(probe:kind(), doctype.KIND.unknown)
end)

test.it("compares the key type of an index signature", function()
	test.equal(doctype.satisfies(doctype.array(doctype.NUMBER), parse("table<string, number>")), false,
		"a list is not a table of string keys")
	test.equal(doctype.satisfies(doctype.array(doctype.NUMBER), parse("{ [string]: number }")), false)
	test.equal(doctype.satisfies(doctype.array(doctype.STRING), parse("{ [integer]: string }")), true)
	test.equal(doctype.satisfies(doctype.array(doctype.STRING), parse("table<any, string>")), true)
	test.equal(doctype.satisfies(doctype.object({ a = doctype.NUMBER }), parse("table<string, number>")), true,
		"a named field is a string key")
end)

test.it("does not answer a pair past the depth cap with true", function()
	local left, right = doctype.NUMBER, doctype.STRING
	for _ = 1, 70 do
		left = doctype.array(left)
		right = doctype.array(right)
	end
	test.equal(doctype.satisfies(left, right), false, "nothing past the cap has been shown to fit")
end)

test.it("reads `??` as the left side without nil", function()
	test.equal(doctype.display(doctype.binaryResult("??", doctype.NIL_TYPE, doctype.numberValue(5))), "5")
	local optional = doctype.union({ doctype.NUMBER, doctype.NIL_TYPE })
	test.equal(doctype.display(doctype.binaryResult("??", optional, doctype.numberValue(0))), "number")
	test.equal(doctype.display(doctype.binaryResult("??", doctype.STRING, doctype.NIL_TYPE)), "string?",
		"a nil fallback leaves the result optional")
end)

test.it("does not fold a number no value can be", function()
	test.equal(doctype.display(doctype.binaryResult("/", doctype.numberValue(1), doctype.numberValue(0))), "number")
	test.equal(doctype.display(doctype.binaryResult("/", doctype.numberValue(0), doctype.numberValue(0))), "number")
	test.equal(doctype.display(doctype.binaryResult("*", doctype.numberValue(1e308), doctype.numberValue(10))), "number")
	test.equal(doctype.display(doctype.operation("/", doctype.numberValue(1), doctype.numberValue(0))), "number",
		"a const generic's operation follows the same rule")
	test.equal(doctype.display(doctype.binaryResult("/", doctype.numberValue(4), doctype.numberValue(2))), "2",
		"a finite fold is still the number it is")
end)

test.it("prints the type of a union key in a table", function()
	local key = doctype.union({ doctype.STRING, doctype.NUMBER })
	local map = doctype.object({}, { key = "union", keyType = key, type = doctype.STRING })
	test.equal(doctype.display(map), "table<number|string, string>")
end)

test.it("drops the display cache when a type is promoted", function()
	doctype.enableDisplayCache()
	local held = doctype.mutable()
	test.equal(doctype.display(held), "unknown")
	doctype.promote(held, doctype.NUMBER)
	test.equal(doctype.display(held), "number", "a promoted type is not what it used to render as")
	doctype.disableDisplayCache()
end)
