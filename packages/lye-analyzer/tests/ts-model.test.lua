--[[
	The TypeScript model of mutable locations, against the programs the fuzzer found.

	A field of a table the program builds is a widened type, and it is one location: every write
	to it, through any reference, is part of what every read sees. A local a nested function
	writes is the union of its writes rather than a literal, a parallel assignment evaluates every
	right-hand side before it stores one, and a field the constructor did not write reads optional
	until a write dominates the read.

	The assertions compare the type a reader would see and the diagnostics the analyzer reports,
	not an internal table.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/ts-model.lua"
local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@class tablelib\n",
		"---@field sort fun<T>(list: T[], comp?: fun(a: T, b: T):boolean)\n",
		"table = {}\n",
		"---@class stringlib\n",
		"---@field gsub fun(s: string|number, pattern: string|number, ",
		"repl: string|number|fun(...: string|number): string|number|false|nil, n?: integer): string, integer\n",
		"---@field upper fun(s: string): string\n",
		"string = {}\n",
		"function select(index: integer|\"#\", ...: any): any end\n",
		"function pcall(f: function, ...: any): boolean, any end\n",
		"function tostring(v: any): string end\n",
	}, ""),
})

---@param source string
local function analyze(source)
	local result = lye.analyze(source, PRELUDE, nil, nil, nil, nil, nil, nil, nil, nil, { uri = URI })
	local kept = {}
	for _, entry in ipairs(result.diagnostics) do
		if (entry.severity or 1) <= 2
			and not entry.message:match("^unused local")
			and not entry.message:match("^undefined global")
			and entry.code ~= "no-any" and entry.code ~= "plain-table" then
			kept[#kept + 1] = entry
		end
	end
	result.diagnostics = kept
	return result
end

---@param result lye.analyzer.Result
---@param name string
local function variableOf(result, name)
	for _, variable in ipairs(result.variables) do
		if variable.name == name then return variable end
	end
end

---@param result lye.analyzer.Result
---@param name string
---@return string? type
local function typeOf(result, name)
	local variable = variableOf(result, name)
	return variable and types.display(lye.typeAt(result, variable, #result.parser.source))
end

---@param result lye.analyzer.Result
---@param name string
---@param offset integer
---@return string? type
local function typeAt(result, name, offset)
	local variable = variableOf(result, name)
	return variable and types.display(lye.typeAt(result, variable, offset))
end

---@param result lye.analyzer.Result
local function messages(result)
	local list = {}
	for _, entry in ipairs(result.diagnostics) do list[#list + 1] = entry.message end
	return table.concat(list, "\n")
end

test.it("widens the fields an inferred constructor writes", function()
	-- `{ n = 0 }` is a table a program builds and a later write may put another number there, so
	-- the field is `number` and not the literal zero. The same goes for the other literal families.
	local result = analyze([[
local nums = { n = 0 }
local texts = { s = "x" }
local flags = { b = true }
]])
	test.equal(typeOf(result, "nums"), "{ n: number }")
	test.equal(typeOf(result, "texts"), "{ s: string }")
	test.equal(typeOf(result, "flags"), "{ b: boolean }")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps an annotated literal union literal and still narrows it by its discriminant", function()
	-- An annotation is a promise about every field, so the literal union it writes is untouched.
	-- `shape.kind == "circle"` then proves the member, which is what a tagged union is read by.
	local result = analyze([[
---@type { kind: "a" | "b" }
local tagged = { kind = "a" }
local read = tagged.kind

---@alias Shape { kind: "circle", radius: number } | { kind: "square", side: number }
---@param shape Shape
local function measure(shape)
	if shape.kind == "circle" then
		return shape.radius
	end
	return shape.side
end
]])
	test.equal(typeOf(result, "tagged"), "{ kind: \"a\"|\"b\" }")
	test.equal(typeOf(result, "read"), "\"a\"|\"b\"")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("unions a field write through an alias into the table every reference shares", function()
	-- The alias-write fuzzer repro: the write is on `alias`, but `alias` is `base`, so `base.n`
	-- is the number that was written and not the constructor's zero.
	local result = analyze([[
local base = { n = 0 }
local alias = base
alias.n = 8
local field = base.n
]])
	test.equal(typeOf(result, "base"), "{ n: number }")
	test.equal(typeOf(result, "alias"), "{ n: number }")
	test.equal(typeOf(result, "field"), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("unions a field write through a parameter into the argument table", function()
	-- The param-mutation fuzzer repro: `bump` writes `target.n`, and the table passed as `target`
	-- is the one `box` holds, so the read after the call is the written number.
	local result = analyze([[
local function bump(target)
	target.n = 9
end
local box = { n = 0 }
bump(box)
local field = box.n
]])
	test.equal(typeOf(result, "box"), "{ n: number }")
	test.equal(typeOf(result, "field"), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("unions a field write into a table a function returned", function()
	-- The returned-table fuzzer repro: the table `make` returns is the same shape every reference
	-- holds, so a write through the call's result is the table's field.
	local result = analyze([[
local function make()
	return { n = 0 }
end
local made = make()
made.n = 5
local field = made.n
]])
	test.equal(typeOf(result, "made"), "{ n: number }")
	test.equal(typeOf(result, "field"), "5", "the dominating write refines the read")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("unions a field write made inside a closure into the table", function()
	-- The closure-field fuzzer repro: the write happens where only the closure can run it, and the
	-- table's field is still the union at the read.
	local result = analyze([[
local box = { n = 0 }
local function bump()
	box.n = box.n + 1
end
local field = box.n
]])
	test.equal(typeOf(result, "box"), "{ n: number }")
	test.equal(typeOf(result, "field"), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a field the constructor did not write as optional before the write", function()
	-- A read the write does not dominate may see nil because the field is only there once the write
	-- has run; a read the write dominates is the value it wrote.
	local result = analyze([[
local m = { a = 1 }
local before = m
m.d = 5
local after = m.d
]])
	local beforeAt = assert(result.parser.source:find("local before", 1, true))
	test.equal(typeAt(result, "m", beforeAt), "{ a: number, d: number? }")
	test.equal(typeOf(result, "before"), "{ a: number, d: number? }")
	test.equal(typeOf(result, "after"), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps a dominating field write the type it wrote", function()
	-- Field write dominance is unchanged: a write before the read in the same function is what the
	-- read holds. The value it wrote is a mutable location's family, so the read is a number.
	local result = analyze([[
local t = {}
t.n = 5
local field = t.n
local box = { n = 0 }
box.n = 7
local second = box.n
]])
	test.equal(typeOf(result, "field"), "number")
	test.equal(typeOf(result, "second"), "number")
	test.equal(typeOf(result, "t"), "{ n: number? }")
	test.equal(typeOf(result, "box"), "{ n: number }")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a local a nested function writes as the widened union of its writes", function()
	-- The upvalue-total fuzzer repro. The closure may have run before the read, so the answer is a
	-- number rather than the literal zero, inside the closure as well as outside it.
	local result = analyze([[
local function main()
	local captured = 0
	local function add(n)
		captured = captured + n
	end
	add(3)
	local total = captured
end
]])
	test.equal(typeOf(result, "captured"), "number")
	test.equal(typeOf(result, "total"), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a counter closure's result as a number, not the literal of one call", function()
	-- The counter-closure fuzzer repro: `count` is written by the returned closure, so its read is
	-- the widened union and the second call is a number too. `return count` after the write is not
	-- the literal 1 the first call happened to produce.
	local result = analyze([[
local function makeCounter()
	local count = 0
	return function()
		count = count + 1
		return count
	end
end
local counter = makeCounter()
local first = counter()
local second = counter()
]])
	local insideAt = assert(result.parser.source:find("return count", 1, true))
	test.equal(typeAt(result, "count", insideAt), "number")
	test.equal(typeOf(result, "first"), "number")
	test.equal(typeOf(result, "second"), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a local written by a nested nested function as a number", function()
	-- The nested-total fuzzer repro: the write is two functions deep, and the read outside both of
	-- them still sees the union.
	local result = analyze([[
local function main()
	local value = 2
	local function outer()
		local function inner()
			value = value + 2
		end
		inner()
	end
	outer()
	local total = value
end
]])
	test.equal(typeOf(result, "value"), "number")
	test.equal(typeOf(result, "total"), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("evaluates every right-hand side of a parallel assignment before storing any", function()
	-- The parallel-swap fuzzer repro: `l, r = r, l` swaps the types rather than copying one onto
	-- the other. The read after the statement is a number on the right and not the old string.
	local result = analyze([[
local function main()
	local left, right = 8, "text"
	left, right = right, left
	local swapped = right
end
]])
	test.equal(typeOf(result, "left"), "number|string")
	test.equal(typeOf(result, "right"), "number|string")
	test.equal(typeOf(result, "swapped"), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a computed key back as the value written to it", function()
	-- The computed-key fuzzer repro: `map[key] = 5` feeds the table's index signature, so reading
	-- the same key is a number rather than an unknown.
	local result = analyze([[
local map = { a = 1, b = 2 }
local key = "d"
map[key] = 5
local read = map[key]
]])
	test.equal(typeOf(result, "map"), "{ [\"d\"]: number, a: number, b: number }")
	test.equal(typeOf(result, "read"), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a field written in a loop as a number", function()
	-- The loop-field-read fuzzer repro: the write inside the loop is the field's value, so the read
	-- after the loop is a number rather than the unknown a name written by code the flow cannot
	-- follow used to give.
	local result = analyze([[
local box = { count = 0, label = "box" }
for _ = 1, 3 do
	box.count = box.count + 1
end
local count = box.count
]])
	test.equal(typeOf(result, "box"), "{ count: number, label: string }")
	test.equal(typeOf(result, "count"), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("fits a declared promise with the fields a program-built table writes", function()
	-- The table is built field by field, so each field is optional where a read does not follow the
	-- write; the value it does hold is what the class promises, and the function's result has to fit.
	-- This is the shape a prelude, an index or a plugin provider table takes, and dropping the
	-- write left the promise contradicted by a table whose field was never in its constructor.
	local result = analyze([[
---@class Handler
---@field count integer
---@field enabled boolean
---@field label string

---@param name string
---@return Handler
local function make(name)
	local handler = {}
	handler.count = 0
	handler.enabled = true
	handler.label = name
	return handler
end
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reads a captured name assigned after a nil guard as the value the branch assigns", function()
	-- `if cache then return cache end` inside the closure is a real branch: the earlier read must
	-- not be a contradiction, and the assignment that follows is what the later read holds.
	local result = analyze([[
local function main()
	local cache
	local function get()
		if cache then return cache end
		cache = { n = 1 }
		return cache
	end
	local found = get()
	return found
end
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)
