--[[
Tests for reading classes and aliases out of annotations.
]]

local test = require("lde-test")
local doc = require("lye-doc")

local classes = doc.classes
local doctype = require("lye-doc.type")

---@param source string
local function read(source)
	local file = doc.parse(source)
	---@cast file lye.doc.File
	return classes.read(file)
end

--- The fields of a class as `name: type` strings, sorted, so a test can compare them.
---@param namespace lye.doc.Namespace
---@param text string
---@return string[]
local function fields(namespace, text)
	local found = classes.fieldsOf(namespace, text)
	---@cast found table<string, lye.doc.Field>
	local out = {}
	for name, field in pairs(found) do
		---@cast name string
		---@cast field lye.doc.Field
		out[#out + 1] = name .. ": " .. field.type
	end
	table.sort(out)
	return out
end

--- The operator types a class carries, read through a typed parameter: the arena keeps a row's
--- operators as `unknown`, and the test knows this class declared them.
---@param value unknown
---@return table<string, lye.Type>
local function operatorTypes(value)
	assert(type(value) == "table")
	return value
end

test.it("reads a class and its fields", function()
	local namespace = read(table.concat({
		"---@class Point\n",
		"---@field x number\n",
		"---@field y number\n",
		"local Point = {}\n",
	}, ""))
	test.equal(namespace.classes.Point.name, "Point")
	test.equal(#namespace.classes.Point.params, 0)
	test.equal(table.concat(fields(namespace, "Point"), ", "), "x: number, y: number")
end)

test.it("stops a class at the next declaration", function()
	local namespace = read(table.concat({
		"---@class Point\n",
		"---@field x number\n",
		"local Point = {}\n",
		"---@param v number\n",
		"---@field stray number\n",
		"local function f(v) end\n",
	}, ""))
	test.equal(#namespace.classes.Point.fields, 1, "a field after another declaration is not the class's")
end)

test.it("substitutes a type parameter with the argument given", function()
	local namespace = read(table.concat({
		"---@class Box<T>\n",
		"---@field item T\n",
		"local Box = {}\n",
	}, ""))
	test.equal(table.concat(fields(namespace, "Box<number>"), ", "), "item: number")
	test.equal(table.concat(fields(namespace, "Box<string>"), ", "), "item: string")
end)

test.it("reads a bare generic name as unknown", function()
	-- `Box` on its own has to mean something, so its parameter is unknown.
	local namespace = read("---@class Box<T>\n---@field item T\nlocal Box = {}\n")
	test.equal(table.concat(fields(namespace, "Box"), ", "), "item: unknown")
end)

test.it("substitutes every parameter of a multi-parameter class", function()
	local namespace = read("---@class Pair<K, V>:\nlocal Pair = {}\n")
	test.equal(#namespace.classes.Pair.params, 2)
	test.equal(namespace.classes.Pair.params[1], "K")
	test.equal(namespace.classes.Pair.params[2], "V")
end)

test.it("does not rewrite a parameter inside a longer name", function()
	-- `T` must not turn `Table` into `numberable`.
	local namespace = read(table.concat({
		"---@class Box<T>\n",
		"---@field kind string\n",
		"---@field items T\n",
		"---@field name T\n",
		"local Box = {}\n",
	}, ""))
	local text = table.concat(fields(namespace, "Box<number>"), ", ")
	test.equal(text, "items: number, kind: string, name: number")
end)

test.it("keeps a nested generic argument whole", function()
	local namespace = read("---@class Map<K, V>\n---@field value V\nlocal Map = {}\n")
	test.equal(table.concat(fields(namespace, "Map<string, List<number>>"), ", "), "value: List<number>")
end)

test.it("extends a class, parent arguments included", function()
	local namespace = read(table.concat({
		"---@class Animal<T>\n",
		"---@field sound T\n",
		"local Animal = {}\n",
		"---@class Dog: Animal<string>\n",
		"---@field name string\n",
		"local Dog = {}\n",
	}, ""))
	test.equal(namespace.classes.Dog.parent, "Animal<string>")
	test.equal(table.concat(fields(namespace, "Dog"), ", "), "name: string, sound: string")
end)

test.it("lets a child override a parent's field", function()
	local namespace = read(table.concat({
		"---@class Base\n",
		"---@field id number\n",
		"local Base = {}\n",
		"---@class Child: Base\n",
		"---@field id string\n",
		"local Child = {}\n",
	}, ""))
	test.equal(table.concat(fields(namespace, "Child"), ", "), "id: string")
end)

test.it("reads a field's visibility, inline and on its own line", function()
	local namespace = read(table.concat({
		"---@class Account\n",
		"---@field public name string\n",
		"---@field private balance number\n",
		"---@protected\n",
		"---@field secret boolean\n",
		"local Account = {}\n",
	}, ""))
	local found = classes.fieldsOf(namespace, "Account")
	---@cast found table<string, lye.doc.Field>
	test.equal(found.name.visibility, "public")
	test.equal(found.balance.visibility, "private")
	test.equal(found.secret.visibility, "protected")
end)

test.it("carries visibility through extension", function()
	local namespace = read(table.concat({
		"---@class Base\n",
		"---@field private id number\n",
		"local Base = {}\n",
		"---@class Child: Base\n",
		"---@field name string\n",
		"local Child = {}\n",
	}, ""))
	local childFields = classes.fieldsOf(namespace, "Child")
	---@cast childFields table<string, lye.doc.Field>
	test.equal(childFields.id.visibility, "private")
end)

test.it("reads an optional field", function()
	local namespace = read("---@class Ref\n---@field value? number\nlocal Ref = {}\n")
	local found = classes.fieldsOf(namespace, "Ref").value
	test.equal(found.type, "number", "the type it says, without the marker in the text")
	test.equal(found.optional, true, "and a value may leave it out")
end)

test.it("reads an enum as a number and a table on the class that holds it", function()
	local namespace = read(table.concat({
		"---@class Enums\n",
		"---@enum Enums.Format\n",
		"Enums.Format = { RGBA = 1, BGRA = 2 }\n",
		"---@enum Enums.PresentMode\n",
		"Enums.PresentMode = { FIFO = 1 }\n",
	}, ""))
	test.equal(table.concat(fields(namespace, "Enums"), ", "),
	"Format: table<string, number>, PresentMode: table<string, number>")
	local resolve = classes.resolver(namespace)
	---@cast resolve fun(name: string): lye.Type
	test.equal(doctype.display(resolve("Enums.Format")), "number",
	"the enum's own type is the value it holds")
end)

test.it("reads the default marker on the first alias member", function()
	-- The definitions copied from LuaLS write the first member with `|>`; the `>` marks its
	-- default, and it is not part of the text to compare against.
	local namespace = read(table.concat({
		"---@alias openmode\n",
		'---|>"r" # Read mode.\n',
		'---| "w" # Write mode.\n',
	}, ""))
	local resolve = classes.resolver(namespace)
	---@cast resolve fun(name: string): lye.Type
	test.equal(doctype.display(resolve("openmode")), '"r"|"w"')
end)

test.it("reads an alias", function()
	local namespace = read("---@alias Id number|string\n")
	test.equal(namespace.aliases.Id.body, "number|string")
	test.equal(#namespace.aliases.Id.params, 0)
end)

test.it("substitutes the arguments of a generic alias", function()
	local namespace = read("---@alias ArrayOfNumberLike<T: number> T[]\n")
	test.equal(namespace.aliases.ArrayOfNumberLike.body, "T[]", "the limit is not part of the body")
	local resolve = classes.resolver(namespace)
	---@cast resolve fun(name: string): lye.Type
	test.equal(doctype.display(resolve("ArrayOfNumberLike<number>")), "number[]")
	test.equal(doctype.display(resolve("ArrayOfNumberLike<string>")), "string[]")
	test.equal(doctype.display(resolve("ArrayOfNumberLike")), "unknown[]",
	"an alias with no argument holds unknown, as a class does")
end)

test.it("substitutes a class's parameters into a method added after it was built", function()
	-- `function Box:get()` is written after the class, and a Box<number> built before it has
	-- already had its fields read. The method has to arrive as `number`, not as the raw `T`.
	local namespace = read("---@class Box<T>\nlocal Box = {}\n")
	local resolve = classes.resolver(namespace)
	local built = assert(resolve("Box<number>"))
	classes.evolve(namespace, "Box", "get", doctype.fn({}, doctype.extern("T")))
	local get = assert(built:field("get"))
	test.equal(doctype.display(get:returns()), "number")
end)

test.it("uses a generic parameter's default when none is written", function()
	local namespace = read("---@alias Box<T = number> { value: T }\n")
	local resolve = classes.resolver(namespace)
	local box = resolve("Box")
	local boxedBoolean = resolve("Box<boolean>")
	---@cast box lye.Type
	---@cast boxedBoolean lye.Type
	test.equal(doctype.display(assert(doctype.fieldOf(box, "value"))), "number")
	test.equal(doctype.display(assert(doctype.fieldOf(boxedBoolean, "value"))), "boolean")
end)

test.it("reads an alias that names a class declared below it", function()
	local namespace = read(table.concat({
		"---@alias Ids Point[]\n",
		"---@class Point\n",
		"---@field x number\n",
		"local Point = {}\n",
	}, ""))
	local resolve = classes.resolver(namespace)
	---@cast resolve fun(name: string): lye.Type
	test.equal(doctype.display(resolve("Ids")), "Point[]",
	"the body is resolved where it is used, so a class below it is found")
end)

test.it("answers nothing for a class it does not know", function()
	local namespace = read("---@class Point\nlocal Point = {}\n")
	test.equal(next(classes.fieldsOf(namespace, "Missing")), nil)
end)

test.it("resolves every name a run of files declares against the whole run", function()
	-- A class another file declares is what its fields are, not its name: a reader that merges the
	-- run — `lye check` reads a batch this way and the LSP reads the workspace this way — hands an
	-- analysis these types rather than the names alone, so a table built for one is checked
	-- against what the class says.
	local point = doc.parse("---@class Point\n---@field x number\nlocal Point = {}\n")
	---@cast point lye.doc.File
	local aliases = doc.parse("---@alias Points Point[]\n")
	---@cast aliases lye.doc.File
	local declared = classes.declare({ point, aliases })
	---@cast declared table<string, lye.Type>
	local classType = declared.Point
	---@cast classType { variant: string, fields: table<string, lye.Type> }
	test.equal(classType:kind(), doctype.KIND.class, "the class is the class")
	test.equal(doctype.display(classType:field("x")), "number", "with the field it declares")
	local aliasType = declared.Points
	---@cast aliasType { type: { variant: string, name: string } }
	test.equal(aliasType:element():kind(), doctype.KIND.class, "and the alias read the other file's class")
	test.equal(aliasType:element():name(), "Point")
end)

test.it("keeps the name of a parameter that carries a limit", function()
	local namespace = read("---@class Box<T: number>\n---@field item T\nlocal Box = {}\n")
	test.equal(namespace.classes.Box.name, "Box")
	test.equal(table.concat(namespace.classes.Box.params, ","), "T",
	"the limit is not part of the parameter's name")
	local resolve = classes.resolver(namespace)
	local boxType = resolve("Box<string>")
	---@cast boxType { fields: table<string, lye.Type> }
	test.equal(doctype.display(boxType:field("item")), "string")
end)

test.it("reads a class whose name carries the internal marker", function()
	-- The marker says how a name is used, not what it is called, so the class is the one named
	-- `file`: a definition writing `ffi.cdata*` and a reader writing `ffi.cdata` have to mean the
	-- same class, or a value of one is not a value of the other.
	local namespace = read("---@class file*\nlocal file = {}\n")
	test.equal(namespace.classes["file"] ~= nil, true, "`file*` is a class the definitions declare")
	test.equal(namespace.classes["file*"], nil, "and it is not a second class of its own")
	test.equal(classes.resolve(namespace, "file*") ~= nil, true, "either spelling resolves")
	test.equal(classes.resolve(namespace, "file") ~= nil, true)
end)

test.it("reads a const parameter and what limits it", function()
	local params, constraints, consts = classes.readParams("A, const B: number")
	test.equal(table.concat(params, ","), "A,B")
	test.equal(consts.B, true, "the marked one takes a value")
	test.equal(consts.A, nil, "and the other takes a type")
	test.equal(constraints.B, "number")
end)

test.it("substitutes an argument into arithmetic in a type", function()
	local namespace = read("---@alias F<A, const B: number> { x: A[], y: B + 2 }\n")
	local resolve = classes.resolver(namespace)
	---@cast resolve fun(name: string): lye.Type
	local types = doctype
	test.equal(types.display(resolve("F<string, 5>")), "{ x: string[], y: 7 }",
	"the arithmetic is worked out where the type is used")
	test.equal(types.display(resolve("F<string, 40 + 2>")), "{ x: string[], y: 44 }",
	"and an argument may be an expression itself")
end)

test.it("reads the operators a class declares", function()
	local namespace = read(table.concat({
		"---@class Vec\n",
		"---@operator add(number): number\n",
		"---@operator unm(): Vec\n",
		"---@field x number\n",
		"local Vec = {}\n",
	}, ""))
	local vecClass = namespace.classes.Vec
	---@cast vecClass { operators: table<string, string> }
	test.equal(vecClass.operators.add, "(number): number")
	local resolve = classes.resolver(namespace)
	local vec = assert(resolve("Vec"))
	local operators = operatorTypes(vec:operators())
	test.equal(doctype.display(assert(operators.add)), "fn(number) -> number",
	"the signature is read as the callable the operator is")
	test.equal(doctype.display(assert(operators.unm)), "fn() -> Vec")
end)

test.it("marks a field the annotation above it deprecates", function()
	local namespace = read(table.concat({
		"---@class Config\n",
		"---@field name string\n",
		"---@deprecated\n",
		"---@field legacy number\n",
		"local Config = {}\n",
	}, ""))
	local found = classes.fieldsOf(namespace, "Config")
	---@cast found table<string, lye.doc.Field>
	test.equal(found.legacy and found.legacy.deprecated, true, "the marker belongs to the field below it")
	test.equal(found.name and found.name.deprecated, nil, "and not to the one above")
end)

test.it("reads a field with the parameter's default when the name leaves it out", function()
	local namespace = read(table.concat({
		"---@class Fallback\n",
		"---@field name string\n",
		"---@class Box<T = Fallback>\n",
		"---@field item T\n",
		"local Box = {}\n",
	}, ""))
	test.equal(table.concat(fields(namespace, "Box"), ","), "item: Fallback",
	"`Box` is `Box<Fallback>`, not a box of nothing")
end)

test.it("reads another file's generic class with the arguments this file writes", function()
	local base = doc.parse(table.concat({
		"---@class Slot<S>\n",
		"---@field state S\n",
		"local Slot = {}\n",
	}))
	---@cast base lye.doc.File
	local state = doc.parse("---@class MenuState\n---@field anchor number\nlocal MenuState = {}\n")
	---@cast state lye.doc.File
	local declared = classes.declare({ base, state })
	local use = read("---@class Menu\n---@field slot Slot<MenuState>\nlocal Menu = {}\n")
	local resolve = classes.resolver(use, declared)
	local slot = assert(resolve("Slot<MenuState>"))
	local fields = slot:fields()
	test.equal(doctype.display(assert(fields.state)), "MenuState",
		"the argument is the class this file names")
end)

test.it("merges two declarations of one class", function()
	-- A build declares the part of a class it uses and the library it links declares the rest.
	-- Both field sets are the class, whichever file the run read first.
	local minimal = assert(doc.parse("---@class Dup\n---@field load fun(self: Dup, code: string): string\nlocal A = {}\n"))
	local full = assert(doc.parse("---@class Dup\n---@field L number?\n---@field eval fun(self: Dup, code: string): string\nlocal B = {}\n"))
	local classType = assert(doctype.asType(classes.declare({ minimal, full }).Dup))
	test.equal(doctype.display(assert(classType:field("load"))), "fn(Dup, string) -> string")
	test.equal(doctype.display(assert(classType:field("L"))), "number?")
	test.equal(doctype.display(assert(classType:field("eval"))), "fn(Dup, string) -> string")
end)

test.it("merges a class declared again in the same file", function()
	-- LuaLS-style augmentation: a second `---@class Same` adds fields; it does not replace the
	-- declaration above it.
	local namespace = read(table.concat({
		"---@class Same\n",
		"---@field a number\n",
		"---@class Same\n",
		"---@field b number\n",
	}))
	test.equal(table.concat(fields(namespace, "Same"), ", "), "a: number, b: number")
end)
