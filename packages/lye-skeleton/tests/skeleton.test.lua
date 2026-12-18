require("lye-lexer.testing.setup")
local test = require("lde-test")
local skeleton = require("lye-skeleton")
local parser = require("lye-parser")
local lexer = require("lye-lexer")
local ast = require("lye-parser.ast")
local bit = require("bit")
local columns = require("lye-skeleton.columns")
local info = assert(debug.getinfo(1, "S"))
local TESTS_DIR = assert(info.source:sub(2):match("^(.*)/[^/]+$"))
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
---@param source string
---@return lye.skeleton.Skeleton
local function build(source)
	return skeleton.build(source)
end
---@param list lye.skeleton.Function[]
---@param id string
---@return lye.skeleton.Function?
local function functionById(list, id)
	for _, record in ipairs(list) do
		if record.id == id then return record end
	end
end
---@param result lye.skeleton.Skeleton
---@param name string
---@return integer?
local function localIndexByName(result, name)
	for index = 1, columns.fileLocalCount(result) do
		if columns.fileLocalName(result, index) == name then return index end
	end
end
---@param result lye.skeleton.Skeleton
---@return table<string, integer>
local function localIndexes(result)
	local map = {}
	for index = 1, columns.fileLocalCount(result) do
		map[columns.fileLocalName(result, index)] = index
	end
	return map
end
---@param a unknown
---@param b unknown
---@return boolean
local function deepEqual(a, b)
	if type(a) ~= type(b) then return false end
	if type(a) == "table" then
		local left = a --[[@as table<string, unknown> ]]
		local right = b --[[@as table<string, unknown> ]]
		if left.functions and right.functions then
			return skeleton.encode(a --[[@as lye.skeleton.Skeleton ]] ) == skeleton.encode(b --[[@as lye.skeleton.Skeleton ]] )
		end
		for key, value in pairs(left) do
			if not deepEqual(value, right[key]) then return false end
		end
		for key in pairs(right) do
			if left[key] == nil then return false end
		end
		return true
	end
	return a == b
end
---@param state integer
---@return integer
local function nextRandom(state)
	return (state * 1103515245 + 12345) % 2147483648
