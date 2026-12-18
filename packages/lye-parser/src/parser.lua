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
local clearTable = require("table.clear")
local bit = require("bit")

local KIND = ast.KIND
local FLAG = ast.FLAG

---@alias lye.parser.Qualifier "local"|"global"|"field"|"param"|"loop"|"label"

--- A problem reported about a file, whether the parser found it or a check over the parse did.
--- The parser's own reports carry the statement they belong to; a checker's carry a severity.
--- The scanner's problems fit this shape too: the fields beyond `message`, `start` and `stop`
--- are optional, so one list can hold both without inventing a class for each producer.
---@alias lye.parser.Problem { message: string, start: integer, stop: integer, statementStart: integer?, severity: integer?, code: string?, notes: { kind: string, text: string }[]?, data: table<string, unknown>? }

---@class lye.parser.ResumeStats
---@field nodes integer nodes kept from the previous parse, 0 for a full parse
---@field tokens integer tokens kept from the previous scan, 0 for a full parse

---@class lye.parser.Frame
---@field start integer
---@field conditionIdx integer?
---@field scopeId integer the scope this frame opened, for a caller that reads it back
---@field bindCount integer how many name activations were open when the scope began

---@class lye.parser.Scratch
---@field kinds integer[]
---@field starts integer[]
---@field stops integer[]
---@field marks integer[]
---@field scopeStarts lye.parser.Frame[]
---@field names table<integer, integer>
---@field boundNames integer[]
---@field boundPrevious integer[]
---@field functionHeads integer[]
---@field functionTails integer[]
---@field declarationLinks integer[]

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
---@field marks table<integer, integer> where each token's own index resolves past comments, and the previous content token above `tokenCount`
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
---@field names table<integer, integer> the declaration each interned name visible now resolves to
---@field boundNames integer[] interned names made visible, in the order they were activated
---@field boundPrevious integer[] the declaration each activation shadowed, 0 for none
---@field boundCount integer how many activations the open scopes hold
---@field functionDepth integer how many function bodies are open
---@field functionHeads integer[] the first declaration each open function owns, 0 when none
---@field functionTails integer[] the last declaration each open function owns, 0 when none
---@field declarationLinks integer[] the next declaration in its function's chain, 0 at the end
---@field lastDeclaration integer? the declaration the last `declare` made
---@field emit fun(self: lye.parser.Parser, kind: integer, start: integer, stop: integer, child1: integer?, child2: integer?, child3: integer?): lye.NodeId
---@field adopt fun(self: lye.parser.Parser, parent: integer, children: integer[])
---@field report fun(self: lye.parser.Parser, token: integer, message: string)
---@field parseBlock fun(self: lye.parser.Parser): integer[]
---@field marksDefinition fun(source: string, tokens: lye.lexer.Tokens): boolean
---@field resumeAt fun(parsed: lye.Tree, offset: integer): lye.parser.Resume?
---@field spliceDelta integer? bytes this text added over the previous one, when a resume can splice
---@field spliceMarkIndex integer the first pool mark of the previous parse at or after the cut
---@field resumeStats lye.parser.ResumeStats
---@field resumeState lye.parser.Resume?
---@field scratch lye.parser.Scratch? borrowed full-parse scratch tables, nil for a resume parse
---@field trySpliceSuffix fun(self: lye.parser.Parser): boolean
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

--- Restore the chunk-scope names a resumed parse kept. `resumeAt` snapshots the chunk-scope
--- bindings as parallel arrays at the cut, in source order, so a later declaration of the same
--- name wins exactly as it did before the cut. Only depth-0 locals are in the snapshot, which is
--- all a chunk scope can hold now that global declarations are not activated.
---@param self lye.parser.Parser
---@param resumeState lye.parser.Resume
local function restoreNames(self, resumeState)
	local nameIds, decls = resumeState.nameIds, resumeState.decls
	local names = self.names
	for index = 1, #nameIds do
		names[nameIds[index]] = decls[index]
	end
