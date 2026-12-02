--[[
	Generic binding, predicate names, compound negations and the flow facts of `and`/`or`.

	Each case is a program whose annotations are right. The wrong twin beside it is the same
	shape with one genuine defect, so the assertion proves the checker is silent on the correct
	spelling rather than blind to the mistake.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/generics-flow.lua"

local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@class stringlib\n",
		"---@field upper fun(s: string): string\n",
		"string = {}\n",
		"function type(v: any): string end\n",
		"function pairs<K, V>(t: table<K, V>): fun(t: table<K, V>): K, V end\n",
		"function print(...: any) end\n",
	}, ""),
})

---@param source string
local function analyze(source)
	local result = lye.analyze(source, PRELUDE, nil, nil, nil, nil, nil, nil, nil, nil, { uri = URI })
	local kept = {}
	for _, entry in ipairs(result.diagnostics) do
		if (entry.severity or 1) <= 2
			and not entry.message:match("^unused local")
			and not entry.message:match("^undefined global") then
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
---@param offset integer
---@return string? type
local function typeAt(result, name, offset)
	local variable = lye.lookupAt(result, name, offset)
	return variable and types.display(lye.typeAt(result, variable, offset))
end

---@param source string
---@param needle string
local function offsetOf(source, needle)
	return assert(source:find(needle, 1, true), "the needle is not in the source: " .. needle)
end

