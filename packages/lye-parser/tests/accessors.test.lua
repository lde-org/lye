require("lye-lexer.testing.setup")
local test = require("lde-test")
local ast = require("lye-parser.ast")
local text = require("lye-parser.text")
local Parser = require("lye-parser")
local KIND = ast.KIND
test.it("exposes AST accessors and unescapes numeric escapes", function()
	local tree = Parser.new("local a, b = 1, 2\nif a then return b elseif b then return a else return nil end\nlocal f = function() return a + b end\nreturn a ? b : nil, -a, #b, f\n"):parse()
	local localNode
	for i = 1, tree:kindCount(KIND.localName) do localNode = tree:kindAt(KIND.localName, i) end
	local declId = assert(localNode)
	test.truthy(tree:declarationCountAt(declId) >= 1)
	test.equal(tree:declarationCountAt(tree:root()), -1)
	local ifNode, binary, ternary, unary, fn
	for i = 1, tree:kindCount(KIND["if"]) do ifNode = tree:kindAt(KIND["if"], i) end
	for i = 1, tree:kindCount(KIND.binary) do binary = tree:kindAt(KIND.binary, i) end
	for i = 1, tree:kindCount(KIND.ternary) do ternary = tree:kindAt(KIND.ternary, i) end
	for i = 1, tree:kindCount(KIND.unary) do unary = tree:kindAt(KIND.unary, i) end
	for i = 1, tree:kindCount(KIND["function"]) do fn = tree:kindAt(KIND["function"], i) end
	test.truthy(tree:condition(assert(ifNode)) ~= nil)
	test.truthy(tree:left(assert(binary)) ~= nil and tree:right(assert(binary)) ~= nil)
	test.truthy(tree:left(assert(ternary)) ~= nil and tree:right(assert(ternary)) ~= nil)
	test.truthy(tree:alternative(assert(ternary)) ~= nil)
	test.truthy(tree:operand(assert(unary)) ~= nil)
	test.equal(tree:group(assert(binary)), nil)
	local prefix
	for i = 1, tree:kindCount(KIND.prefix) do prefix = tree:kindAt(KIND.prefix, i) end
	if prefix then test.truthy(tree:group(prefix) == nil or tree:group(prefix) >= 0) end
	test.equal(tree:functionBase(assert(fn)), nil)
	test.equal(tree:statementCount() >= 1, true)
	test.truthy(tree:statementAt(1) ~= 0)
	local decl = tree:declarationAt(1)
	test.truthy(decl:functionNode() >= 0)
	test.equal(type(decl:isFunction()), "boolean")
	local parts = { "if a then return 1" }
	for i = 1, 80 do parts[#parts + 1] = "elseif a == " .. i .. " then return " .. i end
	parts[#parts + 1] = "end"
	local big = Parser.new(table.concat(parts, " ")):parse()
	test.truthy(big:kindCount(KIND["if"]) > 0)
	test.equal(text('"\\65\\066"'), "AB")
	test.equal(text('"\\255"'), "\255")
end)
return true
