--[[
	Tests for writing a type graph out and reading it back.
]]

local test = require("lde-test")
local sequel = require("lye-doc.serial")

local types = require("lye-doc.type")

---@param value lye.Type
local function roundTrip(value)
	local text = assert(sequel.write(value))
	local back = assert(sequel.read(text))
	return assert(types.isType(back) and back, "round trip did not give a type")
end

test.it("gives back a type as the type it was", function()
	local class = types.classType("Vec", {}, { x = types.NUMBER, y = types.NUMBER }, {}, {})
	local written = roundTrip(class)
	test.equal(types.display(written), "Vec")
	test.equal(types.display(assert(written:field("x"))), "number")
	test.equal(written:kind(), types.KIND.class)
end)

test.it("writes the same graph as the same bytes however it was built", function()
	-- A map built by two analyses has its fields in whatever order `pairs` happens to give them.
	-- The bytes are a cache key, so the order they were inserted in must not be part of it.
	local first = { beta = "two", alpha = "one", nested = { z = 3, y = 2, x = 1 } }
	local second = { nested = { x = 1, z = 3, y = 2 }, alpha = "one", beta = "two" }
	test.equal(assert(sequel.write(first)), assert(sequel.write(second)),
		"two insertion orders are one entry")
end)

test.it("writes a graph it read back as the bytes it read", function()
	local value = { list = { "a", "b" }, alpha = "one", nested = { z = 3, y = 2 } }
	local text = assert(sequel.write(value))
	test.equal(assert(sequel.write(assert(sequel.read(text)))), text,
		"a round trip is the same bytes, not only the same fields")
end)

test.it("keeps a type that holds itself in one piece", function()
	-- A class with a field of its own type is a cycle, and the chunk has to make every table
	-- before it points one at another.
	local node = types.classType("Node", {}, {}, {}, {})
	node:setField("next", node)
	local written = roundTrip(node)
	test.equal(written:field("next"), written)
end)

test.it("gives a builtin back as the very table the type system uses", function()
	-- `returns == types.VOID` is asked by the checks, so a copy would not do.
	test.equal(roundTrip(types.VOID), types.VOID)
	test.equal(roundTrip(types.NIL_TYPE), types.NIL_TYPE)
	test.equal(roundTrip(types.ANY_TYPE), types.ANY_TYPE)
	local fn = types.fn({ types.STRING }, types.VOID, false, false)
	local written = roundTrip(fn)
	test.equal(written:returns(), types.VOID)
	test.equal(written:paramAt(1), types.STRING)
end)

test.it("keeps a shared table shared", function()
	local point = types.classType("Point", {}, { x = types.NUMBER }, {}, {})
	local pair = types.classType("Pair", {}, { left = point, right = point }, {}, {})
	local written = roundTrip(pair)
	test.equal(written:field("left"), written:field("right"), "one table, not two")
end)

test.it("gives a named table back as the caller's own", function()
	-- The definitions' methods are looked up by the type they were built for, so a graph holding
	-- one has to come back holding the very table the caller named, not a copy of it.
	local held = types.fn({ types.STRING }, types.VOID, false, false)
	local known = { names = { [held] = "field:ffi.cdef" }, tables = { ["field:ffi.cdef"] = held } }
	local holder = types.classType("Holder", {}, { cdef = held }, {}, {})
	local back = assert(sequel.read(assert(sequel.write(holder, known)), known))
	if not types.isType(back) then error("a named table did not come back as a type") end
	test.equal(assert(back:field("cdef")), held, "the caller's own table")
	test.equal(sequel.SINGLETONS.void, assert(back:field("cdef")):returns(), "beside the singletons it knows")
end)

test.it("reads nothing when a named table is gone", function()
	local held = types.fn({}, types.VOID, false, false)
	local holder = types.classType("Holder", {}, { cdef = held }, {}, {})
	local text = assert(sequel.write(holder, { names = { [held] = "field:gone" } }))
	local value, err = sequel.read(text, { tables = {} })
	test.equal(value, nil, "an answer naming a type the reader does not have")
	test.truthy(err, "is not an answer")
end)

test.it("does not run what an entry holds", function()
	-- The cache lives beside a project, so a repository can ship one. Reading an entry must not be
	-- the same as running it: only this module's own bytes are read, and anything else is ignored.
	RAN = nil
	local value, err = sequel.read("return function(S) RAN = true end")
	test.equal(value, nil, "a chunk where an entry should be is not an entry")
	test.truthy(err, "and says so")
	test.equal(RAN, nil, "nothing in it ran")
	RAN = nil
end)

test.it("ignores bytes that are not an entry", function()
	local value, err = sequel.read("\0\1\2\3")
	test.equal(value, nil, "garbage is not an entry")
	test.truthy(err, "and says so")
end)

test.it("keeps a number that is not a whole one, and one below zero", function()
	local held = types.classType("Held", {}, {
		negative = types.numberValue(-3),
		fractional = types.numberValue(1.5),
		large = types.numberValue(2 ^ 60),
	}, {}, {})
	local written = roundTrip(held)
	test.equal(assert(written:field("negative")):value(), -3)
	test.equal(assert(written:field("fractional")):value(), 1.5)
	test.equal(assert(written:field("large")):value(), 2 ^ 60)
end)

test.it("keeps text as text", function()
	local fn = types.fn({}, types.extern("a\\\"b\nc"), false, false)
	local written = roundTrip(fn)
	test.equal(written:returns():name(), "a\\\"b\nc")
end)

test.it("keeps the bound of a constrained generic variable", function()
	-- `---@generic T: Entry` makes a value of `T` an `Entry` wherever one is taken. A signature
	-- carrying that variable in an interface is read in another process, so the bound has to be
	-- part of the bytes: without it the variable comes back unconstrained.
	local held = types.extern("T")
	held:setBound(types.classType("Entry", {}, {}, {}, {}))
	local written = roundTrip(held)
	test.equal(written:name(), "T")
	local bound = assert(written:bound(), "the bound is part of the entry")
	test.equal(types.display(bound), "Entry")
end)

test.it("keeps a module interface's C symbols", function()
	-- A module's interface carries what a file that requires it needs — the C functions its
	-- `ffi.cdef` blocks reach — and a threaded check hands that interface to another worker as
	-- bytes. Without them in the entry, the findings depend on which thread analysed the module.
	local symbols = types.object({
		tcgetattr = types.fn({ types.NUMBER, types.extern("termios*") }, types.NUMBER, false),
	})
	local moduleType = types.object({}, { key = "string", type = types.UNKNOWN_TYPE })
	moduleType:setSide("cdefSymbols", symbols)
	local written = roundTrip(moduleType)
	local back = assert(written:side("cdefSymbols"), "the symbols are part of the entry")
	test.equal(types.display(back), types.display(symbols))
	test.equal(types.display(assert(back:field("tcgetattr"))), "fn(number, termios*) -> number")
end)

test.it("keeps a tuple literal's written positions", function()
	-- `{ 1, "x" }` is an array to every later write, and its positions are what a written index
	-- reads. A module's interface crosses to another worker as bytes, so the positions travel too.
	local held = types.array(types.NUMBER)
	held:setPositions({ types.numberValue(1), types.stringValue("x") })
	local written = roundTrip(held)
	local positions = assert(written:positions(), "the positions are part of the entry")
	test.equal(#positions, 2)
	test.equal(types.display(positions[1]), "1")
	test.equal(types.display(positions[2]), '"x"')
end)

return true
