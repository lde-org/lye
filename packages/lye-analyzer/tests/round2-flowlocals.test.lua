--[[
	A name's type at a read follows control flow: the write that reaches the read is the answer,
	and a branch the read is not inside joins with the path that skips it, carrying that path's
	negated condition.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/round2-flowlocals.lua"

local PRELUDE = lye.prelude({
	defs = table.concat({
		"function ipairs<T: table, V>(t: T) end\n",
		"function pairs<T: table, K, V>(t: T) end\n",
		"function print(...: any) end\n",
		"function error(message: any) end\n",
		"function assert(v: any, message?: any): any end\n",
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

---@param source string
---@param needle string
local function offsetOf(source, needle)
	return assert(source:find(needle, 1, true), needle)
end

--- The read at a needle, optionally past a prefix of it: `at(source, "local y = x", 10)`.
---@param source string
---@param needle string
---@param past integer?
local function at(source, needle, past)
	return offsetOf(source, needle) + (past or 0)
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

test.it("follows a write inside a branch and joins both paths after it", function()
	local source = table.concat({
		"---@param blackbox boolean\n",
		"local function f(blackbox)\n",
		"\tlocal x = 5\n",
		"\tif blackbox then\n",
		"\t\tx = \"foo\"\n",
		"\t\tlocal inBranch = x\n",
		"\t\tprint(inBranch)\n",
		"\tend\n",
		"\tlocal after = x\n",
		"\tx = true\n",
		"\tlocal last = x\n",
		"\treturn after, last\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "x", at(source, "local inBranch = x", #"local inBranch = ")), "string",
		"the branch's write reaches the read inside it")
	test.equal(typeAt(result, "x", at(source, "local after = x", #"local after = ")), "number|string",
		"the read after the `if` sees both paths")
	test.equal(typeAt(result, "x", at(source, "local last = x", #"local last = ")), "boolean",
		"a straight-line write replaces what came before it")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("narrows the path that skips a branch that cannot fall through", function()
	local source = table.concat({
		"---@param found number?\n",
		"local function f(found)\n",
		"\tif not found then return nil end\n",
		"\treturn found + 1\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "found", offsetOf(source, "return found + 1")), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("narrows an assignment guard with the negated condition", function()
	local source = table.concat({
		"---@param maybe number?\n",
		"local function f(maybe)\n",
		"\tif maybe == nil then maybe = 1 end\n",
		"\treturn maybe + 1\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "maybe", offsetOf(source, "return maybe + 1")), "number")
	test.equal(#result.diagnostics, 0, messages(result))
end)

test.it("keeps the non-nil half when a falsy branch assigns a fallback", function()
	local source = table.concat({
		"---@param dir string?\n",
		"local function f(dir)\n",
		"\tif not dir then dir = \"/tmp\" end\n",
		"\treturn dir\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "dir", offsetOf(source, "return dir")), "string")
end)

test.it("joins only the branches of an if/else that both write", function()
	local source = table.concat({
		"---@param c boolean\n",
		"local function f(c)\n",
		"\tlocal dir\n",
		"\tif c then dir = \"a\" else dir = \"b\" end\n",
		"\treturn dir\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "dir", offsetOf(source, "return dir")), "string",
		"a written name is widened, and the nil before the branches does not survive")
end)

test.it("leaves out a branch that leaves the function", function()
	local source = table.concat({
		"---@param c boolean\n",
		"local function f(c)\n",
		"\tlocal dir\n",
		"\tif c then\n",
		"\t\tdir = \"a\"\n",
		"\telse\n",
		"\t\treturn nil\n",
		"\tend\n",
		"\treturn dir\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "dir", offsetOf(source, "return dir")), "string",
		"the only path that reaches the read wrote a string")
end)

test.it("keeps the literal of a name that is written once", function()
	local source = "local a = 1\nlocal b = a\n"
	local result = analyze(source)
	test.equal(typeAt(result, "a", offsetOf(source, "local b = a") + #"local b = "), "1")
end)

test.it("widens the write that reaches a read once the name is written again", function()
	local source = "local t\nt = 1\nlocal seen = t\n"
	local result = analyze(source)
	test.equal(typeAt(result, "t", offsetOf(source, "local seen = t") + #"local seen = "), "number")
end)

test.it("joins a nullable name with a write inside a branch", function()
	local source = table.concat({
		"---@param c boolean\n",
		"local function f(c)\n",
		"\tlocal x = \"a\"\n",
		"\tif c then x = nil end\n",
		"\treturn x\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "x", offsetOf(source, "return x")), "string?")
end)

test.it("lets a read before a write in a loop body see the back edge", function()
	local source = table.concat({
		"---@param list string[]\n",
		"local function f(list)\n",
		"\tlocal x = 1\n",
		"\tfor _, value in ipairs(list) do\n",
		"\t\tlocal seen = x\n",
		"\t\tprint(seen)\n",
		"\t\tx = value\n",
		"\tend\n",
		"\treturn x\n",
		"end\n",
	}, "")
	local result = analyze(source)
	local seen = typeAt(result, "x", at(source, "local seen = x", #"local seen = "))
	test.truthy(seen and seen:find("number", 1, true), tostring(seen))
	test.truthy(seen and seen:find("string", 1, true), tostring(seen))
	local after = typeAt(result, "x", offsetOf(source, "return x"))
	test.truthy(after and after:find("number", 1, true), tostring(after))
	test.truthy(after and after:find("string", 1, true), tostring(after))
end)

test.it("joins a loop body's write with the path that runs it zero times", function()
	local source = table.concat({
		"---@param list string[]\n",
		"local function f(list)\n",
		"\tlocal acc = 0\n",
		"\tfor _, value in ipairs(list) do acc = value end\n",
		"\treturn acc\n",
		"end\n",
	}, "")
	local result = analyze(source)
	local after = typeAt(result, "acc", offsetOf(source, "return acc"))
	test.truthy(after and after:find("number", 1, true), tostring(after))
	test.truthy(after and after:find("string", 1, true), tostring(after))
end)

test.it("follows the same flow for an annotated name", function()
	local source = table.concat({
		"---@param c boolean\n",
		"local function f(c)\n",
		"\t---@type number|string\n",
		"\tlocal v = 1\n",
		"\tif c then v = \"s\" end\n",
		"\treturn v\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "v", offsetOf(source, "return v")), "number|string")
end)

test.it("narrows an `or` write to the value it cannot be nil as", function()
	local source = table.concat({
		"---@param c boolean\n",
		"local function f(c)\n",
		"\t---@type string?\n",
		"\tlocal x\n",
		"\tx = x or \"default\"\n",
		"\treturn x\n",
		"end\n",
	}, "")
	local result = analyze(source)
	test.equal(typeAt(result, "x", offsetOf(source, "return x")), "string")
end)
