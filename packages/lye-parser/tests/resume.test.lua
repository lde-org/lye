--[[
	Resume differential.

	`Parser.new(source, Parser.resumeAt(previous, from)):parse()` must build the same tree a fresh
	parse of `source` builds. The snapshot below is the explicit field list of the API: it names
	every node field, list, declaration, scope and table map a caller can observe, and comparing
	its encoding compares the whole parse. Only identity is allowed to differ, and it never
	appears in the snapshot.

	The cases are deterministic: the seeded edits below always generate the same sources.
]]

local test = require("lde-test")
local ast = require("lye-parser.ast")

local KIND = ast.KIND
local FLAG = ast.FLAG

local Parser = require("lye-parser")

--- A total, deterministic encoding of a value, used to compare two parses exactly. Numeric keys
--- sort numerically so an index list keeps its order.
local encode

--- The table case of `encode`: a keyed table's entries, sorted by the key's spelling.
---@param value table<unknown, unknown>
---@param parts string[]
local function encodeTable(value, parts)
	local keys = {}
	for key in pairs(value) do keys[#keys + 1] = key end
	table.sort(keys, function(a, b)
		local typeA, typeB = type(a), type(b)
		if typeA == typeB then
			if typeA == "number" or typeA == "string" then return a < b end
			return tostring(a) < tostring(b)
		end
		return typeA < typeB
	end)
	parts[#parts + 1] = "{"
	for _, key in ipairs(keys) do
		parts[#parts + 1] = tostring(key) .. "="
		encode(value[key], parts)
		parts[#parts + 1] = ";"
	end
	parts[#parts + 1] = "}"
	return parts
end

---@param value unknown
---@param parts string[]?
function encode(value, parts)
	parts = parts or {}
	local valueType = type(value)
	if valueType == "table" then
		return encodeTable(value, parts)
	elseif valueType == "string" then
		parts[#parts + 1] = string.format("%q", value)
	else
		parts[#parts + 1] = tostring(value)
	end
	return parts
end

--- The encoding of a whole value, concatenated once. Concatenating at every recursion level
--- copies the parts collected so far each time, which is quadratic on a large tree.
---@param value unknown
local function flatten(value)
	return table.concat(encode(value, {}))
end

--- Every field a declaration exposes, under the names the old table used.
---@param declaration lye.Declaration
local function declarationSnapshot(declaration)
	local held = {
		name = declaration:name(),
		qualifier = declaration:qualifier(),
		start = declaration:start(),
		stop = declaration:stop(),
		depth = declaration:depth(),
	}
	if declaration:isFunction() then held.isFunction = true end
	local initializer = declaration:initializer()
	if initializer then held.initializer = initializer end
	local valueIndex = declaration:valueIndex()
	if valueIndex then held.valueIdx = valueIndex end
	local anchor = declaration:anchorIndex()
	if anchor then held.anchorIdx = anchor end
	local position = declaration:position()
	if position then held.position = position end
	local valuePosition = declaration:valuePosition()
	if valuePosition then held.valuePosition = valuePosition end
	if declaration:isConst() then held.isConst = true end
	if declaration:isOptional() then held.inlineOptional = true end
	if declaration:isImplicit() then held.isImplicit = true end
	local inlineType = declaration:inlineType()
	if inlineType then held.inlineType = inlineType end
	local inlineStart = declaration:inlineTypeStart()
	if inlineStart then held.inlineTypeStart = inlineStart end
	local inlineStop = declaration:inlineTypeStop()
	if inlineStop then held.inlineTypeStop = inlineStop end
	return held
end

--- Every field a scope exposes. The `kind = "scope"` marker the old record carried is dropped:
--- nothing read it, and the class of the handle says what it is.
---@param scope lye.Scope
local function scopeSnapshot(scope)
	local held = {
		start = scope:start(),
		stop = scope:stop(),
		depth = scope:depth(),
	}
	if scope:isLoop() then held.isLoop = true end
	local branch = scope:branch()
	if branch then held.branch = branch end
	local condition = scope:conditionIndex()
	if condition then held.conditionIdx = condition end
	return held
end

-- The method names the snapshot asks for, typed once: indexing a handle by a string would
-- otherwise be unknown.
local NODE_COUNTS = {
	childCount = ast.Node.childCount, argCount = ast.Node.argCount, bodyCount = ast.Node.bodyCount,
	targetCount = ast.Node.targetCount, assignedValueCount = ast.Node.assignedValueCount,
	targetValueCount = ast.Node.targetValueCount, iteratorCount = ast.Node.iteratorCount,
	thenBodyCount = ast.Node.thenBodyCount, elseBodyCount = ast.Node.elseBodyCount,
}
---@param node lye.Node
---@param index integer
local function childAt(node, index) return node:childAt(index) end
---@param node lye.Node
---@param index integer
local function argAt(node, index) return node:argAt(index) end
---@param node lye.Node
---@param index integer
local function bodyAt(node, index) return node:bodyAt(index) end
---@param node lye.Node
---@param index integer
local function targetAt(node, index) return node:targetAt(index) end
---@param node lye.Node
---@param index integer
local function assignedValueAt(node, index) return node:assignedValueAt(index) end
---@param node lye.Node
---@param index integer
local function targetValueAt(node, index) return node:targetValueAt(index) end
---@param node lye.Node
---@param index integer
local function iteratorAt(node, index) return node:iteratorAt(index) end
---@param node lye.Node
---@param index integer
local function thenBodyAt(node, index) return node:thenBodyAt(index) end
---@param node lye.Node
---@param index integer
local function elseBodyAt(node, index) return node:elseBodyAt(index) end
local NODE_ATS = {
	childAt = childAt, argAt = argAt, bodyAt = bodyAt, targetAt = targetAt,
	assignedValueAt = assignedValueAt, targetValueAt = targetValueAt,
	iteratorAt = iteratorAt, thenBodyAt = thenBodyAt, elseBodyAt = elseBodyAt,
}
local DECL_COUNTS = {
	parameterCount = ast.Node.parameterCount, declarationCount = ast.Node.declarationCount,
	controlDeclarationCount = ast.Node.controlDeclarationCount,
}
---@param node lye.Node
---@param index integer
local function parameterAt(node, index) return node:parameterAt(index) end
---@param node lye.Node
---@param index integer
local function declarationAt(node, index) return node:declarationAt(index) end
---@param node lye.Node
---@param index integer
local function controlDeclarationAt(node, index) return node:controlDeclarationAt(index) end
local DECL_ATS = {
	parameterAt = parameterAt, declarationAt = declarationAt,
	controlDeclarationAt = controlDeclarationAt,
}

--- The ids of a node list, or nil when the node has no such list.
---@param node lye.Node
---@param countMethod string
---@param atMethod string
local function nodeIds(node, countMethod, atMethod)
	local count = NODE_COUNTS[countMethod](node)
	if count < 0 then return nil end
	local list = {}
	for index = 1, count do
		local child = assert(NODE_ATS[atMethod](node, index))
		list[index] = child:index()
	end
	return list
end

--- The declaration handles of a node list, or nil when the node has no such list.
---@param node lye.Node
---@param countMethod string
---@param atMethod string
local function declarationIds(node, countMethod, atMethod)
	local count = DECL_COUNTS[countMethod](node)
	if count < 0 then return nil end
	local list = {}
	for index = 1, count do
		local declaration = assert(DECL_ATS[atMethod](node, index))
		list[index] = declarationSnapshot(declaration)
	end
	return list
end

--- Every field a node exposes, under the names the old table used. A field the old parser left
--- absent stays absent here; a field it wrote as `false` is written as `false` too.
---@param tree lye.Tree
---@param id integer
local function nodeSnapshot(tree, id)
	local node = tree:node(id)
	local kind = node:kind()
	local held = {
		index = id,
		kind = kind,
		start = node:start(),
		stop = node:stop(),
		depth = node:depth(),
	}
	local parent = tree:parent(id)
	if parent then held.parent = parent end
	if node:isStatement() then held.isStatement = true end
	if node:isGrouped() then held.isGrouped = true end
	if kind == KIND["function"] then
		held.isFunction = true
		held.isVariadic = node:isVariadic()
		if node:isArrow() then
			held.isArrow = true
			held.isBareArrow = node:isBareArrow()
		end
		if node:is(FLAG.FUNCTION_STATEMENT) then
			-- A function statement writes all of these, including the `false` ones; a function
			-- expression writes none of them.
			held.isMethod = node:isMethod()
			held.isLocal = node:isLocal()
		end
	elseif kind == KIND.call then
		held.isCall = true
		held.isSafe = node:isSafe()
		if node:is(FLAG.PARENS_KNOWN) then held.hasParens = node:hasParens() end
		if node:isMethod() then held.isMethod = true end
	elseif kind == KIND.index then
		held.isSafe = node:isSafe()
		if node:isField() then held.isField = true end
		if node:isDynamic() then held.isDynamic = true end
	elseif kind == KIND.forLoop then
		held.isNumeric = node:isNumeric()
	end

	local text
	text = node:callee()
	if text then held.callee = text end
	text = node:field()
	if text then held.field = text end
	text = node:op()
	if text then held.op = text end
	text = node:name()
	if text then held.name = text end
	text = node:keyword()
	if text then held.keyword = text end
	text = node:text()
	if text then held.text = text end
	local value = node:value()
	if value ~= nil then held.value = value end

	local child
	child = node:group()
	if child then held.group = child:index() end
	child = node:target()
	if child then held.target = child:index() end
	child = node:key()
	if child then held.key = child:index() end
	child = node:body()
	if child then held.body = child:index() end
	child = node:condition()
	if child then held.condition = child:index() end
	child = node:left()
	if child then held.left = child:index() end
	child = node:right()
	if child then held.right = child:index() end
	child = node:alternative()
	if child then held.alternative = child:index() end
	child = node:operand()
	if child then held.operand = child:index() end
	child = node:fromValue()
	if child then held.fromValue = child:index() end
	child = node:toValue()
	if child then held.toValue = child:index() end
	child = node:stepValue()
	if child then held.stepValue = child:index() end
	child = node:valueIndex()
	if child then held.valueIdx = child:index() end

	local anchor = node:anchorIndex()
	if anchor then held.anchorIdx = anchor end
	local bodyStart = node:bodyStart()
	if bodyStart then held.bodyStart = bodyStart end
	local bodyStop = node:bodyStop()
	if bodyStop then held.bodyStop = bodyStop end
	local thenStart = node:thenStart()
	if thenStart then held.thenStart = thenStart end
	local thenStop = node:thenStop()
	if thenStop then held.thenStop = thenStop end
	local elseStart = node:elseStart()
	if elseStart then held.elseStart = elseStart end
	local elseStop = node:elseStop()
	if elseStop then held.elseStop = elseStop end

	local inlineReturns = node:inlineReturns()
	if inlineReturns then
		held.inlineReturns = inlineReturns
		held.inlineReturnsStart = node:inlineReturnsStart()
		held.inlineReturnsStop = node:inlineReturnsStop()
	end
	local inlineVariadic = node:inlineVariadic()
	if inlineVariadic then
		held.inlineVariadic = inlineVariadic
		held.inlineVariadicStart = node:inlineVariadicStart()
		held.inlineVariadicStop = node:inlineVariadicStop()
	end
	local inlineGenerics = node:inlineGenerics()
	if inlineGenerics then held.inlineGenerics = inlineGenerics end

	local children = nodeIds(node, "childCount", "childAt")
	if children then held.children = children end
	local args = nodeIds(node, "argCount", "argAt")
	if args then held.args = args end
	local body = nodeIds(node, "bodyCount", "bodyAt")
	if body then held.bodyStatements = body end
	local params = declarationIds(node, "parameterCount", "parameterAt")
	if params then held.params = params end
	local declarations = declarationIds(node, "declarationCount", "declarationAt")
	if declarations then held.declarations = declarations end
	local controlDeclarations = declarationIds(node, "controlDeclarationCount", "controlDeclarationAt")
	if controlDeclarations then held.controlDeclarations = controlDeclarations end
	local targets = nodeIds(node, "targetCount", "targetAt")
	if targets then held.targets = targets end
	local assignedValues = nodeIds(node, "assignedValueCount", "assignedValueAt")
	if assignedValues then held.assignedValues = assignedValues end
	local targetValues = nodeIds(node, "targetValueCount", "targetValueAt")
	if targetValues then held.targetValues = targetValues end
	local targetPositionCount = node:targetPositionCount()
	if targetPositionCount >= 0 then
		local positions = {}
		for index = 1, targetPositionCount do
			positions[index] = node:targetPositionAt(index)
		end
		held.targetPositions = positions
	end
	local iteratorValues = nodeIds(node, "iteratorCount", "iteratorAt")
	if iteratorValues then held.iteratorValues = iteratorValues end
	local controlNameCount = node:controlNameCount()
	if controlNameCount >= 0 then
		local names = {}
		for index = 1, controlNameCount do names[index] = node:controlNameAt(index) end
		held.controlNames = names
	end
	local thenBody = nodeIds(node, "thenBodyCount", "thenBodyAt")
	if thenBody then held.thenBody = thenBody end
	local elseBody = nodeIds(node, "elseBodyCount", "elseBodyAt")
	if elseBody then held.elseBody = elseBody end
	local elseIfCount = node:elseIfCount()
	if elseIfCount >= 0 then
		local clauses = {}
		for index = 1, elseIfCount do
			local clauseBody = {}
			for at = 1, node:elseIfBodyCountAt(index) do
				clauseBody[at] = node:elseIfBodyAt(index, at):index()
			end
			clauses[index] = {
				condition = node:elseIfConditionAt(index):index(),
				body = clauseBody,
				bodyStart = node:elseIfBodyStartAt(index),
				bodyStop = node:elseIfBodyStopAt(index),
				start = node:elseIfStartAt(index),
			}
		end
		held.elseIfs = clauses
	end
	local fieldCount = node:fieldCount()
	if fieldCount >= 0 then
		local fields = {}
		for index = 1, fieldCount do
			local key = node:fieldKeyAt(index)
			fields[index] = {
				kind = node:fieldKindAt(index),
				name = node:fieldNameAt(index),
				nameStart = node:fieldNameStartAt(index),
				nameStop = node:fieldNameStopAt(index),
				key = key and key:index() or nil,
				value = node:fieldValueAt(index):index(),
				separator = node:fieldSeparatorAt(index),
			}
		end
		held.fields = fields
	end
	return held
end

--- Everything a caller may observe in a parse. The table maps the old result exposed as
--- `tableFields`/`tableFieldValues`/`tableFieldAnchors`/`tableIndexes` are rebuilt per table
--- node from the arena, so a map that is absent stays absent.
---@param parsed lye.Tree
---@return table<string, unknown>
local function snapshot(parsed)
	local tokens = {}
	for index = 1, parsed.tokens.count do
		local token = parsed.tokens.arena[index]
		tokens[index] = {
			index = token.index, kind = token.kind, start = token.start, stop = token.stop,
			text = parsed.tokens.texts[index],
		}
	end
	local nodes = {}
	for id = 1, parsed:nodeCount() do nodes[id] = nodeSnapshot(parsed, id) end
	local declarations = {}
	for index = 1, parsed:declarationCount() do
		declarations[index] = declarationSnapshot(parsed:declarationAt(index))
	end
	local scopes = {}
	for index = 1, parsed:scopeCount() do scopes[index] = scopeSnapshot(parsed:scopeAt(index)) end
	local byKind = {}
	for kind, name in pairs(ast.KIND_NAMES) do
		local count = parsed:kindCount(kind)
		if count > 0 then
			local list = {}
			for index = 1, count do list[index] = parsed:kindAt(kind, index) end
			byKind[name] = list
		end
	end
	local topLevel = {}
	for index = 1, parsed:topLevelCount() do topLevel[index] = parsed:topLevelAt(index) end
	local tableFields, tableFieldValues, tableFieldAnchors, tableIndexes = {}, {}, {}, {}
	for id = 1, parsed:nodeCount() do
		if parsed:kind(id) == KIND.table then
			local node = parsed:node(id)
			local mapCount = node:mapCount()
			if mapCount >= 0 then
				local kinds, values, anchors = {}, {}, {}
				for index = 1, mapCount do
					local name = node:mapNameAt(index)
					kinds[name] = node:mapKindAt(index)
					values[name] = node:mapValueAt(index):index()
					local anchor = node:mapAnchorAt(index)
					if anchor then anchors[name] = anchor end
				end
				tableFields[id] = kinds
				tableFieldValues[id] = values
				if next(anchors) then tableFieldAnchors[id] = anchors end
			end
			local elementCount = node:elementCount()
			if elementCount >= 0 then
				local elements = {}
				for index = 1, elementCount do elements[index] = node:elementAt(index):index() end
				tableIndexes[id] = elements
			end
		end
	end
	return {
		root = parsed:root(),
		tokens = tokens,
		nodes = nodes,
		declarations = declarations,
		scopes = scopes,
		tableFields = tableFields,
		tableFieldValues = tableFieldValues,
		tableFieldAnchors = tableFieldAnchors,
		tableIndexes = tableIndexes,
		diagnostics = parsed.diagnostics,
		byKind = byKind,
		topLevel = topLevel,
	}
end

--- The number of leading bytes two sources share.
---@param a string
---@param b string
local function commonPrefix(a, b)
	local limit = math.min(#a, #b)
	local index = 1
	while index <= limit and a:byte(index) == b:byte(index) do index += 1 end
	return index - 1
end

--- A short window around the first difference between two encodings.
---@param a string
---@param b string
local function difference(a, b)
	local index = 1
	local limit = math.min(#a, #b)
	while index <= limit and a:byte(index) == b:byte(index) do index += 1 end
	local from = math.max(1, index - 160)
	return string.format("at byte %d\n  resumed: %s\n  fresh:   %s",
		index, a:sub(from, index + 160), b:sub(from, index + 160))
end

--- The invariants a resumed parse promises, checked on the parse itself so a corrupt-but-equal
--- tree cannot hide behind the comparison.
---@param parsed lye.Tree
---@param source string
---@param label string
local function checkInvariants(parsed, source, label)
	local tokens = parsed.tokens

	test.equal(tokens.count, #parsed.tokens.texts, label .. ": one text per token")
	for index = 1, tokens.count do
		local token = tokens.arena[index]
		test.equal(token.index, index, label .. ": token " .. index .. " keeps its index")
		if token.kind ~= require("lye-lexer").KIND.eof then
			test.equal(tokens.texts[index], source:sub(token.start, token.stop),
				label .. ": token " .. index .. " text is its own slice")
		end
	end

	local seen = 0
	for kind = 1, ast.KIND_COUNT do
		local name = assert(ast.KIND_NAMES[kind])
		local count = parsed:kindCount(kind)
		seen = seen + count
		for index = 1, count do
			test.equal(parsed:kind(parsed:kindAt(kind, index)), kind,
				label .. ": byKind lists a node under its kind " .. name)
		end
	end
	test.equal(seen, parsed:nodeCount() - 1, label .. ": byKind holds every non-chunk node once")

	-- A problem belongs to the statement that reported it, which is how a resume tells the ones
	-- a cut above it would report again from the ones it would lose.
	for _, diagnostic in ipairs(parsed.diagnostics) do
		if diagnostic.statementStart then
			test.truthy(diagnostic.statementStart <= diagnostic.start,
				label .. ": a problem lies at or after the statement that reported it")
		end
	end

	local root = parsed:root()
	test.equal(parsed:kind(root), KIND.chunk, label .. ": the root is the chunk")
	test.equal(root, parsed:nodeCount(), label .. ": the chunk is emitted last")
	local chunkChildren = parsed:childCount(root)
	if chunkChildren < 0 then chunkChildren = 0 end
	test.equal(chunkChildren, parsed:topLevelCount(), label .. ": topLevel is the chunk's children")
	for index = 1, parsed:topLevelCount() do
		local child = parsed:topLevelAt(index)
		test.equal(parsed:childAt(root, index), child, label .. ": chunk child " .. index)
		test.equal(parsed:parent(child), root, label .. ": a statement is parented to the chunk")
	end
	for index = 1, parsed:nodeCount() do
		local parent = parsed:parent(index)
		if parent then
			test.truthy(parent > index, label .. ": node " .. index .. " parent follows it")
			test.truthy(parent <= parsed:nodeCount(), label .. ": node " .. index .. " parent exists")
		end
	end
end

--- Parse `oldText`, resume at the point `newText` first differs, and compare the whole parse with
--- a fresh one. `expectResume`, when given, is checked against whether a resume was possible.
---@param label string
---@param oldText string
---@param newText string
---@param expectResume boolean?
local function checkEdit(label, oldText, newText, expectResume)
	local previous = Parser.new(oldText):parse()
	local from = commonPrefix(oldText, newText) + 1
	local resume = Parser.resumeAt(previous, from)
	if expectResume ~= nil then
		test.equal(resume ~= nil, expectResume, label .. ": whether a resume is possible")
	end
	if resume then
		test.equal(resume.kind, "statement", label .. ": the resume kind")
		-- No kept token may span the cut. A literal or comment that starts before it and ends
		-- after it is a token of the old text, and a scan resumed at the cut would start inside
		-- it, so every kept token ends before the statement the cut re-reads.
		for index = 1, resume.tokenIndex - 1 do
			local token = resume.tokens.arena[index]
			test.truthy(token.stop < resume.from,
				label .. ": kept token " .. index .. " ends before the cut")
		end
		for index = 1, resume.declarationCount do
			test.truthy(resume.tree:declarationAt(index):start() < resume.from,
				label .. ": a kept declaration is in the prefix")
		end
		for index = 1, resume.scopeCount do
			test.truthy(resume.tree:scopeStartAt(index) < resume.from,
				label .. ": a kept scope is in the prefix")
		end
		for _, diagnostic in ipairs(resume.diagnostics) do
			test.truthy(diagnostic.stop < resume.from, label .. ": a carried problem lies before the cut")
		end
		-- A problem at or after the cut is one the resumed parse has to find on its own. When the
		-- statement above the cut reported it across the boundary, the cut has to be that
		-- statement instead: a parse beginning lower has no construct open and loses it.
		for _, diagnostic in ipairs(previous.diagnostics) do
			if diagnostic.start >= resume.from and diagnostic.statementStart then
				test.truthy(diagnostic.statementStart >= resume.from,
					label .. ": a problem at the cut belongs to a statement the cut re-reads")
			end
		end
	end

	local resumed = Parser.new(newText, resume):parse()
	local fresh = Parser.new(newText):parse()
	test.equal(fresh.resumeStats.nodes, 0, label .. ": a full parse keeps no nodes")
	test.equal(fresh.resumeStats.tokens, 0, label .. ": a full parse keeps no tokens")
	checkInvariants(resumed, newText, label)
	-- The diagnostic list is capped, and the cap is a budget that a scanner finding spends: a
	-- carried problem the cold parse drops because its budget fell is a problem the resumed parse
	-- must drop too. Every problem the resumed parse reports is therefore one the cold parse
	-- reports at the same place with the same message.
	local coldProblems = {}
	for _, diagnostic in ipairs(fresh.diagnostics) do
		coldProblems[string.format("%d|%d|%s", diagnostic.start, diagnostic.stop, diagnostic.message)] = true
	end
	for _, diagnostic in ipairs(resumed.diagnostics) do
		test.truthy(coldProblems[string.format("%d|%d|%s", diagnostic.start, diagnostic.stop, diagnostic.message)],
			label .. ": every resumed problem is one a cold parse keeps")
	end
	local resumedEncoding, freshEncoding = flatten(snapshot(resumed)), flatten(snapshot(fresh))
	if resumedEncoding ~= freshEncoding then
		error(label .. ": resumed parse differs from a fresh one\n" .. difference(resumedEncoding, freshEncoding), 2)
	end

	if resume then
		test.equal(resumed.resumeStats.nodes, resume.nodeCount, label .. ": kept node count")
		test.equal(resumed.resumeStats.tokens, resume.tokenIndex - 1, label .. ": kept token count")
		test.equal(resumed.tokens.arena[resume.tokenIndex].start, resume.from,
			label .. ": the resume point is a token boundary")
	end
end

--- An insertion at `at` (1-based, `at` may be `#base + 1`).
---@param base string
---@param at integer
---@param text string
local function insert(base, at, text)
	return base:sub(1, at - 1) .. text .. base:sub(at)
end

--- Replace the bytes `from..to` of `base` (inclusive; `from == to + 1` inserts).
---@param base string
---@param from integer
---@param to integer
---@param text string
local function splice(base, from, to, text)
	return base:sub(1, from - 1) .. text .. base:sub(to + 1)
end

--- The offset of `needle` in `base`, plus `offset`, failing the test when it is absent.
---@param base string
---@param needle string
---@param offset integer?
local function at(base, needle, offset)
	local found = base:find(needle, 1, true)
	test.truthy(found, "the fixture text should contain " .. string.format("%q", needle))
	return found + (offset or 0)
end

local RICH = table.concat({
	"local Vec = {}\n",
	"-- a line comment\n",
	"function Vec.new(x, y)\n",
	"\treturn setmetatable({ x = x, y = y }, Vec)\n",
	"end\n",
	"\n",
	"local s = \"hello world\"\n",
	"local long = [[line one\n",
	"line two]]\n",
	"--[[ a long\n",
	"comment ]]\n",
	"local n = 12 + 3 * (4 - 1)\n",
	"if n > 3 then\n",
	"\tprint(\"big\", s)\n",
	"elseif n == 3 then\n",
	"\tprint(long)\n",
	"else\n",
	"\tprint(\"small\")\n",
	"end\n",
	"\n",
	"---@param values number[]\n",
	"---@return number\n",
	"local function total(values)\n",
	"\tlocal sum = 0\n",
	"\tfor i = 1, #values do\n",
	"\t\tsum += values[i]\n",
	"\tend\n",
	"\treturn sum\n",
	"end\n",
	"\n",
	"local t = { a = 1, [2] = \"two\", 3, nested = { 4, 5 } }\n",
	"return Vec, s, long, n, t, total\n",
}, "")

local SMALL = "local a = 1\nlocal b = 2\nlocal c = 3\n"

--- The cases the seeded generator cannot be relied on to hit, one per edit site.
local DEFINITION = "---@meta\n---@param n number\n---@return number\nfunction square(n: number): number end\nlocal x: number = 1\nreturn x\n"
-- An argument list left open above reports its missing `)` on the first token of the statement
-- that follows, so that token is not a boundary a parse beginning there can see: `function` is
-- read as a fresh statement and the problem the whole text has is lost. The cut has to step back
-- to the statement that holds the list — the shape a definitions file's broken call takes.
local OPEN_CALL = "local a = 1\nf(1,\ng()\n--- a note\nh()\n"
local OPEN_CALL_DEFINITION = "---@meta\nlocal a = 1\nf(1,\nfunction g(): thread? end\nlocal z = 2\n"
local BROKEN = "local a = 1\nlocal = 2\nlocal c = 3\nlocal d @ 4\nreturn a, c\n"
local UNFINISHED_SHORT = "local s = \"unclosed\nlocal next = 1\n"
local UNFINISHED_LONG = "local s = [[unclosed\nlocal next = 1\n"
local CRLF = "local a = 1\r\nlocal b = 2\r\nreturn a + b"

-- Deleting a byte inside a short string can leave its closing quote escaped, so the string runs
-- on and every following string opens where the one before closed. Each leaked `\` is then a
-- scanner problem, and one keystroke turns a text with a single parser problem into one whose
-- scanner findings alone fill the diagnostic cap: the cold parse's budget for parser problems
-- falls to zero and it drops the one before the edit, which the resume must drop as well.
---@param lines integer
local function cappedBudget(lines)
	local parts = { "local = 1\n", "local s = \"\\0\"\n" }
	for index = 1, lines do
		parts[#parts + 1] = string.format("local v%d = \"a\\nb\"\n", index)
	end
	parts[#parts + 1] = "local tail = 2\nreturn tail\n"
	return table.concat(parts)
end
local CAPPED = cappedBudget(30)
local CAPPED_EDITED = splice(CAPPED, at(CAPPED, "\\0", 2), at(CAPPED, "\\0", 2), "")

--- One edit site: the text it starts from, the text it turns into, and whether the change can be
--- resumed rather than reparsed whole.
---@param label string
---@param oldText string
---@param newText string
---@param expectResume boolean
local function edit(label, oldText, newText, expectResume)
	return { label = label, oldText = oldText, newText = newText, expectResume = expectResume }
end

local EDITS = {
	edit("insert inside a short string", RICH, insert(RICH, at(RICH, "\"hello world\"", 3), "XY"), true),
	edit("delete inside a short string", RICH, splice(RICH, at(RICH, "\"hello world\"", 2), at(RICH, "\"hello world\"", 5), ""), true),
	edit("replace inside a short string", RICH, splice(RICH, at(RICH, "\"hello world\"", 2), at(RICH, "\"hello world\"", 6), "bye"), true),
	edit("insert inside a long string", RICH, insert(RICH, at(RICH, "line one", 5), "zero "), true),
	edit("delete the newline in a long string", RICH, splice(RICH, at(RICH, "line one", 4), at(RICH, "line one", 4), ""), true),
	edit("insert inside a line comment before the second statement", RICH, insert(RICH, at(RICH, "a line comment", 3), "!!"), false),
	edit("insert inside a long comment", RICH, insert(RICH, at(RICH, "a long", 2), "very "), true),
	edit("edit after a call an open list reported on", OPEN_CALL, OPEN_CALL .. "local z = 1\n", true),
	edit("edit after an open list's problem in a definition file", OPEN_CALL_DEFINITION,
		splice(OPEN_CALL_DEFINITION, at(OPEN_CALL_DEFINITION, "z = 2", 5),
			at(OPEN_CALL_DEFINITION, "z = 2", 5), "22"), true),
	edit("edit inside a function body", RICH, insert(RICH, at(RICH, "return setmetatable", 3), "\n\t"), true),
	edit("delete inside a function body", RICH, splice(RICH, at(RICH, "setmetatable", 4), at(RICH, "setmetatable", 9), ""), true),
	edit("insert inside an annotation", RICH, insert(RICH, at(RICH, "---@param values", 8), "x"), true),
	edit("insert at top level between statements", RICH, insert(RICH, at(RICH, "local s ="), "local extra = 1\n"), true),
	edit("insert before the first statement", RICH, insert(RICH, 1, "-- header\n"), false),
	edit("insert at the first byte", RICH, insert(RICH, 1, "x"), false),
	edit("append at the end of the file", RICH, RICH .. "local last = true\n", true),
	edit("delete the file's tail", RICH, RICH:sub(1, at(RICH, "if n > 3") - 1), true),
	edit("replace across a statement boundary", RICH, splice(RICH, at(RICH, "local s =") - 1, at(RICH, "local n =") + 3, "-- cut\n"), true),
	edit("edit a table literal", RICH, splice(RICH, at(RICH, "nested ="), at(RICH, "nested =") + 5, "racy"), true),
	edit("edit a nested loop", RICH, insert(RICH, at(RICH, "sum += values[i]", 5), "0 + "), true),
	edit("edit the last statement", RICH, insert(RICH, at(RICH, "return Vec", 8), "0, "), true),
	edit("insert a trailing comma before the next statement", SMALL, insert(SMALL, at(SMALL, "local b =") - 1, ","), false),
	edit("insert an operator before the next statement", SMALL, insert(SMALL, at(SMALL, "local b =") - 1, " + 9"), false),
	edit("edit after a malformed declaration", BROKEN, insert(BROKEN, at(BROKEN, "local c") + 2, " -- x"), true),
	edit("edit after a malformed statement in a prefix", BROKEN, insert(BROKEN, at(BROKEN, "return a", 4), "0, "), true),
	edit("edit a definition file after its typed signature", DEFINITION, insert(DEFINITION, at(DEFINITION, "return x", 3), "2, "), true),
	edit("edit after an unfinished short string", UNFINISHED_SHORT, splice(UNFINISHED_SHORT, at(UNFINISHED_SHORT, "next = 1", 7), at(UNFINISHED_SHORT, "next = 1", 7), "22"), true),
	edit("edit inside an unfinished long bracket", UNFINISHED_LONG, splice(UNFINISHED_LONG, at(UNFINISHED_LONG, "next = 1", 7), at(UNFINISHED_LONG, "next = 1", 7), "22"), false),
	edit("edit a CRLF source", CRLF, splice(CRLF, at(CRLF, "b = 2", 4), at(CRLF, "b = 2", 4), "22"), true),
	edit("edit a comment-only source", "-- only\n-- comments\n", "-- only\n-- comments!\n", false),
	edit("edit an empty file", "", "local x = 1\n", false),
	-- A dense source whose tail is deleted: the kept tokens outnumber what the new length would
	-- estimate, which used to copy past the scan arena.
	edit("delete the tail of a dense source", string.rep("a=1;", 100) .. "b=2\n",
		(string.rep("a=1;", 100) .. "b=2\n"):sub(1, 200), true),
	-- An edit whose cascade of scanner findings shrinks the room the previous parser problems had.
	edit("delete a byte that spills a string across many findings", CAPPED, CAPPED_EDITED, true),
}

test.it("resumes every edit at the same tree a full parse builds", function()
	for _, held in ipairs(EDITS) do
		checkEdit(held.label, held.oldText, held.newText, held.expectResume)
	end
end)

--- A small deterministic generator: the same seed gives the same edits every run.
---@param seed integer
local function generator(seed)
	local state = seed
	return function(limit)
		state = (state * 1103515245 + 12345) % 2147483648
		return (state % limit) + 1
	end
end

local SNIPPETS = {
	"x", "42", "\"str\"", "--c\n", "local z = 1\n", "end\n", "[[", "\n", "function g() end\n",
	",", "(", ")", "---@type number\n", "return 1\n", "\"unclosed\n", "--[[\n", "...", " + ",
}

local SEEDED_BASES = { RICH, SMALL, "local a = 1\nlocal = 2\nlocal c = 3\nlocal d @ 4\nreturn a\n",
	"---@meta\nfunction f(x: number): string return \"x\" end\nlocal y: string = f(1)\nreturn y\n",
	"local a = 1\r\nlocal b = 2\r\nreturn a + b\r\n",
	OPEN_CALL, OPEN_CALL_DEFINITION,
	string.rep("a = 1\n", 40) .. "return a\n" }

test.it("resumes seeded edits at the same tree a full parse builds", function()
	for baseIndex, base in ipairs(SEEDED_BASES) do
		for seed = 1, 24 do
			local random = generator(baseIndex * 100003 + seed * 7919)
			local position = random(#base + 1)
			local operation = random(3)
			local width = random(20) - 1
			local stop = math.min(#base + 1, position + width)
			if stop <= position then stop = position + 1 end
			local newText
			if operation == 1 then
				newText = insert(base, position, SNIPPETS[random(#SNIPPETS)])
			elseif operation == 2 then
				newText = splice(base, position, stop - 1, "")
			else
				newText = splice(base, position, stop - 1, SNIPPETS[random(#SNIPPETS)])
			end
			if newText ~= base then
				checkEdit(string.format("base %d seed %d", baseIndex, seed), base, newText)
			end
		end
	end
end)

test.it("keeps the previous tree valid across a resumed parse", function()
	local previous = Parser.new(RICH):parse()
	local before = flatten(snapshot(previous))
	local cut = at(RICH, "local n =")
	local resume = Parser.resumeAt(previous, cut + 1)
	test.truthy(resume, "a later statement resumes")
	local edited = insert(RICH, cut + 1, "x")
	local resumed = Parser.new(edited, resume):parse()
	test.truthy(resumed.resumeStats.nodes > 0, "the resumed parse kept a prefix")
	-- The kept prefix was copied, so the old tree still describes the old text: the same nodes,
	-- spans, fields and token texts it had before the new parse existed.
	test.equal(flatten(snapshot(previous)), before, "the previous tree did not change")
end)

test.it("falls back to a full parse at the first statement", function()
	local parsed = Parser.new(RICH):parse()
	local firstStatement = parsed:node(parsed:topLevelAt(1))
	-- Nothing precedes the first statement, so no offset in it can keep anything.
	for offset = 1, firstStatement:stop() do
		test.equal(Parser.resumeAt(parsed, offset), nil,
			"no complete statement precedes byte " .. offset)
	end
	-- The first statement is kept once the change is inside the second.
	local secondStart = parsed:start(parsed:topLevelAt(2))
	test.truthy(Parser.resumeAt(parsed, secondStart + 1), "the first statement is kept")
end)

test.it("carries a prefix diagnostic exactly once", function()
	local broken = "local a = 1\nlocal = 2\nlocal c = 3\nlocal d @ 4\nreturn a, c\n"
	local previous = Parser.new(broken):parse()
	test.truthy(#previous.diagnostics > 0, "the fixture has problems to carry")
	local newText = insert(broken, at(broken, "return", 3), "0, ")
	local resume = Parser.resumeAt(previous, at(broken, "return"))
	test.truthy(resume, "an edit in the last statement can resume")
	test.truthy(#resume.diagnostics > 0, "the kept problems travel with the resume")
	local resumed = Parser.new(newText, resume):parse()
	local fresh = Parser.new(newText):parse()
	test.equal(#resumed.diagnostics, #fresh.diagnostics, "no problem is lost or repeated")
	for index = 1, #fresh.diagnostics do
		test.equal(resumed.diagnostics[index].message, fresh.diagnostics[index].message, "diagnostic " .. index)
		test.equal(resumed.diagnostics[index].start, fresh.diagnostics[index].start, "diagnostic " .. index .. " start")
	end
end)

test.it("keeps the tokens before the cut from the previous scan", function()
	local previous = Parser.new(RICH):parse()
	local cut = at(RICH, "local n =")
	local resume = Parser.resumeAt(previous, cut + 1)
	test.truthy(resume, "a later statement can resume")
	local resumed = Parser.new(insert(RICH, cut + 1, "x"), resume):parse()
	local lexer = require("lye-lexer")
	local tokens = assert(lexer.resume(insert(RICH, cut + 1, "x"), resume.from, previous.tokens))
	local resumedTokens = assert(resumed.tokens)
	local previousTokens = assert(previous.tokens)
	test.equal(tokens.count, resumedTokens.count, "the resumed scan is what the parser read")
	for index = 1, assert(resume).tokenIndex - 1 do
		local before, after = assert(previousTokens.arena[index]), assert(tokens.arena[index])
		test.equal(after.kind, before.kind, "token " .. index .. " kind")
		test.equal(after.start, before.start, "token " .. index .. " start")
		test.equal(after.stop, before.stop, "token " .. index .. " stop")
		test.equal(tokens.texts[index], previousTokens.texts[index], "token " .. index .. " text")
	end
end)

test.it("resumes an edit inside a long literal after a resumed parse", function()
	local base = "local head = 1\nlocal s = [[line one\nline two]]\nlocal tail = 2\nreturn head, s, tail\n"
	local appended = base .. "-- note\n"
	-- The parse the next keystroke resumes from is itself resumed, which is the state an editor
	-- holds between two edits.
	local firstResume = Parser.resumeAt(Parser.new(base):parse(), #base + 1)
	test.truthy(firstResume, "the append resumes")
	local first = Parser.new(appended, firstResume):parse()
	test.truthy(first.resumeStats.nodes > 0, "the first parse kept a prefix")

	-- An edit inside the long string, resumed from the parse that already carried a prefix.
	local cut = at(appended, "line one", 5)
	local edited = insert(appended, cut, "zero ")
	local held = Parser.resumeAt(first, cut)
	test.truthy(held, "an edit inside the long string resumes")
	for index = 1, held.tokenIndex - 1 do
		test.truthy(held.tokens.arena[index].stop < held.from,
			"kept token " .. index .. " ends before the cut")
	end
	local warm = Parser.new(edited, held):parse()
	local fresh = Parser.new(edited):parse()
	test.equal(flatten(snapshot(warm)), flatten(snapshot(fresh)),
		"the edit inside a long string is fresh-equivalent after a resumed parse")

	-- The same shape with a long comment and a cut that was itself found on a resumed parse.
	local commented = appended .. "--[[ a long\ncomment ]]\nlocal z = 3\n"
	local commentResume = Parser.resumeAt(first, #appended + 1)
	test.truthy(commentResume, "the comment insertion resumes")
	local resumedComment = Parser.new(commented, commentResume):parse()
	local commentCut = at(commented, "a long", 3)
	local commentEdit = insert(commented, commentCut, "and ")
	local commentHeld = Parser.resumeAt(resumedComment, commentCut)
	test.truthy(commentHeld, "an edit inside the long comment resumes")
	local commentWarm = Parser.new(commentEdit, commentHeld):parse()
	local commentFresh = Parser.new(commentEdit):parse()
	test.equal(flatten(snapshot(commentWarm)), flatten(snapshot(commentFresh)),
		"the edit inside a long comment is fresh-equivalent after a resumed parse")
end)

test.it("refuses a resume cut inside a literal", function()
	local lexer = require("lye-lexer")
	local source = "local a = 1\nlocal s = [[line one\nline two]]\nlocal b = 2\n"
	local tokens = lexer.tokenize(source)
	test.equal(lexer.resume(source, at(source, "line one", 2), tokens), nil,
		"a cut inside a long string has no prefix that fits")
	local commented = "local a = 1\n--[[ a long\ncomment ]]\nlocal b = 2\n"
	local commentTokens = lexer.tokenize(commented)
	test.equal(lexer.resume(commented, at(commented, "a long", 2), commentTokens), nil,
		"a cut inside a long comment has no prefix that fits")
	local short = "local a = 1\nlocal s = \"line one\"\nlocal b = 2\n"
	test.equal(lexer.resume(short, at(short, "line one", 2), lexer.tokenize(short)), nil,
		"a cut inside a short string has no prefix that fits")

	-- A statement boundary is a cut every kept token ends before.
	local boundary = at(source, "local b")
	local resumedTokens = lexer.resume(source, boundary, tokens)
	test.truthy(resumedTokens, "a statement boundary resumes")
	for index = 1, resumedTokens.count do
		local token = resumedTokens.arena[index]
		if token.start < boundary then
			test.truthy(token.stop < boundary, "kept token " .. index .. " ends before the cut")
		end
	end
end)

--- The 2331-line fixture, found by walking up from the test file so the path does not depend on
--- the runner's working directory.
local function benchmarkFixture()
	local source = debug.getinfo(1, "S").source
	local directory = source:match("^@(.*)[/\\][^/\\]*$")
	local candidates = { "editors/vscode/tests/fixtures/benchmark-lde.lua.txt" }
	if directory then
		local walk = directory
		for _ = 1, 8 do
			candidates[#candidates + 1] = walk .. "/editors/vscode/tests/fixtures/benchmark-lde.lua.txt"
			local parent = walk:match("^(.*)[/\\][^/\\]+$")
			if not parent or parent == walk then break end
			walk = parent
		end
	end
	for _, path in ipairs(candidates) do
		local handle = io.open(path)
		if handle then
			local text = handle:read("*a")
			handle:close()
			return text
		end
	end
	return nil
end

test.it("resumes a large file repeatedly and reports the reuse", function()
	local source = benchmarkFixture()
	assert(source, "the benchmark fixture is readable")
	local first = Parser.new(source):parse()
	test.truthy(first:nodeCount() > 3000, "the fixture should be the large one")

	-- Edit near the end: a comment inserted at a line break after the last complete statement.
	local cut = source:find("\n", #source - 60, true) or #source
	local edited = insert(source, cut + 1, "-- bench edit\n")
	local resume = Parser.resumeAt(first, cut + 1)
	test.truthy(resume, "an edit near the end resumes")
	local resumed = Parser.new(edited, resume):parse()
	local fresh = Parser.new(edited):parse()
	checkInvariants(resumed, edited, "fixture")
	test.equal(flatten(snapshot(resumed)), flatten(snapshot(fresh)), "the large resumed parse is fresh-equivalent")
	test.truthy(resumed.resumeStats.nodes > fresh:nodeCount() / 2, "most of the file is kept")
	test.truthy(resumed.resumeStats.tokens > fresh.tokens.count / 2, "most of the scan is kept")
	print(string.format(
		"resume fixture: nodes kept %d/%d, tokens kept %d/%d",
		resumed.resumeStats.nodes, fresh:nodeCount(), resumed.resumeStats.tokens, fresh.tokens.count))

	-- A later edit, resuming from the parse that was itself resumed: the chain is stable.
	local secondEdit = edited .. "\n-- later edit\n"
	local secondResume = Parser.resumeAt(resumed, #edited + 1)
	test.truthy(secondResume, "a later edit resumes from a resumed parse")
	local second = Parser.new(secondEdit, secondResume):parse()
	local secondFresh = Parser.new(secondEdit):parse()
	test.equal(flatten(snapshot(second)), flatten(snapshot(secondFresh)), "the second resume is fresh-equivalent")
	test.truthy(second.resumeStats.nodes > 0, "the second resume keeps nodes")
	print(string.format(
		"resume fixture later edit: nodes kept %d/%d, tokens kept %d/%d",
		second.resumeStats.nodes, secondFresh:nodeCount(), second.resumeStats.tokens, secondFresh.tokens.count))
end)

--- A resume must start from the prefix's pools, not from every slice the previous parse ever
--- allocated. The text after the cut is re-read and appends its slices again, so copying the
--- whole old pool adds the suffix's slices on every edit and never forgets them; after enough
--- typing the pool is far larger than the file's own parse. The same holds for the record
--- arrays a suffix fills (`spans`, `elseIfs`, `fields`, map entries) and its interned strings,
--- so each is compared too.
test.it("a repeated resume keeps the pools of the text it keeps", function()
	local lines = {}
	for index = 1, 200 do
		local step = index % 6
		if step == 0 then
			lines[index] = string.format("local value%d = { left = %d, right = %d }", index, index, index)
		elseif step == 1 then
			lines[index] = string.format(
				"if value%d then local a%d = %d elseif value%d > 0 then local b%d = %d else local c%d = %d end",
				index, index, index, index, index, index, index, index)
		elseif step == 2 then
			lines[index] = string.format("for i = 1, %d do local total%d = i + %d end", index, index, index)
		elseif step == 3 then
			lines[index] = string.format("local f%d = function(x) return x * %d end", index, index)
		elseif step == 4 then
			lines[index] = string.format("local value%d = compute(%d, %d, %d)", index, index, index, index)
		else
			lines[index] = string.format("local value%d = %d + compute(%d, %d)", index, index, index, index)
		end
	end
	-- The statement the edit lands in sits in the middle, so half the file is re-read each time
	-- and the re-read suffix contributes a large pool to every edit.
	lines[100] = "local middle = makeTable(1, 2, 3, 4, 5)"
	lines[101] = "local after = middle.field"
	local base = table.concat(lines, "\n") .. "\n"
	local anchor = base:find("local middle", 1, true)
	test.truthy(anchor, "the middle statement is in the fixture")
	-- Inside the statement, after `local `: a space there keeps the statement valid and the
	-- resume point is the statement's own start, so everything below it is re-read.
	local cut = anchor + #"local "

	local text = base
	local previous = Parser.new(text):parse()
	for _ = 1, 50 do
		local inserted = text:sub(1, cut - 1) .. " " .. text:sub(cut)
		local resume = Parser.resumeAt(previous, cut)
		test.truthy(resume, "an edit in the middle resumes")
		previous = Parser.new(inserted, resume):parse()
		text = inserted

		resume = Parser.resumeAt(previous, cut)
		test.truthy(resume, "deleting the edit resumes")
		previous = Parser.new(text:sub(1, cut - 1) .. text:sub(cut + 1), resume):parse()
		text = text:sub(1, cut - 1) .. text:sub(cut + 1)
	end
	test.equal(text, base, "the edits cancel out")
	local fresh = Parser.new(base):parse()
	local near = function(label, kept, expected)
		local tolerance = expected * 0.1
		print(string.format("resume pools: %s kept %d fresh %d", label, kept, expected))
		test.truthy(math.abs(kept - expected) <= tolerance,
			string.format("%s: a resumed parse kept %d, a fresh parse has %d", label, kept, expected))
	end
	near("ids", previous.idCount, fresh.idCount)
	near("slices", previous.sliceCount, fresh.sliceCount)
	near("spans", previous.spanCount, fresh.spanCount)
	near("else ifs", previous.elseIfTotal, fresh.elseIfTotal)
	near("fields", previous.fieldTotal, fresh.fieldTotal)
	near("map entries", previous.mapTotal, fresh.mapTotal)
	near("strings", previous.stringCount, fresh.stringCount)
end)

return true
