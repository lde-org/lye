--[[
	names helpers.
]]

local ast = require("lye-parser.ast")
local AST_KIND, AST_FLAG = ast.KIND, ast.FLAG
local analyzer = require("lye-analyzer")
local lexer = require("lye-lexer")
local KIND = lexer.KIND
local types = require("lye-doc.type")
local TYPE_KIND = types.KIND
local fs = require("fs")

local syntax = {}
---@param result lye.Tree
---@param offset integer
---@return lye.lexer.ffi.token? token
function syntax.tokenAt(result, offset)
	local tokens = result.tokens.arena
	local low, high = 1, result.tokens.count
	while low <= high do
		local mid = math.floor((low + high) / 2)
		local token = tokens[mid]
		if offset < token.start then
			high = mid - 1
		elseif offset > token.stop then
			low = mid + 1
		else
			return token
		end
	end
end

--- Whether a token is something a hover can be about: a name or a literal. A `}` or a `,` is not,
--- and answering about the expression around one is how a hover ends up describing a call nobody
--- pointed at.
---@param token lye.lexer.ffi.token
function syntax.isValueToken(token)
	local kind = token.kind
	return kind == KIND.name or kind == KIND.number or kind == KIND.string or kind == KIND.keyword
end

---@param result lye.Tree
---@param offset integer
---@return string? name
---@return lye.lexer.ffi.token?
function syntax.nameAt(result, offset)
	local token = syntax.tokenAt(result, offset)
	if token and token.kind == KIND.name then return result.tokens.texts[token.index], token end
end

--- Whether the token at this offset names the field of an index or a call rather than a lexical
--- variable. `handle:read()` is the method `read`, not the local function `read`; resolving the
--- spelling through the scope chain found the local and showed its signature for the method.
---@param parsed lye.Tree
---@param token lye.lexer.ffi.token
---@param name string
---@return boolean
function syntax.fieldUseAt(parsed, token, name)
	local source = parsed.source or ""
	local at = token.start - 1
	while at >= 1 and source:sub(at, at):match("%s") do at = at - 1 end
	local separator = at >= 1 and source:sub(at, at) or ""
	if separator ~= "." and separator ~= ":" then return false end
	local nameId = parsed.stringIds and parsed.stringIds[name]
	if not nameId then return false end
	for index = 1, parsed:kindCount(AST_KIND.index) do
		local node = parsed:kindAt(AST_KIND.index, index)
		if parsed:fieldId(node) == nameId
			and parsed:start(node) <= token.start and parsed:stop(node) >= token.stop then
			return true
		end
	end
	for index = 1, parsed:kindCount(AST_KIND.call) do
		local node = parsed:kindAt(AST_KIND.call, index)
		if parsed:fieldId(node) == nameId
			and parsed:start(node) <= token.start and parsed:stop(node) >= token.stop then
			return true
		end
	end
	return false
end

--- The declaration a name at an offset refers to. The analyzer already resolves names
--- through the scope chain, so this asks it instead of repeating the search with looser rules:
--- two resolvers can disagree about which declaration shadows which.
---@param names lye.analyzer.Result
---@param offset integer
function syntax.declarationFor(names, offset)
	local name, token = syntax.nameAt(names.parser, offset)
	if not name or not token then return nil end
	-- A field is not a lexical name, even when a variable of the same spelling is in scope.
	---@type lye.analyzer.Variable?
	local variable
	if not syntax.fieldUseAt(names.parser, token, name) then
		variable = analyzer.lookupAt(names, name, offset)
	end
	if variable then return variable.declaration end
	-- A `function t.m()` is declared under its dotted name, which no plain lookup reaches.
	local declarations = names.parser
	for index = declarations:declarationCount(), 1, -1 do
		local candidate = declarations:declarationAt(index)
		local candidateName = candidate:name()
		if candidate:start() <= offset and candidateName
			and candidateName:match("([^%.:]+)$") == name then
			local qualifier = candidate:qualifier()
			if qualifier == "field" or qualifier == "global" then
				return candidate
			end
		end
	end