end

--- The comment-skip lookup for a resumed parse. Only the kept boundary and the re-read suffix
--- can be asked about, so only that window is filled — a couple of hundred rows where a full
--- parse fills two per token. A lookup below the window still answers: a recovery walk may step
--- back over kept text, and the scanner's rows for it are in the same stream, so one row is
--- filled on demand.
---@param tokenStream lye.lexer.Tokens
---@param first integer the first re-read token
---@return integer[]
local function resumedMarks(tokenStream, first)
	local count = tokenStream.count
	local kinds = tokenStream.kinds
	local from = first - 1
	if from < 1 then from = 1 end
	local marks = newTable(2 * (count - from) + 4, 0)
	local found = count
	for index = count, from, -1 do
		if kinds[index] ~= lexer.KIND.comment then found = index end
		marks[index] = found
	end
	found = 0
	for index = from, count do
		if kinds[index] ~= lexer.KIND.comment then found = index end
		marks[count + 1 + index] = found
	end
	return setmetatable(marks, {
		---@param self integer[]
		---@param index integer
		---@return integer
		__index = function(self, index)
			local value
			if index <= count then
				value = index
				while value <= count and kinds[value] == lexer.KIND.comment do value = value + 1 end
				if value > count then value = count end
			else
				value = index - count - 1
				while value >= 1 and kinds[value] == lexer.KIND.comment do value = value - 1 end
				if value < 0 then value = 0 end
			end
			self[index] = value
			return value
		end,
	})
end

--- A full parse borrows its token lookup tables and scratch maps from this pool; the parse
--- overwrites them for its own token count and returns them when the tree is finished. Resume
--- parses keep the scanner's arrays directly and use fresh scratch maps; they are rare and their
--- tables outlive part of the previous parse through `resumeState`.
---@type lye.parser.Scratch[]
local parserScratchPool = {}

---@param count integer
---@return lye.parser.Scratch
local function newParserScratch(count)
	---@type lye.parser.Scratch
	local scratch = {
		kinds = newTable(count, 0),
		starts = newTable(count, 0),
		stops = newTable(count, 0),
		marks = newTable(2 * count + 2, 0),
		scopeStarts = {}, names = {}, boundNames = {}, boundPrevious = {},
		functionHeads = {}, functionTails = {}, declarationLinks = {},
	}
	return scratch
end

---@param count integer
---@return lye.parser.Scratch
local function borrowParserScratch(count)
	local slot = #parserScratchPool
	local held = slot > 0 and parserScratchPool[slot] or nil
	if held == nil then return newParserScratch(count) end
	parserScratchPool[slot] = nil
	clearTable(held.kinds)
	clearTable(held.starts)
	clearTable(held.stops)
	clearTable(held.marks)
	clearTable(held.scopeStarts)
	clearTable(held.names)
	clearTable(held.boundNames)
	clearTable(held.boundPrevious)
	clearTable(held.functionHeads)
	clearTable(held.functionTails)
	clearTable(held.declarationLinks)
	return held
end

