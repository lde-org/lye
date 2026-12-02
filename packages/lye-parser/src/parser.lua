--[[
	The parser's class table: the state a parse holds, its constants and its entry points.

	The grammar and helper modules load this module, never the package entry point, so the
	require graph stays a DAG: `lye-parser` requires them and fills in the methods they export.
	The grammar calls a few of those methods through the instance — `parseBlock` is the one
	recursion that cannot be a module edge — so the slots are declared here and set by the entry
	point before the modules that use them load.
]]

local lexer = require("lye-lexer")
local ast = require("lye-parser.ast")
local newTable = require("table.new")

local KIND = ast.KIND
local FLAG = ast.FLAG

---@alias lye.parser.Qualifier "local"|"global"|"field"|"param"|"loop"|"label"

--- A problem reported about a file, whether the parser found it or a check over the parse did.
--- The parser's own reports carry the statement they belong to; a checker's carry a severity.
--- The scanner's problems fit this shape too: the fields beyond `message`, `start` and `stop`
--- are optional, so one list can hold both without inventing a class for each producer.
---@alias lye.parser.Problem { message: string, start: integer, stop: integer, statementStart: integer?, severity: integer?, code: string? }

---@class lye.parser.ResumeStats
---@field nodes integer nodes kept from the previous parse, 0 for a full parse
---@field tokens integer tokens kept from the previous scan, 0 for a full parse

---@class lye.parser.Frame
---@field start integer
---@field conditionIdx integer?
---@field scopeId integer the scope this frame opened, for a caller that reads it back

---@class lye.parser.Parser
---@field KIND table<string, integer> the ast kinds, as `lye.ast.KIND` names them
---@field MAX_DIAGNOSTICS integer how many problems are kept before the rest are dropped
---@field KEYWORD_LIST string[] the reserved words, in the order they are written
---@field KEYWORDS table<string, boolean> the same set, for lookup
---@field UNARY string[] the operators that take one operand
---@field BINARY string[][] those that take two, grouped by precedence
---@field BINARY_LEVEL table<string, integer> each operator's precedence level
---@field COMPOUND table<string, boolean> the assignments that also compute: `+=`, `..=`
---@field source string
---@field tokens lye.lexer.Tokens
---@field kinds ffi.array<ffi.int32_t>
---@field starts ffi.array<ffi.int32_t>
---@field stops ffi.array<ffi.int32_t>
---@field texts string[]
---@field columns ffi.array<ffi.int32_t> the tree's node columns, refreshed after a growth
---@field tokenCount integer
---@field index integer the current token index
---@field diagnostics lye.parser.Problem[]
---@field tree lye.Tree
---@field depth integer
---@field lastKind string?
---@field definition boolean? the file describes a library rather than an implementation
---@field statementStart integer? the byte the top-level statement now being parsed began at
---@field scopeStarts lye.parser.Frame[]
---@field lastDeclaration integer? the declaration the last `declare` made
---@field emit fun(self: lye.parser.Parser, kind: integer, start: integer, stop: integer, child1: integer?, child2: integer?, child3: integer?): integer
---@field adopt fun(self: lye.parser.Parser, parent: integer, children: integer[])
---@field report fun(self: lye.parser.Parser, token: integer, message: string)
---@field parseBlock fun(self: lye.parser.Parser): integer[]
---@field marksDefinition fun(source: string, tokens: lye.lexer.Tokens): boolean
---@field resumeAt fun(parsed: lye.Tree, offset: integer): lye.parser.Resume?
local Parser = {}
Parser.KIND = KIND
Parser.FLAG = FLAG
Parser.STR = ast.STR
Parser.ast = ast

Parser.__index = Parser

Parser.MAX_DIAGNOSTICS = 25

