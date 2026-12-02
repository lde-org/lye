--[[
	A condition on a property is a fact about that property path, not about every read through the
	object. Writing another field, or a field of the value the condition narrowed, leaves it alone;
	only a write to that path or one of its prefixes can change what the path holds. Assignment to
	the path itself replaces the fact with the assigned value.
]]

local test = require("lde-test")
local lye = require("lye-analyzer")
local types = require("lye-doc.type")

local URI = "file:///tmp/narrow-fields.lua"

---@param source string
---@return lye.analyzer.Result
local function analyzeResult(source)
	return lye.analyze(source, nil, nil, nil, nil, nil, nil, nil, nil, nil, { uri = URI })
end

---@param source string
---@return lye.analyzer.Diagnostic[]
local function analyze(source)
	local result = analyzeResult(source)
	local kept = {}
	for _, entry in ipairs(result.diagnostics) do
		if (entry.severity or 1) <= 2
			and not entry.message:match("^unused local")
			and not entry.message:match("^undefined global") then
			kept[#kept + 1] = entry
		end
	end
	return kept
end

---@param diagnostics lye.analyzer.Diagnostic[]
---@return string
local function messages(diagnostics)
	local list = {}
	for _, entry in ipairs(diagnostics) do list[#list + 1] = entry.message end
	return table.concat(list, "\n")
end

---@param source string
---@return integer
local function nilReads(source)
	local count = 0
	for _, entry in ipairs(analyze(source)) do
		if entry.message:match("may be nil") then count = count + 1 end
	end
	return count
end

local CLASSES = table.concat({
	"---@class Inner\n",
	"---@field x number\n",
	"---@field y number\n",
	"\n",
	"---@class Holder\n",
	"---@field w Inner?\n",
	"---@field n number\n",
	"local Holder = {}\n",
}, "")

test.it("keeps a field's guard across a write to another field", function()
	local source = CLASSES .. table.concat({
		"function Holder:m()\n",
		"\tif self.w then\n",
		"\t\tself.n = self.w.x\n",
		"\t\tprint(self.w.y)\n",
		"\tend\n",
		"end\n",
		"return Holder\n",
	}, "")
	test.equal(nilReads(source), 0, messages(analyze(source)))
end)

test.it("narrows a field the guard's own clause assigns", function()
	local source = CLASSES .. table.concat({
		"function Holder:k()\n",
		"\tif not self.w then\n",
		"\t\tself.w = { x = 1, y = 2 }\n",
		"\tend\n",
		"\tprint(self.w.y)\n",
		"end\n",
		"return Holder\n",
	}, "")
	test.equal(nilReads(source), 0, messages(analyze(source)))
end)

test.it("narrows a field the guard's clause assigns a call's result", function()
	local source = CLASSES .. table.concat({
		"---@return Inner\n",
		"local function make() return { x = 1, y = 2 } end\n",
		"function Holder:cache()\n",
		"\tif not self.w then\n",
		"\t\tself.w = make()\n",
		"\tend\n",
		"\tprint(self.w.y)\n",
		"end\n",
		"return Holder\n",
	}, "")
	test.equal(nilReads(source), 0, messages(analyze(source)))
end)

test.it("keeps a field's guard across a write to a field of its value", function()
	local source = table.concat({
		"---@class Track\n",
		"---@field sourceStart number\n",
		"---@field startFrame number\n",
		"\n",
		"---@class Player\n",
		"---@field playing Track?\n",
		"local Player = {}\n",
		"function Player:stop()\n",
		"\tif self.playing then\n",
		"\t\tself.playing.sourceStart = 0\n",
		"\t\tself.playing.startFrame = 0\n",
		"\t\tprint(self.playing.startFrame)\n",
		"\tend\n",
		"end\n",
		"return Player\n",
	}, "")
	test.equal(nilReads(source), 0, messages(analyze(source)))
end)

test.it("keeps a field's guard across a call handed the object", function()
	local source = CLASSES .. table.concat({
		"---@param touch fun(holder: Holder)\n",
		"function Holder:run(touch)\n",
		"\tif self.w then\n",
		"\t\ttouch(self)\n",
		"\t\tprint(self.w.y)\n",
		"\tend\n",
		"end\n",
		"return Holder\n",
	}, "")
	test.equal(nilReads(source), 0, messages(analyze(source)))
end)

test.it("keeps a field's guard across a call handed a parameter", function()
	local source = CLASSES .. table.concat({
		"---@param holder Holder\n",
		"---@param touch fun(holder: Holder)\n",
		"local function run(holder, touch)\n",
		"\tif holder.w then\n",
		"\t\ttouch(holder)\n",
		"\t\tprint(holder.w.y)\n",
		"\tend\n",
		"end\n",
		"return run\n",
	}, "")
	test.equal(nilReads(source), 0, messages(analyze(source)))
end)

test.it("keeps a guard across a call after an early return", function()
	local source = CLASSES .. table.concat({
		"---@param holder Holder\n",
		"---@param touch fun(holder: Holder)\n",
		"local function run(holder, touch)\n",
		"\tif holder.w == nil then return end\n",
		"\ttouch(holder)\n",
		"\tprint(holder.w.y)\n",
		"end\n",
		"return run\n",
	}, "")
	test.equal(nilReads(source), 0, messages(analyze(source)))
end)

test.it("narrows a field a non-nil write stores", function()
	local source = CLASSES .. table.concat({
		"---@param other Inner\n",
		"function Holder:replace(other)\n",
		"\tif not self.w then\n",
		"\t\tself.w = other\n",
		"\tend\n",
		"\tprint(self.w.y)\n",
		"end\n",
		"return Holder\n",
	}, "")
	test.equal(nilReads(source), 0, messages(analyze(source)))
end)

test.it("narrows a field its own write stores", function()
	local source = CLASSES .. table.concat({
		"---@param other Inner\n",
		"function Holder:assign(other)\n",
		"\tself.w = other\n",
		"\tprint(self.w.y)\n",
		"end\n",
		"return Holder\n",
	}, "")
	test.equal(nilReads(source), 0, messages(analyze(source)))
end)

test.it("keeps the value a field's own write stored across a sibling write", function()
	local source = CLASSES .. table.concat({
		"---@param other Inner\n",
		"function Holder:assignThenTouch(other)\n",
		"\tself.w = other\n",
		"\tself.n = 2\n",
		"\tprint(self.w.y)\n",
		"end\n",
		"return Holder\n",
	}, "")
	test.equal(nilReads(source), 0, messages(analyze(source)))
end)

test.it("keeps a guard on a nested path across a sibling write", function()
	local source = table.concat({
		"---@class Inner\n",
		"---@field x number?\n",
		"---@field y number\n",
		"\n",
		"---@class Holder\n",
		"---@field w Inner?\n",
		"local Holder = {}\n",
		"function Holder:use()\n",
		"\tif self.w and self.w.x then\n",
		"\t\tself.w.y = 1\n",
		"\t\tprint(self.w.x + 1)\n",
		"\tend\n",
		"end\n",
		"return Holder\n",
	}, "")
	test.equal(nilReads(source), 0, messages(analyze(source)))
end)

test.it("ends a field's guard when the object itself is written", function()
	local source = CLASSES .. table.concat({
		"---@param other Holder\n",
		"function Holder:reset(other)\n",
		"\tif self.w then\n",
		"\t\tself = other\n",
		"\t\tprint(self.w.y)\n",
		"\tend\n",
		"end\n",
		"return Holder\n",
	}, "")
	test.equal(nilReads(source), 1, messages(analyze(source)))
end)

test.it("ends a nested guard when a prefix is written", function()
	local source = table.concat({
		"---@class Inner\n",
		"---@field x number?\n",
		"---@field y number\n",
		"\n",
		"---@class Holder\n",
		"---@field w Inner?\n",
		"local Holder = {}\n",
		"---@param other Inner\n",
		"function Holder:swap(other)\n",
		"\tif self.w and self.w.x then\n",
		"\t\tself.w = other\n",
		"\t\tprint(self.w.x + 1)\n",
		"\tend\n",
		"end\n",
		"return Holder\n",
	}, "")
	test.equal(nilReads(source), 1, messages(analyze(source)))
end)

test.it("ends a field's guard when the field itself is written nil", function()
	local source = CLASSES .. table.concat({
		"function Holder:clear()\n",
		"\tif self.w then\n",
		"\t\tself.w = nil\n",
		"\t\tprint(self.w.y)\n",
		"\tend\n",
		"end\n",
		"return Holder\n",
	}, "")
	test.equal(nilReads(source), 1, messages(analyze(source)))
end)

test.it("does not rule the object out by a test on one of its fields", function()
	-- A `type(f)` test on a field says what the field holds, not what the object is. Applying it
	-- as a discriminant turned a server whose `plugins` is a map into a value that never exists.
	local source = table.concat({
		"---@class Spec\n",
		"---@class Server\n",
		"---@field plugins table<string, Spec[]>?\n",
		"---@class Decls\n",
		"---@field lye Server\n",
		"---@param self Decls\n",
		"local function pick(self)\n",
		"\tlocal lye = self.lye\n",
		"\tif not lye or type(lye.plugins) ~= \"function\" then return nil end\n",
		"\treturn lye\n",
		"end\n",
		"return pick\n",
	}, "")
	local diagnostics = analyze(source)
	test.equal(#diagnostics, 0, messages(diagnostics))
	local at = assert(source:find("return lye", 1, true))
	local result = analyzeResult(source)
	local variable = lye.lookupAt(result, "lye", at)
	test.truthy(variable, "the local is in scope at its return")
	---@cast variable lye.analyzer.Variable
	test.equal(types.display(lye.typeAt(result, variable, at)), "Server")
end)

test.it("narrows a bare table to the strict table, whose fields read unknown", function()
	-- `table?` is the written bare table, a map of anything. The owner's rule is that
	-- `type(x) == "table"` proves only that the value is a table: it narrows to the strict table,
	-- so a field reads `unknown` and must be narrowed before use. Keeping the loose map would
	-- read every field as `any` and turn the guard into an `any`-use finding.
	local source = table.concat({
		"---@param v table?\n",
		"local function f(v)\n",
		"\tif type(v) ~= \"table\" then return end\n",
		"\tlocal held = v.x\n",
		"\treturn held\n",
		"end\n",
		"return f\n",
	}, "")
	-- `type` is the builtin the guard reads, so the prelude has to declare it: a local of that
	-- name is the writer's own function and proves nothing about a value.
	local prelude = lye.prelude({ defs = "function type(v: any): string end\n" })
	local result = lye.analyze(source, prelude, nil, nil, nil, nil, nil, nil, nil, nil, { uri = URI })
	local at = assert(source:find("return held", 1, true))
	local held = lye.lookupAt(result, "held", at)
	test.truthy(held, "the field read is a value")
	---@cast held lye.analyzer.Variable
	test.equal(types.display(lye.typeAt(result, held, at)), "unknown")
end)

-- A boolean discriminant is read the way a string one is: `tag: true` and `tag: false` members are
-- told apart by the field, and a field declared `nil` can never equal `true`.
local BOOL_TAG = table.concat({
	"---@class BoolTag\n",
	"---@field tag nil\n",
	"---@field b string\n",
	"---@class TrueTag\n",
	"---@field tag true\n",
	"---@field a number\n",
}, "")

test.it("narrows a union by a boolean-literal discriminant on both branches of ==", function()
	local source = BOOL_TAG .. table.concat({
		"---@param x TrueTag\n",
		"local function onlyA(x) return x.a end\n",
		"---@param x BoolTag\n",
		"local function onlyB(x) return x.b end\n",
		"---@param w BoolTag|TrueTag\n",
		"local function k(w)\n",
		"\tif w.tag == true then return onlyA(w) end\n",
		"\treturn onlyB(w)\n",
		"end\n",
		"return k\n",
	}, "")
	local diagnostics = analyze(source)
	test.equal(#diagnostics, 0, messages(diagnostics))
end)

test.it("narrows a union by a boolean-literal discriminant on both branches of ~=", function()
	local source = BOOL_TAG .. table.concat({
		"---@param x TrueTag\n",
		"local function onlyA(x) return x.a end\n",
		"---@param x BoolTag\n",
		"local function onlyB(x) return x.b end\n",
		"---@param w BoolTag|TrueTag\n",
		"local function k(w)\n",
		"\tif w.tag ~= true then return onlyB(w) end\n",
		"\treturn onlyA(w)\n",
		"end\n",
		"return k\n",
	}, "")
	local diagnostics = analyze(source)
	test.equal(#diagnostics, 0, messages(diagnostics))
end)

test.it("narrows a union by a false-literal discriminant", function()
	local source = table.concat({
		"---@class FalseTag\n",
		"---@field tag false\n",
		"---@field f string\n",
		"---@class YesTag\n",
		"---@field tag true\n",
		"---@field a number\n",
		"---@param x FalseTag\n",
		"local function onlyF(x) return x.f end\n",
		"---@param x YesTag\n",
		"local function onlyA(x) return x.a end\n",
		"---@param w FalseTag|YesTag\n",
		"local function k(w)\n",
		"\tif w.tag == false then return onlyF(w) end\n",
		"\treturn onlyA(w)\n",
		"end\n",
		"return k\n",
	}, "")
	local diagnostics = analyze(source)
	test.equal(#diagnostics, 0, messages(diagnostics))
end)

test.it("rules out a member whose discriminant field is nil or absent on == true", function()
	local source = BOOL_TAG .. table.concat({
		"---@param x TrueTag\n",
		"local function onlyA(x) return x.a end\n",
		"---@param w BoolTag|TrueTag\n",
		"local function declaredNil(w)\n",
		"\tif w.tag == true then return onlyA(w) end\n",
		"\treturn 0\n",
		"end\n",
		"---@param v { b: string }|TrueTag\n",
		"local function absent(v)\n",
		"\tif v.tag == true then return onlyA(v) end\n",
		"\treturn 0\n",
		"end\n",
		"return declaredNil, absent\n",
	}, "")
	local diagnostics = analyze(source)
	test.equal(#diagnostics, 0, messages(diagnostics))
end)

test.it("narrows through an `and` chain and keeps the other side past an early return", function()
	local source = table.concat({
		"---@class BoolRest\n",
		"---@field tag nil\n",
		"---@field b string\n",
		"---@class TrueRest\n",
		"---@field tag true\n",
		"---@field a number\n",
		"---@param x TrueRest\n",
		"local function onlyA(x) return x.a end\n",
		"---@param z BoolRest|TrueRest|false\n",
		"local function h(z)\n",
		"\tif z ~= false and z.tag == true then\n",
		"\t\treturn onlyA(z)\n",
		"\tend\n",
		"\tlocal rest = z\n",
		"\treturn rest\n",
		"end\n",
		"return h\n",
	}, "")
	local diagnostics = analyze(source)
	test.equal(#diagnostics, 0, messages(diagnostics))
	-- Both guards failing leaves the member whose tag is nil and the `false` member, but not the
	-- member the guard accepted.
	local at = assert(source:find("local rest = z", 1, true)) + #"local rest = "
	local result = analyzeResult(source)
	local variable = lye.lookupAt(result, "z", at)
	test.truthy(variable, "the parameter is in scope at the join")
	---@cast variable lye.analyzer.Variable
	test.equal(types.display(lye.typeAt(result, variable, at)), "BoolRest|false")
end)

test.it("narrows a string-literal discriminant on both branches", function()
	local source = table.concat({
		"---@class OneKind\n",
		"---@field kind \"one\"\n",
		"---@field a number\n",
		"---@class TwoKind\n",
		"---@field kind \"two\"\n",
		"---@field b string\n",
		"---@param x OneKind\n",
		"local function onlyOne(x) return x.a end\n",
		"---@param x TwoKind\n",
		"local function onlyTwo(x) return x.b end\n",
		"---@param y OneKind|TwoKind\n",
		"local function g(y)\n",
		"\tif y.kind == \"one\" then return onlyOne(y) end\n",
		"\treturn onlyTwo(y)\n",
		"end\n",
		"return g\n",
	}, "")
	local diagnostics = analyze(source)
	test.equal(#diagnostics, 0, messages(diagnostics))
end)

test.it("does not narrow an indexed table to never when a field test finds no declared field", function()
	-- A `table<string, unknown>` does not declare its keys, so a field comparison is no proof
	-- that the value cannot hold it. Treating the miss as a contradiction made `entry` `never`
	-- and silenced every check inside the guard.
	local source = table.concat({
		"---@param entry table<string, unknown>\n",
		"local function f(entry)\n",
		"\tif entry.isParsed ~= true then return false end\n",
		"\treturn entry.isParsed\n",
		"end\n",
		"return f\n",
	}, "")
	local diagnostics = analyze(source)
	test.equal(#diagnostics, 0, messages(diagnostics))
	local at = assert(source:find("return entry.isParsed", 1, true))
	local result = analyzeResult(source)
	local variable = lye.lookupAt(result, "entry", at)
	test.truthy(variable, "the parameter is in scope at its read")
	---@cast variable lye.analyzer.Variable
	test.equal(types.display(lye.typeAt(result, variable, at)), "table<string, unknown>")
end)

test.it("keeps a field read off a bare table from turning into an any use through a discriminant", function()
	-- The bare `table` reads every field as `any`, and a discriminant comparison cannot refine
	-- it: keeping the loose map in the branch made `message.page` an `any` use where the branch
	-- used to be left unentered.
	local source = table.concat({
		"---@param message table\n",
		"local function f(message)\n",
		"\tif message.type == \"navigate\" then return message.page end\n",
		"\treturn nil\n",
		"end\n",
		"return f\n",
	}, "")
	local anyUses = {}
	for _, entry in ipairs(analyze(source)) do
		if entry.message:match("uses a value of type") then anyUses[#anyUses + 1] = entry.message end
	end
	test.equal(#anyUses, 0, table.concat(anyUses, "\n"))
end)
