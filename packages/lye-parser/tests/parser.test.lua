--[[
	Tests for `lye-parser`.

	Acceptance is checked against `loadstring`, since the engine is the ground truth for
	the dialect. Rejection is checked the other way round: the parser must report a
	diagnostic for input the engine rejects, and must not raise.

	The parse result is a `lye.Tree`: nodes are integer ids into its columns, and a `lye.Node`
	handle carries one id and answers the field methods. The assertions below name every field
	they read, which is the API contract the consumers migrate to.
]]

local test = require("lde-test")
local lexer = require("lye-lexer")
local ast = require("lye-parser.ast")

local KIND = ast.KIND

local Parser = require("lye-parser")

---@param source string
local function engineAccepts(source)
	local fn = loadstring(source)
	return fn ~= nil
end

local VALID = {
	"local x = 1",
	"local a, b = 1, 2",
	"local function f() end",
	"function f() end",
	"function a.b.c() end",
	"function a:m() end",
	"return 1 + 2 * 3 ^ 4",
	"return -x",
	"return not x",
	"return #t",
	"return a and b or c",
	"return a .. b .. c",
	"return f()(g())",
	"return a.b.c.d",
	"return t[1][2]",
	"return f{1, 2}",
	'return f"str"',
	"return {1, 2; 3}",
	"return {a = 1, ['b'] = 2, [3] = 4}",
	"if a then elseif b then else end",
	"while true do break end",
	"repeat until true",
	"for i = 1, 10, 2 do end",
	"for k, v in pairs(t) do end",
	"do local y = 1 end",
	"return ...",
	"local t = {}; t.x = 1",
	"x, y = y, x",
	"::top:: goto top",
	-- LuaJIT 3.0 syntax, all verified present on this build.
	"local a = c ? 1 : 2",
	"local a = t?.x?.y",
	-- The guard is written before whatever it guards, not only before a field: `?.[k]`, `?.:m()`
	-- and `?.()` are all accepted, and only the field form was read.
	"local s = 'a' return s?.lower()",
	"local s = 'a' return s?.:lower()",
	"local s = 'a' return s?.[1]",
	"local s = 'a' return s?.()",
	"local s = 'a' return s?.(1)",
	"return t?.x.a?.[1]:m()",
	"local a = x ?? 1",
	"local a = 1 ~>> 2",
	"local a = 1 << 2 | 3 & 4 ~ 5",
	"local a = !b",
	"local a = b && c || d != e",
	"local a = 1_000_000",
	"local a = 0b1010",
	"const x = 1",
	"local f = x -> x + 1",
	"local f = |a, b| -> a + b",
	"for i = 1, 3 do continue end",
	"local a = 1 a += 2",
	"local s = 'a' s ..= 'b'",
	-- Nested and combined.
	"local f = function(a, b) return a ? b : a end",
	"local t = { f = x -> x * 2, g = |n| -> n + 1 }",
	"if a ? b : c then return t?.x ?? 0 end",
	-- Lua's loader drops a first line that names an interpreter; the dialect does the same.
	"#!/usr/bin/env lua\nprint(1)",
}

local INVALID = {
	"local = 1",
	"if then end",
	-- Only the first line is the interpreter's: the same text below it is syntax the engine
	-- refuses, so a parser that skipped it anywhere would accept a file Lua cannot run.
	"print(1)\n#!/usr/bin/env lua\n",
	"function end",
	"local x = ",
	"return return",
	"for do end",
	"end",
	"local x = {",
	"f(",
	-- A guard owns its dot, and guards only what follows it: `s?..lower` writes two, and a `:`
	-- directly on the `?` is not the guard at all.
	"local s = 'a' return s?..lower",
	"local s = 'a' return s?:lower()",
	"local s = 'a' return s?.?.b",
	"local s = 'a' return s?.1",
}