end

--- The line a location sits on in a URI's text, counting from 1.
---@param location lye.DefinitionLocation
---@param uri string
---@param text string
function syntax.lineOfLocation(location, uri, text)
	local source = text
	if location.uri ~= uri then
		local path = location.uri:gsub("^file://", "")
		source = fs.read(path)
	end
	if type(source) ~= "string" then return nil end
	local line = 1
	for _ in source:sub(1, math.max(0, location.start - 1)):gmatch("\n") do line = line + 1 end
	return line
end

--- What a name reads as, from the type behind it rather than from the syntax it was written with:
--- a global holding a table is a namespace, a name holding a function is a function.
---@param names lye.analyzer.Result
---@param name string
---@param offset integer
---@param at integer?
---@return string?
function syntax.readAsName(names, name, offset, at)
	---@type lye.analyzer.Variable?
	local variable = (at and names.byStart and names.byStart[at])
	or analyzer.lookupAt(names, name, offset)
	if variable then
		local held = analyzer.typeAt(names, variable, offset)
		if types.isFn(held) then return "function" end
		if variable.qualifier == "global" then
			-- `math` and `string` are globals the definitions describe as classes: a reader sees
			-- a namespace, not a class they could construct.
			return held:is(TYPE_KIND.class) and "namespace" or "variable"
		end
		if held:is(TYPE_KIND.class) then return "class" end
		return variable.qualifier == "param" and "parameter" or "variable"
	end
	-- A function declared in the definitions has no variable in the document: `print` and
	-- `setmetatable` are known by their signature.
	if names.signatures and names.signatures[name] then return "function" end
end

--- The last byte of a value expression. A `prefix` node spans the first byte of its name, so the
--- name's own length says where it ends. Everything else spans what it reads.
--- A grouped expression is the exception: the node spans its opening `(` alone, so its inner
--- expression's end is one byte short of where the value ends — and every reader of the text after
--- it, like the `:` of a method call, was one byte out because of that.
--- `result` may be an analysis (whose tree is `result.parser`) or the tree alone.
---@param result { parser: lye.Tree? }|lye.Tree
---@param node integer
function syntax.valueStop(result, node)
	local tree = result.parser or result
	local group = tree:group(node)
	if group then return syntax.valueStop(result, group) + 1 end
	local callee = tree:callee(node)
	if tree:kind(node) == AST_KIND.prefix and callee then
		return tree:start(node) + #callee - 1
	end
	return tree:stop(node)
end

--- How the value at a node is written, for a hover heading: `print`, `math.floor`, `p:add`. A call
--- node spans its arguments, so what it is called is read from the chain the arena recorded rather
--- than from the text under the cursor.
---@param result lye.analyzer.Result
---@param node integer
---@param source string
function syntax.writtenName(result, node, source)
	local tree = result.parser
	local field = tree:field(node)
	if field then
		local target = tree:target(node)
		local base = target and syntax.writtenName(result, target, source) or tree:callee(node) or ""
		return base .. (tree:is(node, AST_FLAG.METHOD) and ":" or ".") .. field
	end
	if tree:kind(node) == AST_KIND.call and tree:target(node) then
		return syntax.writtenName(result, assert(tree:target(node)), source)
	end
	local callee = tree:callee(node)
	if callee then return callee end
	return (source:sub(tree:start(node), syntax.valueStop(result, node)))
end

