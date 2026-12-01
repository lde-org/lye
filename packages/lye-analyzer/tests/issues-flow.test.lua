--[[
	The flow model against the defects in ISSUES.md section 2: facts about a name across a write,
	unjoined branches, closures, declared-without-value names, the dead-region bookkeeping, and the
	narrowing shapes `type()` is read through.

	Every assertion is the type or the message a reader sees, never an internal table.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/issues-flow.lua"

local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@class oslib\n",
		"---@field getenv fun(name: string): string?\n",
		"os = {}\n",
		"function type(v: any): string end\n",
		"function ipairs<T: table, V>(t: T) end\n",
		"function pairs<T: table, K, V>(t: T) end\n",
		"function print(...: any) end\n",
		"function error(message: any) end\n",
		"function assert(v: any, message?: any): any end\n",
		"function setmetatable(t: table, mt: table): table end\n",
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

---@param source string
---@param needle string
local function offsetOf(source, needle)
	return assert(source:find(needle, 1, true), "the needle is not in the source: " .. needle)
end

test.it("cuts a narrowing fact at the first write to the name", function()
	-- The linked-list walk: `while cur` proves `cur` is a node, but `cur = cur.next` may bring
	-- back the nil the loop condition ends on.
	local source = table.concat({
		"---@class Node\n",
		"---@field next Node?\n",
		"---@field value number\n",
		"---@param head Node?\n",
		"local function walk(head)\n",
		"\tlocal cur = head\n",
		"\twhile cur do\n",
		"\t\tcur = cur.next\n",
		"\t\tlocal v = cur.value\n",
		"\tend\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "cur", offsetOf(source, "cur.value")), "Node?")
end)

test.it("gives the optional type back when a guard is followed by a write", function()
	local source = table.concat({
		"local x = os.getenv(\"A\")\n",
		"if x then\n",
		"\tx = os.getenv(\"B\")\n",
		"\tlocal y = x:upper()\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "x", offsetOf(source, "x:upper")), "string?")
end)

test.it("reports the nil read a write after a guard makes possible", function()
	local source = table.concat({
		"---@type string?\n",
		"local x = os.getenv(\"A\")\n",
		"if x then\n",
		"\tx = os.getenv(\"B\")\n",
		"\tlocal y = x:upper()\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.truthy(messages(result):match("may be nil"), messages(result))
end)

test.it("reports a field read of a name the walk writes again", function()
	local source = table.concat({
		"---@class Node\n",
		"---@field next Node?\n",
		"---@field value number\n",
		"---@param head Node?\n",
		"local function walk(head)\n",
		"\t---@type Node?\n",
		"\tlocal cur = head\n",
		"\twhile cur do\n",
		"\t\tcur = cur.next\n",
		"\t\tlocal v = cur.value\n",
		"\tend\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.truthy(messages(result):match("may be nil"), messages(result))
end)

test.it("joins a declared optional with a write inside a branch", function()
	-- The write may not have run, so the read still sees the declared type rather than the one
	-- literal the branch assigns.
	local source = table.concat({
		"---@param c boolean\n",
		"local function f(c)\n",
		"\t---@type string?\n",
		"\tlocal s\n",
		"\tif c then s = \"x\" end\n",
		"\treturn s\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "s", offsetOf(source, "return s")), "string?")
end)

test.it("reports the nil read of a declared name after a branch write", function()
	local source = table.concat({
		"---@param c boolean\n",
		"local function f(c)\n",
		"\t---@type string?\n",
		"\tlocal s = os.getenv(\"A\")\n",
		"\tif c then s = os.getenv(\"B\") end\n",
		"\treturn s:upper()\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "s", offsetOf(source, "s:upper")), "string?")
	test.truthy(messages(result):match("may be nil"), messages(result))
end)

test.it("joins a parameter with a write inside a branch", function()
	local source = table.concat({
		"---@param x number?\n",
		"---@param c boolean\n",
		"local function g(x, c)\n",
		"\tif c then x = 5 end\n",
		"\treturn x + 1\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "x", offsetOf(source, "x + 1")), "number?")
end)

test.it("keeps a declared primitive union across a branch write", function()
	local source = table.concat({
		"---@param c boolean\n",
		"local function h(c)\n",
		"\t---@type string|number\n",
		"\tlocal v = \"a\"\n",
		"\tif c then v = 1 end\n",
		"\tlocal z = v\n",
		"\treturn z\n",
		"end\n",
	}, "")
	local result = analyze(source)
	local held = typeAt(result, "v", offsetOf(source, "local z = v"))
	test.truthy(held and held:find("number", 1, true), held)
	test.truthy(held and held:find("string", 1, true), held)
	test.truthy(held ~= "1" and held ~= "number", held)
end)

test.it("ignores a write inside a nested function for an outer read", function()
	-- `clear` may never be called, and the textually last write is not the value every read below
	-- sees: the declared optional stands.
	local source = table.concat({
		"---@type string?\n",
		"local x = \"a\"\n",
		"local function clear() x = nil end\n",
		"local y = x\n",
		"clear()\n",
		"local z = x\n",
		"return y, z, clear\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "x", offsetOf(source, "local y = x")), "string?")
	test.equal(typeAt(result, "x", offsetOf(source, "local z = x")), "string?")
end)

test.it("drops a captured variable's narrowing inside a closure written before a later write", function()
	-- `inner` may be called after `v = nil`, so the guard does not hold inside its body.
	local source = table.concat({
		"---@param v string?\n",
		"local function g(v)\n",
		"\tif not v then return end\n",
		"\tlocal function inner()\n",
		"\t\treturn v\n",
		"\tend\n",
		"\tv = nil\n",
		"\treturn inner\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "v", offsetOf(source, "return v")), "string?")
end)

test.it("keeps a captured variable's narrowing inside a closure when nothing writes later", function()
	local source = table.concat({
		"---@param v string?\n",
		"local function g(v)\n",
		"\tif not v then return end\n",
		"\tlocal function inner()\n",
		"\t\treturn v\n",
		"\tend\n",
		"\treturn inner\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "v", offsetOf(source, "return v")), "string")
end)

test.it("types a local declared without a value from what is assigned", function()
	local source = "local t\nt = 1\nlocal seen = t\nreturn seen\n"
	local result = analyze(source)
	-- The write dominates the read, so the nil the declaration started as is gone.
	test.equal(typeAt(result, "t", offsetOf(source, "local seen = t")), "number")
end)

test.it("types a local assigned in both branches", function()
	local source = table.concat({
		"---@param c boolean\n",
		"local function f(c)\n",
		"\tlocal s\n",
		"\tif c then s = \"x\" else s = 5 end\n",
		"\treturn s\n",
		"end\n",
	}, "")
	local result = analyze(source)
	local held = typeAt(result, "s", offsetOf(source, "return s"))
	test.truthy(held and held ~= "unknown", held)
	test.truthy(held and held:find("string", 1, true), held)
	test.truthy(held and held:find("number", 1, true), held)
end)

test.it("types an accumulator written in a loop body", function()
	local source = table.concat({
		"---@param list string[]\n",
		"local function find(list)\n",
		"\tlocal found\n",
		"\tfor _, item in ipairs(list) do\n",
		"\t\tif item == \"x\" then found = item end\n",
		"\tend\n",
		"\treturn found\n",
		"end\n",
	}, "")
	local result = analyze(source)
	local found = lye.lookupAt(result, "found", offsetOf(source, "return found"))
	assert(found, "the accumulator resolves")
	local shown = types.display(lye.typeAt(result, found, offsetOf(source, "return found")))
	test.truthy(shown:find("string", 1, true), shown)
end)

test.it("does not grow the dead-region list on repeated reads", function()
	-- A cached result is asked what a name is at one offset again and again (hover does this);
	-- every read used to append another range and every report scanned them all.
	local source = table.concat({
		"---@type number\n",
		"local n = 1\n",
		"if type(n) == \"string\" then\n",
		"\tlocal z = n\n",
		"end\n",
	}, "")
	local result = analyze(source)
	local variable = assert(lye.lookupAt(result, "n", offsetOf(source, "local z = n")))
	for _ = 1, 1000 do lye.typeAt(result, variable, offsetOf(source, "local z = n")) end
	test.equal(#(result.unreachable or {}), 1, "one range for the one dead scope")
end)

test.it("reports a fault after a guard whose contradiction is only the guard's", function()
	-- `type(n) == "string"` cannot hold for a number, but only the right operand of the `and`
	-- is dead. The contradiction used to take the whole enclosing scope as dead, and here that
	-- scope is the function body, so the report after the guard was dropped.
	local source = table.concat({
		"---@type number\n",
		"local n = 1\n",
		"---@type string?\n",
		"local opt\n",
		"local function f()\n",
		"\tlocal face = type(n) == \"string\" and n.upper\n",
		"\topt:upper()\n",
		"\treturn face\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.truthy(messages(result):match("may be nil"), messages(result))
end)

test.it("reports a fault after a clause that returns from a nested if", function()
	-- The clause ends in `if known then return known end`, which does fall through when `known`
	-- is nil. Reading the nested `return` as the clause's own last statement proved the code past
	-- the `if` unreachable, so the report after it was dropped.
	local source = table.concat({
		"---@type string?\n",
		"local opt\n",
		"---@param cache table<integer, string>?\n",
		"local function f(cache)\n",
		"\tif cache then\n",
		"\t\tlocal known = cache[1]\n",
		"\t\tif known then return known end\n",
		"\telse\n",
		"\t\tcache = {}\n",
		"\tend\n",
		"\tlocal v = cache\n",
		"\topt:upper()\n",
		"\treturn v\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.truthy(messages(result):match("may be nil"), messages(result))
end)

test.it("drops a report inside a branch the solver proved dead", function()
	-- `type(x) == "string"` cannot hold for a number, so the then branch is dead: the nil read
	-- inside it is not worth reporting. The reads in the live branch and after the chain are.
	local source = table.concat({
		"---@type number\n",
		"local x = 1\n",
		"---@type string?\n",
		"local opt\n",
		"if type(x) == \"string\" then\n",
		"\tlocal z = x\n",
		"\topt:upper()\n",
		"else\n",
		"\topt:upper()\n",
		"end\n",
		"opt:upper()\n",
		"return x\n",
	}, "")
	local result = analyze(source)
	local reported = {}
	for _, entry in ipairs(result.diagnostics) do
		if entry.message:match("may be nil") then reported[#reported + 1] = entry.start end
	end
	test.equal(#reported, 2, messages(result))
	local deadFrom = offsetOf(source, "local z = x")
	test.truthy(reported[1] > deadFrom, "the dead branch's read is not reported")
end)

test.it("reports never for the last else of an exhaustive chain", function()
	local source = table.concat({
		"---@alias Mode \"r\"|\"w\"\n",
		"---@param m Mode\n",
		"local function k(m)\n",
		"\tif m == \"r\" then\n",
		"\t\treturn 1\n",
		"\telseif m == \"w\" then\n",
		"\t\treturn 2\n",
		"\telse\n",
		"\t\tlocal z = m\n",
		"\t\treturn z\n",
		"\tend\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "m", offsetOf(source, "local z = m")), "never")
end)

test.it("narrows a type alias against the guard that already ran", function()
	-- `t == "number"` inside `type(v) ~= "number"` cannot be true: the branch is dead, and the
	-- alias narrows what the guard left rather than the declared union.
	local source = table.concat({
		"---@param v string|number\n",
		"local function f(v)\n",
		"\tif type(v) ~= \"number\" then\n",
		"\t\tlocal t = type(v)\n",
		"\t\tif t == \"number\" then\n",
		"\t\t\tlocal z = v\n",
		"\t\t\treturn z\n",
		"\t\tend\n",
		"\tend\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "v", offsetOf(source, "local z = v")), "never")
end)

test.it("narrows the positive branch of two type tests joined by or", function()
	local source = table.concat({
		"---@param v string|number|boolean\n",
		"local function g(v)\n",
		"\tif type(v) == \"string\" or type(v) == \"number\" then\n",
		"\t\tlocal z = v\n",
		"\t\treturn z\n",
		"\tend\n",
		"end\n",
	}, "")
	local result = analyze(source)
	local held = typeAt(result, "v", offsetOf(source, "local z = v"))
	test.equal(held, "number|string")
end)

test.it("narrows a union of shapes by the type of one field", function()
	local source = table.concat({
		"---@class ShapeA\n",
		"---@field kind string\n",
		"---@field a number\n",
		"---@class ShapeB\n",
		"---@field kind number\n",
		"---@param t ShapeA|ShapeB\n",
		"local function h(t)\n",
		"\tif type(t.kind) == \"string\" then\n",
		"\t\tlocal z = t\n",
		"\t\treturn z\n",
		"\tend\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "t", offsetOf(source, "local z = t")), "ShapeA")
end)

test.it("does not treat a local named type as the builtin", function()
	local source = table.concat({
		"local function type(v)\n",
		"\treturn v\n",
		"end\n",
		"---@param v string|number\n",
		"local function f(v)\n",
		"\tif type(v) == \"string\" then\n",
		"\t\tlocal z = v\n",
		"\t\treturn z\n",
		"\tend\n",
		"end\n",
		"return f\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "v", offsetOf(source, "local z = v")), "number|string")
end)

test.it("does not recombine every write on every read", function()
	-- `x = x + N` for four thousand lines used to cost the square of the file because each read
	-- recombined every earlier write. The running type is built once; this is the guard.
	local lines = { "local x = 0\n" }
	for index = 1, 4000 do lines[#lines + 1] = "x = x + " .. index .. "\n" end
	local started = os.clock()
	local result = analyze(table.concat(lines))
	local elapsed = os.clock() - started
	test.equal(#result.diagnostics, 0, messages(result))
	test.truthy(elapsed < 0.6, string.format("a long accumulation took %.3f s", elapsed))
end)

test.it("keeps the object itself after an early return guarded by its field", function()
	-- `if state.flag then return end` narrows `state.flag`, not `state`. Reading the object after
	-- the guard used to find no member whose `flag` could be falsy, so `state` became `never` and
	-- every loop element taken from it became `unknown`.
	local source = table.concat({
		"---@class Guarded\n",
		"---@field flag boolean\n",
		"---@field names string[]\n",
		"---@param state Guarded\n",
		"local function f(state)\n",
		"\tif state.flag then return end\n",
		"\tfor _, name in ipairs(state.names) do\n",
		"\t\tprint(name)\n",
		"\tend\n",
		"end\n",
		"return f\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "state", offsetOf(source, "for _, name")), "Guarded")
	test.equal(typeAt(result, "name", offsetOf(source, "print(name)")), "string")
	test.equal(#result.diagnostics, 0, messages(result))
end)
