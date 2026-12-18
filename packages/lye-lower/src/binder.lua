--[[
	The per-tree binder facts lowering needs: the parser already resolved every name node's
	declaration and wrote it in `tree.binding`, so this module only derives the declaration
	start, the owning function, function parents, and which declarations a nested function
	references.

	The index is built once per tree and cached weakly; lowering reads it cold.
]]

local ffi = require("ffi")
local bit = require("bit")
local lexer = require("lye-lexer")
local ast = require("lye-parser.ast")
local state = require("lye-lower.state")
local shape = require("lye-lower.shape")

local K, F, C = ast.KIND, ast.FLAG, ast.COLUMN


---@class lye.lower.BindingIndex
---@field binding ffi.array<ffi.int32_t> parser binding column
---@field declCount integer?
---@field starts ffi.array<ffi.int32_t> declaration start bytes
---@field functionNodes integer[] function node ids, sorted by start
---@field fnParent integer[] parent function node per function node
---@field declFn ffi.array<ffi.int32_t> owning function node per declaration
---@field captured boolean[] captures the re-read text added
---@field capturedOld boolean[]? captures the kept prefix already recorded
---@field declPrefix integer declarations shared with the previous binder
---@field declSplice integer declarations the splice carried, 0 without a splice
---@field written table<integer, boolean>? declarations assigned anywhere in this tree
---@field declValue table<integer, integer> function node -> its declaration
---@field typeAlias ffi.array<ffi.int32_t> declaration -> the local its `type(...)` alias names
---@field annotation integer[] declaration -> annotation text string id
---@field first ffi.array<ffi.int32_t> first node id of every subtree
---@field owner ffi.array<ffi.int32_t> enclosing function node per node, 0 for the chunk

local binder = {}

---@type table<lye.Tree, lye.lower.BindingIndex>
local cache = setmetatable({}, { __mode = "k" })

-- The anchor walk lives at module level: a closure made per tree captures the token arena and the
-- declaration table, and a recorded JIT trace keeps that tree alive for the process. The state is
-- set for one build and cleared after the anchors are attached.
---@class lye.lower.BinderTree: lye.Tree
---@field binderIndex lye.lower.BindingIndex?

---@type lye.Tree
local anchorTree
---@type lye.lexer.Tokens
local anchorArena
---@type ffi.array<ffi.int32_t>
local anchorStarts, anchorKinds
---@type string[]
local anchorTexts
---@type ffi.array<lye_ast_decl>
local anchorDeclarations
---@type integer
local anchorPrefix, anchorMiddleEnd
---@type boolean
local anchorTesting
local TOKEN_NAME = 1

--- The token the declaration's statement starts with, derived from its name byte start. A carried
--- row's token index is derived data and drifts with token-count edits; the byte start is what the
--- splice shifts exactly, so the anchor is re-read from the current stream.
---@param start integer
---@return integer
local function derivedAnchor(start)
	local low, high, nameToken = 1, anchorArena.count, 0
	while low <= high do
		local middle = bit.rshift(low + high, 1)
		if anchorStarts[middle] < start then
			low = middle + 1
		else
			nameToken = middle
			high = middle - 1
		end
	end
	if nameToken == 0 or anchorStarts[nameToken] ~= start then return 0 end
	while true do
		local comma = nameToken - 1
		if anchorTexts[comma] ~= "," then break end
		local previous = comma - 1
		if anchorTexts[previous] == ">" and anchorTexts[previous - 2] == "<" then
			previous = previous - 3
		end
		if anchorKinds[previous] ~= TOKEN_NAME then break end
		nameToken = previous
	end
	local previous = nameToken - 1
	local text = anchorTexts[previous]
	if text == "local" or text == "const" or text == "for" then return previous end
	if text == "function" then
		if anchorTexts[previous - 1] == "local" then return previous - 1 end
		return previous
	end
	return 0
end

---@param id integer
---@return integer
local function anchorOf(id)
	local row = anchorDeclarations[id]
	-- A zero anchor is the parser saying this declaration has no annotation of its own (loop
	-- variables); there is nothing to re-derive.
	if row.anchor == 0 then return 0 end
	local derived = derivedAnchor(row.start)
	if id > anchorPrefix and id <= anchorMiddleEnd then
		if anchorTesting and derived ~= 0 then
			assert(derived == row.anchor, string.format(
				"binder anchor mismatch at declaration %d (%s): stored %d derived %d",
				id, anchorTree:string(row.name) or "?", row.anchor, derived))
		end
		return row.anchor
	end
	return derived ~= 0 and derived or row.anchor