end
---@param text string
---@return integer[]
local function digitsOf(text)
	local found = {}
	for at = 1, #text do
		if text:sub(at, at):match("%d") then found[#found + 1] = at end
	end
	return found
end
test.it("reads the module's return expression", function()
	local named = build("local M = {}\nreturn M\n")
	local namedReturn = assert(named.returnExpr)
	local namedExpr = skeleton.exprColumns(named, namedReturn.expr)
	test.equal(namedReturn.kind, "name")
	test.equal(namedExpr.kind[1], skeleton.EXPR.name)
	test.equal(namedExpr.text[1], "M")
	local tabled = build("return { a = 1, b = 2 }\n")
	local tabledReturn = assert(tabled.returnExpr)
	local tabledExpr = skeleton.exprColumns(tabled, tabledReturn.expr)
	test.equal(tabledReturn.kind, "table")
	test.deepEqual(assert(tabledExpr.names)[1], { "a", "b" })
end)
test.it("updates a require or annotation line to the same skeleton a full build gives", function()
	---@type string[][]
	local cases = {
		{ "local function f()\n  ---@type number\n  local x = 1\n  return x\nend\nreturn f\n", "number", "string" },
		{ "local function f()\n  local m = require(\"alpha\")\n  return m\nend\nreturn f\n", "alpha", "beta" },
		{ "local function f()\n  return 1\nend\nreturn f\n", "  return 1", "  local m = require(\"gamma\")\n  return 1" }
	}
	for index, case in ipairs(cases) do
		local source = assert(case[1])
		local needle = assert(case[2])
		local replacement = assert(case[3])
		local at = assert(source:find(needle, 1, true))
		local edited = source:sub(1, at - 1) .. replacement .. source:sub(at + #needle)
		local old = skeleton.build(source)
		local tree = parser.new(edited):parse()
		local updated = skeleton.update(old, tree, at, at + #needle - 1, #replacement - #needle)
		local full = skeleton.build(edited)
		test.truthy(deepEqual(updated, full), "case " .. index .. " equals a full build")
	end
end)
test.it("matches a full build over 200 random body edits", function()
	local source = table.concat({
		"local function outer(a)\n",
		"\tlocal function inner(b)\n",
		"\t\treturn b + 1\n",
		"\tend\n",
		"\tlocal total = a\n",
		"\tfor i = 1, 3 do total = total + i end\n",
		"\treturn inner(total)\n",
		"end\n",
		"local function other(c)\n",
		"\treturn c * 2\n",
		"end\n",
		"return outer, other\n"
	}, "")
	local old = skeleton.build(source)
	local random = 12345
	for iteration = 1, 200 do
		random = nextRandom(random)
		local functionIndex = (random % #old.functions) + 1
		local record = assert(old.functions[functionIndex])
		local body = source:sub(record.bodyStart, record.bodyStop)
		---@type integer[]
		local digits = {}
		for _, at in ipairs(digitsOf(body)) do digits[#digits + 1] = record.bodyStart + at - 1 end
		if #digits > 0 then
			random = nextRandom(random)
			local pos = assert(digits[(random % #digits) + 1])
			local edited = source:sub(1, pos - 1) .. tostring((iteration % 9) + 1) .. source:sub(pos + 1)
			local tree = parser.new(edited):parse()
			local updated = skeleton.update(old, tree, pos, pos, 0)
			local full = skeleton.build(edited)
			test.truthy(deepEqual(updated, full), "edit " .. iteration .. " at " .. pos)
			source = edited
			old = full
		end
	end
end)
test.it("round-trips the skeletons of the parser's own sources", function()
	local handle = assert(io.popen("find " .. string.format("%q", PACKAGE_DIR .. "/../lye-parser/src") .. " -type f -name '*.lua' | sort"))
	local checked = 0
	for path in handle:lines() do
		local file = assert(io.open(path, "rb"))
		local text = file:read("*a")
		file:close()
		local result = skeleton.build(text)
		local decoded = skeleton.decode(skeleton.encode(result))
		test.truthy(deepEqual(result, decoded), "round trip of " .. path)
		checked = checked + 1
	end
	handle:close()
	test.greater(checked, 0, "at least one parser source was checked")
end)
test.it("learns class fields independent of where the class source is written", function()
	local annotated = build(table.concat({
		"---@class Point\n",
		"local Point = {}\n",
		"function Point:move(dx)\n",
		"\tself.x = dx\n",
		"end\n"
	}, ""))
	local point
	for _, record in ipairs(annotated.classes) do if record.name == "Point" then point = record end end
	test.truthy(point, "the annotated class is found")
	test.equal(#point.selfWrites, 1)
	test.equal(assert(point.selfWrites[1]).field, "x")
	local late = build(table.concat({
		"local C = {}\n",
		"function C:init()\n",
		"\tself.a = 1\n",
		"end\n",
		"C.__index = C\n"
	}, ""))
	local class
	for _, record in ipairs(late.classes) do if record.name == "C" then class = record end end
	test.truthy(class, "__index after the method still finds the class")
	test.equal(#class.selfWrites, 1, "the write before __index is kept")
	test.equal(assert(class.selfWrites[1]).field, "a")
	local nested = build(table.concat({
		"local C = setmetatable({}, { __index = {} })\n",
		"local function make()\n",
		"\tfunction C.new()\n",
		"\t\tlocal self = setmetatable({}, C)\n",
		"\t\tself.ready = true\n",
		"\t\treturn self\n",
		"\tend\n",
		"end\n"
	}, ""))
	local made
	for _, record in ipairs(nested.classes) do if record.name == "C" then made = record end end
	test.truthy(made, "the class registered by setmetatable")
	test.equal(#made.selfWrites, 1, "a nested method's self write is attributed")
end)
test.it("builds four thousand module locals without a quadratic scan", function()
	local parts = {}
	for index = 1, 4000 do parts[index] = "local v" .. index .. " = " .. index .. "\n" end
	local source = table.concat(parts)
	local started = os.clock()
	local result = build(source)
	local elapsed = (os.clock() - started) * 1000
	test.equal(columns.fileLocalCount(result), 4000)
	test.less(elapsed, 100, "4000 locals build in " .. string.format("%.1f", elapsed) .. " ms")
end)
---@param path string
---@return string
local function readFile(path)
	local file = assert(io.open(path, "rb"))
	local text = file:read("*a")
	file:close()
	return text
end
---@param updated lye.skeleton.Skeleton
---@param full lye.skeleton.Skeleton
---@param label string
local function assertSameFunctions(updated, full, label)
	test.equal(#updated.functions, #full.functions, label .. ": function count")
	for index = 1, #full.functions do
		local left = assert(updated.functions[index])
		local right = assert(full.functions[index])
		test.equal(left.id, right.id, label .. ": id " .. index)
		test.equal(left.sigHash, right.sigHash, label .. ": sigHash " .. index)
		test.equal(left.returnsHash, right.returnsHash, label .. ": returnsHash " .. index)
		test.equal(left.fallsOffEnd, right.fallsOffEnd, label .. ": fallsOffEnd " .. index)
		test.equal(left.bodyHash, right.bodyHash, label .. ": bodyHash " .. index)
	end
end
test.it("patches a body with a function literal, an arrow and a never-returning tail to a cold build", function()
	local source = readFile(PACKAGE_DIR .. "/tests/fixtures/interaction.lua")
	local original = skeleton.build(source)
	local parsed = parser.new(source):parse()
	local arrows = {}
	local functionKind = ast.KIND["function"]
	for at = 1, parsed:kindCount(functionKind) do
		local node = parsed:kindAt(functionKind, at)
		if bit.band(parsed:columnAt(node, ast.COLUMN.flags), ast.FLAG.ARROW) ~= 0 then
			arrows[parsed:columnAt(node, ast.COLUMN.start) .. ":" .. parsed:columnAt(node, ast.COLUMN.stop)] = true
		end
	end
	local inserted = 0
	for index = 1, #original.functions do
		local record = original.functions[index]
		if record.bodyStart > 0 and record.bodyStop >= record.bodyStart and not arrows[record.start .. ":" .. record.stop] then
			do
				local old = skeleton.build(source)
				local position = record.bodyStart
				local text = "local __x = 1\n"
				local edited = source:sub(1, position - 1) .. text .. source:sub(position)
				local tree = parser.new(edited):parse()
				local originalBuild = skeleton.build
				local rebuilt = false
				skeleton.build = function(...)
					rebuilt = true
					return originalBuild(...)
				end
				local updated = skeleton.update(old, tree, position, position - 1, #text)
				skeleton.build = originalBuild
				test.equal(rebuilt, false, "function " .. record.id .. " used the fast path")
				local full = skeleton.build(edited)
				assertSameFunctions(updated, full, "function " .. record.id)
				inserted = inserted + 1
			end
		end
	end
	test.greater(inserted, 5, "the fixture has functions to insert into")
end)
test.it("patches random body edits on real sources to the same hashes a cold build gives", function()
	local paths = {}
	for _, directory in ipairs({ PACKAGE_DIR .. "/src", PACKAGE_DIR .. "/../lye-parser/src" }) do
		local handle = assert(io.popen("find " .. string.format("%q", directory) .. " -maxdepth 1 -type f -name '*.lua' | sort"))
		for path in handle:lines() do paths[#paths + 1] = path end
		handle:close()
	end
	test.greater(#paths, 0, "at least one source file was found")
	local random = 20261211
	local edits = 0
	for _, path in ipairs(paths) do
		local source = readFile(path)
		local old = skeleton.build(source)
		if #old.functions == 0 then goto continue end
		for iteration = 1, 4 do
			random = nextRandom(random)
			local record = assert(old.functions[(random % #old.functions) + 1])
			local body = source:sub(record.bodyStart, record.bodyStop)
			---@type integer[]
			local digits = {}
			for _, at in ipairs(digitsOf(body)) do digits[#digits + 1] = record.bodyStart + at - 1 end
			if #digits == 0 then break end
			random = nextRandom(random)
			local position = assert(digits[(random % #digits) + 1])
			local edited = source:sub(1, position - 1) .. tostring((edits % 9) + 1) .. source:sub(position + 1)
			local newTree = parser.new(edited):parse()
			local updated = skeleton.update(old, newTree, position, position, 0)
			local full = skeleton.build(edited)
			assertSameFunctions(updated, full, path .. " edit " .. iteration)
			source, old = edited, full
			edits = edits + 1
		end
		::continue::
	end
	test.greater(edits, 20, "many body edits were compared")
end)
test.it("reads ordered generics, optional params, varargs and signature flags", function()
	local result = build(table.concat({
		"---@generic T: number\n",
		"---@param x? number\n",
		"---@param ... string\n",
		"---@return v is T\n",
		"---@deprecated\n",
		"---@nodiscard\n",
		"---@async\n",
		"---@operator add(Box): Box\n",
		"local function f(x, ...) end\n"
	}, ""))
	local fn = assert(functionById(result.functions, "local:f"))
	local genericName, genericConstraint = columns.annotationGeneric(fn, 1)
	test.equal(columns.annotationGenericCount(fn), 1)
	test.equal(genericName, "T")
	test.equal(genericConstraint, "number")
	test.equal(select(3, columns.annotationParam(fn, 1)), true)
	test.equal(columns.annotationVararg(fn), "string")
	test.equal(columns.annotationDeprecated(fn), true)
	test.equal(columns.annotationNodiscard(fn), true)
	test.equal(columns.annotationAsync(fn), true)
	local operator, operatorParam, operatorType = columns.annotationOperator(fn, 1)
	test.equal(columns.annotationOperatorCount(fn), 1)
	test.equal(operator, "add")
	test.equal(operatorParam, "Box")
	test.equal(operatorType, "Box")
	local predicateName, predicateType, predicateNegated = columns.annotationPredicate(fn)
	test.equal(predicateName, "v")
	test.equal(predicateType, "T")
	test.equal(predicateNegated, false)
	test.equal(columns.paramOptional(fn, 1), true)
end)
test.it("splits generic lists inside escaped string quotes", function()
	local result = build('---@generic T: "\\"", U: number\nlocal function f(x) return x end\n')
	local fn = assert(functionById(result.functions, "local:f"))
	test.equal(columns.annotationGenericCount(fn), 2)
	local firstName, firstConstraint = columns.annotationGeneric(fn, 1)
	test.equal(firstName, "T")
	test.equal(firstConstraint, '"\\""')
	local secondName, secondConstraint = columns.annotationGeneric(fn, 2)
	test.equal(secondName, "U")
	test.equal(secondConstraint, "number")
end)
test.it("reads inline parameter, variadic and return types", function()
	local result = build(table.concat({
		"---@meta test\n",
		"local function f(a: number, b?: string, ...: boolean): integer\n",
		"\treturn 1\n",
		"end\n",
		"function io.close(file?: file*)\n",
		"end\n"
	}, ""))
	local f = assert(functionById(result.functions, "local:f"))
	test.equal(columns.paramTypeText(f, 1), "number")
	test.equal(columns.paramOptional(f, 1), false)
	test.equal(columns.paramTypeText(f, 2), "string")
	test.equal(columns.paramOptional(f, 2), true)
	test.equal(columns.annotationVararg(f), "boolean")
	test.equal(columns.annotationReturn(f, 1), "integer")
	local close = assert(functionById(result.functions, "io.close"))
	test.equal(columns.paramTypeText(close, 1), "file*")
	test.equal(columns.paramOptional(close, 1), true)
end)
test.it("reads and round-trips the operators a class declares", function()
	local result = build(table.concat({
		"---@class Box\n",
		"---@operator add(Box): Box\n",
		"---@operator unm(): Box\n",
		"local Box = {}\n"
	}, ""))
	local class = assert(result.classes[1])
	test.deepEqual(class.operators, {
		{ op = "add", paramText = "Box", typeText = "Box" },
		{ op = "unm", paramText = "", typeText = "Box" }
	})
	local decoded = skeleton.decode(skeleton.encode(result))
	test.deepEqual(assert(decoded.classes[1]).operators, class.operators)
end)
test.it("gives a class annotation a stop and each parent its own span", function()
	local line = "---@class WonderlandApp<Message>: wonderland.Plugin, { onWindowCreate: Message }"
	local source = table.concat({ line, "\n", "---@field clicks number\n" }, "")
	local value = build(source)
	local class = assert(assert(value.classes[1]))
	test.equal(class.start, 1)
	test.equal(class.stop, #line)
	local first = assert(source:find("wonderland.Plugin", 1, true))
	test.equal(class.parentStarts[1], first)
	test.equal(class.parentStops[1], first + #"wonderland.Plugin" - 1)
	local second = assert(source:find("{ onWindowCreate: Message }", 1, true))
	test.equal(class.parentStarts[2], second)
	test.equal(class.parentStops[2], second + #"{ onWindowCreate: Message }" - 1)
	local decoded = skeleton.decode(skeleton.encode(value))
	local held = assert(assert(decoded.classes[1]))
	test.equal(held.stop, class.stop)
	test.equal(held.parentStarts[1], class.parentStarts[1])
	test.equal(held.parentStops[2], class.parentStops[2])
end)
test.it("links a metatable index table to the annotated instance's class", function()
	local result = build(table.concat({
		"---@class M.Store\n",
		"---@field id integer\n",
		"local Methods = {}\n",
		"function Methods.get(self) return 1 end\n",
		"local MT = { __index = Methods }\n",
		"---@return M.Store\n",
		"local function new()\n",
		"\tlocal st ---@type M.Store\n",
		"\treturn setmetatable(st, MT)\n",
		"end\n"
	}, ""))
	local store
	for _, class in ipairs(result.classes) do if class.name == "M.Store" then store = class end end
	local methods
	for index, record in ipairs(result.tables) do if record.name == "Methods" then methods = index end end
	test.equal(assert(store).methodTable, assert(methods))
	local decoded = skeleton.decode(skeleton.encode(result))
	local decodedStore
	for _, class in ipairs(decoded.classes) do if class.name == "M.Store" then decodedStore = class end end
	test.equal(assert(decodedStore).methodTable, methods)
end)
test.it("attaches a type annotation only to the statement directly below it", function()
	local result = build(table.concat({
		"local obj = {}\n",
		"---@type table<string, string>\n",
		"local map = {}\n",
		"if false then\n",
		"\tobj.a = require(\"a\")\n",
		"\tobj.b = require(\"b\")\n",
		"end\n"
	}, ""))
	local tableRecord
	for _, record in ipairs(result.tables) do
		if record.name == "obj" then tableRecord = record end
	end
	tableRecord = assert(tableRecord)
	for index = 1, #tableRecord.writes do
		test.equal(tableRecord.writeTypes and tableRecord.writeTypes[index], nil)
	end
	local typed = build("local o = {}\no.x = 1 ---@type number\n---@type string\no.y = \"\"\n")
	local o
	for _, record in ipairs(typed.tables) do
		if record.name == "o" then o = record end
	end
	o = assert(o)
	for index = 1, #o.writes do
		if o.writes[index] == "x" then test.equal(assert(o.writeTypes)[index], "number") end
		if o.writes[index] == "y" then test.equal(assert(o.writeTypes)[index], "string") end
	end
end)
-- Each row: test name, source, expected module, path and field.
---@type string[][]
local importWriteCases = {
	{ "records a field write through a value imported by require", "local store = require(\"m\")\nlocal Methods = store.Methods\nMethods.union = function(a, b) return a end\n", "m", "Methods", "union" },
	{ "records a method declaration on a required table as an import write", "local Printer = require(\"printer\")\n---@param self P\nfunction Printer:writeExpression(i) return i end\n", "printer", "", "writeExpression" },
	{ "records a dot method declaration on a required table as an import write", "local Printer = require(\"printer\")\n---@param self P\nfunction Printer.writeExpression(i) return i end\n", "printer", "", "writeExpression" }
}
for _, case in ipairs(importWriteCases) do
	local name = assert(case[1])
	local source = assert(case[2])
	local module = assert(case[3])
	local path = assert(case[4])
	local field = assert(case[5])
	test.it(name, function()
		local result = build(source)
		test.equal(#result.importWrites, 1)
		local write = assert(result.importWrites[1])
		test.equal(write.module, module)
		test.equal(write.path, path)
		test.equal(write.field, field)
		local decoded = skeleton.decode(skeleton.encode(result))
		local packed = assert(decoded.importWrites[1])
		test.equal(packed.module, module)
		test.equal(packed.path, path)
		test.equal(packed.field, field)
	end)
end
test.it("records a constructor-local field write in its function's slice", function()
	local source = [[
---@class Box
local Box = {}
function Box.new(n)
	local made = setmetatable({}, Box)
	made.n = n
	return made
end
return Box
]]
	local value = build(source)
	local constructor
	for _, record in ipairs(value.functions) do
		if record.name == "Box.new" then constructor = record end
	end
	assert(constructor, "Box.new is a function record")
	test.equal(columns.fieldWriteCount(constructor), 1, "made.n is the constructor's one candidate")
	test.equal(value.strings[columns.fieldWriteName(constructor, 1)], "n")
	test.truthy(columns.fieldWriteBase(constructor, 1) ~= 0, "the base is an expression root")
	test.truthy(columns.fieldWriteValue(constructor, 1) ~= 0, "the value is an expression root")
	local at = assert(source:find("made.n = n", 1, true)) + 9
	local edited = source:sub(1, at - 1) .. "n + 1" .. source:sub(at + 1)
	local updated = skeleton.update(value, parser.new(edited):parse(), at, at, 4)
	test.truthy(deepEqual(updated, build(edited)), "the patched slice equals a full build")
	local decoded = skeleton.decode(skeleton.encode(updated))
	test.equal(columns.fieldWriteCount(assert(decoded.functions[constructor.index])), 1, "the slice round-trips")
end)