---@param scratch lye.parser.Scratch
---@return nil
local function releaseParserScratch(scratch)
	parserScratchPool[#parserScratchPool + 1] = scratch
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
	local kinds, starts, stops, marks
	local scratch
	if resumeState then
		-- The kept tokens are read through the scanner's own arrays: the prefix is already in
		-- them, and copying it into Lua tables was half of what a resumed parse cost. The
		-- grammar indexes either kind the same way, so only a full parse pays for the copy.
		kinds, starts, stops = ffiKinds, ffiStarts, ffiStops
		marks = resumedMarks(tokenStream, resumeState.tokenIndex)
	else
		scratch = borrowParserScratch(count)
		kinds, starts, stops, marks = scratch.kinds, scratch.starts, scratch.stops, scratch.marks
		for index = 1, count do
			kinds[index] = ffiKinds[index]
			starts[index] = ffiStarts[index]
			stops[index] = ffiStops[index]
		end
		-- Comments carry annotations, which other readers want, but no syntax. Skipping them where
		-- the grammar asks about a token is a loop, and a loop entered from a traced statement ends
		-- that trace ("leaving loop in root trace") — a file whose declarations carry doc comments,
		-- which is most real code, then never keeps a trace over one. Both directions are precomputed
		-- once instead: `marks[index]` is the token at or after `index` that is not a comment, and
		-- `marks[count + 1 + index]` is the last non-comment token at or before it, which the span
		-- readers ask for. The lookup is one array read where the loop was.
		local found = count
		for index = count, 1, -1 do
			if kinds[index] ~= lexer.KIND.comment then found = index end
			marks[index] = found
		end
		found = 0
		for index = 1, count do
			if kinds[index] ~= lexer.KIND.comment then found = index end
			marks[count + 1 + index] = found
		end
	end
	-- The scanner's problems are copied rather than appended to, so the parse's diagnostics and
	-- `tokens.problems` stay separate lists: a resumed parse reports its own after the carried
	-- ones, and a reader of the token list sees exactly what the scanner found.
	local diagnostics = {}
	local problems = tokenStream.problems
	for index = 1, #problems do diagnostics[index] = problems[index] end
	-- A resumed parse already knows how many rows it keeps: the kept prefix is copied over the
	-- fresh arena, so the capacity only has to hold it plus what the re-read text can add.
	local tree
	if resumeState then
		local suffix = count - resumeState.tokenIndex + 1
		tree = ast.new(source, tokenStream, diagnostics, resumeState.nodeCount + suffix + 64)
	else
		tree = ast.new(source, tokenStream, diagnostics)
	end
	local self = setmetatable({
		source = source,
		tokens = tokenStream,
		kinds = kinds,
		starts = starts,
		stops = stops,
		texts = tokenStream.texts,
		marks = marks,
		columns = tree.columns,
		tokenCount = tokenStream.count,
		index = 1,
		-- A literal the scanner could not finish is a syntax error like any other, and the
		-- tokens the scan recovered from are what the tree is built on.
		diagnostics = diagnostics,
		tree = tree,
		depth = 0,
		scratch = scratch,
		scopeStarts = scratch and scratch.scopeStarts or {},
		names = scratch and scratch.names or {},
		boundNames = scratch and scratch.boundNames or {},
		boundPrevious = scratch and scratch.boundPrevious or {},
		boundCount = 0,
		functionDepth = 0,
		functionHeads = scratch and scratch.functionHeads or {},
		functionTails = scratch and scratch.functionTails or {},
		declarationLinks = scratch and scratch.declarationLinks or {},
		lastDeclaration = nil,
		lastKind = nil,
		-- How much of this parse was taken from a previous one, which the caller reports. A
		-- full parse keeps nothing.
		resumeStats = tree.resumeStats,
		resumeState = resumeState,
		-- A definition file may write its types inline. A `.d.lua` name says so, and a `---@meta`
		-- marker says it for any name.
		definition = definition == true or Parser.marksDefinition(source, tokenStream),
	}, Parser)
	if not resumeState then return self end

	-- The kept rows are copied, not shared: the previous tree is still the previous text, which
	-- is what lets an editor hold both while it compares them.
	tree:copyPrefix(resumeState)
	restoreNames(self, resumeState)
	self.columns = tree.columns
	self.index = resumeState.tokenIndex
	tree.resumeStats.nodes = resumeState.nodeCount
	tree.resumeStats.tokens = resumeState.tokenIndex - 1
	-- A splice maps the new text after the edit back to the old text by one byte and one token
	-- delta, because a keystroke is one replacement. The first old statement boundary that can
	-- match is found by walking the old marks from the cut, not by searching per statement.
	self.spliceDelta = #source - #resumeState.tree.source
	local oldMarks = resumeState.tree.poolMarks
	local low, high = 1, resumeState.tree.markCount
	while low <= high do
		local middle = math.floor((low + high) / 2)
		if oldMarks[middle].start < resumeState.from then low = middle + 1 else high = middle - 1 end
	end
	self.spliceMarkIndex = low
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

--- Try to carry the rest of the previous parse once this one reaches a top-level statement
--- boundary where the suffix is unchanged. The copy is only as wide as the statement boundary:
--- the suffix bytes and tokens must match, every pool count at the boundary must match, and the
--- old suffix must hold no parser problem, because a problem is not derivable from the rows.
---@param self lye.parser.Parser
---@return boolean whether the suffix was carried, leaving the parse at the end of the text
function Parser:trySpliceSuffix()
	local state = self.resumeState
	if state == nil then return false end
	-- Comments carry no statement syntax; the statement loop reads the token after them.
	local index = self.marks[self.index] --[[@as integer ]]
	if index ~= self.index then self.index = index end
	if index >= self.tokenCount then return false end
	local newStart = assert(self.starts[index])
	-- A boundary at or before the first changed byte has the change in its suffix, so it can
	-- never match; skipping those statements is the common case for an edit late in a file.
	if newStart <= state.from then return false end
	local delta = assert(self.spliceDelta)
	local old = state.tree
	local oldStart = newStart - delta
	if oldStart < state.from then return false end
	local marks = old.poolMarks
	local markCount = old.markCount
	local markIndex = self.spliceMarkIndex
	while markIndex <= markCount and marks[markIndex].start < oldStart do
		markIndex = markIndex + 1
	end
	self.spliceMarkIndex = markIndex
	if markIndex > markCount then return false end
	local mark = marks[markIndex]
	if mark.start ~= oldStart then return false end
	local newText, oldText = self.source, old.source
	local window = #oldText - oldStart + 1
	if window > 32 then window = 32 end
	for offset = 0, window - 1 do
		if newText:byte(newStart + offset) ~= oldText:byte(oldStart + offset) then return false end
	end
	-- The grammar sees the same remaining text, so the whole suffix must be equal, not a prefix.
	if newText:sub(newStart) ~= oldText:sub(oldStart) then return false end
	-- Map the boundary to the old token stream, then check the tokens the grammar would read are
	-- the same ones. The byte check makes this an assertion more than a filter, and a scanner
	-- that carried different state across the edit would fail it.
	local oldTokens = state.tokens
	local low, high = 1, oldTokens.count
	local oldToken = 0
	local oldStarts = oldTokens.starts
	while low <= high do
		local middle = math.floor((low + high) / 2)
		local at = oldStarts[middle]
		if at == oldStart then oldToken = middle; break end
		if at < oldStart then low = middle + 1 else high = middle - 1 end
	end
	if oldToken == 0 then return false end
	local kinds, texts = self.kinds, self.texts
	local oldKinds, oldTexts = oldTokens.kinds, oldTokens.texts
	local compared = self.tokenCount - index + 1
	if compared > 16 then compared = 16 end
	if oldTokens.count - oldToken + 1 < compared then compared = oldTokens.count - oldToken + 1 end
	for step = 0, compared - 1 do
		if kinds[index + step] ~= oldKinds[oldToken + step] then return false end
		if texts[index + step] ~= oldTexts[oldToken + step] then return false end
	end
	-- A parser problem in the old suffix would be lost by carrying its rows instead of reading
	-- the text; only a suffix that produced none is safe to skip.
	local diagnostics = old.diagnostics
	for problemIndex = 1, #diagnostics do
		if diagnostics[problemIndex].start >= oldStart then return false end
	end
	-- The statement at the boundary is copied whole. Its subtree is a contiguous id range ending
	-- at the statement's root, so the first id is found by walking down while the starts stay at
	-- or above the statement's first byte; the node before it is the boundary. (The statement
	-- index is source-ordered across every nesting level, so the entry before it is often one of
	-- its own descendants, not the previous sibling.)
	local statements = old.statements
	low, high = 1, old.statementTotal
	local statementId = 0
	while low <= high do
		local middle = math.floor((low + high) / 2)
		local statement = statements[middle]
		local at = old:start(statement)
		if at == oldStart then statementId = statement; break end
		if at < oldStart then low = middle + 1 else high = middle - 1 end
	end
	if statementId == 0 then return false end
	local first = statementId
	while first > 1 and old:start(first - 1) >= oldStart do first = first - 1 end
	local boundary = first - 1
	-- Copying and remapping a short suffix costs more than reading it; only carry one large
	-- enough to pay for itself.
	if old.count - boundary < 256 then return false end
	local tree = self.tree
	if tree.count ~= boundary
		or tree.sliceCount ~= mark.slices or tree.idCount ~= mark.ids
		or tree.spanCount ~= mark.spans or tree.inlineCount ~= mark.inlines
		or tree.elseIfTotal ~= mark.elseIfs or tree.fieldTotal ~= mark.fields
		or tree.mapTotal ~= mark.maps or tree.declTotal ~= mark.declarations
		or tree.scopeTotal ~= mark.scopes then
		return false
	end
	tree:spliceSuffix(old, state.chunkIndex, markIndex, boundary, delta,
		self.tokenCount - oldTokens.count, self.names, mark.declarations, nil, nil, nil)
	self.columns = tree.columns
	self.index = self.tokenCount
	return true