end


--- Split a written type list at top-level commas, so `local a, b` with
--- `---@type number, string` gives each name its own type.
---@param text string
---@return string[]
local function typeParts(text)
	local parts, depth, from = {}, 0, 1
	local quote = nil
	for at = 1, #text + 1 do
		local char = text:sub(at, at)
		if quote then
			if char == quote and text:sub(at - 1, at - 1) ~= "\\" then quote = nil end
		elseif char == '"' or char == "'" then quote = char
		elseif char == "<" or char == "{" or char == "(" or char == "[" then depth = depth + 1
		elseif char == ">" or char == "}" or char == ")" or char == "]" then depth = depth - 1
		elseif (char == "," or char == "") and depth == 0 then
			local part = text:sub(from, at - 1):gsub("^%s+", ""):gsub("%s+$", "")
			-- A `fun(...)` return list starts after `):`/`) ->`: commas there separate its results,
			-- not the values of a multi-target annotation, and keep running to the enclosing
			-- delimiter. `fun(...)` is the written form; `fn(...)` and `function(...)` are accepted.
			local isFunction = part:match("^fun%s*[%({<]") ~= nil
				or part:match("^fn%s*[%({<]") ~= nil
				or part:match("^function%s*[%({<]") ~= nil
			local returnsList = isFunction and (part:find("%)%s*:") ~= nil or part:find("%)%s*%-%>") ~= nil)
			if not (char == "," and returnsList) then
				if part ~= "" then parts[#parts + 1] = part end
				from = at + 1
			end
		end
	end
	return parts
end

local sortTree
---@param left integer
---@param right integer
---@return boolean
local function compareStart(left, right)
	return sortTree:start(left) < sortTree:start(right)
end


---@param tree lye.Tree
---@param old lye.lower.BindingIndex?
---@param prefix integer
---@param declPrefix integer
---@param nodeCount integer
---@param declCount integer
---@param splice integer
---@param declSplice integer
---@return lye.lower.BindingIndex
local function newIndex(tree, old, prefix, declPrefix, nodeCount, declCount, splice, declSplice)
	local captured, annotation = {}, {}
	local starts = ffi.new("int32_t[?]", declCount + 1)
	local declFn = ffi.new("int32_t[?]", declCount + 1)
	local declValue = {}
	local typeAlias = ffi.new("int32_t[?]", declCount + 1)
	local first = ffi.new("int32_t[?]", nodeCount + 1)
	if old then
		-- A resumed tree shares its first `prefix` nodes and `declPrefix` declarations with the
		-- previous one; later rows in the previous index describe rows that no longer exist. The
		-- per-node and per-declaration columns are C arrays, so the shared prefix is one copy
		-- each, not a Lua loop per row. The two Lua tables are read through a view in the
		-- accessors instead: a per-declaration copy was the largest per-edit Lua loop here.
		--
		-- The copies include index 0 and the boundary row: `first[prefix]` and `starts[declPrefix]`
		-- belong to the kept prefix too. A missing boundary row leaves it 0, and a function node
		-- whose `first` is 0 stops bounding its subtree in `scan`, which then lowers every body
		-- inline instead of one CLOSURE each.
		ffi.copy(starts, old.starts, (declPrefix + 1) * 4)
		ffi.copy(declFn, old.declFn, (declPrefix + 1) * 4)
		ffi.copy(typeAlias, old.typeAlias, (declPrefix + 1) * 4)
		ffi.copy(first, old.first, (prefix + 1) * 4)
		-- A splice kept rows above a middle: those rows have the previous parse's ids, so the
		-- previous index describes them too. One copy each is the whole reuse. Their `starts` are
		-- not copied: the parser shifts a carried declaration row's byte offset by the edit delta
		-- (ast.lua splice), so only the current tree has the position the edited text moved to.
		if splice > 0 then
			ffi.copy(first + splice + 1, old.first + splice + 1, (nodeCount - splice) * 4)
		end
		if declSplice > 0 then
			ffi.copy(declFn + declSplice + 1, old.declFn + declSplice + 1,
				(declCount - declSplice) * 4)
			ffi.copy(typeAlias + declSplice + 1, old.typeAlias + declSplice + 1,
				(declCount - declSplice) * 4)
		end
	end
	local owner = ffi.new("int32_t[?]", nodeCount + 1)
	if old ~= nil and splice > 0 then
		ffi.copy(owner + splice + 1, old.owner + splice + 1, (nodeCount - splice) * 4)
	end
	return {
		binding = tree.binding,
		starts = starts,
		functionNodes = {},
		fnParent = {},
		declFn = declFn,
		captured = captured,
		capturedOld = old and old.captured or nil,
		declPrefix = declPrefix,
		declSplice = declSplice,
		declValue = declValue,
		typeAlias = typeAlias,
		owner = owner,
		annotation = annotation,
		first = first,
	}
end

---@param tree lye.Tree
---@return lye.lower.BindingIndex
function binder.new(tree)
	local held = cache[tree]
	if held then return held end
	local binderTree = tree --[[@as lye.lower.BinderTree]]
	local from = tree.binderFrom
	local old = from and (binderTree.binderIndex or cache[from]) or nil
	if from ~= nil and old == nil then
		-- A resumed tree may name a predecessor whose index no one needed yet. Build it now:
		-- the splice rows below describe that tree's nodes, and guessing "no old index" would
		-- leave every row past the splice at zero (a zero `first` bounds no subtree).
		old = binder.new(from)
	end
	local prefix, declPrefix = 0, 0
	if old then
		prefix = tree.resumeStats.nodes
		declPrefix = math.min(tree.binderDeclPrefix or 0, tree:declarationCount())
	end
	local nodeCount = tree:nodeCount()
	local declCount = tree:declarationCount()
	-- The splice markers describe the parse this tree resumed from; without its index (a tree
	-- whose predecessor was released) there is nothing to splice against, and the rows are this
	-- tree's own.
	local splice = old ~= nil and (tree.resumeSplicedAt or 0) or 0
	local declSplice = old ~= nil and (tree.resumeSpliceDecls or 0) or 0
	if splice > nodeCount then splice = nodeCount end
	if declSplice > declCount then declSplice = declCount end
	-- The splice rows above the middle were shared with the predecessor's index. Without that
	-- index (a predecessor whose own link was already cleared before its binder was built) there
	-- is nothing to copy those rows from, so every row is derived from this tree instead.
	local spliced = old ~= nil and splice > 0
	local middleEnd = spliced and splice or nodeCount
	local declSpliced = old ~= nil and declSplice > 0
	local declMiddleEnd = declSpliced and declSplice or declCount
	local index = newIndex(tree, old, prefix, declPrefix, nodeCount, declCount, splice, declSplice)
	local declarations = tree.declarations
	index.declCount = declCount
	index.first[0] = 0
	for id = prefix + 1, middleEnd do
		index.first[id] = shape.firstOf(tree, id, tree:kind(id), index.first)
	end
	-- Every declaration row of this tree carries the current byte offset, including the rows the
	-- resume spliced from the previous parse (the parser shifted those). Read them all: a carried
	-- tail start is what an upvalue's `declStart` names, and a stale one makes the checker fail to
	-- find the declaration and type the read `any`.
	for id = declPrefix + 1, declCount do index.starts[id] = declarations[id].start end
	local count = tree:kindCount(K["function"])
	local nodes = index.functionNodes
	for i = 1, count do nodes[i] = tree:kindAt(K["function"], i) end
	sortTree = tree
	table.sort(nodes, compareStart)
	local active = {}
	local activeCount = 0
	for i = 1, count do
		local node = assert(nodes[i])
		local start = tree:start(node)
		while activeCount > 0 and tree:stop(assert(active[activeCount])) < start do
			activeCount = activeCount - 1
		end
		index.fnParent[node] = activeCount > 0 and assert(active[activeCount]) or 0
		activeCount = activeCount + 1
		active[activeCount] = node
	end
	if old ~= nil then
		for i = 1, count do
			local node = assert(nodes[i])
			if node <= prefix and old.declValue[node] ~= nil then
				index.declValue[node] = old.declValue[node]
			end
		end
		ffi.copy(index.owner, old.owner, (math.min(prefix, nodeCount) + 1) * 4)
	end
	local functionMark = ffi.new("uint8_t[?]", nodeCount + 1)
	for i = 1, count do
		local node = assert(nodes[i])
		if node > prefix and (splice == 0 or node <= splice) then functionMark[node] = 1 end
	end
	local owner = index.owner
	local stack = ffi.new("int32_t[?]", count + 1)
	local top = 0
	for id = middleEnd, prefix + 1, -1 do
		while top > 0 and index.first[stack[top]] > id do top = top - 1 end
		owner[id] = top > 0 and stack[top] or 0
		if functionMark[id] ~= 0 then
			top = top + 1
			stack[top] = id
		end
	end
	index.owner = owner
	for id = declPrefix + 1, declMiddleEnd do
		index.declFn[id] = tree.declarations[id].functionNode
	end
	for id = declPrefix + 1, declMiddleEnd do
		local row = tree.declarations[id]
		if row.flags & 1 ~= 0 and row.value > 0 then index.declValue[row.value] = id end
	end
	-- A whole-tail splice carries the declarations above the middle with the previous parse's
	-- ids, exactly like their `starts`/`declFn`/`typeAlias` rows copied above. `declValue` is a
	-- Lua table with no column to copy, so the carried rows are rebuilt from their declaration
	-- records: without this every function node in the carried tail has no declaration, and the
	-- lowering reads its slot declaration as 0.
	if declSpliced then
		for id = declMiddleEnd + 1, declCount do
			local row = tree.declarations[id]
			if row.flags & 1 ~= 0 and row.value > 0 then index.declValue[row.value] = id end
		end
	end
	-- Annotation lookup. Every declaration's anchor is a token index; parameters share their
	-- function declaration's anchor. Group by anchor, then one token-order walk resolves each
	-- group against the comment block before that token.
	local tokenArena = tree.tokens
	local tokenStarts, tokenKinds, tokenTexts = tokenArena.starts, tokenArena.kinds, tokenArena.texts
	local TOKEN_NAME = 1
	local TEST_SETUP = package.loaded["lye-lexer.testing.setup"] ~= nil

	anchorTree, anchorArena = tree, tokenArena
	anchorStarts, anchorKinds, anchorTexts = tokenStarts, tokenKinds, tokenTexts
	anchorDeclarations, anchorPrefix, anchorMiddleEnd = declarations, declPrefix, declMiddleEnd
	anchorTesting = TEST_SETUP

	local annotation = index.annotation
	local anchorHead = {}
	local anchorNext = {}
	local isParam = {}
	-- Attachment depends on the comment block before the anchor, which a carried row does not
	-- own: re-read every anchor from the current tokens, prefix and carried tail included. This
	-- is the one attachment rule; a carried declaration must not keep an annotation the new text
	-- detaches with a blank line.
	for id = 1, declCount do
		local anchor = anchorOf(id)
		if anchor ~= 0 then
			anchorNext[id] = anchorHead[anchor] or 0
			anchorHead[anchor] = id
		end
	end
	for i = 1, count do
		local fnNode = assert(nodes[i])
		local fnDeclaration = index.declValue[fnNode] or 0
		if fnDeclaration ~= 0 then
			local anchor = anchorOf(fnDeclaration)
			if anchor ~= 0 then
				local parameterCount = tree:parameterCount(fnNode)
				for at = 1, parameterCount do
					local decl = tree:parameterIdAt(fnNode, at)
					isParam[decl] = true
					anchorNext[decl] = anchorHead[anchor] or 0
					anchorHead[anchor] = decl
				end
			end
		end
	end
	local tokens = tree.tokens.arena
	-- A `local a, b` statement shares one anchor; declaration order is name order in it, which
	-- is the order a comma-separated `---@type` list is read in.
	local seenAnchor, anchorPosition = {}, {}
	for id = 1, declCount do
		local anchor = anchorOf(id)
		if anchor ~= 0 then
			local position = (seenAnchor[anchor] or 0) + 1
			seenAnchor[anchor] = position
			anchorPosition[id] = position
		end
	end
	anchorTree = nil --[[@as lye.Tree]]
	anchorArena = nil --[[@as lye.lexer.Tokens]]
	anchorDeclarations = nil --[[@as ffi.array<lye_ast_decl>]]
	anchorStarts = nil --[[@as ffi.array<ffi.int32_t>]]
	anchorKinds = nil --[[@as ffi.array<ffi.int32_t>]]
	anchorTexts = nil --[[@as string[] ]]
	-- Only the anchors carry a declaration, so walk them in token order instead of every token
	-- in the file: a resumed build re-reads the suffix and the anchors are a small set.
	local anchors = {}
	for anchor in pairs(anchorHead) do anchors[#anchors + 1] = anchor end
	table.sort(anchors)
	for anchorIndex = 1, #anchors do
		local token = anchors[anchorIndex]
		local decl = anchorHead[token]
		if decl ~= nil then
			local shared = token - 1
			local offset = tokens[token].start
			while decl ~= 0 do
				local row = declarations[decl]
				local found = state.annotationAt(tree, shared, offset, tree:string(row.name) or "",
					isParam[decl] == true)
				if found == 0 and not isParam[decl] then
					-- A `---@type` written after the initializer on the declaration's own line
					-- (`local m = {…} ---@type table<string, T>`) is the declaration's annotation:
					-- the comment block before the anchor cannot see it.
					local lineStop = tree.source:find("\n", row.stop or row.start, true)
					if lineStop == nil then lineStop = #tree.source end
					local scan = token + 1
					local tokenCount = tree.tokens.count
					while scan <= tokenCount and tokens[scan].start <= lineStop do
						if tokens[scan].kind == lexer.KIND.comment then
							local text = tree.tokens.texts[scan]
							if text and text:find("@type", 1, true) then found = scan; break end
						end
						scan = scan + 1
					end
				end
				if found ~= 0 then
					local text = tree.tokens.texts[found]
					local position = anchorPosition[decl] or 1
					if text and not isParam[decl] then
						local written = text:match("^%-%-%-@type%s+(.+)$")
						local parts = written and typeParts(written) or nil
						if parts and #parts > 1 and parts[position] ~= nil then
							text = "---@type " .. parts[position]
						end
					end
					if text then annotation[decl] = tree:stringId(text) end
				end
				decl = anchorNext[decl]
			end
		end
	end
	index.annotation = annotation

	-- A declaration is captured when a name inside a nested function names it; the parser's
	-- binding column answers the question without a second resolution pass.
	local binding = tree.binding
	-- Only nodes the re-read text added can expose a capture this parse did not see before; the
	-- kept prefix found its captures in the previous build. The kind index holds node ids sorted,
	-- so the suffix begins at the first id above the prefix instead of being found by scanning.
	local prefixKind = K.prefix
	local kindHead, kindLength, kindNodes = tree.kindHead, tree.kindLength, tree.kindNodes
	local nodeBase = kindHead[prefixKind]
	-- Every carried declaration can be named by a name node in the kept prefix, and a splice may
	-- have renumbered declarations, so the captured bit cannot be split between "old table" and
	-- "new suffix": derive it from the current tree's binding/owner for every row.
	for at = 1, kindLength[prefixKind] do
		local node = kindNodes[nodeBase + at - 1]
		local declaration = binding[node]
		if declaration ~= 0 and not tree:is(node, F.DECLARATION) then
			if index.declFn[declaration] ~= owner[node] then
				index.captured[declaration] = true
			end
		end
	end
	-- `local k = type(x)` makes k a type-name alias of x. Only a single-name declaration with
	-- an unshadowed builtin `type` and no later write to either name keeps the link; the checker
	-- turns `k == "string"` into the type fact on x.
	local declarations = tree.declarations
	local anchorCount = {}
	local valueCount = {}
	for id = declPrefix + 1, declMiddleEnd do
		local anchor = declarations[id].anchor
		if anchor ~= 0 then anchorCount[anchor] = (anchorCount[anchor] or 0) + 1 end
		local value = declarations[id].value
		if value ~= 0 then valueCount[value] = (valueCount[value] or 0) + 1 end
	end
	local written = {}
	if old ~= nil and old.written ~= nil then
		for id in pairs(old.written) do written[id] = true end
	end
	local assignmentKind = K.assignment
	local assignmentHead = tree.kindHead[assignmentKind]
	local assignmentBase = assignmentHead
	local assignmentTotal = tree.kindLength[assignmentKind]
	local assignmentLow, assignmentHigh = 1, assignmentTotal
	while assignmentLow <= assignmentHigh do
		local middle = math.floor((assignmentLow + assignmentHigh) / 2)
		if tree.kindNodes[assignmentBase + middle - 1] <= prefix then
			assignmentLow = middle + 1
		else
			assignmentHigh = middle - 1
		end
	end
	for at = assignmentLow, assignmentTotal do
		local node = tree.kindNodes[assignmentBase + at - 1]
		if node > middleEnd then break end
		local targets = tree:targetCount(node)
		for position = 1, targets do
			local target = tree:targetAt(node, position)
			local declaration = target ~= 0 and binding[target] or 0
			if declaration ~= 0 then written[declaration] = true end
		end
	end
	index.written = written
	for id = declPrefix + 1, declMiddleEnd do
		local row = declarations[id]
		local call = row.value
		if call ~= 0 and tree:kind(call) == K.call
			-- Several names may share a statement (`local kind, n = type(x), 1`); the alias is
			-- still this declaration's own value. Only a value node several declarations share
			-- (`local a, b = type(x)`) is ambiguous about which name the alias is.
			and (row.anchor == 0 or (anchorCount[row.anchor] or 0) == 1
				or valueCount[call] == 1)
			and tree:calleeId(call) == ast.STR.type then
			local callee = tree:slot(call, C.a)
			local shadowed = callee ~= 0 and binder.resolveNode(index, callee) ~= 0
			if not shadowed and tree:argCount(call) == 1 then
				local argument = tree:argAt(call, 1)
				if argument ~= 0 and tree:kind(argument) == K.prefix then
					local subject = binder.resolveNode(index, argument)
					if subject ~= 0 and subject ~= id and not written[id] and not written[subject] then
						index.typeAlias[id] = subject
					end
				end
			end
		end
	end
	cache[tree] = index
	binderTree.binderIndex = index
	return index
end

---@param index lye.lower.BindingIndex
---@param declaration integer
---@return integer
function binder.annotationOf(index, declaration)
	-- Every declaration, carried or fresh, was walked against the current comment text in
	-- `binder.new`; a previous tree's row is never an answer.
	return index.annotation[declaration] or 0
end

---@param index lye.lower.BindingIndex
---@param node integer
---@return integer
function binder.ownerOf(index, node)
	return index.owner[node]
end

---@param index lye.lower.BindingIndex
---@param fnNode integer
---@return integer
function binder.firstOf(index, fnNode)
	local value = index.first[fnNode]
	if value ~= 0 then return value end
	return 1
end

---@param index lye.lower.BindingIndex
---@param node integer
---@return integer
function binder.resolveNode(index, node)
	return index.binding[node]
end

---@param index lye.lower.BindingIndex
---@param declaration integer
---@return integer
function binder.declStart(index, declaration)
	return index.starts[declaration]
end

---@param index lye.lower.BindingIndex
---@param declaration integer
---@return boolean
function binder.isCaptured(index, declaration)
	if index.captured[declaration] == true then return true end
	local old = index.capturedOld
	if old ~= nil and (declaration <= index.declPrefix
		or (index.declSplice > 0 and declaration > index.declSplice)) then
		return old[declaration] == true
	end
	return false
end

---@param index lye.lower.BindingIndex
---@param fnNode integer
---@param declaration integer
---@return integer
function binder.depthFor(index, fnNode, declaration)
	local owner = index.declFn[declaration]
	if fnNode == owner then return 0 end
	local parent = index.fnParent[fnNode] or 0
	if parent == owner then return 1 end
	if parent == 0 then return 1 end
	local depth = 1
	local at = parent
	while at ~= 0 do
		if at == owner then return depth end
		depth = depth + 1
		at = index.fnParent[at] or 0
	end
	return 1
end


---@param index lye.lower.BindingIndex
---@param node integer
---@return integer
function binder.declValueOf(index, node)
	return index.declValue[node] or 0
end

---@param index lye.lower.BindingIndex
---@param declaration integer
---@return integer
function binder.typeAliasOf(index, declaration)
	return declaration ~= 0 and index.typeAlias[declaration] or 0
end




return binder