--- Where the name of an access starts: past the guard and the separator that introduce it. The
--- guard `?.` is two bytes and the `.`, `:` or `[` of the access itself is one more, so `a?.b`
--- names its field one byte later than `a.b`, and `a?.:m()` and `t?.[k]` two bytes later than
--- `a:m()` and `t[k]`. Reading the run as the single one it is without a guard named every guarded
--- field early — the name was there, and what was coloured was the byte before it.
---@param text string
---@param targetStop integer
function syntax.fieldStartAt(text, targetStop)
	local at = targetStop + 1
	-- Lua allows a suffix to start on the next line: `obj:method()` followed by a new line and
	-- spaces before `:other()`. Measuring from the receiver's last byte without skipping that
	-- whitespace pointed at the newline rather than the method name, leaving the name uncoloured.
	while at <= #text do
		local byte = text:byte(at)
		if byte == 32 or byte == 9 or byte == 10 or byte == 13 then
			at += 1
		elseif text:sub(at, at + 1) == "--" then
			-- A comment may sit between the receiver and the chained `:`, as it does after a
			-- chained call in the triangle example. Skip the comment as whitespace.
			local long = text:match("^%-%-%[(=*)%[", at)
			if long then
				local close = text:find("]" .. long .. "]", at + 4 + #long, true)
				at = close and close + #long + 2 or #text + 1
			else
				at = text:find("\n", at + 2, true) or #text + 1
			end
		else
			break
		end
	end
	if text:sub(at, at + 1) == "?." then at = at + 2 end
	local delimiter = text:sub(at, at)
	return (delimiter == "." or delimiter == ":" or delimiter == "[") and at + 1 or at
end

--- The expression node holding an offset, innermost first. Spans are enough: the arena already
--- says what each node is, so nothing is re-read from the text.
---
--- A hover also needs the literal nodes: a string inside `f("x")` is a string, while the call
--- around it is the function that takes one. Resolution elsewhere — `require` completion, a
--- definition lookup — asks for the expression node and leaves the literals out.
---@param result lye.analyzer.Result
---@param offset integer
---@param withLiterals boolean? include strings, numbers, booleans and table constructors
function syntax.nodeAtScan(result, offset, withLiterals)
	local tree = result.parser
	local found
	for id = 1, tree:nodeCount() do
		local kind = tree:kind(id)
		local isValue = kind == AST_KIND.prefix or kind == AST_KIND.index or kind == AST_KIND.call
		if withLiterals and (kind == AST_KIND.string or kind == AST_KIND.literal
			or kind == AST_KIND.number or kind == AST_KIND.table) then
			isValue = true
		end
		local start, stop = tree:start(id), tree:stop(id)
		if isValue and start <= offset and offset <= stop + 1 then
			-- The innermost: the latest start, and among those the shortest span.
			if not found or start > tree:start(found)
			or (start == tree:start(found) and stop < tree:stop(found)) then
				found = id
			end
		end
	end
	return found
end

--- The value nodes of a tree, sorted by start, built once per tree and per literal choice. A
--- position query used to scan every node of the file, and an index asks one for every byte: the
--- answer is the same, found by a binary search over the starts and a walk back over the nodes
--- that began before the offset and still enclose it.
---@type table<lye.Tree, { [boolean]: { ids: integer[], starts: integer[], stops: integer[], reach: integer[] } }>
local nodeIndexes = setmetatable({}, { __mode = "k" })

---@param tree lye.Tree
---@param withLiterals boolean
local function valueNodes(tree, withLiterals)
	local byChoice = nodeIndexes[tree]
	if not byChoice then
		byChoice = {}
		nodeIndexes[tree] = byChoice
	end
	local held = byChoice[withLiterals]
	if held then return held end
	local ids = {}
	for id = 1, tree:nodeCount() do
		local kind = tree:kind(id)
		if kind == AST_KIND.prefix or kind == AST_KIND.index or kind == AST_KIND.call
			or (withLiterals and (kind == AST_KIND.string or kind == AST_KIND.literal
				or kind == AST_KIND.number or kind == AST_KIND.table)) then
			ids[#ids + 1] = id
		end
	end
	-- Sorted the way the scan prefers its answer: by start, then the shortest span, then the
	-- earliest id, so the last enclosing entry at the latest start is the scan's pick.
	table.sort(ids, function(left, right)
		local leftStart, rightStart = tree:start(left), tree:start(right)
		if leftStart ~= rightStart then return leftStart < rightStart end
		local leftStop, rightStop = tree:stop(left), tree:stop(right)
		if leftStop ~= rightStop then return leftStop > rightStop end
		return left > right
	end)
	local starts, stops, reach = {}, {}, {}
	local farthest = -1
	for index, id in ipairs(ids) do
		starts[index], stops[index] = tree:start(id), tree:stop(id)
		-- The farthest any node up to this one reaches: a walk back stops once nothing behind it
		-- can still enclose the offset.
		if stops[index] > farthest then farthest = stops[index] end
		reach[index] = farthest
	end
	held = { ids = ids, starts = starts, stops = stops, reach = reach }
	byChoice[withLiterals] = held
	return held
end

---@param result lye.analyzer.Result
---@param offset integer
---@param withLiterals boolean? include strings, numbers, booleans and table constructors
function syntax.nodeAt(result, offset, withLiterals)
	local nodes = valueNodes(result.parser, withLiterals == true)
	local starts, stops, reach, ids = nodes.starts, nodes.stops, nodes.reach, nodes.ids
	-- The last node starting at or before the offset.
	local low, high = 1, #ids
	local last = 0
	while low <= high do
		local middle = bit.rshift(low + high, 1)
		if starts[middle] <= offset then
			last = middle
			low = middle + 1
		else
			high = middle - 1
		end
	end
	-- Walking back from it, the first node that encloses the offset has the latest start; among
	-- nodes of that start the sort put the shortest last, so it is met first.
	for index = last, 1, -1 do
		if reach[index] + 1 < offset then return nil end
		if offset <= stops[index] + 1 then return ids[index] end
	end
	return nil
end

--- The name written at an offset, read from the source: an identifier, dotted if it is one.
---@param source string
---@param offset integer
function syntax.writtenAt(source, offset)
	local at = offset
	if not source:sub(at, at):match("[%w_%.]") and source:sub(at - 1, at - 1):match("[%w_%.]") then
		at = at - 1
	end
	if not source:sub(at, at):match("[%w_%.]") then return nil end
	local from, to = at, at
	while from > 1 and source:sub(from - 1, from - 1):match("[%w_%.]") do from = from - 1 end
	while to < #source and source:sub(to + 1, to + 1):match("[%w_%.]") do to = to + 1 end
	return source:sub(from, to)
end

--- The name an offset sits under, when it sits inside a doc annotation rather than in code.
---@param names lye.analyzer.Result
---@param source string
---@param offset integer
---@return string? name
---@return lye.doc.Annotation? annotation
function syntax.nameInAnnotation(names, source, offset)
	for _, annotation in ipairs(names.doc and names.doc.annotations or {}) do
		if annotation.nameStart and annotation.nameStop
			and offset >= annotation.nameStart and offset <= annotation.nameStop then
			-- The name the annotation declares is a declaration in its own right: `---@field call`
			-- is where the field is, and `---@class App` where the class is.
			return syntax.writtenAt(source, offset), annotation
		end
		local from, to = annotation.typeStart, annotation.typeStop
		if not from or not to or offset < from or offset > to then
			from, to = annotation.start, annotation.stop
			if offset < from or offset > to then from = nil end
		end
		if from then return syntax.writtenAt(source, offset), nil end
	end
end

--- The span of the word an offset sits in, extended over the `%w_%.` characters around it.
---@param source string
---@param offset integer
---@return integer? from
---@return integer? to
function syntax.wordSpan(source, offset)
	local at = offset
	if not source:sub(at, at):match("[%w_%.]") and source:sub(at - 1, at - 1):match("[%w_%.]") then
		at = at - 1
	end
	if not source:sub(at, at):match("[%w_%.]") then return nil end
	local from, to = at, at
	while from > 1 and source:sub(from - 1, from - 1):match("[%w_%.]") do from = from - 1 end
	while to < #source and source:sub(to + 1, to + 1):match("[%w_%.]") do to = to + 1 end
	return from, to
end

--- A declaration shown as a type rather than as the annotations that wrote it: classes as a
--- class shape with their fields, aliases as an alias and unions as a union. The text is fenced
--- as Lua so clients that highlight hover code still colour comments, strings and numbers.
---@param lines string the class/alias declaration read from the index
---@return string? declaration
---@return string? documentation

return syntax
