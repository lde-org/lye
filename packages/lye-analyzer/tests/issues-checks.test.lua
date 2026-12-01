--[[
	The checks section 5 of the solver audit names: arguments, returns, operators, accesses,
	optional operands and writes to a declared shape. Each assertion is the message a reader sees.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")

local PRELUDE = lye.prelude({
	defs = table.concat({
		"---@class stringlib\n",
		"---@class string: stringlib\n",
		"---@field upper fun(s: string): string\n",
		"---@field gsub fun(s: string, pattern: string, repl: any, n?: integer): string, integer\n",
		"string = {}\n",
	}, ""),
})

local URI = "file:///tmp/issues-checks.lua"

---@param source string
local function analyze(source)
	local result = lye.analyze(source, PRELUDE, nil, nil, nil, nil, nil, nil, nil, nil, { uri = URI })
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

---@param result lye.analyzer.Result
local function messages(result)
	local list = {}
	for _, entry in ipairs(result.diagnostics) do list[#list + 1] = entry.message end
	return table.concat(list, "\n")
end

test.it("reports missing and superfluous call arguments", function()
	local result = analyze([[
---@param x number
---@param y string
local function two(x, y) return x, y end
two()
two(1)
two(1, "a", 2)
]])
	local reported = messages(result)
	test.truthy(reported:match("missing argument `x`"), reported)
	test.truthy(reported:match("missing argument `y`"), reported)
	test.truthy(reported:match("expects 2 arguments, but this call passes 3"), reported)
end)

test.it("does not require an optional, any or variadic parameter", function()
	local result = analyze([[
---@param x? number
---@param y any
local function f(x, y) return x, y end
f()
---@param first number
---@param ... string
local function g(first, ...) return first end
g(1, "a", "b")
]])
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("reports a body that contradicts its return annotation", function()
	local reported = messages(analyze([[
---@return number
local function empty() end
---@return number
local function onePath(c)
	if c then return 1 end
end
---@return number, string
local function short() return 1 end
]]))
	test.truthy(reported:match("returns number, but nothing is returned"), reported)
	test.truthy(reported:match("returns number, but not every path does"), reported)
	test.truthy(reported:match("returns number, string, but this return gives 1 value"), reported)
end)

test.it("reports operators a value cannot answer", function()
	local reported = messages(analyze([[
local a = nil .. "x"
local b = "x" .. {}
local c = 1 < "2"
local d = {} < {}
local e = #5
local f = -{}
local g = #nil
local kk = 1
kk += "s"
]]))
	test.truthy(reported:match("'%.%.' needs strings or numbers, but this is nil"), reported)
	test.truthy(reported:match("'%.%.' needs strings or numbers, but this is a table"), reported)
	test.truthy(reported:match("'<' needs two numbers or two strings"), reported)
	test.truthy(reported:match("'#' needs a table or a string, but this is a number"), reported)
	test.truthy(reported:match("'-' needs a number, but this is a table"), reported)
	test.truthy(reported:match("'%+' needs numbers, but this is a string"), reported)
end)

test.it("reports a call or an index a value cannot answer", function()
	local reported = messages(analyze([[
local aa = nil
local j = aa()
aa.x = 1
local k = (5).x
local bool = true
bool.x = 1
local l = ("s").nope
]]))
	test.truthy(reported:match("cannot call nil"), reported)
	test.truthy(reported:match("cannot index nil"), reported)
	test.truthy(reported:match("cannot index a number"), reported)
	test.truthy(reported:match("cannot index a boolean"), reported)
	test.truthy(reported:match("`nope` is not a field of string"), reported)
end)

test.it("reports an operand that may be nil", function()
	local reported = messages(analyze([[
---@type number?
local opt = 1
local m = opt + 1
---@type { b: string? }
local o = { b = "x" }
local n = #o.b
local p = o.b .. "x"
---@type string?
local s = "x"
s:upper()
]]))
	test.truthy(reported:match("this value may be nil"), reported)
	-- The arithmetic, the length, the concatenation and the method call each report their operand.
	test.equal(select(2, reported:gsub("this value may be nil", "")), 4, reported)
end)

test.it("checks a write against a declared shape and a dictionary", function()
	local reported = messages(analyze([[
---@type table<string, number>
local dict = {}
dict.bar = "s"
---@type { a: number }
local shape = { a = 1 }
shape.c = 1
]]))
	test.truthy(reported:find('bar is declared as number but is assigned "s"', 1, true), reported)
	test.truthy(reported:match("`c` is not a field of { a: number }"), reported)
end)

test.it("reports a nil read through a local that starts optional", function()
	local reported = messages(analyze([[
---@class Node
---@field value number
---@param n Node?
local function walk(n)
	local cur = n
	local v = cur.value
	return v
end
]]))
	test.truthy(reported:match("this value may be nil"), reported)
end)

test.it("reads a written name through its variable for arithmetic", function()
	local reported = messages(analyze([[
local x = "s"
x = nil
local y = x + 1
return y
]]))
	-- The write below replaces the string rather than joining it, so the read is nil there.
	test.truthy(reported:match("'%+' needs numbers, but this is a nil"), reported)
end)