Parser.KEYWORD_LIST = {}
for word in string.gmatch("and break do else elseif end false for function if in local nil not or repeat return then true until while const continue", "%S+") do
	Parser.KEYWORD_LIST[#Parser.KEYWORD_LIST + 1] = word
end
table.sort(Parser.KEYWORD_LIST)

Parser.KEYWORDS = {}
for word in string.gmatch("and break do else elseif end false for function if in local nil not or repeat return then true until while const continue", "%S+") do
	Parser.KEYWORDS[word] = true
end

Parser.UNARY = { "-", "not", "#", "~", "!" }

Parser.BINARY = {
	{ "??" },
	{ "or", "||" },
	{ "and", "&&" },
	{ "<", ">", "<=", ">=", "~=", "==", "!=" },
	{ "|" },
	{ "~" },
	{ "&" },
	{ "<<", ">>", "~>>" },
	{ ".." },
	{ "+", "-" },
	{ "*", "/", "%" },
	{ "^" },
}

Parser.BINARY_LEVEL = {}
for level, group in ipairs(Parser.BINARY) do
	for _, symbol in ipairs(group) do
		Parser.BINARY_LEVEL[symbol] = level
	end
end

Parser.COMPOUND = {}
for _, symbol in ipairs({"+=", "-=", "*=", "/=", "%=", "^=", "..=", "|=", "&=", "~=", "<<=", ">>=", "~>>="}) do
	Parser.COMPOUND[symbol] = true
end

---@param source string
---@param resumeState lye.parser.Resume? a parse to carry on from, when the text before it is unchanged
---@param definition boolean? the source is a library definition
---@return lye.parser.Parser
function Parser.new(source, resumeState, definition)
	local tokenStream
	if resumeState then
		tokenStream = lexer.resume(source, resumeState.from, resumeState.tokens)
		-- A cut inside a literal has no token boundary to start from. The kept nodes and token
		-- indices belong to the old scan, so the parse starts over rather than build on tokens
		-- that no longer line up with the text.
		if not tokenStream then
			resumeState = nil
			tokenStream = lexer.tokenize(source)
		end
	else
		tokenStream = lexer.tokenize(source)
	end
	-- The token arrays are read through plain Lua tables from here: the interpreter reads a table
	-- slot several times faster than an FFI array element, and the grammar reads a token's kind and
	-- span many times. The scanner's FFI arrays stay in the token stream the tree carries, so every
	-- other reader is unchanged.
	local count = tokenStream.count
	local ffiKinds, ffiStarts, ffiStops = tokenStream.kinds, tokenStream.starts, tokenStream.stops
	local kinds = newTable(count, 0)
	local starts = newTable(count, 0)
	local stops = newTable(count, 0)
	for index = 1, count do
		kinds[index] = ffiKinds[index]
		starts[index] = ffiStarts[index]
		stops[index] = ffiStops[index]
	end
	-- The scanner's problems are copied rather than appended to, so the parse's diagnostics and
	-- `tokens.problems` stay separate lists: a resumed parse reports its own after the carried
	-- ones, and a reader of the token list sees exactly what the scanner found.
	local diagnostics = {}
	local problems = tokenStream.problems
	for index = 1, #problems do diagnostics[index] = problems[index] end
	local tree = ast.new(source, tokenStream, diagnostics)
	local self = setmetatable({
		source = source,
		tokens = tokenStream,
		kinds = kinds,
		starts = starts,
		stops = stops,
		texts = tokenStream.texts,
		columns = tree.columns,
		tokenCount = tokenStream.count,
		index = 1,
		-- A literal the scanner could not finish is a syntax error like any other, and the
		-- tokens the scan recovered from are what the tree is built on.
		diagnostics = diagnostics,
		tree = tree,
		depth = 0,
		scopeStarts = {},
		lastDeclaration = nil,
		lastKind = nil,
		-- How much of this parse was taken from a previous one, which the caller reports. A
		-- full parse keeps nothing.
		resumeStats = tree.resumeStats,
		-- A definition file may write its types inline. A `.d.lua` name says so, and a `---@meta`
		-- marker says it for any name.
		definition = definition == true or Parser.marksDefinition(source, tokenStream),
	}, Parser)
	if not resumeState then return self end

	-- The kept rows are copied, not shared: the previous tree is still the previous text, which
	-- is what lets an editor hold both while it compares them.
	tree:copyPrefix(resumeState)
	self.columns = tree.columns
	self.index = resumeState.tokenIndex
	tree.resumeStats.nodes = resumeState.nodeCount
	tree.resumeStats.tokens = resumeState.tokenIndex - 1
	-- The scanner's problems (kept by `lexer.resume` when they lie before the resume point, and
	-- found again after it) come first, in source order, then the parser's own. The problems the
	-- previous parse found before the resume point are stable text, so they are carried rather
	-- than dropped or duplicated by a second walk over the kept statements.
	--
	-- The capped list is a budget, not a filter: a cold parse seeds the scanner's findings first
	-- and then reports while there is room, and the previous parse kept the first reports its own
	-- budget allowed. So only the first carried reports that the new scan leaves room for are
	-- ones a cold parse of this text would still hold; carrying the rest leaves the resumed list
	-- with findings the cold list dropped. An edit that turns one unterminated literal into many
	-- scanner findings moves the budget under the kept prefix, and `resumeAt` guarantees the
	-- previous list is whole, so the kept reports are exactly that prefix.
	local carried = resumeState.diagnostics or {}
	local room = Parser.MAX_DIAGNOSTICS - #problems
	if room > #carried then room = #carried end
	for index = 1, room do diagnostics[#diagnostics + 1] = carried[index] end
	return self
end

---@return lye.Tree
---@param self lye.parser.Parser
function Parser:parse()
	self:parseBlock()

	local last = self.index
	if self.kinds[last] ~= lexer.KIND.eof then
		self:report(last, string.format("unexpected '%s'", self.texts[last]))
	end

	local tree = self.tree
	local eof = self.tokenCount
	-- The chunk's children are the statements, which are the nodes still without a parent. The
	-- same walk leaves each node under its kind in `finish`, so a pass that only wants the calls
	-- or the index reads walks those and not every node in the document.
	local topLevel = newTable(tree:nodeCount(), 0)
	local columns = self.columns
	local stride = ast.STRIDE
	local parentColumn, kindColumn = ast.COLUMN.parent, ast.COLUMN.kind
	for id = 1, tree:nodeCount() do
		local base = id * stride
		if columns[base + parentColumn] == 0 and columns[base + kindColumn] ~= KIND.chunk then
			topLevel[#topLevel + 1] = id
		end
	end
	local chunkIdx = self:emit(KIND.chunk, 1, self.stops[eof])
	-- The chunk is emitted last, so its statements are adopted afterwards rather than appended
	-- as they were parsed. Adopting walks them rather than unpacking them: `unpack` gives up past
	-- a few thousand values, and a generated file can have that many statements.
	self:adopt(chunkIdx, topLevel)
	tree.rootId = chunkIdx
	tree:finish()
	return tree
end

return Parser
