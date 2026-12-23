--[[
	The per-tree structural index every editor feature reads. One packed row table holds the
	value nodes in source order; the same preparation records call spans, field uses and
	declaration lookups so features binary-search a map instead of walking the tree per request.
]]

local ffi = require("ffi")
local layout = require("lye-lexer.layout")
local ast = require("lye-parser.ast")
local AST_KIND, AST_FLAG, AST_STR = ast.KIND, ast.FLAG, ast.STR
local analyzer = require("lye-engine")
local lexer = require("lye-lexer")
local KIND = lexer.KIND
local types = require("lye-types")
local TYPE_KIND = types.KIND
local fs = require("fs")
local Parser = require("lye-parser")
local doc = require("lye-doc")
local resolver = require("lye-resolve")
local Uri = require("lye-resolve.uri")

local INDEX = layout.declare("semantic.index", {
	start = "uint32", stop = "uint32", node = "uint32", reach = "uint32",
}, { pad = 8, initial = 64 })

local semantic = {}

---@class lye.SemanticFieldSpan
---@field start integer
---@field stop integer

---@class lye.SemanticDeclaration
---@field index integer
---@field start integer
---@field stop integer
---@field qualifier string

---@class lye.SemanticNodeIndex
---@field count integer
---@field capacity integer
---@field start ffi.array<ffi.uint32_t>
---@field stop ffi.array<ffi.uint32_t>
---@field node ffi.array<ffi.uint32_t>
---@field reach ffi.array<ffi.uint32_t>

---@class lye.SemanticMap
---@field calls integer[]
---@field callsSorted integer[]
---@field callReach integer[]
---@field fieldsByName table<string, lye.SemanticFieldSpan[]>
---@field declarationsByName table<string, lye.SemanticDeclaration[]>
---@field indexes table<boolean, lye.SemanticNodeIndex>

---@type table<lye.Tree, lye.SemanticMap>
local maps = setmetatable({}, { __mode = "k" })
---@type table<integer, lye.Tree>
local lastTree = setmetatable({}, { __mode = "v" })

---@param tree lye.Tree
---@param left integer
---@param right integer
---@return boolean
local function compareNode(tree, left, right)
	local leftStart, rightStart = tree:start(left), tree:start(right)
	if leftStart ~= rightStart then return leftStart < rightStart end
	local leftStop, rightStop = tree:stop(left), tree:stop(right)
	if leftStop ~= rightStop then return leftStop > rightStop end
	return left < right
end

