require("lye-lexer.testing.setup")
local test = require("lde-test")
local ast = require("lye-parser.ast")
local KIND = ast.KIND
local Parser = require("lye-parser")
---@param source string
---@return boolean
local function engineAccepts(source)
	local fn = loadstring(source)
	return fn ~= nil
end
---@type string[]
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
	"local a = c ? 1 : 2",
	"local a = t?.x?.y",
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
	"local f = function(a, b) return a ? b : a end",
	"local t = { f = x -> x * 2, g = |n| -> n + 1 }",
	"if a ? b : c then return t?.x ?? 0 end",
	"#!/usr/bin/env lua\nprint(1)"
}
---@type string[]
local INVALID = {
	"local = 1",
	"if then end",
	"print(1)\n#!/usr/bin/env lua\n",
	"function end",
	"local x = ",
	"return return",
	"for do end",
	"end",
	"local x = {",
	"f(",
	"local s = 'a' return s?..lower",
	"local s = 'a' return s?:lower()",
	"local s = 'a' return s?.?.b",
	"local s = 'a' return s?.1"
}
test.it("parses every valid program without a diagnostic", function()
	for _, source in ipairs(VALID) do
		local label = string.format("%q", source)
		test.equal(engineAccepts(source), true, "engine should accept " .. label)
		local result = Parser.new(source):parse()
		test.equal(#result.diagnostics, 0, "should parse cleanly: " .. label .. " -> " .. (result.diagnostics[1]?.message or ""))
	end
end)
test.it("reports rather than raises on invalid input", function()
	for _, source in ipairs(INVALID) do
		local label = string.format("%q", source)
		test.equal(engineAccepts(source), false, "engine should reject " .. label)
		local isOk, result = pcall(|| -> Parser.new(source):parse())
		test.equal(isOk, true, "parser must not raise on " .. label)
		test.truthy(#result.diagnostics > 0, "should report a diagnostic for " .. label)
	end
end)
test.it("parses a safe method call after a call or index suffix", function()
	---@param source string
	---@param field string
	---@return lye.Tree tree
	---@return integer node
	local function callWith(source, field)
		local tree = Parser.new(source):parse()
		for index = 1, tree:kindCount(KIND.call) do
			local node = tree:kindAt(KIND.call, index)
			if tree:field(node) == field then return tree, node end
		end
		error("no call to " .. field .. " in " .. source)
	end
	local tree, guarded = callWith("return a?.:m()\n", "m")
	test.equal(tree:is(guarded, ast.FLAG.METHOD), true)
	test.equal(tree:is(guarded, ast.FLAG.SAFE), true)
	test.equal(tree:kind(assert(tree:target(guarded))), KIND.prefix)
	tree, guarded = callWith("return f()?.:m(1)\n", "m")
	test.equal(tree:is(guarded, ast.FLAG.METHOD), true)
	test.equal(tree:is(guarded, ast.FLAG.SAFE), true)
	test.equal(tree:argCount(guarded), 1)
	test.equal(tree:kind(assert(tree:target(guarded))), KIND.call)
	tree, guarded = callWith("return x.y?.:m{}\n", "m")
	test.equal(tree:is(guarded, ast.FLAG.METHOD), true)
	test.equal(tree:is(guarded, ast.FLAG.SAFE), true)
	test.equal(tree:argCount(guarded), 1)
	test.equal(tree:kind(assert(tree:argAt(guarded, 1))), KIND.table)
	tree, guarded = callWith("return x:m()?.:n()?.k\n", "n")
	test.equal(tree:is(guarded, ast.FLAG.METHOD), true)
	test.equal(tree:is(guarded, ast.FLAG.SAFE), true)
	test.equal(tree:kind(assert(tree:target(guarded))), KIND.call)
	local unguarded
	for index = 1, tree:kindCount(KIND.call) do
		local node = tree:kindAt(KIND.call, index)
		if tree:field(node) == "m" then unguarded = node end
	end
	test.equal(tree:is(assert(unguarded), ast.FLAG.METHOD), true)
	test.equal(tree:is(assert(unguarded), ast.FLAG.SAFE), false)
	local field
	for index = 1, tree:kindCount(KIND.index) do
		local node = tree:kindAt(KIND.index, index)
		if tree:field(node) == "k" then field = node end
	end
	test.equal(tree:is(assert(field), ast.FLAG.SAFE), true)
end)
test.it("records the condition guarding a block", function()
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
		"until w\n"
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
	local source = "local a, b, c, d, e, f = 1, 2, 3, 4, 5, 6\nf(1, 2, 3, 4, 5)\n"
	local result = Parser.new(source):parse()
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
		test.equal(result:parent(nodeId), isArgument and callNode or localNode, "operand at " .. result:start(nodeId))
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
		"end\n"
	}, "")):parse()
	local byName = {}
	for index = 1, result:declarationCount() do
		local declaration = result:declarationAt(index)
		byName[assert(declaration:name())] = declaration
	end
	test.equal(assert(byName.top):depth(), 0)
	test.equal(assert(byName.top):qualifier(), "local")
	test.equal(assert(byName.f):depth(), 0)
	test.equal(assert(byName.f):qualifier(), "global")
	test.equal(assert(byName.a):depth(), 1)
	test.equal(assert(byName.a):qualifier(), "param")
	test.equal(assert(byName.inner):depth(), 1)
	test.equal(assert(byName.deepest):depth(), 2)
