--[[
	Where a parse can carry on from, and whether a source is a definition file.

	Both are questions about a whole tree rather than about the token being read, which is why
	they live apart from the grammar and the cursor helpers.
]]

local Parser = require("lye-parser.parser")
local ast = require("lye-parser.ast")
local lexer = require("lye-lexer")

local T = lexer.KIND
local MAX_DIAGNOSTICS = Parser.MAX_DIAGNOSTICS
local QUALIFIER = ast.QUALIFIER

--- What a resumed parse is handed. The tree is the previous parse, which stays valid: the new
--- parse copies the rows it keeps instead of writing into them.
---@class lye.parser.Resume
---@field kind string what was kept: "statement", a run of top-level statements
---@field from integer the byte a statement starts at, where scanning resumes
---@field tokenIndex integer the token that statement starts with
---@field nodeCount integer how many nodes were emitted before it
---@field idCount integer list elements the kept prefix allocated
---@field sliceCount integer slices the kept prefix allocated
---@field spanCount integer body spans the kept prefix allocated
---@field inlineCount integer inline types the kept prefix allocated
---@field elseIfCount integer else-if records the kept prefix allocated
---@field fieldCount integer table field records the kept prefix allocated
---@field mapCount integer table map records the kept prefix allocated
---@field stringCount integer interned strings the kept prefix reached
---@field chunkIndex integer the chunk node of the parse being continued
---@field tokens lye.lexer.Tokens
---@field tree lye.Tree the previous parse
---@field declarationCount integer how many declarations lie wholly before the cut
---@field nameIds integer[] the chunk-scope names visible at the cut, in declaration order
---@field decls integer[] the declaration each name in `nameIds` resolves to, at the same index
---@field scopeCount integer how many scopes lie wholly before the cut
---@field diagnostics lye.parser.Problem[] the parser's problems wholly before the resume point

local resume = {}

--- Whether a source marks itself a definition file. `---@meta` says the file describes a library
--- rather than running, and such a file writes its types where a reader sees them:
--- `function f(n: number)`, `function f<T: number>(x: T): string`.
---@param source string
---@param tokens lye.lexer.Tokens
---@return boolean
function resume.marksDefinition(source, tokens)
	-- A plain search first: nearly every file has no marker. A hit is then resolved to the token
	-- that holds it and only that comment's text is read — the marker a file of five thousand
	-- lines writes once does not need every token's text matched against a pattern.
	local starts, kinds, texts = tokens.starts, tokens.kinds, tokens.texts
	local from = 1
	while true do
		local offset = source:find("@meta", from, true)
		if not offset then return false end
		local low, high, found = 1, tokens.count, nil
		while low <= high do
			local middle = math.floor((low + high) / 2)
			if starts[middle] <= offset then
				found = middle
				low = middle + 1
			else
				high = middle - 1
			end
		end
		if found then
			local foundText = texts[found ] --[[@as string ]]
			if kinds[found] == T.comment and offset <= tokens.stops[found]
				and foundText:match("^%-%-%-?%s*@meta%f[%A]") then
				return true
			end
		end
		from = offset + 5
	end
end

