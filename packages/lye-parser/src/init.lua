--[[
	Recursive descent parser for LuaJIT and its 3.0 backports. `Parser.new(source):parse()`
	lexes and parses once and returns a `lye.Tree`: tokens, the node arena, declarations,
	scopes and diagnostics together.

	The grammar writes integer node ids into the tree; see `lye-parser.ast` for the arena and
	the handle API.

	Tokens are identified by their index in the lexer's arrays, not by a cdata struct. Reading
	`arena[index]` in the interpreter makes a struct reference for every access, and the parser
	reads a token several times: the flat kind/start/stop arrays cost one load and no object.

	This module is the package entry point and nothing else: it requires the class table and the
	modules that define the parser's methods, then joins those tables onto the class. No module
	requires this one, so the require graph is a DAG. The cursor helpers are in
	`lye-parser.tokens`, emission and records in `lye-parser.build`, resumability in
	`lye-parser.resume`, and the grammar in `expressions`, `prefix`, `functions`, `statements`
	and `declarations`.
]]

local Parser = require("lye-parser.parser")
local tokens = require("lye-parser.tokens")
local build = require("lye-parser.build")
local resume = require("lye-parser.resume")
local expressions = require("lye-parser.expressions")
local statements = require("lye-parser.statements")
local declarations = require("lye-parser.declarations")

for name, helper in pairs(tokens) do Parser[name] = helper end
for name, helper in pairs(build) do Parser[name] = helper end
for name, helper in pairs(expressions) do Parser[name] = helper end
for name, helper in pairs(statements) do Parser[name] = helper end
for name, helper in pairs(declarations) do Parser[name] = helper end

Parser.resumeAt = resume.resumeAt
Parser.marksDefinition = resume.marksDefinition

--- The grammar is mutually recursive: a trace rooted in one of its loops enters the next
--- construct's loop and aborts with "inner loop in root trace" or runs past the recorder's
--- limit, and LuaJIT then spends the cold parse compiling traces it throws away. Measured on
--- the packages' own sources, leaving recording on made a cold parse about four times slower
--- than interpreting the recursive functions while the leaf helpers — node emission, token
--- access, slices, scopes, the scanner — still compile. The list is every function on the
--- recursion cycle; the helpers deliberately stay off it.
local jit = require("jit")
local RECURSIVE = {
	"parsePrefix", "parseArguments", "parseTable", "parseFunctionBody", "skipInlineType",
	"skipGenerics", "parsePrimary", "parseUnary", "parseBinary", "parseIf", "parseDoBlock",
	"parseWhile", "parseRepeat", "parseFor", "parseFunctionName", "parseFunctionStatement",
	"parseLocal", "parseConst", "parseReturn", "parseExpressionStatement", "parseStatement",
	"parseBlock", "parseExpression",
}
for index = 1, #RECURSIVE do
	jit.off(Parser[RECURSIVE[index]], true)
end

return Parser