---@param tree lye.Tree
---@param withLiterals boolean
---@return lye.SemanticNodeIndex
local function buildIndex(tree, withLiterals)
	local ids = {}
	for id = 1, tree:nodeCount() do
		local kind = tree:kind(id)
		if kind == AST_KIND.prefix or kind == AST_KIND.index or kind == AST_KIND.call
			or (withLiterals and (kind == AST_KIND.string or kind == AST_KIND.literal
				or kind == AST_KIND.number or kind == AST_KIND.table)) then
			ids[#ids + 1] = id
		end
	end
	table.sort(ids, function(left, right) return compareNode(tree, left, right) end)
	local index = { count = #ids, capacity = #ids } --[[@as lye.SemanticNodeIndex]]
	INDEX.allocate(index, index.capacity)
	local capacity = #ids > 0 and #ids or 1
	index.capacity = capacity
	index.count = #ids
	local starts, stops, nodes, reach = index.start, index.stop, index.node, index.reach
	local farthest = 0
	for at = 1, #ids do
		local id = assert(ids[at])
		local start, stop = tree:start(id), tree:stop(id)
		starts[at], stops[at], nodes[at] = start, stop, id
		if stop > farthest then farthest = stop end
		reach[at] = farthest
	end
	return index
end

---@param tree lye.Tree
---@return lye.SemanticMap
local function mapOf(tree)
	local held = maps[tree]
	if held then return held end
	local map = {
		calls = {}, callsSorted = {}, callReach = {},
		fieldsByName = {}, declarationsByName = {}, indexes = {},
	} --[[@as lye.SemanticMap]]
	maps[tree] = map
	for id = 1, tree:nodeCount() do
		local kind = tree:kind(id)
		if kind == AST_KIND.index or kind == AST_KIND.call then
			local field = tree:field(id)
			if field then
				local list = map.fieldsByName[field] or {}
				map.fieldsByName[field] = list
				list[#list + 1] = { start = tree:start(id), stop = tree:stop(id) }
			end
			if kind == AST_KIND.call then map.calls[#map.calls + 1] = id end
		end
	end
	for at = 1, #map.calls do map.callsSorted[at] = map.calls[at] end
	table.sort(map.callsSorted, function(left, right) return compareNode(tree, left, right) end)
	local farthest = 0
	for at = 1, #map.callsSorted do
		local stop = tree:stop(map.callsSorted[at])
		if stop > farthest then farthest = stop end
		map.callReach[at] = farthest
	end
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		local name = declaration:name()
		if name then
			local suffix = name:match("([^%.:]+)$")
			if suffix then
				local list = map.declarationsByName[suffix] or {}
				map.declarationsByName[suffix] = list
				list[#list + 1] = {
					index = index, start = declaration:start(), stop = declaration:stop(),
					qualifier = declaration:qualifier(),
				}
			end
		end
	end
	return map
end

--- Drop every prepared map but the tree the last query read.
---@return nil
function semantic.release()
	for tree in pairs(maps) do
		if tree ~= lastTree[1] then maps[tree] = nil end
	end
	lastTree[1] = nil
end

---@param result lye.engine.Result
---@param offset integer
---@param withLiterals boolean?
---@return integer?
function semantic.nodeAt(result, offset, withLiterals)
	local tree = result.parser
	lastTree[1] = tree
	local map = mapOf(tree)
	local key = withLiterals == true
	local index = map.indexes[key]
	if index == nil then
		index = buildIndex(tree, key)
		map.indexes[key] = index
	end
	local starts, stops, nodes, reach = index.start, index.stop, index.node, index.reach
	local low, high, last = 1, index.count, 0
	while low <= high do
		local middle = math.floor((low + high) / 2)
		if starts[middle] <= offset then last = middle; low = middle + 1
		else high = middle - 1 end
	end
	for at = last, 1, -1 do
		if reach[at] + 1 < offset then return nil end
		if offset <= stops[at] + 1 then return nodes[at] end
	end
	return nil
end

---@param parsed lye.Tree
---@param token lye.lexer.ffi.token
---@param name string
---@return boolean
function semantic.fieldUseAt(parsed, token, name)
	local source = parsed.source or ""
	local at = token.start - 1
	while at >= 1 and source:sub(at, at):match("%s") do at = at - 1 end
	local separator = at >= 1 and source:sub(at, at) or ""
	if separator ~= "." and separator ~= ":" then return false end
	local list = mapOf(parsed).fieldsByName[name]
	if list == nil then return false end
	for index = 1, #list do
		local held = list[index]
		if token.start >= held.start and token.stop <= held.stop then return true end
	end
	return false
end

---@param parsed lye.Tree
---@param name string
---@return lye.SemanticDeclaration[]
function semantic.declarationsNamed(parsed, name)
	return mapOf(parsed).declarationsByName[name] or {}
end

---@param tree lye.Tree
---@param offset integer
---@return integer?
function semantic.callAt(tree, offset)
	lastTree[1] = tree
	local map = mapOf(tree)
	local calls = map.callsSorted
	local low, high, last = 1, #calls, 0
	while low <= high do
		local middle = math.floor((low + high) / 2)
		if tree:start(assert(calls[middle])) <= offset then last = middle; low = middle + 1
		else high = middle - 1 end
	end
	for at = last, 1, -1 do
		if assert(map.callReach[at]) + 1 < offset then return nil end
		local id = assert(calls[at])
		if offset <= tree:stop(id) + 1 then return id end
	end
	return nil
end

---@param tree lye.Tree
---@return integer[]
function semantic.calls(tree)
	return mapOf(tree).calls
end

---@param result lye.Tree
---@param offset integer
---@return lye.lexer.ffi.token? token
function semantic.tokenAt(result, offset)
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
---@return boolean
function semantic.isValueToken(token)
	local kind = token.kind
	return kind == KIND.name or kind == KIND.number or kind == KIND.string or kind == KIND.keyword
end

---@param result lye.Tree
---@param offset integer
---@return string? name
---@return lye.lexer.ffi.token?
function semantic.nameAt(result, offset)
	local token = semantic.tokenAt(result, offset)
	if token and token.kind == KIND.name then return result.tokens.texts[token.index], token end
end


--- The declaration a name at an offset refers to. The analyzer already resolves names
--- through the scope chain, so this asks it instead of repeating the search with looser rules:
--- two resolvers can disagree about which declaration shadows which.
---@param names lye.engine.Result
---@param offset integer
---@return lye.Declaration?
function semantic.declarationFor(names, offset)
	local name, token = semantic.nameAt(names.parser, offset)
	if not name or not token then return nil end
	-- A field is not a lexical name, even when a variable of the same spelling is in scope.
	---@type lye.engine.Variable?
	local variable
	if not semantic.fieldUseAt(names.parser, token, name) then
		variable = analyzer.lookupAt(names, name, offset)
	end
	if variable then return variable.declaration end
	-- A `function t.m()` is declared under its dotted name, which no plain lookup reaches.
	-- A field declaration only names its own final token, so the fallback may answer the token
	-- it declares; any later use of another owner's `.m` is a field read the type engine resolves,
	-- not that declaration. A plain global function keeps answering its later uses by name.
	local declarations = semantic.declarationsNamed(names.parser, name)
	for index = #declarations, 1, -1 do
		local held = declarations[index]
		if held.start <= offset then
			if held.qualifier == "field" then
				if offset <= held.stop then return names.parser:declarationAt(held.index) end
			elseif held.qualifier == "global" then
				return names.parser:declarationAt(held.index)
			end
		end
	end
end

--- The line a location sits on in a URI's text, counting from 1.
---@param location lye.DefinitionLocation
---@param uri string
---@param text string
---@return integer?
function semantic.lineOfLocation(location, uri, text)
	local source = text
	if location.uri ~= uri then
		source = fs.read(Uri.toPath(location.uri))
	end
	if type(source) ~= "string" then return nil end
	local line = 1
	for _ in source:sub(1, math.max(0, location.start - 1)):gmatch("\n") do line = line + 1 end
	return line
end

--- What a name reads as, from the type behind it rather than from the syntax it was written with:
--- a global holding a table is a namespace, a name holding a function is a function.
---@param names lye.engine.Result
---@param name string
---@param offset integer
---@param at integer?
---@return string?
function semantic.readAsName(names, name, offset, at)
	---@type lye.engine.Variable?
	local variable = (at and names.byStart and names.byStart[at])
	or analyzer.lookupAt(names, name, offset)
	if variable then
		local held = analyzer.typeAt(names, variable, offset)
		if held and analyzer.isFn(held) then return "function" end
		if variable.qualifier == "global" then
			-- `math` and `string` are globals the definitions describe as classes: a reader sees
			-- a namespace, not a class they could construct.
			return held and analyzer.isKind(held, TYPE_KIND.class) and "namespace" or "variable"
		end
		if held and analyzer.isKind(held, TYPE_KIND.class) then return "class" end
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
---@param tree lye.Tree
---@param node integer
---@return integer
function semantic.valueStop(tree, node)
	local group = tree:group(node)
	if group then return semantic.valueStop(tree, group) + 1 end
	local callee = tree:callee(node)
	if tree:kind(node) == AST_KIND.prefix and callee then
		return tree:start(node) + #callee - 1
	end
	return tree:stop(node)
end

--- How the value at a node is written, for a hover heading: `print`, `math.floor`, `p:add`. A call
--- node spans its arguments, so what it is called is read from the chain the arena recorded rather
--- than from the text under the cursor.
---@param result { parser: lye.Tree }
---@param node integer
---@param source string
---@return string
function semantic.writtenName(result, node, source)
	local tree = result.parser
	local field = tree:field(node)
	if field then
		local target = tree:target(node)
		local base = target and semantic.writtenName(result, target, source) or tree:callee(node) or ""
		return base .. (tree:is(node, AST_FLAG.METHOD) and ":" or ".") .. field
	end
	if tree:kind(node) == AST_KIND.call and tree:target(node) then
		return semantic.writtenName(result, assert(tree:target(node)), source)
	end
	local callee = tree:callee(node)
	if callee then return callee end
	return (source:sub(tree:start(node), semantic.valueStop(tree, node)))
end

--- Where the name of an access starts: past the guard and the separator that introduce it. The
--- guard `?.` is two bytes and the `.`, `:` or `[` of the access itself is one more, so `a?.b`
--- names its field one byte later than `a.b`, and `a?.:m()` and `t?.[k]` two bytes later than
--- `a:m()` and `t[k]`. Reading the run as the single one it is without a guard named every guarded
--- field early — the name was there, and what was coloured was the byte before it.
---@param text string
---@param targetStop integer
---@return integer
function semantic.fieldStartAt(text, targetStop)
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


--- The name written at an offset, read from the source: an identifier, dotted if it is one.
---@param source string
---@param offset integer
---@return string?
function semantic.writtenAt(source, offset)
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
---@param names lye.engine.Result
---@param source string
---@param offset integer
---@return string? name
---@return lye.doc.Annotation? annotation
function semantic.nameInAnnotation(names, source, offset)
	for _, annotation in ipairs(names.doc and names.doc.annotations or {}) do
		if annotation.nameStart and annotation.nameStop
			and offset >= annotation.nameStart and offset <= annotation.nameStop then
			-- The name the annotation declares is a declaration in its own right: `---@field call`
			-- is where the field is, and `---@class App` where the class is.
			return semantic.writtenAt(source, offset), annotation
		end
		local from, to = annotation.typeStart, annotation.typeStop
		if not from or not to or offset < from or offset > to then
			from, to = annotation.start, annotation.stop
			if offset < from or offset > to then from = nil end
		end
		if from then return semantic.writtenAt(source, offset), nil end
	end
end

--- The span of the word an offset sits in, extended over the `%w_%.` characters around it.
---@param source string
---@param offset integer
---@return integer? from
---@return integer? to
function semantic.wordSpan(source, offset)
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

---@param result lye.engine.Result
---@param idx integer?
---@param offset integer
---@return integer?
function semantic.typeOfExpression(result, idx, offset)
	if not idx then return nil end
	local tree = result.parser
	-- The checker types every expression node, including a group, an `or`, and a call whose
	-- generic bound belongs to the call: that answer is the one the reader sees.
	local checked = analyzer.typeAtNode(result, idx)
	if checked then return checked end
	local kind = tree:kind(idx)
	-- A group is the expression it holds: `(s:gsub("%s+", "")):gsub(...)` calls `gsub` on the string
	-- the inner call returned, and `("a b"):gsub(...)` on a string literal.
	if kind == AST_KIND.prefix then
		local group = tree:group(idx)
		if group then return semantic.typeOfExpression(result, group, offset) end
		local callee = tree:callee(idx)
		local variable = callee
			and (result.byStart and result.byStart[tree:start(idx)]
			or analyzer.lookupAt(result, callee, offset))
		return variable and analyzer.typeAt(result, variable, offset) or nil
	end
	if kind == AST_KIND.string then return analyzer.base("string") end
	if kind == AST_KIND.index then
		local target = tree:target(idx)
		local field = target and tree:field(idx)
		if field then
			local base = semantic.typeOfExpression(result, target, offset)
			-- `s?.field` only reads when `s` is not nil, so the guarded access's base is the
			-- truthy member; without this the value carries the receiver's nil into the field.
			if base and tree:is(idx, AST_FLAG.SAFE) then base = analyzer.narrowTruthy(base) end
			if base then
				-- Through the analyzer rather than the type alone, so what the environment arranges is
				-- applied as well: a string reads the `string` table's fields, which is what makes
				-- `s.upper` the function it is rather than the string a bare index of one gives.
				local baseName = tree:kind(target) == AST_KIND.prefix and tree:callee(target) or nil
				return analyzer.fieldTypeAt(result, base, baseName, field, offset)
			end
		end
	end
	if kind == AST_KIND.binary then
		-- A value written as an expression is still a value: `(s or ""):lower()` calls a method on
		-- what the `or` gave. Only `prefix`, `index`, `call` and a literal were read here, so a
		-- grouped `or` — the shape a writer reaches for exactly when a value may be absent —
		-- resolved to nothing at all.
		local left = semantic.typeOfExpression(result, tree:left(idx), offset)
		local right = semantic.typeOfExpression(result, tree:right(idx), offset)
		if left and right then return analyzer.binaryResult(tree:op(idx) or "", left, right) end
		return nil
	end
	if kind == AST_KIND.call then
		-- A generic result belongs to the call rather than to the function, so the analyzer's
		-- binding is read first and the callee's own return type is the fallback.
		local bound = result.callTypes and result.callTypes[idx]
		if bound then return bound end
		-- The checker types the call node itself: `require("ffi")` is the module table, and a
		-- generic or overloaded call is the value the checker selected, not the callee's `any`.
		local checked = analyzer.typeAtNode(result, idx)
		if checked then return checked end
		local target = tree:target(idx)
		local field = tree:field(idx)
		if field and target then
			local base = semantic.typeOfExpression(result, target, offset)
			-- The analyzer's answer, so a string receiver gives the function the `string` table
			-- holds: `s:sub(2):upper()` is a string either way, and reading the field off the type
			-- alone gives back the string for both halves of the chain.
			local baseName = tree:kind(target) == AST_KIND.prefix and tree:callee(target) or nil
			if base then
				local called = analyzer.fieldTypeAt(result, base, baseName, field, offset)
				if called then
					if analyzer.isFn(called) then return analyzer.returnsOf(called) end
				end
			end
		else
			-- A dotted call keeps its field on the node it targets, so what is being called is that
			-- field rather than the name the call itself carries: `string.gsub(s, " ", "-")` is
			-- read off the `string` table, and `string.gsub(s, " ", "-"):upper()` of its result.
			if target and tree:kind(target) == AST_KIND.index and tree:field(target) then
				local base = semantic.typeOfExpression(result, tree:target(target), offset)
				local owner = tree:target(target)
				local baseName = owner and tree:kind(owner) == AST_KIND.prefix and tree:callee(owner) or nil
				if base then
					local fieldName = assert(tree:field(target))
					local called = analyzer.fieldTypeAt(result, base, baseName, fieldName, offset)
					if called then
						if analyzer.isFn(called) then return analyzer.returnsOf(called) end
					end
				end
			else
				local callee = tree:callee(idx)
				---@type lye.engine.Variable?
				local variable = callee and analyzer.lookupAt(result, callee, offset)
				if variable then
					local called = analyzer.typeAt(result, variable, offset)
					if called and analyzer.isFn(called) then return analyzer.returnsOf(called) end
				end
			end
		end
	end
end

--- The function a call's field holds, rather than the value the call returns. Hovering the name
--- of `queue:submit` is asking what `submit` is, and a void method otherwise looked like its `any`
--- result.
---@param result lye.engine.Result
---@param node integer
---@param offset integer
---@return integer?
function semantic.fieldTypeOf(result, node, offset)
	local tree = result.parser
	if tree:kind(node) ~= AST_KIND.call then return nil end
	local field = tree:field(node)
	local target = tree:target(node)
	if not field or not target then return nil end
	local base = semantic.typeOfExpression(result, target, offset)
	if not base then return nil end
	if tree:is(node, AST_FLAG.SAFE) then
		base = analyzer.narrowTruthy(base)
		if base == nil then return nil end
	end
	local baseName = tree:kind(target) == AST_KIND.prefix and tree:callee(target) or nil
	return analyzer.fieldTypeAt(result, base, baseName, field, offset)
end

--- The key of a table field written at an offset: the table node, the field name, and the token
--- span of the key. A hover over `type` in `{ type = "open" }` is asking about the field the
--- table's expected type declares, not about the word.
---@param result lye.engine.Result
---@param offset integer
---@return integer? tableIdx
---@return string? fieldName
---@return integer? from
---@return integer? to
function semantic.tableKeyAt(result, offset)
	local tree = result.parser
	for index = 1, tree:kindCount(AST_KIND.table) do
		local tableIdx = tree:kindAt(AST_KIND.table, index)
		local count = tree:mapCount(tableIdx)
		for at = 1, count do
			local tokenIdx = tree:mapAnchor(tableIdx, at)
			local token = tokenIdx and tree.tokens.arena[tokenIdx]
			if token and offset >= token.start - 1 and offset <= token.stop + 1 then
				return tableIdx, tree:mapName(tableIdx, at), token.start, token.stop
			end
		end
	end
end

--- The declaration a value's own index belongs to, by the value it initializes.
---@param result lye.engine.Result
---@param idx integer
---@return lye.engine.Variable?
function semantic.declarationVariableOf(result, idx)
	local tree = result.parser
	for at = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(at)
		if declaration:valueIndex() == idx then
			local held = result.byStart
			return held and held[declaration:start()] or nil
		end
	end
end

--- The function a call calls: a method's field, or the value the callee expression holds.
---@param result lye.engine.Result
---@param call integer
---@param offset integer
---@return integer?
local function calledFunction(result, call, offset)
	local tree = result.parser
	local callee = semantic.fieldTypeOf(result, call, offset)
		or semantic.typeOfExpression(result, tree:target(call), offset)
	if callee and not analyzer.isFn(callee) then callee = analyzer.narrowTruthy(callee) end
	return callee and analyzer.isFn(callee) and callee or nil
end

--- The type one function shape gives the argument written at `position` of a call.
---@param result lye.engine.Result
---@param shape integer
---@param call integer
---@param position integer
---@param offset integer
---@return integer?
local function parameterFor(result, shape, call, position, offset)
	local tree = result.parser
	-- A method call's first written argument is the second parameter: the receiver is
	-- parameter 1 when it is assignable to it, the same alignment the checker uses.
	local at = position
	if tree:is(call, AST_FLAG.METHOD) then
		local receiver = semantic.typeOfExpression(result, tree:target(call), offset)
		local first = analyzer.paramAt(shape, 1)
		if first ~= nil and first ~= 0 and receiver and analyzer.isAssignable(receiver, first) then
			at = position + 1
		end
	end
	if at <= analyzer.paramCount(shape) then return analyzer.paramAt(shape, at) end
	return analyzer.isVariadic(shape) and analyzer.variadicType(shape) or nil
end

--- The types a call accepts at `position`, one for each overload the arguments before it leave
--- possible.
---@param result lye.engine.Result
---@param call integer
---@param position integer
---@param offset integer
---@return integer[]
function semantic.expectedArguments(result, call, position, offset)
	local tree = result.parser
	---@type integer[]
	local expected = {}
	local callee = calledFunction(result, call, offset)
	if not callee then return expected end
	for index = 0, analyzer.overloadCount(callee) do
		local shape = index == 0 and callee or analyzer.overloadAt(callee, index)
		local isPossible = true
		for before = 1, position - 1 do
			local wanted = parameterFor(result, shape, call, before, offset)
			local actual = semantic.typeOfExpression(result, tree:argAt(call, before), offset)
			if wanted and actual and not analyzer.isAssignable(actual, wanted) then
				isPossible = false
				break
			end
		end
		local wanted = isPossible and parameterFor(result, shape, call, position, offset) or nil
		if wanted then expected[#expected + 1] = wanted end
	end
	return expected
end

--- The type a value is written to become. A table handed to a call takes the parameter's type, a
--- table written as a result takes the return's, and one assigned to a typed name is that type:
--- this is what the fields a writer leaves out are checked against, read here for the hover.
---@param result lye.engine.Result
---@param idx integer
---@param offset integer
---@param seen table<integer, boolean>? the values already walked, so a self-nesting table ends
---@return integer?
function semantic.expectedTypeOf(result, idx, offset, seen)
	local tree = result.parser
	local parent = tree:parent(idx)
	if not parent then return nil end
	seen = seen or {}
	if seen[idx] then return nil end
	seen[idx] = true
	local parentKind = tree:kind(parent)

	if parentKind == AST_KIND.table then
		---@type string?
		local fieldName
		for at = 1, tree:mapCount(parent) do
			if tree:mapValue(parent, at) == idx then fieldName = tree:mapName(parent, at) break end
		end
		if not fieldName then return nil end
		local expected = semantic.expectedTypeOf(result, parent, offset, seen)
		return expected and analyzer.fieldOf(expected, fieldName)
	end

	if parentKind == AST_KIND.localName then
		local variable = semantic.declarationVariableOf(result, idx)
		if not variable then return nil end
		local held = variable.declaredType
		if held == nil or held == 0 or analyzer.isAny(held) or analyzer.isMutable(held) then
			held = analyzer.typeAt(result, variable, offset)
		end
		return held
	end

	if parentKind == AST_KIND.returnStmt then
		local fn = tree:parent(parent)
		while fn and tree:kind(fn) ~= AST_KIND["function"] do fn = tree:parent(fn) end
		local variable = fn and semantic.declarationVariableOf(result, fn)
		if not variable then return nil end
		local held = analyzer.typeAt(result, variable, offset)
		if held and analyzer.isFn(held) then return analyzer.returnsOf(held) end
		return nil
	end

	if parentKind == AST_KIND.call then
		local position
		for at = 1, tree:argCount(parent) do
			if tree:argAt(parent, at) == idx then position = at break end
		end
		if not position then return nil end
		-- The checker keeps no contextual table per node; the parameter's declared type is
		-- what the call expects, and the field a table literal leaves out is read from it.
		local callee = calledFunction(result, parent, offset)
		return callee and parameterFor(result, callee, parent, position, offset)
	end

	if parentKind == AST_KIND.assignment then
		local target = tree:target(parent)
		if not target then return nil end
		local targetKind = tree:kind(target)
		if targetKind == AST_KIND.index and tree:field(target) then
			local base = semantic.typeOfExpression(result, tree:target(target), offset)
			return base and analyzer.fieldOf(base, assert(tree:field(target)))
		end
		if targetKind == AST_KIND.prefix and tree:callee(target) then
			local variable = analyzer.lookupAt(result, assert(tree:callee(target)), offset)
			return variable and analyzer.typeAt(result, variable, offset)
		end
	end
end

--- The one member of a union a table's discriminant names. A message is a union of kinds; the
--- table written with `type = "open"` is the `OpenMessage`, and its hover points at that class's
--- field rather than at all of them.
---@param expected integer?
---@param result lye.engine.Result
---@param idx integer
---@param offset integer
---@return integer?
function semantic.narrowByDiscriminant(expected, result, idx, offset)
	if expected == nil then return expected end
	local current = expected
	while true do
		local body = analyzer.aliasBody and analyzer.aliasBody(current) or nil
		if body == nil then break end
		current = body
	end
	if not analyzer.isKind(current, TYPE_KIND.union) then return current end
	-- The constructor's written `type` names the member before any shape is built: the
	-- checker's table type has the widening, the literal node has the value the union picks.
	local tree = result.parser
	local discriminant
	for at = 1, tree:mapCount(idx) do
		if tree:mapName(idx, at) == "type" then
			local value = tree:mapValue(idx, at)
			discriminant = value and analyzer.typeAtNode(result, value) or nil
			break
		end
	end
	-- Only a `type` the table itself writes discriminates. Falling back to the checked
	-- table's `type` field answers the absent fallback (an object's `nil`, a class's
	-- `unknown`, or a broad family the checker widened to), and comparing that against a
	-- member's own absent `type` matched whichever member the union row listed first.
	if not discriminant or discriminant == 0 then return current end
	-- Several members can name the same discriminant. Which one the row lists first is row
	-- allocation order, not the type: the narrowed answer is their union.
	local matches, count = {}, 0
	for index = 1, analyzer.memberCount(current) do
		local member = analyzer.memberAt(current, index)
		local wanted = analyzer.fieldTypeAt(result, member, nil, "type", offset)
		if wanted and analyzer.display(wanted) == analyzer.display(discriminant) then
			count = count + 1
			matches[count] = member
		end
	end
	if count == 0 then return current end
	if count == 1 then return matches[1] end
	return analyzer.union(matches, count)
end
---@class lye.WorkspaceMethod
---@field owner string
---@field name string
---@field start integer
---@field stop integer
---@field isMethod boolean?
---@field class string?

local methods = {}

--- The class each table name declares, from the class annotations in a file.
---@param source string
---@param annotations lye.doc.Annotation[]
---@return table<string, string>
function semantic.classOfTable(source, annotations)
	local found = {}
	for _, annotation in ipairs(annotations) do
		if annotation.tag == "class" then
			local className = (annotation.text or annotation.name or ""):match("^([^%s:<]+)")
			local rest = source:sub((annotation.stop or annotation.start) + 1)
			for line in rest:gmatch("([^\n]*)\n") do
				if not line:match("^%s*$") and not line:match("^%s*%-%-") then
					local global = line:match("^%s*([%w_%.]+)%s*=%s*{%s*}%s*$")
					-- `const` is the other spelling the dialect this checker reads declares a
					-- table with, and it survives lowering as written.
					local localName = line:match("^%s*local%s+([%w_%.]+)%s*=%s*{%s*}%s*$")
						or line:match("^%s*const%s+([%w_%.]+)%s*=%s*{%s*}%s*$")
					-- A constructor's result is the same link: `---@class App` over
					-- `local App = wonderland.app()` makes `function App:view` a method of the
					-- class, the same rule the analyzer reads a table literal by.
					local called = line:match("^%s*local%s+([%w_%.]+)%s*=%s*[%w_%.:]+%s*%b()%s*$")
						or line:match("^%s*const%s+([%w_%.]+)%s*=%s*[%w_%.:]+%s*%b()%s*$")
					local key = global or localName or called
					if className and key then found[key] = className end
					break
				end
			end
		end
	end
	return found
end

--- A token's text; the lexer keeps one entry per arena row.
---@param texts string[]
---@param at integer
---@return string
local function textAt(texts, at)
	return assert(texts[at])
end

--- Every method a file declares, in source order.
---@param source string
---@param annotations lye.doc.Annotation[]
---@param tokens lye.lexer.Tokens? the file's tokens, when the caller already read them
---@return lye.WorkspaceMethod[]
function semantic.methodScan(source, annotations, tokens)
	tokens = tokens or lexer.tokenize(source)
	local arena, texts = tokens.arena, tokens.texts
	local tokenCount = tokens.count
	local classes = semantic.classOfTable(source, annotations)
	---@type lye.WorkspaceMethod[]
	local found = {}
	---@param at integer
	local function afterComments(at)
		while at <= tokenCount do
			local token = arena[at]
			if not token or token.kind ~= KIND.comment then break end
			at += 1
		end
		return at
	end
	for index = 1, tokenCount do
		local token = arena[index]
		if token.kind == KIND.keyword and textAt(texts, index) == "function" then
			local first = afterComments(index + 1)
			if first <= tokenCount and arena[first].kind == KIND.name then
				local parts = { textAt(texts, first) }
				local last, isMethod = first, false
				while true do
					local separator = afterComments(last + 1)
					local text = separator <= tokenCount and textAt(texts, separator)
					if text ~= "." and text ~= ":" then break end
					local nameAt = afterComments(separator + 1)
					if nameAt > tokenCount or arena[nameAt].kind ~= KIND.name then break end
					isMethod = text == ":"
					parts[#parts + 1] = textAt(texts, nameAt)
					last = nameAt
				end
				if #parts > 1 then
					local owner = table.concat(parts, ".", 1, #parts - 1)
					local name = parts[#parts]
					found[#found + 1] = {
						owner = owner,
						name = name,
						start = arena[last].start,
						stop = arena[last].stop,
						isMethod = isMethod,
						class = classes[owner],
					}
				end
			end
		end
	end
	return found
end

local declarations = {}

---@class lye.language.Declaration
---@field name string
---@field start integer 1-based byte offset of the name
---@field stop integer inclusive byte offset of the name
---@field owner string? the written table/class the declaration belongs to
---@field class string? the annotated class the owner table stands for
---@field isField boolean? a field write or literal key rather than a callable method
---@field isMethod boolean? declared with `:`, so `self` is implicit
---@field binding integer? parser declaration id of the written base, when it is a local
---@field kind string? "method"|"field"|"literal"|"global"

---@class lye.language.AnnotationField
---@field name string
---@field class string? the class whose `---@field` line this is
---@field start integer
---@field stop integer

---@class lye.language.FileDeclarations
---@field symbols lye.language.Declaration[]
---@field annotations lye.language.AnnotationField[]
---@field classes table<string, string> table-local name -> annotated class name
---@field globals lye.language.Declaration[]

--- The owner a dotted function name belongs to: `T:m` and `T.m` both belong to `T`.
---@param name string?
---@return string?
local function functionOwner(name)
	if type(name) ~= "string" then return nil end
	return name:match("^(.*)[%.:][^%.:]+$")
end

--- The function node an expression sits in, walking registered parents and, when the node is
--- not adopted, the function spans as a fallback.
---@param tree lye.Tree
---@param node integer
---@return integer?
local function enclosingFunction(tree, node)
	local at = node
	for _ = 1, 256 do
		local parent = tree:parent(at)
		if not parent then break end
		if tree:kind(parent) == AST_KIND["function"] then return parent end
		at = parent
	end
	local position = tree:start(node)
	local best, bestSpan
	for index = 1, tree:kindCount(AST_KIND["function"]) do
		local candidate = tree:kindAt(AST_KIND["function"], index)
		local start, stop = tree:start(candidate), tree:stop(candidate)
		if start <= position and position <= stop then
			local span = stop - start
			if bestSpan == nil or span < bestSpan then best, bestSpan = candidate, span end
		end
	end
	return best
end

--- The field name an index access writes, in source coordinates.
---@param tree lye.Tree
---@param source string
---@param node integer
---@return string? name
---@return integer? start
---@return integer? stop
local function fieldSpan(tree, source, node)
	local field = tree:field(node)
	local target = tree:target(node)
	if not field or not target then return nil end
	local start = semantic.fieldStartAt(source, semantic.valueStop(tree, target))
	if source:sub(start, start + #field - 1) ~= field then
		local nodeStart, nodeStop = tree:start(node), tree:stop(node)
		if source:sub(nodeStop - #field + 1, nodeStop) == field then
			start = nodeStop - #field + 1
		else
			return nil
		end
	end
	return field, start, start + #field - 1
end

--- Read every field/class declaration the source writes.
---@param source string
---@param tree lye.Tree
---@param annotations lye.doc.Annotation[]?
---@param tokens lye.lexer.Tokens?
---@return lye.language.FileDeclarations
function semantic.scan(source, tree, annotations, tokens)
	annotations = annotations or {}
	local classes = semantic.classOfTable(source, annotations)
	---@type lye.language.Declaration[]
	local symbols = {}
	---@type lye.language.AnnotationField[]
	local annotationFields = {}
	---@type lye.language.Declaration[]
	local globals = {}
	local seen = {}
	---@param symbol lye.language.Declaration
	local function addSymbol(symbol)
		local key = tostring(symbol.start) .. ":" .. tostring(symbol.stop) .. ":" .. symbol.name
		if seen[key] then return end
		seen[key] = true
		symbols[#symbols + 1] = symbol
	end

	-- `---@field` lines: a field declaration belongs to the class annotation it follows.
	local class
	for _, annotation in ipairs(annotations) do
		if annotation.tag == "class" or annotation.tag == "interface" or annotation.tag == "alias"
			or annotation.tag == "opaque" then
			class = annotation.name
		elseif annotation.tag == "field" and class and annotation.name then
			annotationFields[#annotationFields + 1] = {
				name = annotation.name,
				class = class,
				start = annotation.nameStart or annotation.start,
				stop = annotation.nameStop or annotation.stop,
			}
		end
	end

	-- The table local each table literal initialises, so a field written in the literal can be
	-- found from `t.field` without asking the type checker first.
	---@type table<integer, { owner: string?, class: string?, binding: integer? }>
	local tableOwners = {}
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		local value = declaration:valueIndex()
		local name = declaration:name()
		if value and name and tree:kind(value) == AST_KIND.table then
			tableOwners[value] = {
				owner = name, class = classes[name], binding = declaration:index(),
			}
		end
		if name and (declaration:qualifier() == "global") and not name:find("[%.:]") then
			globals[#globals + 1] = {
				name = name, start = declaration:start(), stop = declaration:stop(),
				kind = "global", isField = true,
			}
		end
	end

	-- Functions and the field writes the method index already sees on annotated classes.
	local scanned = semantic.methodScan(source, annotations, tokens or tree.tokens)
	for _, method in ipairs(scanned) do
		addSymbol({
			name = method.name,
			start = method.start,
			stop = method.stop,
			owner = method.owner,
			class = method.class,
			isMethod = method.isMethod,
			kind = "method",
		})
	end

	-- Assignments: field writes and global semantic. The parser records every assignment and
	-- its targets, so an unannotated `t.x = ...` is as readable as an annotated one.
	for index = 1, tree:kindCount(AST_KIND.assignment) do
		local assignment = tree:kindAt(AST_KIND.assignment, index)
		local targetCount = tree:targetCount(assignment)
		for targetIndex = 1, targetCount do
			local target = tree:targetAt(assignment, targetIndex)
			local kind = tree:kind(target)
			if kind == AST_KIND.index then
				local name, start, stop = fieldSpan(tree, source, target)
				if name and start and stop then
					local base = tree:target(target)
					local baseName = base and tree:kind(base) == AST_KIND.prefix and tree:callee(base) or nil
					local binding = base and tree:bindingOf(base) or 0
					local owner = baseName
					local className
					if baseName == "self" then
						local fn = enclosingFunction(tree, target)
						local fnName = fn and tree:name(fn) or nil
						owner = functionOwner(fnName)
						className = owner and classes[owner] or owner
					elseif baseName then
						className = classes[baseName]
					end
					addSymbol({
						name = name, start = start, stop = stop,
						owner = owner, class = className,
						binding = binding ~= 0 and binding or nil,
						isField = true, kind = "field",
					})
				end
			elseif kind == AST_KIND.prefix then
				local name = tree:callee(target)
				local binding = tree:bindingOf(target)
				if name and binding == 0 then
					local start = tree:start(target)
					local stop = semantic.valueStop(tree, target)
					globals[#globals + 1] = {
						name = name, start = start, stop = stop, kind = "global", isField = true,
					}
					local value = tree:targetValueAt(assignment, targetIndex)
					if value and tree:kind(value) == AST_KIND.table then
						tableOwners[value] = { owner = name, class = classes[name] }
					end
				end
			end
		end
	end

	-- Fields written in table literals: `{ field = value }` and `{ ["field"] = value }`.
	for index = 1, tree:kindCount(AST_KIND.table) do
		local table = tree:kindAt(AST_KIND.table, index)
		local tableOwner = tableOwners[table]
		local count = tree:fieldCount(table)
		for fieldIndex = 1, count do
			local kind = tree:fieldKind(table, fieldIndex)
			local name = tree:fieldName(table, fieldIndex)
			local start = tree:fieldNameStart(table, fieldIndex)
			local stop = tree:fieldNameStop(table, fieldIndex)
			if kind == "key" then
				local key = tree:fieldKey(table, fieldIndex)
				if key and tree:kind(key) == AST_KIND.string then
					local value = tree:value(key)
					if type(value) == "string" then
						name = value
						start = tree:start(key)
						stop = tree:stop(key)
						if source:sub(start, start) == '"' or source:sub(start, start) == "'" then
							start = start + 1
							stop = stop - 1
						end
					else
						name = nil
					end
				end
			elseif kind ~= "name" then
				name = nil
			end
			if name and start and stop and start <= stop then
				addSymbol({
					name = name, start = start, stop = stop,
					owner = tableOwner and tableOwner.owner or nil,
					class = tableOwner and tableOwner.class or nil,
					binding = tableOwner and tableOwner.binding or nil,
					isField = true, kind = "literal",
				})
			end
		end
	end

	-- Stable source order for choosing the declaration that creates a field.
	table.sort(symbols, function(left, right)
		if left.start ~= right.start then return left.start < right.start end
		return left.stop < right.stop
	end)
	table.sort(globals, function(left, right) return left.start < right.start end)
	return {
		symbols = symbols,
		annotations = annotationFields,
		classes = classes,
		globals = globals,
	}
end

--- One spelling of an owner, with the pointer marker and generic arguments reduced to the
--- class name the declaration can carry.
---@param name string?
---@return string?
local function bareOwner(name)
	if type(name) ~= "string" or name == "" then return nil end
	name = name:gsub("%*$", "")
	name = name:match("^([^<]+)") or name
	return name
end

--- Whether a declaration's owner is the queried owner or class.
---@param symbol lye.language.Declaration
---@param owners table<string, boolean>?
---@return boolean
local function ownerMatches(symbol, owners)
	if not owners then return false end
	---@param held string?
	local function matches(held)
		if type(held) ~= "string" then return false end
		if owners[held] then return true end
		local bare = bareOwner(held)
		return bare ~= nil and owners[bare] == true
	end
	return matches(symbol.class) or matches(symbol.owner)
end

--- Whether a declaration at this offset is the one the cursor is on.
---@param symbol lye.language.Declaration
---@param offset integer?
local function contains(symbol, offset)
	return offset ~= nil and symbol.start <= offset and offset <= symbol.stop
end

--- Where a field/method is declared in one file's scan. An annotation field wins over a value
--- write; a method declaration wins over a table key; a cursor already on a declaration returns
--- that declaration.
---@param scan lye.language.FileDeclarations
---@param query { field: string, owners: table<string, boolean>?, binding: integer?, offset: integer?, allowAnyOwner: boolean? }
---@return lye.language.Declaration?
---@return lye.language.AnnotationField?
function semantic.findField(scan, query)
	local field = query.field
	local owners = query.owners
	-- The annotation's `---@field` is the written declaration of a class field.
	local annotated, annotatedAny
	for _, annotation in ipairs(scan.annotations) do
		if annotation.name == field then
			if contains(annotation, query.offset) then return nil, annotation end
			if ownerMatches({ name = annotation.name, start = annotation.start,
				stop = annotation.stop, owner = annotation.class, class = annotation.class }, owners) then
				annotated = annotated or annotation
			elseif query.allowAnyOwner then
				annotatedAny = annotatedAny or annotation
			end
		end
	end
	if annotated then return nil, annotated end
	if query.allowAnyOwner and annotatedAny then return nil, annotatedAny end
	-- Cursor on a field/method declaration itself: answer with that declaration.
	if query.offset then
		for _, symbol in ipairs(scan.symbols) do
			if symbol.name == field and contains(symbol, query.offset) then
				if (query.binding and symbol.binding == query.binding)
					or ownerMatches(symbol, owners)
					or query.allowAnyOwner then
					return symbol
				end
			end
		end
	end
	-- First matching declaration in source order. A local table's own binding is the strongest
	-- identity; an annotated class or table name is next. A module file searched only for its
	-- exported field takes any declaration of that name after exact owner matches fail.
	local best, bestStart
	local any, anyStart
	for _, symbol in ipairs(scan.symbols) do
		if symbol.name == field then
			local match = false
			if query.binding and symbol.binding and symbol.binding == query.binding then
				match = true
			elseif ownerMatches(symbol, owners) then
				match = true
			end
			if match and (best == nil or symbol.start < bestStart) then
				best, bestStart = symbol, symbol.start
			end
			if any == nil or symbol.start < anyStart then
				any, anyStart = symbol, symbol.start
			end
		end
	end
	if best then return best end
	if query.allowAnyOwner then return any end
	return nil
end

--- The global declaration a name refers to in a file's scan.
---@param scan lye.language.FileDeclarations
---@param name string
---@param offset integer?
---@return lye.language.Declaration?
function semantic.findGlobal(scan, name, offset)
	local best, bestStart
	for _, symbol in ipairs(scan.globals) do
		if symbol.name == name then
			if contains(symbol, offset) then return symbol end
			if best == nil or symbol.start < bestStart then best, bestStart = symbol, symbol.start end
		end
	end
	return best
end

--- The owner variants a resolved type can match: the written owner, the class without a pointer
--- marker, and, for a namespaced class, its last segment when a file writes the bare name.
---@param owner string?
---@param className string?
---@return table<string, boolean>
function semantic.ownerSet(owner, className)
	local set = {}
	---@param name string?
	local function add(name)
		if type(name) ~= "string" or name == "" then return end
		set[name] = true
		local bare = bareOwner(name)
		if bare then set[bare] = true end
	end
	add(owner)
	add(className)
	return set
end

--- A source scan is reused while the text is the same: a go-to-definition query asks about
--- the current file and possibly a dependency, and a second query before an edit is the same
--- parse. The cache is small and bounded; an open document keeps its text in the server.
---@type table<string, { text: string, scan: lye.language.FileDeclarations }>
local scanCache = {}
---@type string[]
local scanOrder = {}
local SCAN_KEEP = 24

---@param server lye.Server
---@param uri string
---@return string?
local function textOfUri(server, uri)
	local document = server.server.documents:get(uri)
	if document and type(document.text) == "string" then return document.text end
	local text = fs.read(Uri.toPath(uri))
	return type(text) == "string" and text or nil
end

---@param server lye.Server
---@param uri string
---@param text string?
---@return lye.language.FileDeclarations?
---@return string? source
local function scanOf(server, uri, text)
	text = text or textOfUri(server, uri)
	if not text then return nil end
	local held = scanCache[uri]
	if held and held.text == text then return held.scan, text end
	local names = server.names and server.names[uri]
	local tree, annotations, tokens
	if names and names.parser and names.source == text then
		tree = names.parser
		annotations = names.doc and names.doc.annotations
		tokens = names.parser.tokens
	else
		tree = Parser.new(text):parse()
		local parsed = doc.parse(text, tree.tokens)
		annotations = parsed.annotations
		tokens = tree.tokens
	end
	local scan = semantic.scan(text, tree, annotations or {}, tokens)
	scanCache[uri] = { text = text, scan = scan }
	scanOrder[#scanOrder + 1] = uri
	if #scanOrder > SCAN_KEEP then
		local oldest = table.remove(scanOrder, 1)
		if oldest ~= nil and oldest ~= uri then scanCache[oldest] = nil end
	end
	return scan, text
end

---@param path string?
---@return string?
local function canonicalPath(path)
	if type(path) ~= "string" or path == "" then return nil end
	local ok, canonical = pcall(resolver.canonical, path)
	if ok and type(canonical) == "string" then return canonical end
	return path
end


--- The module a local/global base variable was required into, read from its initializer.
---@param server lye.Server
---@param uri string
---@param names lye.engine.Result
---@param baseName string?
---@param offset integer
---@return string?
local function requiredPathForBase(server, uri, names, baseName, offset)
	if not baseName then return nil end
	local tree = names.parser
	if not tree then return nil end
	---@param node integer?
	---@return string?
	local function requiredName(node)
		if not node or tree:kind(node) ~= AST_KIND.call then return nil end
		if tree:calleeId(node) ~= AST_STR.require or tree:argCount(node) < 1 then return nil end
		local argument = tree:argAt(node, 1)
		if tree:kind(argument) ~= AST_KIND.string then return nil end
		local value = tree:value(argument)
		return type(value) == "string" and value or nil
	end
	local bestStart, bestName
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		if declaration:name() == baseName and declaration:start() < offset then
			local value = declaration:valueIndex()
			local written = requiredName(value)
			if written and (not bestStart or declaration:start() > bestStart) then
				bestStart, bestName = declaration:start(), written
			end
		end
	end
	for index = 1, tree:kindCount(AST_KIND.assignment) do
		local assignment = tree:kindAt(AST_KIND.assignment, index)
		local targetCount = tree:targetCount(assignment)
		for targetIndex = 1, targetCount do
			local target = tree:targetAt(assignment, targetIndex)
			if tree:kind(target) == AST_KIND.prefix and tree:callee(target) == baseName
				and tree:start(target) < offset then
				local value = tree:targetValueAt(assignment, targetIndex)
				local written = requiredName(value)
				if written and (not bestStart or tree:start(target) > bestStart) then
					bestStart, bestName = tree:start(target), written
				end
			end
		end
	end
	if not bestName then return nil end
	return canonicalPath(analyzer.modulePath(uri, bestName))
end

--- Exact parser declaration under the cursor: a local, parameter, function or method name.
---@param names lye.engine.Result
---@param offset integer
---@return { start: integer, stop: integer }?
local function treeDeclarationAt(names, offset)
	local tree = names.parser
	local name, token = semantic.nameAt(tree, offset)
	if not name or not token then return nil end
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		if declaration:start() <= token.start and token.stop <= declaration:stop() then
			local declaredName = declaration:name()
			if type(declaredName) == "string"
				and (declaredName == name or declaredName:match("([^%.:]+)$") == name) then
				return { start = declaration:start(), stop = declaration:stop() }
			end
		end
	end
end

--- The path a `require` call at this offset names, when the cursor sits in its string.
---@param server lye.Server
---@param uri string
---@param text string
---@param names lye.engine.Result
---@param offset integer
---@return string?
local function requiredModuleAt(server, uri, text, names, offset)
	local tree = names.parser
	local node = semantic.nodeAt(names, offset)
	if not node then return nil end
	-- With literals left out of `nodeAt`, a cursor inside the argument resolves to the call.
	local call = node
	if tree:kind(call) ~= AST_KIND.call then
		local parent = tree:parent(call)
		if parent and tree:kind(parent) == AST_KIND.call then call = parent end
	end
	if tree:kind(call) ~= AST_KIND.call then return nil end
	if tree:calleeId(call) ~= AST_STR.require or tree:argCount(call) < 1 then return nil end
	local argument = tree:argAt(call, 1)
	if tree:kind(argument) ~= AST_KIND.string
		or offset < tree:start(argument) or offset > tree:stop(argument) then
		return nil
	end
	local name = tree:value(argument)
	if type(name) ~= "string" then return nil end
	local path = analyzer.modulePath(uri, name)
	return canonicalPath(path)
end

---@param owner string?
---@param baseName string?
---@return table<string, boolean>
local function ownerNames(owner, baseName)
	local set = semantic.ownerSet(owner)
	if owner then
		local bare = owner:gsub("%*$", ""):match("^([^<]+)") or owner
		if bare ~= "" then set[bare] = true end
	end
	if baseName and baseName ~= "" then set[baseName] = true end
	return set
end
---@param written string?
---@return string?
local function ownerFromTypeText(written)
	if type(written) ~= "string" then return nil end
	written = written:gsub("^%s+", "")
	local tag, name = written:match("^(struct%s+)([%w_%.]+)")
	if not tag then tag, name = written:match("^(union%s+)([%w_%.]+)") end
	if not tag then tag, name = written:match("^(enum%s+)([%w_%.]+)") end
	if name then return tag .. name end
	return written:match("^([%w_%.]+)")
end

--- The `---@type`/`---@param` annotation (or inline type) on a local/parameter declaration, when
--- the analysis could not type it (a cdef class the document never required still has its source
--- declaration).
---@param names lye.engine.Result
---@param text string
---@param tree lye.Tree
---@param baseName string?
---@param offset integer
---@return string?
local function annotatedBaseType(names, text, tree, baseName, offset)
	if not baseName then return nil end
	local chosen, chosenStart
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		if declaration:name() == baseName and declaration:start() < offset then
			if not chosen or declaration:start() > chosenStart then chosen, chosenStart = declaration, declaration:start() end
		end
	end
	if not chosen then return nil end
	local inline = chosen:inlineType()
	if inline then
		local owner = ownerFromTypeText(inline)
		if owner then return owner end
	end
	local boundary = chosen:start()
	if chosen:qualifier() == "param" then
		local fn = chosen:functionNode()
		if fn and fn ~= 0 then boundary = tree:start(fn) end
	else
		local anchor = chosen:anchorIndex()
		local token = anchor and tree.tokens and tree.tokens.arena[anchor] or nil
		if token and token.start and token.start <= boundary then boundary = token.start end
	end
	local annotations = names.doc and names.doc.annotations or {}
	local walkBoundary = boundary
	for index = #annotations, 1, -1 do
		local annotation = annotations[index]
		if annotation.stop and annotation.stop < walkBoundary then
			local between = text:sub(annotation.stop + 1, walkBoundary - 1)
			if between:gsub("%s", "") ~= "" then break end
			if select(2, between:gsub("\n", "")) > 1 then break end
			if annotation.tag == "type" then
				local owner = ownerFromTypeText(annotation.type)
				if owner then return owner end
			elseif annotation.tag == "param" and chosen:qualifier() == "param"
				and annotation.name == baseName then
				local owner = ownerFromTypeText(annotation.type)
				if owner then return owner end
			end
			walkBoundary = annotation.start
		end
	end
	return nil
end

--- The owner table/class of the function an expression sits in: `C:m` and `C.m` both own `C`.
---@param tree lye.Tree
---@param node integer
---@return string?
local function enclosingMethodOwner(tree, node)
	local at = node
	for _ = 1, 256 do
		local parent = tree:parent(at)
		if not parent then break end
		if tree:kind(parent) == AST_KIND["function"] then
			local name = tree:name(parent)
			if type(name) == "string" then return name:match("^(.*)[%.:][^%.:]+$") end
			return nil
		end
		at = parent
	end
	-- Body statements are adopted by the chunk, not by their function node; the span is the
	-- authoritative link back to the enclosing method.
	local position = tree:start(node)
	local best, bestSpan
	for index = 1, tree:kindCount(AST_KIND["function"]) do
		local candidate = tree:kindAt(AST_KIND["function"], index)
		local start, stop = tree:start(candidate), tree:stop(candidate)
		if start <= position and position <= stop then
			local span = stop - start
			if bestSpan == nil or span < bestSpan then best, bestSpan = candidate, span end
		end
	end
	if best then
		local name = tree:name(best)
		if type(name) == "string" then return name:match("^(.*)[%.:][^%.:]+$") end
	end
	return nil
end
semantic.textOfUri = textOfUri
semantic.scanOf = scanOf
semantic.canonicalPath = canonicalPath
semantic.requiredPathForBase = requiredPathForBase
semantic.treeDeclarationAt = treeDeclarationAt
semantic.requiredModuleAt = requiredModuleAt
semantic.ownerNames = ownerNames
semantic.ownerFromTypeText = ownerFromTypeText
semantic.annotatedBaseType = annotatedBaseType
semantic.enclosingMethodOwner = enclosingMethodOwner
return semantic