test.it("binds a generic class variable given a class argument", function()
	-- `Box<T>` names its variable in an argument, not in a field a call can walk: the class's
	-- arguments are what the value carries, so `Box<number>` binds `T` to number.
	local source = table.concat({
		"---@class Box<T>\n",
		"---@field value T\n",
		"---@generic T\n",
		"---@param b Box<T>\n",
		"---@return T\n",
		"local function get(b) return b.value end\n",
		"---@type Box<number>\n",
		"local boxed = { value = 1 }\n",
		"local n = get(boxed) + 1\n",
		"return n\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeAt(result, "n", offsetOf(source, "return n")), "number")

	local wrong = analyze(table.concat({
		"---@class Box<T>\n",
		"---@field value T\n",
		"---@generic T\n",
		"---@param b Box<T>\n",
		"---@return T\n",
		"local function get(b) return b.value end\n",
		"---@type Box<string>\n",
		"local boxed = { value = \"v\" }\n",
		"local n = get(boxed) + 1\n",
		"return n\n",
	}, ""))
	test.truthy(messages(wrong):match("needs numbers"), messages(wrong))
end)

test.it("binds a generic class variable given an object literal", function()
	local source = table.concat({
		"---@class Box<T>\n",
		"---@field value T\n",
		"---@generic T\n",
		"---@param b Box<T>\n",
		"---@return T\n",
		"local function get(b) return b.value end\n",
		"local n = get({ value = 2 }) + 1\n",
		"return n\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))
	test.equal(typeAt(result, "n", offsetOf(source, "return n")), "number")
end)

test.it("accepts a generic optional in a function return", function()
	-- `fun(): T?` is substituted like any other written type. The body's own `T` is what the
	-- declaration stands for, so both sides say the same thing and the promise holds.
	local source = table.concat({
		"---@generic T\n",
		"---@param v T\n",
		"---@return fun(): T?\n",
		"local function wrap(v) return function() return v end end\n",
		"local g = wrap(\"x\")\n",
		"local s = g()\n",
		"if s then print(s:upper()) end\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))

	-- A concrete result the body does not provide is still refused: `T` may be anything, so
	-- promising `fun(): string` over a body that returns `T` is not the same promise.
	local wrong = analyze(table.concat({
		"---@generic T\n",
		"---@param v T\n",
		"---@return fun(): string\n",
		"local function wrap(v) return function() return v end end\n",
	}, ""))
	test.truthy(messages(wrong):match("fn%(%) %-> string"), messages(wrong))
end)

test.it("does not widen a generic from a length test in a callback", function()
	-- `#v` accepts a string or a table and cannot say which, so it is not evidence about the
	-- callback's parameter. The list's own element binds `T`, and the `#` still types.
	local source = table.concat({
		"---@generic T\n",
		"---@param t T[]\n",
		"---@param f fun(v: T): boolean\n",
		"---@return T[]\n",
		"local function first(t, f)\n",
		"\tf(t[1])\n",
		"\treturn t\n",
		"end\n",
		"local w = first({ \"a\" }, function(v) return #v > 0 end)\n",
		"print(w[1]:upper())\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))

	-- A number list is still checked: `#v` on a number is not an operation Lua has.
	local wrong = analyze(table.concat({
		"---@generic T\n",
		"---@param t T[]\n",
		"---@param f fun(v: T): boolean\n",
		"---@return T[]\n",
		"local function first(t, f)\n",
		"\tf(t[1])\n",
		"\treturn t\n",
		"end\n",
		"local w = first({ 1 }, function(v) return #v > 0 end)\n",
		"print(w)\n",
	}, ""))
	test.truthy(messages(wrong):match("'#' needs"), messages(wrong))
end)

test.it("does not report a table use against an inferred length parameter", function()
	-- The parameter is a table because the body also gives it to `pairs`; `#val` alone said
	-- "string or table" and the checker then reported its own union at the `pairs` call.
	local source = table.concat({
		"local function f(val) return #val, pairs(val) end\n",
		"return f\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))

	-- The `#` check itself is still there: a number has no length.
	local wrong = analyze(table.concat({
		"---@param val number\n",
		"local function f(val) return #val end\n",
		"return f\n",
	}, ""))
	test.truthy(messages(wrong):match("'#' needs"), messages(wrong))
end)

test.it("reads a predicate on a parameter whose name has an underscore", function()
	local source = table.concat({
		"---@class Thing\n",
		"---@field size number\n",
		"---@param some_value unknown\n",
		"---@return some_value is Thing\n",
		"local function isThing(some_value)\n",
		"\treturn type(some_value) == \"table\"\n",
		"end\n",
		"---@param held string?\n",
		"local function use(held)\n",
		"\tif isThing(held) then\n",
		"\t\tlocal n = held.size\n",
		"\tend\n",
		"end\n",
		"return isThing, use\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))

	-- The predicate names `Thing`, so the guarded value has the class's fields and no others:
	-- reading a name the class does not declare is still reported.
	local wrong = analyze(table.concat({
		"---@class Thing\n",
		"---@field size number\n",
		"---@param some_value unknown\n",
		"---@return some_value is Thing\n",
		"local function isThing(some_value)\n",
		"\treturn type(some_value) == \"table\"\n",
		"end\n",
		"---@param held unknown\n",
		"local function use(held)\n",
		"\tif isThing(held) then\n",
		"\t\tlocal bad = held.missing\n",
		"\t\treturn bad\n",
		"\tend\n",
		"end\n",
		"return isThing, use\n",
	}, ""))
	test.truthy(messages(wrong):match("`missing` is not a field of Thing"), messages(wrong))
end)

test.it("narrows the operands of a negated compound condition", function()
	local source = table.concat({
		"---@param a string?\n",
		"---@param b string?\n",
		"local function conj_after(a, b)\n",
		"\tif not (a and b) then return end\n",
		"\tlocal x, y = #a, #b\n",
		"\treturn x, y\n",
		"end\n",
		"---@param s string?\n",
		"local function disj_then(s)\n",
		"\tif not (s == nil or #s == 0) then\n",
		"\t\tlocal n = #s\n",
		"\t\treturn n\n",
		"\tend\n",
		"end\n",
		"return conj_after, disj_then\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))

	local wrong = analyze(table.concat({
		"---@param a string?\n",
		"local function unguarded(a)\n",
		"\tlocal x = #a\n",
		"\treturn x\n",
		"end\n",
		"return unguarded\n",
	}, ""))
	test.truthy(messages(wrong):match("may be nil"), messages(wrong))
end)

test.it("narrows the guarded binding of an and/or default", function()
	-- `newline == nil and 1 or newline + 1`: the `or` side only runs when the conjunction is
	-- falsy, and its truthy literal makes that mean `newline ~= nil`.
	local source = table.concat({
		"---@param newline number?\n",
		"local function step(newline)\n",
		"\tlocal n = newline == nil and 1 or newline + 1\n",
		"\treturn n\n",
		"end\n",
		"return step\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))

	-- The mirrored test runs the arithmetic on the side where the value is nil, which is the
	-- mistake the narrowing must keep reporting.
	local wrong = analyze(table.concat({
		"---@param newline number?\n",
		"local function step(newline)\n",
		"\tlocal n = newline ~= nil and 1 or newline + 1\n",
		"\treturn n\n",
		"end\n",
		"return step\n",
	}, ""))
	test.truthy(messages(wrong):match("needs numbers"), messages(wrong))
end)

test.it("looks through a do block for a loop that cannot fall through", function()
	local source = table.concat({
		"---@return boolean\n",
		"local function wrapped()\n",
		"\tdo\n",
		"\t\twhile true do\n",
		"\t\t\treturn true\n",
		"\t\tend\n",
		"\tend\n",
		"end\n",
		"return wrapped\n",
	}, "")
	local result = analyze(source)
	test.equal(#result.diagnostics, 0, messages(result))

	local wrong = analyze(table.concat({
		"---@return boolean\n",
		"local function falls()\n",
		"\tdo\n",
		"\t\tlocal x = 1\n",
		"\tend\n",
		"end\n",
		"return falls\n",
	}, ""))
	test.truthy(messages(wrong):match("returns boolean, but"), messages(wrong))
end)