end)
test.it("reads const and continue as names where a name belongs", function()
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
	---@param source string
	local function values(source)
		local parsed = Parser.new(source):parse()
		test.equal(#parsed.diagnostics, 0, "the source parses: " .. source)
		---@type unknown[]
		local values = {}
		for index = 1, parsed:declarationCount() do
			local declaration = parsed:declarationAt(index)
			local valueIdx = declaration:valueIndex()
			local value
			if valueIdx then
				local node = assert(parsed:node(valueIdx))
				value = { kind = parsed:kind(valueIdx), text = source:sub(node:start(), node:stop()) }
			end
			values[#values + 1] = { name = declaration:name(), position = declaration:valuePosition(), value = value }
		end
		test.equal(#values, parsed:declarationCount())
		return values
	end
	for _, form in ipairs({
		{ names = "a, b", init = "f()", count = 2 },
		{ names = "a, b", init = "x, y", count = 2 },
		{ names = "a, b, c", init = "f(), g()", count = 3 }
	}) do
		local asLocal = values("local " .. form.names .. " = " .. form.init)
		local asConst = values("const " .. form.names .. " = " .. form.init)
		test.equal(#asConst, form.count, form.names .. " = " .. form.init)
		test.deepEqual(asConst, asLocal, "const " .. form.names .. " = " .. form.init)
	end
end)
test.it("reads a parameter list a comment is written inside", function()
	for _, source in ipairs({
		"local function f(a --[[string]], b --[[number]])\n\treturn a, b\nend\n",
		"local function f(a, --[[second]] b)\n\treturn a, b\nend\n",
		"local f = function(x --[[u]])\n\treturn x\nend\n",
		"local f = |a --[[t]], b| -> a\n"
	}) do
		local result = Parser.new(source):parse()
		test.equal(#result.diagnostics, 0, "a comment between parameters is not an error: " .. source)
		local fn
		for index = 1, result:declarationCount() do
			local declaration = result:declarationAt(index)
			if declaration:name() == "f" then fn = result:node(assert(declaration:valueIndex())) end
		end
		test.truthy(fn, "the function was read: " .. source)
		local functionNode = fn
		for index = 1, functionNode:parameterCount() do
			local name = functionNode:parameterAt(index):name()
			test.truthy(name == "a" or name == "b" or name == "x", "the parameter is the name, not the comment: " .. tostring(name))
		end
	end
end)
test.it("reads the types a definition file writes inline", function()
	local source = table.concat({
		"local function test(n: number) return n end\n",
		"function generic<T: number>(f: T): string return \"x\" end\n",
		"local held: number = 1\n",
		"function takes(...: string|number): nil return nil end\n",
		"function typed(): fun(x: number): number, string return nil end\n",
		"return test, generic, held\n"
	}, "")
	local parsed = Parser.new(source, nil, true):parse()
	test.equal(#parsed.diagnostics, 0, "a definition file parses its own spelling")
	local bodies = {}
	for index = 1, parsed:kindCount(KIND["function"]) do
		local id = parsed:kindAt(KIND["function"], index)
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
	test.equal(assert(bodies[4]):inlineReturns(), "fun(x: number): number, string", "a function type keeps every result after `):`")
end)
test.it("records the bodies of the statements that open a block", function()
	local source = table.concat({
		"if x then a() elseif y then b() else c() end\n",
		"while x do d() end\n",
		"repeat e() until f\n",
		"for i = 1, 2 do g() end\n",
		"for k, v in pairs(t) do h() end\n",
		"do i() end\n",
		"local function j() k() end\n"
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
test.it("exposes the definition flag on the parsed tree", function()
	test.equal(Parser.new("---@meta\nfunction f() end\n"):parse().definition, true)
	test.equal(Parser.new("local s = \"---@meta\"\nreturn s\n"):parse().definition, false)
end)
test.it("explains a type after a local name outside a definition file", function()
	local parsed = Parser.new("local x: integer = 1\nreturn x\n"):parse()
	test.equal(#parsed.diagnostics, 1)
	local message = assert(parsed.diagnostics[1]).message or ""
	test.truthy(message:find("unexpected `:`", 1, true) ~= nil, message)
	test.truthy(message:find("only allowed in definition files", 1, true) ~= nil, message)
	test.truthy(message:find("---@type", 1, true) ~= nil, message)
	local definition = Parser.new("---@meta\nlocal x: integer = 1\nreturn x\n"):parse()
	test.equal(#definition.diagnostics, 0, "a definition file still writes the type inline")
end)
return true