end

---@return lye.Tree
---@param self lye.parser.Parser
function Parser:parse()
	self:parseBlock()

	local last = self.index
	if self.kinds[last] ~= lexer.KIND.eof then
		self:report(last, "unexpected `" .. (self.texts[last] or "?") .. "`")
	end

	local tree = self.tree
	local eof = self.tokenCount
	-- The chunk's children are the statements, which are the nodes still without a parent. The
	-- same walk leaves each node under its kind in `finish`, so a pass that only wants the calls
	-- or the index reads walks those and not every node in the document.
	local topLevel = newTable(tree:nodeCount(), 0)
	local columns = self.columns
	local stride = ast.STRIDE
	local parentColumn, kindColumn, flagsColumn = ast.COLUMN.parent, ast.COLUMN.kind,
		ast.COLUMN.flags
	local resumeState = self.resumeState
	if resumeState then
		local old = resumeState.tree
		local oldChunk = resumeState.chunkIndex
		local oldCount = old:childCount(oldChunk)
		for index = 1, oldCount do
			local child = old:childAt(oldChunk, index)
			if child <= resumeState.nodeCount then topLevel[#topLevel + 1] = child end
		end
	end
	local first = resumeState and (resumeState.nodeCount + 1) or 1
	for id = first, tree:nodeCount() do
		local base = id * stride
		if columns[base + parentColumn] == 0 and columns[base + kindColumn] ~= KIND.chunk
			and bit.band(columns[base + flagsColumn], FLAG.DISCARDED) == 0 then
			topLevel[#topLevel + 1] = id
		end
	end
	local chunkIdx = self:emit(KIND.chunk, 1, self.stops[eof])
	-- The chunk is emitted last, so its statements are adopted afterwards rather than appended
	-- as they were parsed. Adopting walks them rather than unpacking them: `unpack` gives up past
	-- a few thousand values, and a generated file can have that many statements.
	self:adopt(chunkIdx, topLevel)
	tree.rootId = chunkIdx
	tree.definition = self.definition == true
	-- Parser problems are appended after the tree is made, so the recovery flag is set here.
	tree.syntaxRecovered = #self.diagnostics > 0
	tree:finish()
	if self.scratch ~= nil then
		releaseParserScratch(self.scratch)
		self.scratch = nil
	end
	return tree
end

return Parser
