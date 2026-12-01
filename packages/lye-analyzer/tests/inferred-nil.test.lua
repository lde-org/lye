--[[
	What the checks infer rather than what the writer declared: a type the solver worked out is as
	certain as an annotation, so an optional value it infers is reported the same way. The cases
	after the first three are the shapes the solver must still prove are there: a check that reports
	one of them is a false positive and a regression in the flow solver, not in the check.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")

local URI = "file:///tmp/inferred-nil.lua"
local PRELUDE = lye.prelude({
	defs = table.concat({
		"function print(...: any) end\n",
		"---@param v any\n",
		"---@return v is -false|nil\n",
		"function assert(v: any, msg?: any): any end\n",
		"---@class stringlib\n",
		"---@field upper fun(s: string): string\n",
		"string = {}\n",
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

test.it("reports a concatenation of a value an unannotated function may not return", function()
	local reported = messages(analyze([[
local function maybe(flag)
	if flag then return "v" end
end
local held = maybe(false)
local read = held .. "!"
print(read)
]]))
	test.truthy(reported:match("may be nil"), reported)
end)

test.it("reports the length of a value an unannotated function may not return", function()
	local reported = messages(analyze([[
local function maybe(flag)
	if flag then return "v" end
end
local held = maybe(false)
local read = #held
print(read)
]]))
	test.truthy(reported:match("may be nil"), reported)
end)

test.it("reports an index of a number a table literal holds", function()
	local reported = messages(analyze([[
local t = { a = 1 }
local read = t.a.b
print(read)
]]))
	test.truthy(reported:match("cannot index a number"), reported)
end)

test.it("does not report a value written in an if inside a loop before the read", function()
	local reported = messages(analyze([[
---@param items string[]
local function collect(items)
	local out
	for _, item in ipairs(items) do
		if item ~= "" then
			out = out or {}
			out[#out + 1] = item
		end
	end
	return out
end
]]))
	test.equal(reported, "")
end)

test.it("does not report the same write in a while loop", function()
	local reported = messages(analyze([[
---@param items string[]
local function collect(items)
	local out
	local index = 1
	while index <= #items do
		local item = items[index]
		if item ~= "" then
			out = out or {}
			out[#out + 1] = item
		end
		index += 1
	end
	return out
end
]]))
	test.equal(reported, "")
end)

test.it("reports a read before the loop's write: the previous iteration reaches it", function()
	local reported = messages(analyze([[
---@param items string[]
local function first(items)
	local out
	for _, item in ipairs(items) do
		local held = out
		local count = #held
		out = out or {}
		out[#out + 1] = item
		print(count)
	end
	return out
end
]]))
	test.truthy(reported:match("may be nil"), reported)
end)

test.it("joins a conditional write with the path that skips it", function()
	local reported = messages(analyze([[
---@param items string[]
local function reset(items)
	local out
	for _, item in ipairs(items) do
		if item ~= "" then out = {} end
		local count = #out
		print(count)
	end
	return out
end
]]))
	test.truthy(reported:match("may be nil"), reported)
end)

test.it("does not report an optional name a guard has narrowed", function()
	local reported = messages(analyze([[
---@param x string?
local function use(x)
	if x then
		return x:upper()
	end
	return ""
end
]]))
	test.equal(reported, "")
end)

test.it("does not report an optional name a fallback has filled", function()
	local reported = messages(analyze([[
---@param x string?
local function use(x)
	x = x or "d"
	return x:upper()
end
]]))
	test.equal(reported, "")
end)

test.it("does not report an optional name an early return has cleared", function()
	local reported = messages(analyze([[
---@param x string?
local function use(x)
	if not x then return "" end
	return x:upper()
end
]]))
	test.equal(reported, "")
end)

test.it("does not report an optional name written by a terminating nil check", function()
	local reported = messages(analyze([[
---@param x string?
local function use(x)
	if not x then
		x = "d"
	end
	return x:upper()
end
]]))
	test.equal(reported, "")
end)

test.it("does not report the correlated sibling of a checked return", function()
	local reported = messages(analyze([[
local function pair(flag)
	if flag then return 1, 2 end
	return nil, nil
end
local at, to = pair(true)
if not at then return end
local next_ = to + 1
print(next_)
]]))
	test.equal(reported, "")
end)

test.it("does not report a name an assert has established", function()
	local reported = messages(analyze([[
---@param x string?
local function use(x)
	assert(x)
	return x:upper()
end
]]))
	test.equal(reported, "")
end)

test.it("does not report a name a truthy assertion has established", function()
	local reported = messages(analyze([[
local t = {}
---@param value unknown
---@param msg string?
---@return value is -false|nil
function t.truthy(value, msg) end
---@param x string?
local function use(x)
	t.truthy(x, "x")
	return x:upper()
end
]]))
	test.equal(reported, "")
end)