--- Where a parse could carry on from if `offset` changed, or nil when nothing is gained.
--- A top-level statement is the unit: statements share no state, so the ones before the change can
--- be kept whole. Their node count is found by span, because emission follows the source.
---@param parsed lye.Tree
---@param offset integer the byte the change starts at
---@return lye.parser.Resume?
function resume.resumeAt(parsed, offset)
	local tree = parsed
	local chunk = tree:root()
	local childCount = tree:childCount(chunk)
	if childCount < 0 then return nil end

	-- The last statement that begins before the change, which is the one holding it. It has to
	-- begin strictly before, not merely end after: an edit in the comments above a statement is
	-- inside the text the scan would otherwise keep, and text inserted exactly at a statement's
	-- first byte can still be read as a continuation of the statement before it — a trailing `,`
	-- belongs to the `local` above it, and `+ 2` on the next line continues the value. Starting
	-- one statement earlier leaves that continuation in the re-read text, where a full parse would
	-- have read it.
	-- A nested statement is met part-way through the block holding it and that state is gone, and
	-- the chunk's children are not all statements, so the depth is what says which are.
	---@type integer?
	local first
	for index = 1, childCount do
		local id = tree:childAt(chunk, index)
		if tree:depth(id) == 0 and tree:start(id) < offset then first = id end
	end
	if not first then return nil end
	local firstStart = tree:start(first)

	-- A problem at or after the cut can still belong to the statement before it: an argument list
	-- left open above goes on reading the tokens of the next statement, and reports its missing
	-- `)` on the first one it cannot use — the token the cut starts at. A parse beginning there
	-- has no list open, so it reports nothing and the tree would lose a problem the whole text
	-- has. The cut is only a boundary the previous parse saw if every problem from it on was
	-- reported by a statement it starts inside, which the owner recorded on each problem says.
	-- Where one was not, the cut moves back to that statement: read again whole, it finds the same
	-- problem again on the same text.
	local rewound = true
	while rewound do
		rewound = false
		for index = 1, #parsed.diagnostics do
			local diagnostic = parsed.diagnostics[index]
			local owner = diagnostic.statementStart
			if owner and owner < firstStart and diagnostic.start >= firstStart then
				-- The statement that began at `owner` is the cut. A statement that only recovered
				-- emits no node of its own, and there is no boundary to trust there: the parse is
				-- redone whole instead.
				---@type integer?
				local target
				for child = 1, childCount do
					local id = tree:childAt(chunk, child)
					if tree:depth(id) == 0 and tree:start(id) == owner then
						target = id
						break
					end
				end
				if not target then return nil end
				first, firstStart = target, owner
				rewound = true
				break
			end
		end
	end

	local nodeCount = tree:nodeCount()
	local columns = tree.columns
	local stopColumn = ast.COLUMN.stop
	local stride = ast.STRIDE
	local keep = 0
	while keep < nodeCount and columns[(keep + 1) * stride + stopColumn] < firstStart do keep += 1 end
	if keep == 0 then return nil end

	-- The pools are appended in source order, so the sizes at the cut are what the kept text
	-- allocated. A tree without a mark there cannot say, and copying a finished parse's sizes
	-- would copy the re-read text's own entries a second time.
	local mark = tree:poolMarkAt(firstStart)
	if not mark then return nil end

	-- A capped list cannot be carried. `report` stops once the cap is reached, so a problem the
	-- previous parse found before the cut may simply be absent with nothing saying so, and a cold
	-- parse of the new text can have a larger budget — fewer scanner findings — and hold it again.
	-- The resumed parse cannot walk the kept text to find it, so the parse is redone whole. An
	-- uncapped list holds every problem the previous parse found, which is what makes its prefix
	-- the same prefix a cold parse reports.
	if #parsed.diagnostics >= MAX_DIAGNOSTICS then return nil end

	-- A problem wholly before the change is text that did not move, so the resumed parse keeps it
	-- rather than reporting it twice or losing it. One reaching the change could be about text
	-- that is being re-read, and nothing says the same problem would come out of the new parse, so
	-- there is no safe way to keep it: the whole parse is redone instead.
	local problems = parsed.tokens.problems or {}
	local carried = {}
	for index = 1, #parsed.diagnostics do
		local diagnostic = parsed.diagnostics[index]
		if diagnostic.start < firstStart then
			if diagnostic.stop >= firstStart then return nil end
			-- The scanner's problems are already carried by `lexer.resume`.
			if index > #problems then carried[#carried + 1] = diagnostic end
		end
	end

	local tokenStarts = parsed.tokens.starts
	local tokenStops = parsed.tokens.stops
	local found, low, high = nil, 1, parsed.tokens.count
	while low <= high do
		local mid = math.floor((low + high) / 2)
		if tokenStarts[mid] >= firstStart then
			found = mid
			high = mid - 1
		else
			low = mid + 1
		end
	end
	if not found or tokenStarts[found] ~= firstStart then return nil end
	-- The cut is a token boundary only when the token before it ends before it. A kept token that
	-- spans the cut is a literal or comment the new scan would start inside of, and `lexer.resume`
	-- refuses to continue such a prefix, so carrying one would make the resumed parse disagree
	-- with the text it was handed.
	if found > 1 and tokenStops[found - 1] >= firstStart then return nil end

	-- The lists a parse builds run to the end of the file, so keeping them whole would count the
	-- suffix twice. What lies wholly before the cut is text that did not move, so it is kept.
	-- The chunk-scope bindings at the cut are snapshotted from the same walk: only depth-0 locals
	-- survive there now that global declarations are not activated, and the resume restores these
	-- arrays instead of rescanning every kept declaration. Rows are in source order, so a later
	-- declaration of the same name is restored after the one it shadows.
	local declarationCount = 0
	local nameIds, decls = {}, {}
	local declarationRows = tree.declarations
	for index = 1, tree:declarationCount() do
		local row = declarationRows[index]
		if row.start < firstStart then
			declarationCount = index
			if row.depth == 0 and row.qualifier == QUALIFIER.localName then
				nameIds[#nameIds + 1] = row.name
				decls[#decls + 1] = index
			end
		end
	end
	local scopes = tree.scopes
	local scopeCount = 0
	for index = 1, tree:scopeCount() do
		if scopes[index].start < firstStart then scopeCount = index end
	end

	return {
		kind = "statement",
		from = firstStart, tokenIndex = found, nodeCount = keep, chunkIndex = chunk,
		idCount = mark.ids, sliceCount = mark.slices,
		spanCount = mark.spans, inlineCount = mark.inlines,
		elseIfCount = mark.elseIfs, fieldCount = mark.fields, mapCount = mark.maps,
		stringCount = mark.strings,
		tokens = parsed.tokens, tree = parsed,
		declarationCount = declarationCount, scopeCount = scopeCount,
		nameIds = nameIds, decls = decls,
		diagnostics = carried,
	}
end

return resume