test.it("parses every valid program without a diagnostic", function()
	for _, source in ipairs(VALID) do
		local label = string.format("%q", source)
		test.equal(engineAccepts(source), true, "engine should accept " .. label)
		local result = Parser.new(source):parse()
		test.equal(#result.diagnostics, 0,
			"should parse cleanly: " .. label .. " -> " .. (result.diagnostics[1]?.message or ""))
	end
end)

test.it("reports rather than raises on invalid input", function()
	for _, source in ipairs(INVALID) do
		local label = string.format("%q", source)
		test.equal(engineAccepts(source), false, "engine should reject " .. label)
		local isOk, result = pcall(function() return Parser.new(source):parse() end)
		test.equal(isOk, true, "parser must not raise on " .. label)
		test.truthy(#result.diagnostics > 0, "should report a diagnostic for " .. label)
	end
end)

test.it("keeps a diagnostic inside the source", function()
	local source = "local x = 1\nlocal = 2\n"
	local result = Parser.new(source):parse()
	local first = result.diagnostics[1]
	test.truthy(first)
	test.truthy(first.start >= 1 and first.stop <= #source, "span must be within the source")
	test.truthy(first.stop >= first.start)
end)

test.it("recovers and still parses what follows an error", function()
	-- The reason recovery exists: a broken line must not hide the rest of the file.
	local result = Parser.new("local = 1\nfunction ok(a) end\n"):parse()
	test.truthy(#result.diagnostics > 0)
	local found = false
	for index = 1, result:declarationCount() do
		if result:declarationAt(index):name() == "ok" then found = true end
	end
	test.truthy(found, "the function after the error should still be found")
end)

test.it("records the condition guarding a block", function()
	-- Narrowing needs the condition expression, not a token range it has to re-derive.
	local source = table.concat({
		"if x then\n",
		"\tprint(1)\n",
		"elseif y == nil then\n",
		"\tprint(2)\n",
		"else\n",
		"\tprint(3)\n",
		"end\n",
		"while z do\n",
		"\tprint(4)\n",
		"end\n",
		"repeat\n",
		"\tprint(5)\n",
		"until w\n",
	}, "")
	local result = Parser.new(source):parse()

	local texts = {}
	local hasElse = false
	for index = 1, result:scopeCount() do
		local scope = result:scopeAt(index)
		local condition = scope:condition()
		if condition then
			texts[#texts + 1] = source:sub(condition:start(), condition:stop())
		elseif scope:branch() == "else" then
			hasElse = true
		end
	end
	test.equal(result:scopeCount(), 5, "three clauses plus a while and a repeat")
	test.equal(hasElse, true, "the else scope carries no condition")
	test.equal(#texts, 4, "then, elseif, while and until each keep theirs")
	test.equal(texts[1], "x")
	test.equal(texts[2], "y == nil")
	test.equal(texts[3], "z")
	test.equal(texts[4], "w", "the repeat condition is read after its body")
end)

test.it("parents every operand, however many there are", function()
	-- The parent link is what makes the arena walkable, and it is set from the operands the
	-- emit call names, so a fixed-length list here would silently drop the fifth value.
	local source = "local a, b, c, d, e, f = 1, 2, 3, 4, 5, 6\nf(1, 2, 3, 4, 5)\n"
	local result = Parser.new(source):parse()

	--- Every node, counted by the kind it was emitted as.
	local counts = {}
	local numbers = {}
	for index = 1, result:nodeCount() do
		local kind = result:kind(index)
		if not result:parent(index) and kind ~= KIND.chunk then
			test.equal(true, false, assert(result:kindName(kind)) .. " has no parent")
		end
		counts[kind] = (counts[kind] or 0) + 1
		if kind == KIND.number then numbers[#numbers + 1] = index end
	end
	test.equal(counts[KIND.number], 11, "six values and five arguments")

	local localNode, callNode
	for index = 1, result:nodeCount() do
		if result:kind(index) == KIND.localName then localNode = index end
		if result:kind(index) == KIND.call then callNode = index end
	end
	for _, nodeId in ipairs(numbers) do
		local isArgument = result:start(nodeId) > result:start(assert(callNode))
		test.equal(result:parent(nodeId), isArgument and callNode or localNode,
			"operand at " .. result:start(nodeId))
	end
end)

test.it("parents a generated file with thousands of statements", function()
	-- Re-parenting top-level statements used to go through `unpack`, which stops at a few
	-- thousand values, so a generated file raised instead of parsing.
	local source = string.rep("x = 1\n", 9000)
	local result = Parser.new(source):parse()
	test.equal(#result.diagnostics, 0)
	for index = 1, result:nodeCount() do
		if not result:parent(index) and result:kind(index) ~= KIND.chunk then
			test.equal(true, false, assert(result:kindName(result:kind(index))) .. " has no parent")
		end
	end
end)

test.it("collects local declarations at the right scope depth", function()
	local result = Parser.new(table.concat({
		"local top = 1\n",
		"function f(a)\n",
		"\tlocal inner = 2\n",
		"\tdo\n",
		"\t\tlocal deepest = 3\n",
		"\tend\n",
		"end\n",
	}, "")):parse()

	local byName = {}
	for index = 1, result:declarationCount() do
		local declaration = result:declarationAt(index)
		byName[assert(declaration:name())] = declaration
	end

	test.equal(byName.top:depth(), 0)
	test.equal(byName.top:qualifier(), "local")
	test.equal(byName.f:depth(), 0)
	test.equal(byName.f:qualifier(), "global")
	test.equal(byName.a:depth(), 1)
	test.equal(byName.a:qualifier(), "param")
	test.equal(byName.inner:depth(), 1)
	test.equal(byName.deepest:depth(), 2)
end)

test.it("records a declaration's span on its name", function()
	local source = "local hello = 1"
	local result = Parser.new(source):parse()
	local declaration = result:declarationAt(1)
	test.equal(declaration:name(), "hello")
	test.equal(source:sub(declaration:start(), declaration:stop()), "hello")
end)

test.it("declares method parameters and implicit self", function()
	local result = Parser.new("function M:greet(name) return name end"):parse()
	local names = {}
	for index = 1, result:declarationCount() do
		local declaration = result:declarationAt(index)
		names[assert(declaration:name())] = declaration:qualifier()
	end
	test.equal(names["M:greet"], "field")
	test.equal(names.self, "param")
	test.equal(names.name, "param")
end)

test.it("treats goto as a statement and as a name", function()
	-- LuaJIT keeps `goto` soft, so both of these are legal and must parse cleanly.
	test.equal(#Parser.new("::top:: goto top"):parse().diagnostics, 0)
	test.equal(#Parser.new("local goto = 1"):parse().diagnostics, 0)
end)

test.it("reads const and continue as names where a name belongs", function()
	-- Both are words this parser knows and neither is a word of Lua's, so they are ordinary
	-- identifiers everywhere a reader may write one. A table whose *first* field was called
	-- `const` used to end at that field, and the rest of it was read as statements.
	test.equal(#Parser.new("local t = { const = true, restrict = true }"):parse().diagnostics, 0)
	local parsed = Parser.new("local t = { const = true, restrict = true }"):parse()
	local fields = {}
	for index = 1, parsed:kindCount(KIND.table) do
		local tableNode = parsed:node(parsed:kindAt(KIND.table, index))
		for at = 1, tableNode:mapCount() do
			fields[#fields + 1] = assert(tableNode:mapNameAt(at))
		end
	end
	table.sort(fields)
	test.equal(table.concat(fields, ","), "const,restrict", "both fields belong to the table")
	test.equal(#Parser.new("local const, continue = 1, 2"):parse().diagnostics, 0)
end)

test.it("gives const declarations the values local declarations get", function()
	-- `const a, b = f()` must read like `local a, b = f()`: `b` takes the second value of the call,
	-- not nothing. The checker reads the declaration's value and its position in that value, so a
	-- nil pair types `b` as nil.
	local function values(source)
		local parsed = Parser.new(source):parse()
		test.equal(#parsed.diagnostics, 0, "the source parses: " .. source)
		local values = {}
		for index = 1, parsed:declarationCount() do
			local declaration = parsed:declarationAt(index)
			local valueIdx = declaration:valueIndex()
			local value
			if valueIdx then
				local node = assert(parsed:node(valueIdx))
				value = {
					kind = parsed:kind(valueIdx),
					text = source:sub(node:start(), node:stop()),
				}
			end
			values[#values + 1] = {
				name = declaration:name(),
				position = declaration:valuePosition(),
				value = value,
			}
		end
		test.equal(#values, parsed:declarationCount())
		return values
	end

	for _, form in ipairs({
		{ names = "a, b", init = "f()", count = 2 },
		{ names = "a, b", init = "x, y", count = 2 },
		{ names = "a, b, c", init = "f(), g()", count = 3 },
	}) do
		local asLocal = values("local " .. form.names .. " = " .. form.init)
		local asConst = values("const " .. form.names .. " = " .. form.init)
		test.equal(#asConst, form.count, form.names .. " = " .. form.init)
		test.deepEqual(asConst, asLocal, "const " .. form.names .. " = " .. form.init)
	end
end)

test.it("keeps comments available to callers", function()
	local result = Parser.new("---@param x number\nlocal function f(x) end"):parse()
	local comments = 0
	for index = 1, result.tokens.count do
		local token = result.tokens.arena[index]
		if token.kind == lexer.KIND.comment then comments += 1 end
	end
	test.equal(comments, 1, "a LuaDoc comment must survive for a later annotation pass")
end)

test.it("emits a chunk node spanning the file and a node per construct", function()
	local source = "local x = 1\nif x then end\n"
	local result = Parser.new(source):parse()
	local kinds = {}
	for index = 1, result:nodeCount() do
		local kind = result:kind(index)
		kinds[kind] = true
		test.truthy(result:stop(index) >= result:start(index), "node span should be ordered")
	end
	test.equal(kinds[KIND.chunk], true)
	test.equal(kinds[KIND.localName], true)
	test.equal(kinds[KIND["if"]], true)
end)

test.it("handles an empty file", function()
	local result = Parser.new(""):parse()
	test.equal(#result.diagnostics, 0)
	test.equal(result:declarationCount(), 0)
end)

test.it("keeps an argument's index when it is written as a long string", function()
	-- Every other child in the tree is an arena index, and a reader takes an argument out of the
	-- arena by one: `print[[hello]]` used to put the node table there instead, which read as no
	-- argument at all and left the call untyped.
	for _, source in ipairs({ 'print[[hello]]\n', 'ffi.cdef[[int x;]]\n', 'print{1}\n' }) do
		local result = Parser.new(source):parse()
		for index = 1, result:nodeCount() do
			if result:kind(index) == KIND.call then
				local call = result:node(index)
				test.truthy(call:argCount() >= 1, source)
				local argument = call:argAt(1)
				test.truthy(argument, "the index names a node: " .. source)
				test.truthy(argument:index() >= 1 and argument:index() <= result:nodeCount(),
					"the argument is a node of the tree: " .. source)
			end
		end
	end
end)

test.it("reads a parameter list a comment is written inside", function()
	-- `f(a --[[string]], b)` is a comment between two parameters. The lexer emits comments as
	-- tokens, so a list that steps past a name without stepping past the comment finds the comment
	-- where the comma should be and stops there — which read as a missing `)`.
	for _, source in ipairs({
		"local function f(a --[[string]], b --[[number]])\n\treturn a, b\nend\n",
		"local function f(a, --[[second]] b)\n\treturn a, b\nend\n",
		"local f = function(x --[[u]])\n\treturn x\nend\n",
		"local f = |a --[[t]], b| -> a\n",
	}) do
		local result = Parser.new(source):parse()
		test.equal(#result.diagnostics, 0, "a comment between parameters is not an error: " .. source)
		local fn
		for index = 1, result:declarationCount() do
			local declaration = result:declarationAt(index)
			if declaration:name() == "f" then fn = result:node(assert(declaration:valueIndex())) end
		end
		test.truthy(fn, "the function was read: " .. source)
		local functionNode = assert(fn)
		for index = 1, functionNode:parameterCount() do
			local name = functionNode:parameterAt(index):name()
			test.truthy(name == "a" or name == "b" or name == "x",
				"the parameter is the name, not the comment: " .. tostring(name))
		end
	end
end)

test.it("reads the types a definition file writes inline", function()
	-- A definition file has no bodies to carry the types, so it writes them where they are read:
	-- `function f(n: number)`, `function f<T: number>(x: T): string`, `local held: number = 1`.
	local source = table.concat({
		"local function test(n: number) return n end\n",
		"function generic<T: number>(f: T): string return \"x\" end\n",
		"local held: number = 1\n",
		"function takes(...: string|number): nil return nil end\n",
		"return test, generic, held\n",
	}, "")
	local parsed = Parser.new(source, nil, true):parse()
	test.equal(#parsed.diagnostics, 0, "a definition file parses its own spelling")

	local bodies = {}
	for index = 1, parsed:kindCount(KIND["function"]) do
		local id = parsed:kindAt(KIND["function"], index)
		-- The statement's function is the one with a body block, not the arrow-less expression:
		-- all three here are statements.
		bodies[#bodies + 1] = parsed:node(id)
	end
	local firstParams = assert(bodies[1]):parameterAt(1)
	local secondParams = assert(bodies[2]):parameterAt(1)
	test.equal(firstParams:name(), "n")
	test.equal(firstParams:inlineType(), "number")
	test.equal(assert(bodies[1]):inlineReturns(), nil)
	test.equal(secondParams:inlineType(), "T")
	test.equal(assert(bodies[2]):inlineGenerics(), "<T: number>")
	test.equal(assert(bodies[2]):inlineReturns(), "string")
	test.equal(assert(bodies[3]):isVariadic(), true)
	test.equal(assert(bodies[3]):inlineVariadic(), "string|number")
end)

test.it("does not read that spelling in a file that runs", function()
	-- The engine is the ground truth for the dialect, and it rejects the inline spelling: a file
	-- that is not a definition must keep reporting it.
	test.equal(#Parser.new("local function test(n: number) end"):parse().diagnostics > 0, true)
end)

test.it("records the bodies of the statements that open a block", function()
	local source = table.concat({
		"if x then a() elseif y then b() else c() end\n",
		"while x do d() end\n",
		"repeat e() until f\n",
		"for i = 1, 2 do g() end\n",
		"for k, v in pairs(t) do h() end\n",
		"do i() end\n",
		"local function j() k() end\n",
	}, "")
	local parsed = Parser.new(source):parse()
	---@param kind integer
	---@param index integer
	local function at(kind, index) return parsed:node(parsed:kindAt(kind, index)) end
	local ifNode = at(KIND["if"], 1)
	test.equal(ifNode:thenBodyCount(), 1)
	test.equal(ifNode:elseIfCount(), 1)
	test.equal(ifNode:elseBodyCount(), 1)
	test.equal(at(KIND["while"], 1):bodyCount(), 1)
	test.equal(at(KIND["repeat"], 1):bodyCount(), 1)
	test.equal(at(KIND.forLoop, 1):controlNameCount(), 1)
	test.truthy(at(KIND.forLoop, 1):fromValue())
	test.equal(at(KIND.forLoop, 2):controlNameAt(2), "v")
	test.equal(at(KIND.forLoop, 2):iteratorCount(), 1)
	test.truthy(at(KIND.doBlock, 1):bodyAt(1))
	test.equal(at(KIND["function"], 1):name(), "j")
	test.equal(at(KIND["function"], 1):bodyCount(), 1)
end)

test.it("keeps a table's members in the order they were written", function()
	local parsed = Parser.new("local t = { z = 1, [k] = 2, 3; }"):parse()
	local tableNode = parsed:node(parsed:kindAt(KIND.table, 1))
	test.equal(tableNode:fieldCount(), 3)
	test.equal(tableNode:fieldKindAt(1), "name")
	test.equal(tableNode:fieldNameAt(1), "z")
	test.equal(tableNode:fieldKindAt(2), "key")
	test.equal(tableNode:fieldKindAt(3), "element")
	test.equal(tableNode:fieldSeparatorAt(3), ";")
end)

test.it("keeps an assignment's values and operator as written", function()
	local parsed = Parser.new("a, b, c = 1, f()\nx += 2\n"):parse()
	local first = parsed:node(parsed:kindAt(KIND.assignment, 1))
	local second = parsed:node(parsed:kindAt(KIND.assignment, 2))
	test.equal(first:assignedValueCount(), 2, "the last value is not repeated for the third name")
	test.equal(first:op(), "=")
	test.equal(second:op(), "+=")
end)

test.it("keeps a group and a call's own parentheses as trivia", function()
	local parsed = Parser.new("local a = (f())\nlocal b = g(1)\nlocal c = g{1}\n"):parse()
	local declarations = {}
	for index = 1, parsed:declarationCount() do
		local declaration = parsed:declarationAt(index)
		declarations[assert(declaration:name())] = declaration
	end
	local group = parsed:node(assert(declarations.a:valueIndex()))
	local withParens = parsed:node(assert(declarations.b:valueIndex()))
	local withoutParens = parsed:node(assert(declarations.c:valueIndex()))
	test.equal(group:isGrouped(), true)
	test.equal(withParens:hasParens(), true)
	test.equal(withoutParens:hasParens(), false)
end)

test.it("walks the tree with stateless iterators", function()
	local parsed = Parser.new("local t = { a = 1 }\nif x then f(1, 2) end\n"):parse()
	local chunk = parsed:node(parsed:root())
	local children = 0
	for _, child in chunk:eachChild() do
		children += 1
		test.truthy(assert(child):index() >= 1)
	end
	test.equal(children, chunk:childCount())
	local calls = 0
	for _, id in parsed:eachOfKind(KIND.call) do
		calls += 1
		test.truthy(parsed:node(assert(id)))
	end
	test.equal(calls, parsed:kindCount(KIND.call))
	local statements = 0
	for _, id in parsed:eachStatement() do
		statements += 1
		test.equal(parsed:kind(assert(id)) ~= KIND.chunk, true)
	end
	test.equal(statements, parsed:statementCount())
	local declarations = 0
	for _, declaration in parsed:eachDeclaration() do
		declarations += 1
		test.truthy(assert(declaration):name())
	end
	test.equal(declarations, parsed:declarationCount())
	local scopes = 0
	for _, scope in parsed:eachScope() do
		scopes += 1
		local held = assert(scope)
		test.truthy(held:start() <= held:stop())
	end
	test.equal(scopes, parsed:scopeCount())
	local call = parsed:node(parsed:kindAt(KIND.call, 1))
	local args = 0
	for _, argument in call:eachArg() do
		args += 1
		test.truthy(assert(argument):index() >= 1)
	end
	test.equal(args, call:argCount())
end)

test.it("does not let a comment after a statement into its span", function()
	local source = "local x = 1\n-- next\nlocal y = 2\n"
	local parsed = Parser.new(source):parse()
	local first = parsed:node(parsed:kindAt(KIND.localName, 1))
	test.equal(source:sub(first:start(), first:stop()), "local x = 1")
end)

return true
