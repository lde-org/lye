--[[
What every variable holds, worked out from the arena.

The pass runs twice: a call may be typed before its callee's return is known, so a mutable unknown
stands in and is promoted in place.
]]

local ffi = require("ffi")
local types = require("lye-doc.type")
local KIND = types.KIND
local FLAG = types.FLAG
local memo = require("lye-analyzer.memo")
local infer = require("lye-analyzer.infer")
local shadow = require("lye-analyzer.shadow")
-- Dependency recording is off unless a switch asked for it: the off path is one local test,
-- not a call that bumps a version field on every name a pass writes.
local deps = shadow.enabled
local annotations = require("lye-analyzer.annotations")
local raising = require("lye-analyzer.raising")
local kindToType = annotations.kindToType
local pattern = require("lye-doc.pattern")
local withGenerics = annotations.withGenerics
local ast = require("lye-parser.ast")
local NODE_KIND, NODE_FLAG, STR = ast.KIND, ast.FLAG, ast.STR

--- Everything the rounds share, built by `analyzer.analyze` after the signatures are known.
---@class lye.analyzer.TypingContext
---@field tree lye.Tree
---@field self lye.analyzer.Result
---@field inferCtx lye.infer.Context the memoising context `infer` reads
---@field unboundGenerics boolean? a callback was typed while a generic of its call had no binding yet
---@field signatures table<string, lye.analyzer.Signature>
---@field returns table<string, lye.Type>
---@field resolve fun(text: string): lye.Type?
---@field typeOfText fun(text: string): lye.Type? a written type, parsed once per document
---@field fieldReturns table<integer, lye.Type>
---@field annotationReturns table<integer, lye.Type> return promises written on field functions
---@field loopOf fun(variable: lye.analyzer.Variable): integer?
---@field signatureOfCall fun(node: integer): lye.analyzer.Signature?, lye.Type?, boolean
---@field returnsOf table<integer, integer[]> the `return`s of each body, by node id
---@field bodyOwner table<integer, integer> the declaration each body implements, by node id
---@field annotatedBodies table<integer, boolean> the bodies whose declaration was annotated
---@field signatureOfDecl table<integer, lye.analyzer.Signature> the signature each declaration id was read as
---@field declarationAt fun(id: integer): lye.Declaration
---@field lookupIn fun(scope: lye.analyzer.Scope, name: string, offset: integer): lye.analyzer.Variable?
---@field scopeAt fun(self: lye.analyzer.Result, offset: integer): lye.analyzer.Scope
---@field nodeReads table<string, integer[]>? nodes that read each name
---@field functionNodes integer[]? the function bodies, in source order
---@field callNodes integer[]? the call expressions, in source order
---@field functionOfParam table<integer, integer>? the body each parameter declaration belongs to
---@field bodyNodesByFunction table<integer, integer[]>? the nodes inside each body
---@field checkMetatable fun(self: lye.analyzer.Result, tree: lye.Tree, metatable: lye.Type?, held: lye.Type?, nodeIdx: integer?)
---@field raises fun(node: integer): boolean? whether a statement cannot come back, by name or by body
---@field declaredMethodTypes table<integer, lye.Type>? the callable each field body is read as, by body node
---@field alternativeStack integer[]? the function bodies whose answers are being worked out
---@field alternativeStackSet table<integer, boolean>? the same bodies, for a constant-time check

local typing = {}

---@type fun(tree: lye.Tree, statements: integer[]?, never: fun(node: integer): boolean?): boolean
local fallsThrough

--- Charge the seconds since `from` to one phase of `typeAll`. The rounds walk the document many
--- times, so a single total for the whole pass cannot say which walk is worth shrinking; the
--- marks only exist when a caller asked for counters.
---@param counters table<string, number>?
---@param name string
---@param from number
local function markPhase(counters, name, from)
	if not counters then return from end
	local now = os.clock()
	counters[name] = (counters[name] or 0) + (now - from)
	return now
end

--- The statements of a block node as a Lua list, or nil when the node has no body of its own.
---@param tree lye.Tree
---@param node integer
local function bodyStatements(tree, node)
	local count = tree:bodyCount(node)
	if count < 0 then return nil end
	local list = {}
	for index = 1, count do list[index] = tree:bodyAt(node, index) end
	return list
end

--- Whether a branch body definitely leaves: its last statement is a `return`, a `do` block that
--- leaves, or a call that cannot come back — `error(...)`, or a function whose own body always
--- raises. A branch that raises hands nothing back, so treating it as a fall-through added a nil
--- to the function's inferred return that no path could produce.
---@param tree lye.Tree
---@param statements integer[]?
---@param never fun(node: integer): boolean? whether a statement cannot come back
local function bodyReturns(tree, statements, never)
	local last = statements and statements[#statements]
	if not last then return false end
	local kind = tree:kind(last)
	if kind == NODE_KIND.returnStmt then return true end
	if never ~= nil and never(last) then return true end
	if kind == NODE_KIND.doBlock then
		return not fallsThrough(tree, bodyStatements(tree, last), never)
	end
	-- A branch ending in an `if` returns when every clause does, and one ending in a loop that can
	-- never end does not fall through either. Both are the same whole-block question, asked of one
	-- statement: `bodyReturns` and `fallsThrough` are each other's negative, so the answer lives in
	-- the one that already reads every construct.
	if kind == NODE_KIND["if"] or kind == NODE_KIND["while"] or kind == NODE_KIND["repeat"]
		or kind == NODE_KIND.forLoop then
		return not fallsThrough(tree, { last }, never)
	end
	return false
end

--- The body's answers read against the callable's declared result. A position the body gives keeps
--- the declared type there, without nil; a position it leaves out is nil. The declared `@return`
--- is the upper bound, so a raw shape or an unsettled unknown the body inferred cannot replace
--- the contract — a correlated caller reads the narrowed contract, not the body's guess.
---@param alternatives lye.analyzer.ValueList[]
---@param declared lye.Type
local function declaredAnswers(alternatives, declared)
	-- Only answers that say, at every position, whether they give a value at all. A body
	-- returning a name that may be nil is not an answer saying "this position is there": the
	-- condition on a sibling cannot pick between answers when the answers themselves are
	-- uncertain. And the first position has to discriminate: it is literal true in one answer
	-- and false or nil in another — the status of `pcall`, or the value-or-nil of a decode. A
	-- body that gives truthy first values everywhere, or none, has nothing for a condition on a
	-- sibling to select.
	local sawTrue, sawFalse, givesValue, givesError = false, false, false, false
	for _, values in ipairs(alternatives) do
		if values.spread then return nil end
		for _, value in ipairs(values) do
			if types.truthiness(value) == nil then return nil end
		end
		local first = values[1]
		-- A status written as a boolean literal: `return true, value` / `return false, err`.
		if first ~= nil and first:kind() == KIND.boolean and type(first:value()) == "boolean" then
			if first:value() then sawTrue = true else sawFalse = true end
		end
		local firstNil = first == nil or first:kind() == KIND["nil"]
		local second = values[2]
		local secondPresent = second ~= nil and second:kind() ~= KIND["nil"]
		-- A value-or-error pair: the success answer gives the value and no second, the failure
		-- gives nil and the error.
		if firstNil and secondPresent then givesError = true end
		if not firstNil and not secondPresent then givesValue = true end
	end
	if not ((sawTrue and sawFalse) or (givesValue and givesError)) then return nil end
	local count = declared:valueCount()
	local spread = declared:isSpread()
	-- The declared value at each position is read inline rather than through a closure: a function
	-- made per call here was a trace abort on every return a check inferred.
	---@type lye.analyzer.ValueList[]
	local out = {}
	for index, values in ipairs(alternatives) do
		---@type lye.analyzer.ValueList
		local list = {}
		for position, value in ipairs(values) do
			---@type lye.Type?
			local upper
			if position <= count then upper = declared:valueAt(position)
			elseif spread and count > 0 then upper = declared:valueAt(count)
			elseif position == 1 then upper = declared:returns() end
			if upper == nil then
				list[position] = value
			elseif value ~= nil and value:kind() == KIND["nil"] then
				list[position] = types.NIL_TYPE
			else
				-- An answer that wrote a literal keeps it when it fits the declaration: `return
				-- true` is the value `true`, not the declared `boolean`, and the literal is what
				-- lets a condition on a sibling pick this answer over the other. It can only
				-- narrow the declared type, never widen it.
				local literal = (value ~= nil and value:kind() == KIND.boolean
					and type(value:value()) == "boolean")
					or (value ~= nil and types.stringValueOf(value) ~= nil)
					or (value ~= nil and types.numericValue(value) ~= nil)
				if literal and types.satisfies(value, upper) then
					list[position] = value
				else
					list[position] = types.excludeType(upper, types.NIL_TYPE) or upper
				end
			end
		end
		if values.spread then list.spread = values.spread end
		out[index] = list
	end
	return out
end

--- The per-pass indexes every typing walk shares. Declared here so the return inference below can
--- ask which reads name a function; the builder itself is further down.
---@type fun(ctx: lye.analyzer.TypingContext): nil
local indexes

--- Whether a loop can never fall out of itself: `while true do`, and `repeat ... until false`
--- (or `until nil`), whose condition is never true. Its body may leave by `break` or `goto`, and
--- telling which loop a nested `break` leaves costs more than the answer is worth here, so either
--- one anywhere inside it keeps the loop able to end. `continue` is recorded as a break node too,
--- so it keeps the same conservative answer.
---@param tree lye.Tree
---@param node integer
---@return boolean
local function foreverLoop(tree, node)
	local loopKind = tree:kind(node)
	if loopKind ~= NODE_KIND["while"] and loopKind ~= NODE_KIND["repeat"] then return false end
	local condition = tree:condition(node)
	if not condition or tree:kind(condition) ~= NODE_KIND.literal then return false end
	local text = tree:text(condition)
	if loopKind == NODE_KIND["while"] then
		if text ~= "true" then return false end
	elseif text ~= "false" and text ~= "nil" then
		return false
	end
	local nodeStart, nodeStop = tree:start(node), tree:stop(node)
	local kinds = { NODE_KIND.breakStmt, NODE_KIND.gotoStmt }
	for _, kind in ipairs(kinds) do
		for index = 1, tree:kindCount(kind) do
			local inner = tree:kindAt(kind, index)
			if tree:start(inner) >= nodeStart and tree:stop(inner) <= nodeStop then return false end
		end
	end
	return true
end

--- Whether a block can run to its end without returning. A `return` as the last statement ends
--- the function; an `if` ends it only when every branch does, and a loop does not end it because
--- its body may run no times at all — except `while true do` and `repeat ... until false`, which
--- may only end by leaving.
---@param tree lye.Tree
---@param statements integer[]?
---@param never fun(node: integer): boolean? whether a statement cannot come back
---@return boolean fallsThrough
fallsThrough = function(tree, statements, never)
	local last = statements and statements[#statements]
	if not last then return true end
	local kind = tree:kind(last)
	if kind == NODE_KIND.returnStmt then return false end
	if never ~= nil and never(last) then return false end
	if foreverLoop(tree, last) then return false end
	if kind == NODE_KIND["if"] then
		-- The parser lists an `if`'s then, elseif and else bodies through their own accessors.
		local elseCount = tree:elseBodyCount(last)
		if elseCount < 0 then return true end
		local elseList = {}
		for index = 1, elseCount do elseList[index] = tree:elseBodyAt(last, index) end
		if not bodyReturns(tree, elseList, never) then return true end
		local thenList = {}
		for index = 1, tree:thenBodyCount(last) do thenList[index] = tree:thenBodyAt(last, index) end
		if not bodyReturns(tree, thenList, never) then return true end
		for clause = 1, tree:elseIfCount(last) do
			local body = {}
			for index = 1, tree:elseIfBodyCount(last, clause) do
				body[index] = tree:elseIfBodyAt(last, clause, index)
			end
			if not bodyReturns(tree, body, never) then return true end
		end
		return false
	end
	if kind == NODE_KIND.doBlock then
		return not bodyReturns(tree, bodyStatements(tree, last), never)
	end
	return true
end

--- Whether a value a body returns is the function reading its own declaration: that placeholder
--- is not an answer, and letting it join would replace every settled value with it. A function
--- of its own, not a closure in `inferredValuesOf`: that one runs per return value of every
--- body, and the closure was an FNEW per call that stopped LuaJIT from recording the loop.
---@param ctx lye.analyzer.TypingContext
---@param tree lye.Tree
---@param ownName string?
---@param valueIdx integer
---@return boolean
local function returnsItself(ctx, tree, ownName, valueIdx)
	if ownName == nil then return false end
	local reads = ctx.nodeReads and ctx.nodeReads[ownName]
	if reads == nil then return false end
	local valueStart, valueStop = tree:start(valueIdx), tree:stop(valueIdx)
	for _, read in ipairs(reads) do
		if tree:callee(read) == ownName
		and tree:start(read) >= valueStart and tree:stop(read) <= valueStop then
			return true
		end
	end
	return false
end

--- Add one value at one position of a body's return list. A union, not a combination: the value
--- at this position is one of what the body returns there, so a `return decoded` whose type is
--- not known yet leaves the position unknown rather than reading as the nil of the
--- `return nil` above it — `decodeJson` returns a table or says why not, and only the "why not"
--- was ever seen.
---@param ctx lye.analyzer.TypingContext
---@param tree lye.Tree
---@param ownName string?
---@param values lye.Type[]
---@param position integer
---@param valueType lye.Type?
---@param valueIdx integer
local function addReturnValue(ctx, tree, ownName, values, position, valueType, valueIdx)
	if valueType == nil then return end
	if types.isMutable(valueType) and returnsItself(ctx, tree, ownName, valueIdx) then return end
	local already = values[position]
	values[position] = already ~= nil
	and types.union({ already, valueType }) or valueType
end

--- What a function's body gives back, value by value: the first is the union of the first value
--- of each of its `return`s, the second of their second values, and so on. `return found, args`
--- gives two, and a caller writing `local a, b = find(x)` gets both — reading only the first left
--- every second name in a project unknown. The typing rounds work this out for the functions
--- they walk, and a callback written straight into an argument is not one of those: its result
--- crosses back into C, so the same question is asked of it here.
---
--- The last expression of a return list is in a value list, so a call or `...` there gives every
--- value it has; a parenthesised one is cut down to one. A body that can run off its end gives
--- nil as well, because that is what the caller receives.
---@param ctx lye.analyzer.TypingContext
---@param index integer
---@return lye.Type[] values
---@return integer? spread the position from which every value is the last one, for `...`
function typing.inferredValuesOf(ctx, index)
	local tree = ctx.tree
	local inferCtx = ctx.inferCtx
	local returnsOf = ctx.returnsOf
	---@type lye.Type[]
	local values = {}
	-- A body whose every path raises hands its caller nothing: `local function raise() error() end`
	-- is `fn() -> never`, so a call to it makes what follows unreachable and a guard that ends in
	-- one narrows the name it tested.
	if ctx.self and raising.bodyOf(ctx.self, index, raising.of(ctx.self)) then
		return { types.NEVER }, nil
	end
	local statements = returnsOf[index] or {}
	local body = tree:body(index)
	-- The body's own value is only a fallback for a function written as an expression. Once
	-- the body has `return` statements, their values are the answer: the block's type is the
	-- last statement, which for `local function inner…; return inner` is the unknown the
	-- declaration was being worked out from, and that would absorb every value returned.
	if body ~= nil and #statements == 0 then
		values[1] = infer.at(inferCtx, body)
	end
	-- A function that may return to its caller is reading its own name from a `return`, and that
	-- placeholder is not what the function returns: the non-recursive returns say it, and the
	-- recursive one is settled by a later pass. Letting it join the union would replace every
	-- settled value with the placeholder that is being worked out.
	local ownName
	local ownerId = ctx.bodyOwner and ctx.bodyOwner[index]
	local declaration = ownerId and ctx.declarationAt and ctx.declarationAt(ownerId) or nil
	if declaration ~= nil then
		local name = declaration:name()
		if name and not name:find("[%.:]") then ownName = name end
	end
	indexes(ctx)
	---@type integer?
	local spread
	for _, statement in ipairs(statements) do
		local count = tree:childCount(statement)
		local last = count
		for position = 1, count do
			local valueIdx = tree:childAt(statement, position)
			if position < last then
				addReturnValue(ctx, tree, ownName, values, position,
					infer.at(inferCtx, valueIdx), valueIdx)
			else
				local valueCount = infer.valueCountOf(inferCtx, valueIdx)
				if valueCount == nil then valueCount = 1 end
				-- An open-ended last value keeps only its first entry; every position from it on
				-- is that type, which is what `spread` tells the caller.
				local limit = valueCount == math.huge and 1 or math.max(valueCount, 1)
				if valueCount == math.huge then spread = position end
				for at = 1, limit do
					addReturnValue(ctx, tree, ownName, values, position + at - 1,
						at == 1 and infer.at(inferCtx, valueIdx)
						or infer.valuesAt(inferCtx, valueIdx, at), valueIdx)
				end
			end
		end
	end
	-- The last statement has to be a `return` on every path, or the function hands its caller
	-- nil as well: `if x then return 1 end` is `1?`. A function with no `return` at all keeps
	-- the `void` the typing rounds give a declaration with nothing to promise.
	if values[1] ~= nil and body == nil and fallsThrough(tree, bodyStatements(tree, index), ctx.raises) then
		values[1] = types.union({ values[1], types.NIL_TYPE })
	end
	return values, spread
end

--- The first of them, which is what a call in an expression is worth.
---@param ctx lye.analyzer.TypingContext
---@param index integer
---@return lye.Type?
function typing.inferredReturnOf(ctx, index)
	return typing.inferredValuesOf(ctx, index)[1]
end

--- How many answers a function may keep apart. A wrapper that returns its callee's answers takes
--- that callee's whole list, and a recursive or mutually recursive chain makes each round's list
--- include the previous round's: without a bound the count doubles per round and per call. Past
--- this many the positions are not correlated any more, and the position-wise answer is what a
--- call reads, which is what it read before answers were kept apart.
local MAX_ALTERNATIVES = 8

--- One key per answer list: its type at every position, plus the spread marker. Two lists that
--- say the same thing at every position are one answer.
---@param values lye.analyzer.ValueList
local function answerKey(values)
	local parts = {}
	for index = 1, #values do parts[index] = types.display(values[index]) end
	local key = table.concat(parts, "\0")
	if values.spread then key = key .. "\0..." .. values.spread end
	return key
end

--- Whether a call's answers are being worked out right now: the function itself, or anything
--- whose body is on the expansion stack. Expanding there would take an answer the function has
--- not finished giving, so the call is one position-wise answer instead.
---@param ctx lye.analyzer.TypingContext
---@param callIdx integer
---@return boolean
local function answersInProgress(ctx, callIdx)
	local set = ctx.alternativeStackSet
	if set == nil then return false end
	local tree, inferCtx = ctx.tree, ctx.inferCtx
	local callee = tree:callee(callIdx)
	if callee ~= nil then
		local start = tree:start(callIdx)
		local variable = ctx.lookupIn(ctx.scopeAt(ctx.self, start), callee, start)
		local declaration = variable and variable.declaration
		local valueIdx = declaration and declaration:valueIndex()
		if valueIdx ~= nil and set[valueIdx] and tree:kind(valueIdx) == NODE_KIND["function"] then
			return true
		end
	end
	-- A call through a field or an alias names the same callable without naming the body: the
	-- bodies on the stack are the ones whose callable identity says so.
	local calleeType = infer.calleeTypeOf(inferCtx, callIdx)
	if calleeType == nil then return false end
	for body in pairs(set) do
		if inferCtx.fnTypes[body] == calleeType then return true end
	end
	return false
end

--- Add a tail call's answers to the list, when they can be expanded: not while they are being
--- worked out, and not past the answer bound. Returns whether the call was expanded.
---@param ctx lye.analyzer.TypingContext
---@param alternatives lye.analyzer.ValueList[]
---@param callIdx integer
---@return boolean
local function expandAnswers(ctx, alternatives, callIdx)
	if answersInProgress(ctx, callIdx) then return false end
	local answers = infer.callAlternatives(ctx.inferCtx, callIdx)
	if answers == nil or #answers == 0 then return false end
	if #alternatives + #answers > MAX_ALTERNATIVES then return false end
	for _, list in ipairs(answers) do alternatives[#alternatives + 1] = list end
	return true
end

--- The answers of one body, before the expansion stack is touched. Rebuilt from the body on
--- every call: the round replaces the callable's list rather than adding to it.
---@param ctx lye.analyzer.TypingContext
---@param index integer
local function collectAlternatives(ctx, index)
	local tree, inferCtx = ctx.tree, ctx.inferCtx
	local body = tree:body(index)
	---@type lye.analyzer.ValueList[]
	local alternatives = {}
	if body ~= nil then
		-- An arrow function's body is the expression it returns. A call there is a tail call:
		-- its answers are the answers.
		local expanded = tree:kind(body) == NODE_KIND.call and expandAnswers(ctx, alternatives, body)
		if not expanded then alternatives[1] = { infer.at(inferCtx, body) } end
	else
		local statements = ctx.returnsOf[index] or {}
		-- A definition file's stub — `function loadstring(text) end` — has no answer of its own:
		-- its declaration is the whole of it, and the empty body must not read as "returns nil".
		if #statements == 0 then return nil end
		for _, statement in ipairs(statements) do
			local count = tree:childCount(statement)
			local last = count
			-- `return request(u)` is a tail call: the caller gets request's answers, so a wrapper
			-- keeps the answer its inner call gives rather than the position-wise union. A call
			-- with no answers is still one position-wise answer, as before.
			local expanded = false
			if count == 1 then
				local valueIdx = tree:childAt(statement, 1)
				if tree:kind(valueIdx) == NODE_KIND.call then
					expanded = expandAnswers(ctx, alternatives, valueIdx)
				end
			end
			if not expanded then
				---@type lye.analyzer.ValueList
				local values = {}
				for position = 1, count do
					local valueIdx = tree:childAt(statement, position)
					if position < last then
						values[position] = infer.at(inferCtx, valueIdx)
					else
						-- The last expression expands: `return two()` gives two's two values here.
						local valueCount = infer.valueCountOf(inferCtx, valueIdx) or 1
						local limit = valueCount == math.huge and 1 or math.max(valueCount, 1)
						if valueCount == math.huge then values.spread = position end
						for at = 1, limit do
							values[position + at - 1] = at == 1 and infer.at(inferCtx, valueIdx)
							or infer.valuesAt(inferCtx, valueIdx, at)
						end
					end
				end
				alternatives[#alternatives + 1] = values
			end
		end
		-- Running off the end hands the caller nil for every name, which is one more answer.
		if fallsThrough(tree, bodyStatements(tree, index), ctx.raises) then
			alternatives[#alternatives + 1] = {}
		end
	end
	if #alternatives == 0 then return nil end
	if #alternatives > 1 then
		local seen = {}
		local kept = {}
		for _, values in ipairs(alternatives) do
			local key = answerKey(values)
			if not seen[key] then
				seen[key] = true
				kept[#kept + 1] = values
			end
		end
		alternatives = kept
	end
	if #alternatives > MAX_ALTERNATIVES then
		-- More answers than a caller can correlate: one position-wise list is what a call reads.
		local values, spread = typing.inferredValuesOf(ctx, index)
		if values[1] == nil then return nil end
		---@type lye.analyzer.ValueList
		local single = {}
		for position, value in ipairs(values) do single[position] = value end
		if spread ~= nil then single.spread = spread end
		return { single }
	end
	return alternatives
end

--- What a function's body gives back as separate answers: one list per `return` statement, each
--- holding the values that statement gives at each position, and one all-nil list when the body
--- can also run off its end. `local at, to = spanOf(...)` takes both names from one list, so a
--- condition on `at` says which list was returned and narrows `to` with it. Positions past a
--- list are nil, exactly as Lua fills them.
---@param ctx lye.analyzer.TypingContext
---@param index integer
---@return lye.analyzer.ValueList[]?
function typing.inferredAlternativesOf(ctx, index)
	local stack = ctx.alternativeStack
	if stack == nil then
		stack = {}
		ctx.alternativeStack = stack
	end
	local set = ctx.alternativeStackSet
	if set == nil then
		set = {}
		ctx.alternativeStackSet = set
	end
	stack[#stack + 1] = index
	set[index] = true
	local alternatives = collectAlternatives(ctx, index)
	set[index] = nil
	stack[#stack] = nil
	return alternatives
end

--- The literal a covering condition pins a name to at an offset, when one does. A `string`
--- compared with `"home"` still reads as `string` — it may be any string, and callers rely on
--- that — but on that path the name *is* `"home"`. A table constructor copying the name is the
--- value the branch proved, and the literal is what a declared union of shapes is checked against.
---@param ctx lye.analyzer.TypingContext
---@param name string
---@param offset integer
---@return lye.Type?
local function literalAt(ctx, name, offset)
	local variable = ctx.lookupIn(ctx.scopeAt(ctx.self, offset), name, offset)
	if not variable then return nil end
	local hereAt = ctx.scopeAt(ctx.self, offset)
	local literal
	local scope = hereAt
	while scope do
		local facts = scope.facts[name]
		if facts then
			for _, fact in ipairs(facts) do
				-- Only a positive claim gives a literal: a `~=` test excludes one, and a
				-- `type(x) == "string"` names a family rather than a value.
				if (fact.kind == "type" or fact.kind == "cast") and fact.field == nil
				and annotations.factHolds(fact, offset, hereAt) then
					if not fact.resolved then
						fact.resolvedVariable = ctx.lookupIn(ctx.scopeAt(ctx.self, fact.start),
							fact.name, fact.start)
						fact.resolved = true
					end
					if fact.resolvedVariable == variable then
						local held = fact.type
						local heldKind = held ~= nil and held:kind() or nil
						local isLiteral = held ~= nil and (types.stringValueOf(held) ~= nil
							or ((heldKind == KIND.number or heldKind == KIND.boolean) and held:value() ~= nil))
						if isLiteral then
							-- Two different literals on one path cannot both hold: the branch is
							-- unreachable, and claiming either would be a guess.
							if literal ~= nil and types.display(literal) ~= types.display(held) then
								return nil
							end
							literal = held
						end
					end
				end
			end
		end
		scope = scope.parent
	end
	return literal
end

--- The type a `return`'s value has on its path. A table constructor keeps the literal its field
--- expressions were narrowed to, which is what a declared shape holding a literal tag needs: the
--- constructor itself widens `{ kind = kind }` to `{ kind: string }`, and `kind` there is only
--- `"home"` because the branch proved it.
---@param ctx lye.analyzer.TypingContext
---@param valueIdx integer
local function returnedValueAt(ctx, valueIdx)
	local tree, inferCtx = ctx.tree, ctx.inferCtx
	local held = infer.at(inferCtx, valueIdx)
	if held == nil or held:kind() ~= KIND.object or tree:kind(valueIdx) ~= NODE_KIND.table then
		return held
	end
	local count = tree:mapCount(valueIdx)
	if count < 0 then return held end
	local literals
	for index = 1, count do
		local name = tree:mapName(valueIdx, index)
		local fieldIdx = tree:mapValue(valueIdx, index)
		if name and fieldIdx and tree:kind(fieldIdx) == NODE_KIND.prefix
		and tree:field(fieldIdx) == nil then
			local callee = tree:callee(fieldIdx)
			local literal = callee and literalAt(ctx, callee, tree:start(fieldIdx)) or nil
			local have = held:field(name)
			if literal and have and types.satisfies(literal, have) then
				literals = literals or {}
				literals[name] = literal
			end
		end
	end
	if literals == nil then return held end
	local existing = held:literalFields()
	if type(existing) == "table" then
		for name, literal in pairs(existing) do literals[name] = literal end
	end
	local copy = types.copy(held)
	if copy == nil then return held end
	copy:setLiteralFields(literals)
	return copy
end

--- The value each path of a body gives at its first position, with the literals a branch narrowed
--- a table constructor's fields to. A `---@return` names one value, and each path is checked
--- against it on its own: the joined answer merges two shapes whose literal tags display the
--- same, so one good path must not hide a bad one.
---@param ctx lye.analyzer.TypingContext
---@param index integer
---@return lye.Type[] values
function typing.returnedValuesOf(ctx, index)
	local tree = ctx.tree
	---@type lye.Type[]
	local values = {}
	if ctx.self and raising.bodyOf(ctx.self, index, raising.of(ctx.self)) then
		return { types.NEVER }
	end
	local statements = ctx.returnsOf[index] or {}
	local body = tree:body(index)
	if #statements == 0 then
		if body ~= nil then values[1] = returnedValueAt(ctx, body) or types.NIL_TYPE end
		return values
	end
	for _, statement in ipairs(statements) do
		local count = tree:childCount(statement)
		values[#values + 1] = count >= 1
			and returnedValueAt(ctx, tree:childAt(statement, 1)) or types.NIL_TYPE
	end
	if fallsThrough(tree, bodyStatements(tree, index), ctx.raises) then
		values[#values + 1] = types.NIL_TYPE
	end
	return values
end

--- The per-pass indexes every typing walk shares: name reads, function bodies and the body each
--- parameter belongs to. Built once on the context rather than rescanned by each function.
---@param ctx lye.analyzer.TypingContext
indexes = function(ctx)
	local tree = ctx.tree
	---@type table<string, integer[]>?
	local nodeReads = ctx.nodeReads
	---@type integer[]?
	local functionNodes = ctx.functionNodes
	local callNodes = ctx.callNodes
	if not nodeReads then
		nodeReads = {}
		for node = 1, tree:nodeCount() do
			local name = tree:callee(node)
			if name then
				local list = nodeReads[name]
				if not list then list = {} nodeReads[name] = list end
				list[#list + 1] = node
			end
		end
		ctx.nodeReads = nodeReads
	end
	if not functionNodes then
		functionNodes = {}
		for index = 1, tree:kindCount(NODE_KIND["function"]) do
			functionNodes[index] = tree:kindAt(NODE_KIND["function"], index)
		end
		local functionOfParam = ctx.functionOfParam or {}
		for _, node in ipairs(functionNodes) do
			for index = 1, tree:parameterCount(node) do
				functionOfParam[tree:parameterIdAt(node, index)] = node
			end
		end
		ctx.functionNodes, ctx.functionOfParam = functionNodes, functionOfParam
	end
	if not callNodes then
		callNodes = {}
		for index = 1, tree:kindCount(NODE_KIND.call) do
			callNodes[index] = tree:kindAt(NODE_KIND.call, index)
		end
		ctx.callNodes = callNodes
	end
end

--- The nodes inside functions whose parameters need their body read, built in one pass. The
--- active spans nest, so a walk over the arena knows which functions contain each node; only the
--- functions that need it pay for a list.
---@param ctx lye.analyzer.TypingContext
---@param needed table<integer, boolean>
local function buildBodyNodes(ctx, needed)
	if ctx.bodyNodesByFunction then return ctx.bodyNodesByFunction end
	local tree = ctx.tree
	local nodeCount = tree:nodeCount()
	-- A sort compares each pair through the tree's columns, which is two accessor calls a side;
	-- the spans are read once into arrays and the comparator reads those. Most documents store
	-- their nodes in the order a walk over them wants, so the sort is asked for only when a
	-- linear check says the order is broken.
	local starts = ffi.new("uint32_t[?]", nodeCount + 1)
	local stops = ffi.new("uint32_t[?]", nodeCount + 1)
	for node = 1, nodeCount do
		starts[node], stops[node] = tree:start(node), tree:stop(node)
	end
	local functions = ctx.functionNodes or {}
	---@type integer[]
	local ordered = {}
	for _, node in ipairs(functions) do ordered[#ordered + 1] = node end
	table.sort(ordered, function(left, right) return starts[left] < starts[right] end)
	local byFunction = {}
	for _, node in ipairs(ordered) do if needed[node] then byFunction[node] = {} end end
	---@type integer[]
	local allNodes = {}
	for node = 1, nodeCount do allNodes[node] = node end
	local isOrdered = true
	for node = 2, nodeCount do
		local previousStart, thisStart = starts[node - 1], starts[node]
		if previousStart > thisStart
		or (previousStart == thisStart and stops[node - 1] < stops[node]) then
			isOrdered = false
			break
		end
	end
	if not isOrdered then
		table.sort(allNodes, function(left, right)
			local leftStart, rightStart = starts[left], starts[right]
			if leftStart ~= rightStart then return leftStart < rightStart end
			return stops[left] > stops[right]
		end)
	end
	local active, nextFunction = {}, 1
	for _, node in ipairs(allNodes) do
		local startAt = starts[node]
		while nextFunction <= #ordered and starts[ordered[nextFunction]] <= startAt do
			active[#active + 1] = ordered[nextFunction]
			nextFunction += 1
		end
		while #active > 0 and stops[active[#active]] < startAt do active[#active] = nil end
		local stopAt = stops[node]
		for index = 1, #active do
			local functionNode = active[index]
			if stopAt <= stops[functionNode] then
				local list = byFunction[functionNode]
				if list then list[#list + 1] = node end
			end
		end
	end
	for _, list in pairs(byFunction) do table.sort(list) end
	ctx.bodyNodesByFunction = byFunction
	return byFunction
end

--- Whether a function's parameters are the ones its body's uses and call sites gave it rather
--- than a signature somebody wrote. A call to such a function may pass a value nothing is known
--- about without a word: the writer named no promise for it to break.
---@param self lye.analyzer.Result
---@param tree lye.Tree
---@param node integer
local function hasInferredParams(self, tree, node)
	for index = 1, tree:parameterCount(node) do
		local variable = self.byStart[tree:declaration(tree:parameterIdAt(node, index)):start()]
		if variable and (variable.declaredExplicit or variable.isContextual) then return false end
	end
	return true
end

--- What an unannotated parameter is, from what the body does with it and what callers hand
--- it. Lua is written without parameter annotations most of the time, and a solver that
--- leaves every such name `any` reports the body's own arithmetic and every caller's
--- argument. The two questions are complementary, but they are not the same kind of answer:
--- the body says what the parameter *must* be (`x + 1` needs a number), and a caller only
--- says what one call happened to pass. The body's answer goes into `declared` and is a
--- constraint a call is checked against; the callers' answers are unioned into `inferred`,
--- which is what the body reads, and no argument is ever reported against it — the first
--- call must not fix the type for every later one. Where neither says anything the parameter
--- stays `any`, and the report is against the use rather than an invented type.
---@param ctx lye.analyzer.TypingContext
---@param only table<lye.analyzer.Variable, boolean>?
---@param reused fun(start: integer, stop: integer): boolean?
---@return boolean changed
function typing.inferParameters(ctx, only, reused)
	local tree, self, inferCtx = ctx.tree, ctx.self, ctx.inferCtx
	local lookupIn, scopeAt = ctx.lookupIn, ctx.scopeAt
	if not lookupIn or not scopeAt then return false end
	local changed = false
	indexes(ctx)
	---@type table<string, integer[]>
	local nodeReads = ctx.nodeReads or {}
	---@type integer[]
	local functionNodes = ctx.functionNodes or {}
	---@type table<integer, integer>
	local functionOfParam = ctx.functionOfParam or {}
	local needed = {}
	for _, variable in ipairs(self.variables) do
		if variable.qualifier == "param" and not variable.declaredExplicit then
			local owner = functionOfParam[variable.declaration:index()]
			if owner then needed[owner] = true end
		end
	end
	-- A document whose parameters are all declared has no body to read for an answer: building
	-- the map of nodes inside each function is only worth it when some parameter needs it.
	local bodyNodesByFunction
	if next(needed) == nil then
		-- Every parameter of the document is declared, so no body read can answer anything:
		-- the node map below is built only for a document with a parameter to infer.
		bodyNodesByFunction = {}
	else
		bodyNodesByFunction = buildBodyNodes(ctx, needed)
	end

	-- A name read before the parameter's type was learned is cached as `any`; the node has to
	-- be read again or the body keeps the type the first pass invented for it. The names are
	-- collected and cleared in one walk: a parameter handed a dozen arguments would otherwise
	-- walk the arena once per argument.
	local forgotten = {}
	---@param name string
	local function forget(name) forgotten[name] = true end

	--- A literal handed to a parameter says the family it belongs to, not one value a dozen
	--- call sites would union into: `f(1); f(2)` makes the parameter a number.
	---@param held lye.Type
	local function widen(held)
		local kind = held:kind()
		if kind == KIND.number and held:value() ~= nil then return types.NUMBER end
		if kind == KIND.boolean and held:value() ~= nil then return types.BOOLEAN end
		if kind == KIND.extern then
			local name = held:name()
			if type(name) == "string" then
				local first, last = name:sub(1, 1), name:sub(-1)
				if (first == '"' or first == "'") and last == first then return types.STRING end
			end
		end
		return held
	end

	---@param held lye.Type
	local function offer(held)
		if not held or types.isOpaque(held) or types.isMutable(held) then
			return nil
		end
		return held
	end

	---@param node integer
	---@param name string
	---@param functionNode integer
	local function fromBody(node, name, functionNode)
		local held
		local kind = tree:kind(node)
		if kind == NODE_KIND.binary then
			local left, right = tree:left(node), tree:right(node)
			local isOperand = (left ~= nil and tree:callee(left) == name)
				or (right ~= nil and tree:callee(right) == name)
			if not isOperand then return nil end
			local op = tree:op(node) or ""
			if op == "+" or op == "-" or op == "*" or op == "/" or op == "%" or op == "^"
			or op == "&" or op == "|" or op == "~" or op == "<<" or op == ">>" or op == "~>>" then
				held = types.NUMBER
			elseif op == ".." then
				held = types.union({ types.STRING, types.NUMBER })
			elseif op == "<" or op == "<=" or op == ">" or op == ">=" then
				-- Strings compare as well as numbers, so a comparison says one of the two and
				-- not which: reading it as `number` reported every `f("a", "b")` whose body
				-- wrote `a < b`.
				held = types.union({ types.NUMBER, types.STRING })
			end
		elseif kind == NODE_KIND.assignment then
			-- `i += suffixLength` reads `i` as the left side of `+` and writes the result back, so
			-- the body says the same about it as `i = i + suffixLength`: a number, for a parameter
			-- nothing annotated.
			local target = tree:target(node)
			local op = tree:op(node)
			if target ~= nil and op ~= nil and op ~= "="
			and tree:kind(target) == NODE_KIND.prefix and tree:callee(target) == name then
				held = op == "..=" and types.union({ types.STRING, types.NUMBER }) or types.NUMBER
			end
		elseif kind == NODE_KIND.unary then
			local operand = tree:operand(node)
			local op = tree:op(node)
			-- `#name` reads a length from a string or a table and says nothing about which: the
			-- union is not a type a value can have, and storing it as the parameter's type made
			-- the checker report the very code that produced it (`pairs(#v, …)` wanted a table
			-- from `string|table`, and a callback's `#v` widened the generic it was matched with).
			-- The use still types as a number; only the guess about the parameter is dropped.
			if operand and tree:callee(operand) == name and (op == "-" or op == "~") then
				held = types.NUMBER
			end
		elseif kind == NODE_KIND.index then
			local target = tree:target(node)
			if target ~= nil and tree:callee(target) == name then
				-- `param.field` says the parameter is a table, but not what the field holds.
				held = nil
			end
		elseif kind == NODE_KIND.call then
			local target = tree:target(node)
			if target ~= nil and tree:callee(target) == name and not tree:field(node) then
				held = types.FUNCTION
			end
		end
		return held
	end

	-- What callers pass. A call written to the declaration's own name gives the parameter the
	-- argument at its position; a receiver written with `:` leaves the first parameter alone.
	-- The arguments are unioned into `inferred`, which is what the body reads: a wrong call is
	-- a wrong call, not the type every later caller has to meet.
	for index = 1, tree:kindCount(NODE_KIND.call) do
		local node = tree:kindAt(NODE_KIND.call, index)
		local callStart, callStop = tree:start(node), tree:stop(node)
		local callee = tree:callee(node)
		if not (reused and reused(callStart, callStop)) and callee then
			local variable = lookupIn(scopeAt(self, callStart), callee, callStart)
			local bodyIdx = variable and variable.declaration and variable.declaration:valueIndex()
			local body = bodyIdx
			if body and tree:kind(body) == NODE_KIND["function"] and body ~= node then
				local parameterCount = tree:parameterCount(body)
				local shift = tree:is(node, NODE_FLAG.METHOD) and 1 or 0
				local argCount = tree:argCount(node)
				for argIndex = 1, argCount do
					local argIdx = tree:argAt(node, argIndex)
					-- The last argument is in a value list, so a call or `...` there hands every
					-- value it gives to the parameters at and after its position.
					local count = argIndex == argCount
						and infer.valueCountOf(inferCtx, argIdx) or 1
					if count == nil then count = 1 end
					if count == math.huge then
						count = math.max(parameterCount - shift - argIndex + 1, 1)
					end
					for at = 1, count do
						local paramPosition = argIndex + shift + at - 1
						local paramStart = paramPosition <= parameterCount
							and tree:declaration(tree:parameterIdAt(body, paramPosition)):start() or nil
						local target = paramStart and self.byStart[paramStart]
						if target ~= nil and (only == nil or only[target])
						and not target.declaredExplicit and not target.isContextual then
							local actual = offer(at == 1 and infer.at(inferCtx, argIdx)
							or infer.valuesAt(inferCtx, argIdx, at))
							if actual ~= nil then
								local widened = widen(actual)
								local held = target.inferred
								local combined = held ~= nil and types.combine(held, widened) or widened
								if held == nil or (combined ~= held and types.display(combined) ~= types.display(held)) then
									target.inferred = combined
									-- What the calls gave this name is not a promise the body may
									-- check calls through: `map(list, f)` typing `f` from its callbacks
									-- must not report `f(v)` inside `map`.
									local soft = inferCtx.softCallees
									if not soft then
										soft = {}
										inferCtx.softCallees = soft
									end
									soft[combined] = true
									target.pending = true
									changed = true
									forget(target.name)
								end
							end
						end
					end
				end
			end
		end
	end

	-- What the body does with a parameter no caller named: a local helper called through a
	-- field, or a function only handed to a callback signature this pass did not reach.
	for _, variable in ipairs(self.variables) do
		if variable.qualifier == "param" and not variable.declaredExplicit and not variable.isContextual then
			-- The function that declares the parameter is the one whose span holds it and
			-- whose own parameters include it.
			---@type integer?
			local functionNode = functionOfParam[variable.declaration:index()]
			if functionNode ~= nil then
				---@type lye.Type?
				local bodyType
				local bodyNodes = bodyNodesByFunction[functionNode] or {}
				for _, node in ipairs(bodyNodes) do
					local found = fromBody(node, variable.name, functionNode)
					if found ~= nil then
						-- Every use has to hold, so a use that asks for less does not widen one that
						-- asks for more: `n <= 1` takes a number or a string, `n * 2` only a number.
						if bodyType == nil or types.satisfies(found, bodyType) then
							bodyType = found
						elseif not types.satisfies(bodyType, found) then
							bodyType = types.combine(bodyType, found)
						end
					end
				end
				local declared = variable.declared
				if bodyType ~= nil and declared ~= nil then
					local declaredKind = declared:kind()
					if declaredKind == KIND.any or types.isMutable(declared)
					or declaredKind == KIND.unknown then
						variable.declared = bodyType
						variable.pending = true
						if deps then shadow.touch(variable) end
						changed = true
						forget(variable.name)
					end
				end
			end
		end
	end
	if next(forgotten) then
		for name in pairs(forgotten) do
			for _, read in ipairs(nodeReads[name] or {}) do inferCtx.cache[read] = nil end
		end
	end
	-- The callable a function stands for keeps the parameters this pass learned, so a call
	-- through a name sees `fn(number)`, not the `fn(any)` the body was typed with.
	for _, node in ipairs(functionNodes) do
		local ownerId = ctx.bodyOwner and ctx.bodyOwner[node]
		local declaration = ownerId and ctx.declarationAt and ctx.declarationAt(ownerId) or nil
		local name = declaration and declaration:name()
		local method = name and name:find(":", 1, true)
		local fnType = inferCtx.fnTypes[node]
		-- A reused body already carries the parameters it was inferred with, and no dirty
		-- parameter can reach it: the caller walk above only updates names in `only`. Walking
		-- every node to invalidate reads of its name was the whole arena times every function.
		if fnType and types.isFn(fnType) and not method
		and not (reused and reused(tree:start(node), tree:stop(node))) then
			local params = {}
			for position = 1, tree:parameterCount(node) do
				local paramStart = tree:declaration(tree:parameterIdAt(node, position)):start()
				local variable = self.byStart[paramStart]
				params[position] = (variable and variable.declared) or types.ANY_TYPE
			end
			fnType:setParams(params)
			fnType:setFlag(FLAG.HAS_INFERRED_PARAMS, hasInferredParams(self, tree, node))
			-- A read of the function's name cached the callable before its parameters were
			-- inferred; reading it again is what gives the returned callable its shape.
			if name then
				for _, read in ipairs(nodeReads[name] or {}) do inferCtx.cache[read] = nil end
			end
		end
	end
	return changed
end

--- The table a generic `for` walks, read again because the first pass may have cached the
--- iterator's placeholder. Only a call of `pairs`, `ipairs` or `next` has one; `for k in next,
--- t` hands the function itself and is read from its own signature.
---@param ctx lye.analyzer.TypingContext
---@param node integer
---@return lye.Type? walked
---@return string? callee
local function walkedIterator(ctx, node)
	if not node then return nil end
	local tree = ctx.tree
	local inferCtx = ctx.inferCtx
	local iterator = tree:childCount(node) >= 1 and tree:childAt(node, 1) or nil
	if not iterator or tree:kind(iterator) ~= NODE_KIND.call then return nil end
	local callee = tree:callee(iterator)
	if not callee then return nil end
	if callee ~= "ipairs" and callee ~= "pairs" and callee ~= "next" then return nil end
	if tree:argCount(iterator) < 1 then return nil end
	local argIdx = tree:argAt(iterator, 1)
	-- The field read was cached before the value it reads was known. Ask again, rather than
	-- keeping the placeholder the first pass stored, and put the placeholder back when this
	-- pass still cannot answer.
	local cached = inferCtx.cache[argIdx]
	inferCtx.cache[argIdx] = nil
	local argTarget = tree:kind(argIdx) == NODE_KIND.index and tree:target(argIdx) or nil
	if argTarget then inferCtx.cache[argTarget] = nil end
	local walked = infer.at(inferCtx, argIdx)
	if walked:kind() == KIND.unknown and cached then inferCtx.cache[argIdx] = cached end
	if not walked then return nil end
	-- A narrowed unknown is still unknown, so both callers below decline it: a condition on the
	-- placeholder a local started as says nothing about what the table it holds will be, and the
	-- claim is made again after refinement, when the local has settled.
	return walked, callee
end

--- What a generic `for` gives its *first* name, when the iterator's own signature cannot say:
--- `pairs` is declared as returning `fun(table: table<K, V>): K, V`, and `K` is a generic that
--- nothing in `pairs(t)` binds — the argument is `T`, not `table<K, V>` — so the key reads as
--- unknown. The table it walks says what its keys are, and that is what a `for name in pairs(t)`
--- is asking for.
---@param ctx lye.analyzer.TypingContext
---@param node integer
---@return lye.Type? key
function typing.iteratedKeyOf(ctx, node)
	local walked, callee = walkedIterator(ctx, node)
	if not walked or callee == "ipairs" then return nil end
	-- A table of type `any` has keys of type `any`: TypeScript's rule, and what keeps
	-- `for name in pairs(anytable)` usable when the table is untyped.
	if walked:kind() == KIND.any then return types.ANY_TYPE end
	local kind = walked:kind()
	if kind ~= KIND.object and kind ~= KIND.class and kind ~= KIND.array
	and kind ~= KIND.union then
		return nil
	end
	local keys = types.keyof(walked)
	local keysKind = keys:kind()
	if keysKind == KIND.keyof or keysKind == KIND.never then return nil end
	return keys
end

--- What a generic `for` gives its *second* name: `for key, value in pairs(map)`, `for index,
--- item in ipairs(list)`. The iterator's own type carries the first name and nothing about the
--- second — `ipairs` is written as returning a function of `V[]` — so the table it walks is
--- asked instead, which is what makes `for _, name in ipairs(names)` a string.
---@param ctx lye.analyzer.TypingContext
---@param node integer
function typing.iteratedValueOf(ctx, node)
	local walked = walkedIterator(ctx, node)
	if not walked then return nil end
	-- A list or an index signature says what it holds; a table of named fields is what `pairs`
	-- walks, and its values are what the second name gets.
	local held = types.indexResult(walked, nil)
	if held then
		local kind = held:kind()
		-- `any` is an answer, not a gap: a table of type `any` holds values of type `any`, and
		-- `for _, u in ipairs(data.units)` must not leave `u` unknown.
		if kind ~= KIND.unknown then return held end
	end
	---@type table<string, lye.Type>?
	local fields = walked:kind() == KIND.object and walked:fields() or nil
	if fields ~= nil and next(fields) then
		---@type lye.Type?
		local union
		for _, field in pairs(fields) do
			if union ~= nil then
				union = types.combine(union, field)
			else
				union = field
			end
		end
		return union
	end
end

--- Whether a value may still be settled by another pass: a placeholder nothing filled in, a
--- type nothing is known about, and the permissive `any` an unannotated `@return` gives. All
--- three are read before what they depend on was typed, and all three can change.
---@param held lye.Type
local function unsettled(held)
	if types.isMutable(held) then return true end
	local kind = held:kind()
	return kind == KIND.unknown or kind == KIND.any
end

--- Whether a function was written with a body at all.
---
--- A definition file declares the library it describes as `function file:close() end`: the
--- annotations are the whole of the function, so there is no body that could contradict them.
--- The parser holds a body's statements as nodes of their own rather than as something the
--- function answers for, so what says a body was written is a node inside the function's own
--- span — a parameter is a token, not a node, which is what leaves an empty declaration with
--- nothing in it. The span is also how a `return` was placed in the function that owns it, and
--- what is asked here is the same question one step earlier.
---@param tree lye.Tree
---@param index integer
---@return boolean
local function hasBody(tree, index)
	local fnStart, fnStop = tree:start(index), tree:stop(index)
	for node = 1, tree:nodeCount() do
		-- A node inside the span is a statement of the body, a nested function, or the body
		-- of an arrow, which is the expression itself.
		if node ~= index and tree:start(node) >= fnStart and tree:stop(node) <= fnStop then
			return true
		end
	end
	return false
end

--- What an iterator function gives at `position`: its own return list, or the plain return for
--- the first. Hoisted beside `claimLoops` rather than declared inside its loop: a closure made
--- per variable per typing pass was a table per variable and an FNEW that stopped LuaJIT from
--- recording the loop at all.
---@param fn lye.Type
---@param position integer
local function yieldedFromFn(fn, position)
	local value = position <= fn:valueCount() and fn:valueAt(position) or nil
	if value == nil and position == 1 then value = fn:returns() end
	return value
end

--- What the value `yielded` gives at `position`, looking through a union of callables.
---@param yielded lye.Type
---@param position integer
local function yieldedValueAt(yielded, position)
	if types.isFn(yielded) then return yieldedFromFn(yielded, position) end
	if yielded:kind() == KIND.union then
		for index = 1, yielded:memberCount() do
			local member = yielded:memberAt(index)
			if types.isFn(member) then
				local value = yieldedFromFn(member, position)
				if value then return value end
			end
		end
	end
	return nil
end

--- Claim the names a generic `for` declares from what its iterator yields. A numeric loop
--- counts, and a table walked by `pairs`/`ipairs` names its key and the value it holds.
---
--- The walked table may learn its element type after the typing rounds: `local order = {}` filled
--- by `order[#order + 1] = index` is widened by `recordIndexedWrites`, which runs later. The names
--- are claimed again from the settled table rather than left as the unknown they were.
---@param ctx lye.analyzer.WorkingTypingContext
---@param reused (fun(start: integer, stop: integer): boolean?)? whether a span belongs to a reused item
local function claimLoops(ctx, reused)
	local tree = ctx.tree
	local self, inferCtx, loopOf = ctx.self, ctx.inferCtx, ctx.loopOf
		---@type table<integer, integer>
		local ordinals = {}
		for _, variable in ipairs(self.variables) do
			---@type integer?
			local loopNode
			if variable.qualifier == "loop"
			and not (reused and reused(variable.start, variable.stop or variable.start)) then
				loopNode = loopOf(variable)
			end
			-- Every name a generic `for` declares is typed: an iterator function names what each
			-- call gives in turn, and a table walked by `pairs`/`ipairs` says its key and value.
			if loopNode ~= nil then
				-- The position is the name's place among the loop's own names, so a name that is
				-- still unresolved this round is read again in the same place next round rather
				-- than letting the next name take its slot.
				local position = (ordinals[loopNode] or 0) + 1
				ordinals[loopNode] = position
				local isNumeric = tree:is(loopNode, NODE_FLAG.NUMERIC)
				local iterator = tree:childCount(loopNode) >= 1 and tree:childAt(loopNode, 1) or nil
				local current = variable.declared
				local currentKind = current and current:kind()
				-- An `any` is not an answer: it is what an unbound generic gives before the table
				-- the loop walks has settled, and the name is claimed again once it has. Without
				-- that, a guard read before the table settled left the loop's value `any` for good.
				if not current or currentKind == KIND.unknown or currentKind == KIND.any
					or currentKind == KIND.never
					or (currentKind == KIND.union and current:memberCount() == 0)
					or types.isMutable(current) then
					---@type lye.Type?
					local wanted
					if isNumeric then
						if position == 1 then wanted = types.NUMBER end
					elseif iterator ~= nil then
						local yielded = infer.at(inferCtx, iterator)
						-- A value nothing is known about yet, narrowed or not, is not an iterator
						-- that may be optional: it is still `unknown`, so the lookups below answer
						-- nil and leave the name unclaimed until the typing round has typed it.
						if yielded ~= nil then
							-- `pairs(t)` names its key as a generic the call cannot bind; the table
							-- it walks knows. Everything else takes the iterator's own result.
							if position == 1 then wanted = typing.iteratedKeyOf(ctx, loopNode) end
							if wanted == nil and position == 2 then
								wanted = typing.iteratedValueOf(ctx, loopNode)
								-- A list written in place — `for _, kind in ipairs({ "workspace",
								-- "package" })` — holds the elements as written. The table literal
								-- widened each to `string`; the names are the literals the loop was
								-- written over, which is what the body tests against.
								if wanted ~= nil and wanted:kind() == KIND.string then
									local first
									if tree:kind(iterator) == NODE_KIND.call and tree:argCount(iterator) >= 1 then
										local argIdx = tree:argAt(iterator, 1)
										if tree:kind(argIdx) == NODE_KIND.table
											and tree:elementCount(argIdx) >= 0 then
											first = argIdx
										end
									end
									if first then
										local literal
										for index = 1, tree:elementCount(first) do
											local held = infer.at(inferCtx, tree:elementAt(first, index))
											literal = literal and types.combine(literal, held) or held
										end
										if literal ~= nil then wanted = literal end
									end
								end
							end
							if wanted == nil then wanted = yieldedValueAt(yielded, position) end
							-- `ipairs` and `pairs` never hand the body a nil value: the loop stops
							-- before one. An element type that still carries the nil an optional
							-- expression left in the constructor is the value that is there, not
							-- `T?` — the table `(found.parent and { found.parent }) or {}` only
							-- ever holds the present parent.
							if wanted ~= nil and position == 2 then
								local callee = tree:callee(iterator)
								if (callee == "ipairs" or callee == "pairs")
								and inferCtx.isBuiltin(callee, tree:start(iterator)) then
									wanted = types.excludeType(wanted, types.NIL_TYPE) or wanted
								end
							end
							-- A generic `for` stops when the first value is nil, so the body only
							-- runs with the first name present: `for x in iterator()` is not `x?`.
							if position == 1 and wanted then
								wanted = types.excludeType(wanted, types.NIL_TYPE) or wanted
							end
						end
					end
					if wanted ~= nil and wanted:kind() ~= KIND.unknown
					and not types.isMutable(wanted) then
						variable.declared = wanted
						if deps then shadow.touch(variable) end
					end
				end
			end
		end
	end

--- Claim the names of a generic `for` again, for a table a later pass widened.
---@param ctx lye.analyzer.WorkingTypingContext
function typing.claimLoopVariables(ctx)
	claimLoops(ctx, nil)
end

--- Bind the generic names a call's arguments left unbound from the type its result is stored in.
--- `---@type integer[] local values = array()` with `array<T>(t?: T[]): T[]` makes `T` the integer
--- the declaration promises, the way a contextual result infers a type argument in TypeScript.
--- A name nothing binds, not even the target, stays the permissive `any` the call already gave it.
---@param ctx lye.analyzer.TypingContext
---@param node integer?
---@param held lye.Type
---@param expected lye.Type?
---@param position integer which value of a multi-value call this is
local function bindFromTarget(ctx, node, held, expected, position)
	if expected == nil or node == nil or held == nil then return held end
	local tree = ctx.tree
	if tree:kind(node) ~= NODE_KIND.call then return held end
	if expected:kind() == KIND.any or types.isMutable(expected) then return held end
	local signature, calleeType = ctx.signatureOfCall(node)
	local inferCtx = ctx.inferCtx
	calleeType = calleeType or infer.calleeTypeOf(inferCtx, node)
	if calleeType == nil or not types.isFn(calleeType) then return held end
	-- A callee reached through a field or a required module has no signature entry; the generics
	-- it declares travel on the callable itself.
	local generics = signature and signature.generics or types.booleanMapOf(calleeType:generics())
	if not generics or next(generics) == nil then return held end
	local pattern = calleeType:valueAt(position) or calleeType:returns()
	if pattern == nil or not types.mentions(pattern, generics) then return held end
	-- What the arguments already bind: a name they decide is not the target's to decide, and the
	-- call's own answer is the one the check compares with the declaration.
	---@type table<string, lye.Type>
	local bound = {}
	local argCount = tree:argCount(node)
	for index = 1, argCount do
		local wanted = calleeType:paramAt(index)
		local argIdx = tree:argAt(node, index)
		if wanted and argIdx then
			infer.bindArgument(inferCtx, wanted, infer.at(inferCtx, argIdx), argIdx, generics,
				types.booleanMapOf(calleeType:consts()), bound)
		end
	end
	---@type table<string, boolean>
	local unbound = {}
	for name in pairs(generics) do
		if bound[name] == nil then unbound[name] = true end
	end
	if next(unbound) == nil then return held end
	if not types.mentions(pattern, unbound) then return held end
	---@type table<string, lye.Type>
	local fromTarget = {}
	infer.bind(pattern, expected, unbound, fromTarget)
	if next(fromTarget) == nil then return held end
	for name, value in pairs(fromTarget) do bound[name] = value end
	return types.substitute(pattern, bound)
end

--- Type every variable from the arena. Run until it settles: a call can be met before
--- its callee's `@return` is known, which leaves a mutable unknown for `refine` to
--- promote in place, so one pass is not enough on its own.
---@param ctx lye.analyzer.WorkingTypingContext
---@param only table<lye.analyzer.Variable, boolean>? the names a later pass has to read again
---@param reused fun(start: integer, stop: integer): boolean? whether a span belongs to an item
--- whose cached result is being reused — its nodes are not typed and its diagnostics are copied
---@param passKind string? why the pass runs, when it is not a full walk of the document:
--- `"secondRead"` reads again only the names whose value was still a placeholder, `"settle"`
--- retypes after a shape write landed. Both are followed by a full walk wherever their answers
--- reach a decision, so the phases that only that walk needs are left out of them. Refinement is
--- not one of those: it promotes the narrowed reads the value it settled now reaches.
function typing.typeAll(ctx, only, reused, passKind)
	local isSecondRead = passKind == "secondRead"
	local isSettle = passKind == "settle"
	local tree, self = ctx.tree, ctx.self
	local inferCtx, signatures = ctx.inferCtx, ctx.signatures
	local counters = ctx.counters
	local phaseAt = counters and os.clock() or 0
	indexes(ctx)
	-- A generic call below replaces the value of every declaration that reads it, and those are
	-- found by asking each variable what its declaration's value is. That answer does not change
	-- while a pass runs, so it is built once and kept by declaration value: a document with many
	-- generic calls would otherwise walk every variable for each of them.
	---@type table<integer, lye.analyzer.Variable[]>?
	local variablesByValue
	---@param node integer
	---@return lye.analyzer.Variable[]?
	local function variablesReadingValue(node)
		local held = variablesByValue
		if held == nil then
			held = {}
			for _, variable in ipairs(self.variables) do
				local declaration = variable.declaration
				if (declaration:valuePosition() or 1) == 1 then
					local value = declaration:valueIndex()
					if value then
						local list = held[value]
						if not list then
							list = {}
							held[value] = list
						end
						list[#list + 1] = variable
					end
				end
			end
			variablesByValue = held
		end
		return held[node]
	end
	---@type integer[]
	local functionNodes = ctx.functionNodes or {}
	---@type integer[]
	local callNodes = ctx.callNodes or {}

	-- Every function body has a callable before the walk asks for one. Inference makes these
	-- lazily, and a callback written straight into a call may only be reached at a point after
	-- the loop over bodies, which left its result `any` for every check that read the call.
	for _, node in ipairs(functionNodes) do
		local called = inferCtx.fnTypes[node]
		if not called then
			called = types.fn({}, types.mutable(), tree:is(node, NODE_FLAG.VARIADIC))
			inferCtx.fnTypes[node] = called
		end
		if not called:isParamsFilled() then
			local params = {}
			for position = 1, tree:parameterCount(node) do
				local paramStart = tree:declaration(tree:parameterIdAt(node, position)):start()
				local variable = self.byStart[paramStart]
				params[#params + 1] = (variable and variable.declared) or types.ANY_TYPE
			end
			called:setParams(params)
			called:setFlag(FLAG.HAS_INFERRED_PARAMS, hasInferredParams(self, tree, node))
			called:setFlag(FLAG.PARAMS_FILLED, true)
		end
		called:setFlag(FLAG.VARIADIC, tree:is(node, NODE_FLAG.VARIADIC))
	end
	local returns, resolve = ctx.returns, ctx.resolve
	local fieldReturns = ctx.fieldReturns
	local annotationReturns = ctx.annotationReturns
	local signatureOfCall = ctx.signatureOfCall
	local bodyOwner, annotatedBodies = ctx.bodyOwner, ctx.annotatedBodies
	local signatureOfDecl = ctx.signatureOfDecl
	-- What a function's `...` holds, where its declaration said. Every `...` node inside the body
	-- is that type, so `select(i, ...)` and `{ ... }` stop being a use of an unknown value.
	-- The annotations are read before the rounds start and the map is keyed by node, so the scan
	-- runs once per analysis: finding the innermost body of each `...` costs a walk of every body.
	if not ctx.varargScanned then
		ctx.varargScanned = true
		local varargTypes = {}
		for index, declaration in pairs(bodyOwner) do
			local signature = signatureOfDecl[declaration]
			for _, annotation in ipairs(signature and signature.params or {}) do
				if annotation.name == "..." and annotation.type then
					local resolved = memo.parse(annotation.type,
					withGenerics(signature.generics, signature.constraints, resolve, true))
					if resolved then varargTypes[index] = resolved end
					break
				end
			end
		end
		for index = 1, tree:kindCount(NODE_KIND.literal) do
			local node = tree:kindAt(NODE_KIND.literal, index)
			if tree:text(node) == "..." then
				local nodeStart, nodeStop = tree:start(node), tree:stop(node)
				local owner, ownerStart = nil, 0
				for _, body in ipairs(functionNodes) do
					local bodyStart, bodyStop = tree:start(body), tree:stop(body)
					if bodyStart <= nodeStart and bodyStop >= nodeStop
					and (not owner or bodyStart > ownerStart) then
						owner, ownerStart = body, bodyStart
					end
				end
				if owner and varargTypes[owner] then
					inferCtx.varargAt[node] = varargTypes[owner]
				end
			end
		end
	end
	local checkMetatable = ctx.checkMetatable
	-- A written type, read once per document where the analysis gave a cache for it: a context
	-- built by hand — a test's — has none, and parses as it always did.
	---@param text string
	local function parseOne(text) return memo.parse(text, resolve) end
	local parseType = ctx.typeOfText or parseOne

	--- A node that reads `name` through any number of field accesses. When a variable's type is
	--- replaced after a later pass bound a generic, every read of it cached the old answer.
	---@param name string
	---@param idx integer?
	local function readsName(name, idx)
		if not idx then return false end
		if tree:kind(idx) == NODE_KIND.prefix and tree:callee(idx) == name then return true end
		local target = tree:target(idx)
		return target ~= nil and readsName(name, target)
	end

	-- A value after the first from a signature that names several. A local's callable already
	-- carries them, but a definition file's function is reached by name and its signature values
	-- are the only record of the second and later results.
	--- The overload a definition's signature writes that this exact call matches, when the shape
	--- names a concrete result. Definitions spell alternatives with `---@overload`, and the result
	--- of `tonumber(cdata)` is the number its matching shape promises, not the primary `number?`.
	---@param signature lye.analyzer.Signature
	---@param node integer
	---@param position integer
	local function overloadValue(signature, node, position)
		local writtenList = signature.overloads
		if not writtenList or #writtenList == 0 then return nil end
		---@type lye.Type?
		local best
		local bestScore = -1
		local argCount = tree:argCount(node)
		for _, text in ipairs(writtenList) do
			---@type lye.Type?
			local shape = parseType(text)
			local shapeGenerics = shape and types.booleanMapOf(shape:generics()) or nil
			if shape and types.isFn(shape) and not (shapeGenerics and next(shapeGenerics)) then
				local returns = shape:returns()
				local returnsKind = returns and returns:kind()
				if returns and returnsKind ~= KIND.any
				and returnsKind ~= KIND.unknown and returnsKind ~= KIND.void then
					local variadic = shape:isVariadic()
					local fits = variadic or argCount == shape:paramCount()
					local score = 0
					if fits then
						for index = 1, argCount do
							local argIdx = tree:argAt(node, index)
							local wanted = shape:paramAt(index)
							if not wanted and variadic then wanted = shape:variadic() end
							if wanted then
								local actual = infer.at(inferCtx, argIdx)
								if actual and not types.satisfies(actual, wanted) then
									fits = false
									break
								end
								score += 1
							end
						end
					end
					if fits and score > bestScore then best, bestScore = shape, score end
				end
			end
		end
		if not best or not types.isFn(best) then return nil end
		---@type lye.Type?
		local value = position <= best:valueCount() and best:valueAt(position) or nil
		if not value and position == 1 then value = best:returns() end
		if not value and best:isSpread() then
			local count = best:valueCount()
			value = count > 0 and best:valueAt(count) or best:returns()
		end
		return value
	end

	-- What a definition that spells alternatives promises this call, when its primary result is
	-- only optional: `tonumber(cdata)` is the number its `fun(e: ffi.cnum*)` shape names. Inference
	-- asks this while reading the call, so a return or an argument sees the settled type.
	---@param node integer
	---@param position integer
	---@return lye.Type?
	local function overloadResult(node, position)
		local signature = signatureOfCall(node)
		if not signature then return nil end
		local primary = signature.returns and signature.returns.type
		local optional = primary and (primary:find("%?%s*$") ~= nil
		or primary:find("nil%s*|") ~= nil or primary:find("|%s*nil") ~= nil)
		if not optional then return nil end
		return overloadValue(signature, node, position)
	end
	inferCtx.overloadResult = overloadResult

	---@param signature lye.analyzer.Signature
	---@param node integer
	---@param position integer
	local function signatureValue(signature, node, position)
		local written = signature.values and signature.values[position]
		if written and written:find("%?%s*$") then
			local chosen = overloadValue(signature, node, position)
			if chosen then return chosen end
		end
		if not written then return nil end
		local generics = signature.generics
		if not generics or not next(generics) then return parseType(written) end
		local bindings = {}
		for index = 1, tree:argCount(node) do
			local argIdx = tree:argAt(node, index)
			local wanted = signature.params[index]
			local actual = infer.at(inferCtx, argIdx)
			if wanted and wanted.type and actual then
				---@cast actual lye.Type
				infer.bind(parseType(wanted.type), actual, generics, bindings)
			end
		end
		local fallback = withGenerics(generics, signature.constraints, resolve)
		return types.parse(written, function(text) return bindings[text] or fallback(text) end)
	end

	-- The resolver a generic return is read with at a call: the bindings from that call's
	-- arguments first, the signature's own limits behind them. The state is what the loop sets,
	-- so the function is made once rather than per call site — a closure made in the loop stops
	-- the loop from compiling.
	local bindingsNow, fallbackNow
	---@param text string
	local function boundResolver(text)
		local held = bindingsNow and bindingsNow[text]
		if held then return held end
		return fallbackNow and fallbackNow(text) or nil
	end
	claimLoops(ctx, reused)
	phaseAt = markPhase(counters, "tySetup", phaseAt)

	-- Assignments are typed before initializers, and both re-run to the fixpoint, so
	-- `local y = x` sees what `x` was assigned above it rather than what it started as.
	for _, variable in ipairs(self.variables) do
		-- A standard library constant is not this document's to type, and a later pass reads
		-- again only the names the pass before it left unsettled.
		if not variable.isPrelude and (only == nil or only[variable]) then
			local declaration = variable.declaration
			-- The initializer of a name the explicit list did not reach is the value at its position in what
			-- the last expression gives: `local a, b = find(x)` takes the second value of `find`.
			local initialPosition = declaration:valuePosition() or 1
			local declarationValue = declaration:valueIndex()
			-- What the name holds before each write. A compound assignment reads it: `i += x` is
			-- `i = i + x`, and the left side is the value the statement starts from, which is the
			-- promise for an annotated name and the previous write's answer otherwise.
			---@type lye.Type
			local running = variable.declared or variable.initializer or types.mutable()
			for _, assignment in ipairs(variable.assignments) do
				local position = assignment.valueIdx == declarationValue
				and initialPosition or (assignment.valuePosition or 1)
				---@type lye.Type
				local settled = infer.valuesAt(inferCtx, assignment.valueIdx, position)
				if variable.declared ~= nil and assignment.op == nil then
					settled = bindFromTarget(ctx, assignment.valueIdx, settled, variable.declared,
						assignment.valuePosition or 1)
				end
				if assignment.op ~= nil and assignment.targetIdx ~= nil then
					-- The parser records only the right side as the value, so typing that alone
					-- gave `local suffixLength = 3; i += suffixLength` the literal `3`.
					settled = types.binaryResult(assignment.op:sub(1, -2), running, settled)
				end
				-- `---@return T...` gives every value after the ones it names, so there is no
				-- end to reach: what this call was bound to is what its second name takes too.
				if position > 1 and assignment.valueIdx then
					local node = assignment.valueIdx
					local signature = tree:kind(node) == NODE_KIND.call and signatureOfCall(node) or nil
					local returned = signature and signature.returns and signature.returns.type
					if returned and returned:sub(-3) == "..." then
						settled = inferCtx.callTypes[node] or settled
					end
					if signature and (types.isMutable(settled)
					or settled:kind() == KIND.unknown) then
						settled = signatureValue(signature, node, position) or settled
					end
				end
				-- `local out ---@type string[]?` then `out = {}` is the declared type: the empty
				-- literal says nothing a shape could be read from, so the promise is the shape it
				-- takes, as at a declaration. A promise it cannot take — a class with a required
				-- field — is left to the assignment check to report.
				if variable.declared and assignment.op == nil and assignment.valueIdx
				and tree:kind(assignment.valueIdx) == NODE_KIND.table
				and tree:mapCount(assignment.valueIdx) < 0
				and tree:elementCount(assignment.valueIdx) < 0
				and types.satisfies(types.object({}), variable.declared) then
					-- The literal is a value, so the nil half of `string[]?` is not part of what
					-- this write leaves the name holding.
					settled = types.excludeType(variable.declared, types.NIL_TYPE) or variable.declared
				end
				-- The placeholder an assignment started as is shared with everything that read the variable before
				-- it was typed. Filling it in where the answer arrives keeps those reads from staying unknown.
				local isAssignedGlobal = variable.qualifier == "global" and declaration:start() == -1
				if isAssignedGlobal then
					-- A global is not one value: it is a name in a shared environment, and a reader
					-- storing `G = 5` in another name wants the family, the way a written local is
					-- widened when it is assigned again.
					settled = types.widenLiteral(settled)
				end
				local wasMutable = types.isMutable(assignment.type)
				if wasMutable and settled ~= nil then
					types.promote(assignment.type, settled)
				end
				assignment.type = settled
				running = settled
				-- What a later pass is for: this value was read before what it depends on was
				-- known — a callee written below, a `@return` not yet read — and only the names
				-- holding one of those have to be read again.
				if settled ~= nil and unsettled(settled) then
					variable.pending = true
					ctx.pending = true
				end
			end
			local position = declaration:valuePosition() or 1
			if declaration:start() == -1 and variable.qualifier == "global" then
				-- An assigned global's base is unknown: a read before the write has no value, and
				-- the writes below are combined onto it at each offset.
				variable.initializer = types.UNKNOWN_TYPE
			else
				variable.initializer = declarationValue
				and infer.valuesAt(inferCtx, declarationValue, position)
				or kindToType(declaration:initializer())
				if variable.declared ~= nil and declarationValue ~= nil then
					variable.initializer = bindFromTarget(ctx, declarationValue, variable.initializer,
						variable.declared, position)
				end
			end
			-- A spread gives every value after the ones it names, so the second name of
			-- `local a, b = unpack(list)` is what the call was bound to as much as the first.
			if declarationValue then
				local node = declarationValue
				local signature = tree:kind(node) == NODE_KIND.call and signatureOfCall(node) or nil
				if position > 1 then
					local returned = signature and signature.returns and signature.returns.type
					if returned and returned:sub(-3) == "..." then
						variable.initializer = inferCtx.callTypes[node] or variable.initializer
					end
					-- `pcall(require, "name")` answers the module, or `unknown` when it is missing:
					-- the signature can only say `any`, so it does not replace that answer.
					local isGuardedRequire = position == 2
						and infer.guardedRequireValue(inferCtx, node) ~= nil
					if signature and not isGuardedRequire
					and (not variable.initializer or types.isMutable(variable.initializer)
					or variable.initializer:kind() == KIND.unknown) then
						variable.initializer = signatureValue(signature, node, position) or variable.initializer
					end
				end
				-- A definition can spell alternatives; when the primary signature can only say
				-- `number?`, the matching shape says the argument is handled: `tonumber(cdata)`
				-- is a number. A non-optional primary is the answer already.
				local primary = signature and signature.returns and signature.returns.type
				local optional = primary and (primary:find("%?%s*$") ~= nil
				or primary:find("nil%s*|") ~= nil or primary:find("|%s*nil") ~= nil)
				if optional then
					local chosen = overloadValue(signature, node, position)
					if chosen then variable.initializer = chosen end
				end
			end
			-- A declared type says what the value is, and the initializer may say what Lua
			-- consults about it: `---@type Box local b = setmetatable({}, mt)` keeps both.
			if variable.initializer and unsettled(variable.initializer) then
				variable.pending = true
				ctx.pending = true
			end
			local metatable = types.metatableOf(variable.initializer)
			if metatable and variable.declared and not types.metatableOf(variable.declared) then
				variable.declared = types.withMetatable(variable.declared, metatable)
			end
			-- Whatever this pass wrote — an assignment's type, the initializer, a declaration — is
			-- a new state for every read of the name.
			if deps then shadow.touch(variable) end
		end
	end
	phaseAt = markPhase(counters, "tyVars", phaseAt)
	-- A settle pass exists to re-read the names a landed shape write may have changed. What a
	-- function returns is derived from those names by the next full walk, which also owns the
	-- checks this phase writes; deriving it here walked every body for an answer already held.
	if not isSettle then
	-- What a function returns is read off its body: the union of every value it returns, or nil when it
	-- returns nothing. Annotations are left alone, so a `@return` can be compared later.
	-- Innermost function bodies first: `inner` returns the value `outer` hands back, and a
	-- body read before the one it declares saw the unknown the declaration started as.
	-- The order is the same for every walk of one analysis. Inference can add a callable the setup
	-- did not make, so a count of them decides whether the order has to be built again.
	-- Innermost bodies first, then source order. A named comparator keeps its parameter types
	-- written down: the inline one was read as a generic the checker never bound.
	---@param left integer
	---@param right integer
	local function spanOrder(left, right)
		local spanA = tree:stop(left) - tree:start(left)
		local spanB = tree:stop(right) - tree:start(right)
		if spanA ~= spanB then return spanA < spanB end
		return left < right
	end
	---@type integer[]
	local functionIndexes
	local fnTypeCount = 0
	for _ in pairs(inferCtx.fnTypes) do fnTypeCount += 1 end
	local cachedOrder = ctx.functionOrder
	if cachedOrder ~= nil and ctx.functionOrderCount == fnTypeCount then
		functionIndexes = cachedOrder
	else
		functionIndexes = {}
		for index in pairs(inferCtx.fnTypes) do functionIndexes[#functionIndexes + 1] = index end
		table.sort(functionIndexes, spanOrder)
		ctx.functionOrder, ctx.functionOrderCount = functionIndexes, fnTypeCount
	end
	for _, index in ipairs(functionIndexes) do
		local fnType = inferCtx.fnTypes[index]
		if reused and reused(tree:start(index), tree:stop(index)) then
			-- The cached callable already carries what this body returned; its dependents were
			-- seeded with it, and re-deriving it would walk a body nobody changed.
			goto continue_fn
		end
		local values, spread = typing.inferredValuesOf(ctx, index)
		local inferred = values[1]
		-- The body's answers as separate lists, so a destructured call keeps its positions tied
		-- together: `local at, to = spanOf(...)` and `if at then` says which answer `to` has.
		local alternatives = typing.inferredAlternativesOf(ctx, index)
		if inferred then
			-- A call was typed against the return this function had before its body settled: a
			-- recursive call starts as a placeholder, and the value the body returns is worked out
			-- from the non-recursive path first. When the answer changes, the calls of this name
			-- have to read it again — `local r = rec(5)` is `number`, not the `1` the first round
			-- could see.
			local ownerId = bodyOwner[index]
			local ownerDeclaration = ownerId and ctx.declarationAt and ctx.declarationAt(ownerId) or nil
			local declarationName = ownerDeclaration and ownerDeclaration:name() or nil
			local returnsNow = fnType:returns()
			local previous = returnsNow and types.display(returnsNow) or nil
			-- A `---@field f fun(self: T, x: number)` that wrote no result says the call gives
			-- nothing back. The body's own answers describe the body, not this callable, and
			-- writing them here both contradicted the field and made its value unfit for itself.
			local promisedByField = fieldReturns[index]
			if not (promisedByField ~= nil and promisedByField:kind() == KIND.void) then
				fnType:setReturns(inferred)
				fnType:setValues(values)
				fnType:setAlternatives(alternatives)
			end
			if spread ~= nil then fnType:setFlag(FLAG.SPREAD, true) end
			if previous ~= nil and inferred ~= returnsNow and types.display(inferred) ~= previous then
				if declarationName and not declarationName:find("[%.:]") then
					indexes(ctx)
					local nodeReads = ctx.nodeReads or {}
					for _, read in ipairs(nodeReads[declarationName] or {}) do
						if tree:kind(read) == NODE_KIND.call and tree:callee(read) == declarationName then
							inferCtx.cache[read] = nil
							inferCtx.callTypes[read] = nil
							ctx.callsChanged = true
						end
					end
				end
			end
			-- A declaration that named its parameters but not its return takes the inferred
			-- one. `@return`, where it is written, still wins.
			local signature = ownerId and signatureOfDecl[ownerId]
			local variable = ownerDeclaration and self.byStart[ownerDeclaration:start()]
			if signature and variable and variable.declared then
				-- In place, so a call typed before this round reads the return the body turned
				-- out to have rather than the unknown it was given.
				local declared = variable.declared
				if declared:kind() == KIND.fn then
					if not signature.returns then
						local promised = declared:returns()
						if promised == nil or types.isMutable(promised) then
							types.promote(promised, inferred)
							-- What the placeholder now holds is this declaration's answer, and a later
							-- round may have a better one: an early pass can fold a loop write to a
							-- constant's literal, while the settled body reads a number.
							signature.bodyReturn = declared:returns()
						elseif promised == signature.bodyReturn and promised ~= inferred then
							declared:setReturns(inferred)
							signature.bodyReturn = inferred
						end
						declared:setValues(values)
					end
					-- The body's answers are what a destructured caller reads a position from, whether
					-- or not a `@return` promises their types: `decode` says `string[]?, string?`, and
					-- its own `return nil, "boom"` still says which answer `err` comes from. A
					-- definition that spells its answers with `@result` has no body to ask.
					if alternatives ~= nil then
						local answers = alternatives
						if signature.returns then answers = declaredAnswers(alternatives, declared) end
						if answers ~= nil then declared:setAlternatives(answers) end
					end
				end
			end
			-- A field body is called through the declared callable the table holds, not the body's
			-- own inferred callable: `local ok, e = M.b()` reads the declared type, so the body's
			-- answers are attached there too. `declaredAnswers` keeps the declared types and only
			-- the literal status each answer wrote.
			local declaredMethod = ctx.declaredMethodTypes and ctx.declaredMethodTypes[index]
			local methodSignature = ownerId and signatureOfDecl[ownerId]
			if declaredMethod ~= nil and alternatives ~= nil and methodSignature ~= nil
			and methodSignature.returns ~= nil then
				local answers = declaredAnswers(alternatives, declaredMethod)
				if answers ~= nil then declaredMethod:setAlternatives(answers) end
			end
			-- A field promised its callers a result, and the body written for it has to give that: compared
			-- against what the function turned out to be, once the body is typed. The joined answer is
			-- the settled one; a path read here can be less precise than it — an early `json.array()`
			-- still growing, a helper whose generic only the caller binds — and that is not a body that
			-- contradicts its promise. Only when the joined answer does not fit is a path consulted:
			-- there the branch's own literal says which shape of the promise it gives.
			-- A declaration that wrote no result promises nothing about one: a body that gives a
			-- value back is not contradicting the silence, and only a written result bounds it.
			local promise = fieldReturns[index] or annotationReturns[index]
			if promise and promise:kind() ~= KIND.void and inferred then
				local message = types.strictMismatch(promise, inferred, "the result")
				if message then
					local contradicted = false
					for _, value in ipairs(typing.returnedValuesOf(ctx, index)) do
						if not types.isSettledUnknown(value) and not types.isMutable(value)
						and types.strictMismatch(promise, value, "the result") then
							contradicted = true
							break
						end
					end
					if not contradicted then message = nil end
				end
				if message then
					self.diagnostics[#self.diagnostics + 1] = {
						message = message, severity = 1, code = "type",
						start = tree:start(index), stop = tree:stop(index),
					}
				end
			end
		elseif not annotatedBodies[index] then
			-- No returns at all, or a bare `return`, means the caller gets nil. A declaration
			-- that says what it returns is left alone: a stub has not contradicted it yet.
			fnType:setReturns(types.VOID)
		end
		-- The field promised its callers a result, and a body that gives none at all is the
		-- same contradiction as one that gives the wrong type. A function written with no body
		-- — a definition file's `function file:close() end` — promises nothing yet, the way
		-- an annotated `local function g() end` is left alone above: there is nothing there to
		-- contradict the annotation, and only a body that exists can be held to it.
		local promised = fieldReturns[index]
		-- A field that says nothing about a return promises nothing: only a written one can be
		-- contradicted by a body that returns nothing. A promise that nil fits is kept by a
		-- body with no `return` at all, because that is exactly what it hands back.
		local promisedKind = promised and promised:kind()
		local written = promised and promised ~= types.VOID and promisedKind ~= KIND.unknown
		and promisedKind ~= KIND.any and not types.satisfies(types.NIL_TYPE, promised)
		if written and not inferred and not self.isDefinition and hasBody(tree, index) then
			self.diagnostics[#self.diagnostics + 1] = {
				message = string.format("the type says this returns %s, but nothing is returned",
				types.display(promised)),
				severity = 1, code = "return",
				start = tree:start(index), stop = tree:stop(index),
			}
		end
		::continue_fn::
	end
	end
	phaseAt = markPhase(counters, "tyReturns", phaseAt)
	-- A second read of the names that held a placeholder re-derives their values and the results
	-- read off them. The calls were bound by the pass that produced the placeholders, and the
	-- next full walk binds them again; binding them here paid a document scan for nothing.
	if not isSecondRead then
	-- Generic names are bound from the arguments before the results are read, so `id(5)` is
	-- number and `unpack(t)` is whatever `t` holds. The first walk keeps the calls later walks
	-- have to bind again — one whose signature or callee carries generics, one whose callee
	-- nothing has typed yet, and a pattern or `setmetatable` call — and later walks read only
	-- that list instead of every call in the document.
	local bindNodes = ctx.boundCalls or callNodes
	local collected
	if not ctx.boundCalls then collected = {} end
	for _, node in ipairs(bindNodes) do
		local nodeStart, nodeStop = tree:start(node), tree:stop(node)
		if not (reused and reused(nodeStart, nodeStop)) then
			---@type lye.analyzer.Signature?
			local signature = signatureOfCall(node)
			local argCount = tree:argCount(node)
			local interesting = false
			-- A metatable is a relationship of the value it is set on rather than a replacement for its type,
			-- but a class used as one is how a Lua object is written, so `setmetatable({}, Point)` is a `Point`.
			if tree:kind(node) == NODE_KIND.call and argCount >= 0 then
				-- `s:find("%d+")` gives positions and `s:match` gives captures, and a pattern anchored at both
				-- ends cannot fail. The pattern is written at the call, which is what makes this knowable.
				-- The field the call reads is what `subject` was, taken straight rather than written out
				-- with its owner: building `string.find` to throw the owner away was a string per call.
				local target = tree:target(node)
				local field = tree:field(node)
				if not field and target then field = tree:field(target) end
				local subject = field or ""
				local argument = pattern.CALLS[subject]
				local atIndex = tree:is(node, NODE_FLAG.METHOD) and 1 or 2
				local patternIdx = argument and atIndex <= argCount and tree:argAt(node, atIndex) or nil
				local literal = patternIdx and tree:kind(patternIdx) == NODE_KIND.string
					and tree:value(patternIdx) or nil
				if type(literal) == "string" then
					local values = pattern.values(subject, literal)
					if values then
						interesting = true
						local cached = inferCtx.cache[node]
						if cached and types.isMutable(cached) then types.promote(cached, values[1]) end
						inferCtx.callValues[node] = values
						inferCtx.callTypes[node] = values[1]
						inferCtx.cache[node] = nil
					end
				end
			end
			-- A method declared on a generic class carries variables of its own — `Box<T>` whose
			-- `map` is `---@generic U` — and the call binds those from the arguments the same way
			-- a named generic function binds its own. The first pass read the callback before its
			-- body was typed; this is where the result is bound again once the body settled.
			if tree:kind(node) == NODE_KIND.call then
				local callSignature = signatureOfCall(node)
				---@type lye.Type?
				local callee = callSignature == nil and infer.calleeTypeOf(inferCtx, node) or nil
				if callSignature == nil and (callee == nil or not types.isFn(callee)) then
					-- Nothing has typed the callee yet: a later walk may find it generic.
					interesting = true
				end
				if callee ~= nil and types.isFn(callee) then
					local calleeGenerics = types.booleanMapOf(callee:generics())
					if calleeGenerics and next(calleeGenerics) then
						interesting = true
						---@type table<string, lye.Type>
						local bindings = {}
						-- A method's own parameters leave the receiver out; a plain library
						-- function written `gsub(s, pattern, …)` keeps it in first. Arity decides.
						local shift = (callee:paramCount() == argCount + 1) and 1 or 0
						for index = 1, argCount do
							local argIdx = tree:argAt(node, index)
							local wanted = callee:paramAt(index + shift)
							local actual = infer.at(inferCtx, argIdx)
							if wanted and actual then
								infer.bindArgument(inferCtx, wanted, actual, argIdx, calleeGenerics,
								types.booleanMapOf(callee:consts()), bindings)
							end
						end
						if next(bindings) then
							local bound = types.substitute(callee:returns(), bindings)
							---@type lye.Type?
							local cached = inferCtx.cache[node]
							local differs = true
							if cached and bound then
								differs = cached ~= bound and types.display(cached) ~= types.display(bound)
							end
							if bound and differs then
								inferCtx.callTypes[node] = bound
								inferCtx.cache[node] = nil
								for _, variable in ipairs(self.variables) do
									if variable.declaration:valueIndex() == node
									and (variable.declaration:valuePosition() or 1) == 1 then
										variable.initializer = bound
										variable.pending = true
										if deps then shadow.touch(variable) end
										ctx.callsChanged = true
										for read = 1, tree:nodeCount() do
											if readsName(variable.name, read) then
												inferCtx.cache[read] = nil
											end
										end
									end
								end
							end
						end
					end
				end
			end
			if tree:kind(node) == NODE_KIND.call and tree:calleeId(node) == STR.setmetatable and argCount >= 0 then
				interesting = true
				local firstArg = argCount >= 1 and tree:argAt(node, 1) or nil
				local secondArg = argCount >= 2 and tree:argAt(node, 2) or nil
				local held = infer.at(inferCtx, firstArg)
				local metatable = infer.at(inferCtx, secondArg)
				checkMetatable(self, tree, metatable, held, secondArg)
				---@type lye.Type?
				local bound
				-- A generic class used bare — `setmetatable({ value = v }, Box)` — was built with
				-- every parameter `unknown`, so its declared fields say nothing about the value
				-- being wrapped. The instance is the literal, made a value of the class: keeping
				-- the literal's own fields is what knows `value` is `v`.
				local bareGeneric = false
				if metatable and metatable:kind() == KIND.class then
					local raw = metatable:raw()
					local params = type(raw) == "table" and raw.params or nil
					if type(params) == "table" and #params > 0 and metatable:argCount() > 0 then
						bareGeneric = true
						for index = 1, metatable:argCount() do
							if metatable:argAt(index):kind() ~= KIND.unknown then
								bareGeneric = false
								break
							end
						end
					end
				end
				if held and metatable and metatable:kind() == KIND.class and not bareGeneric then
					-- The instance is a value of the class. A class type is shared, so the copy
					-- keeps the metatable from reaching every other reader while the fields stay
					-- the class's own table: a field the constructor learns is on the class too.
					local existing = inferCtx.callTypes[node]
					if existing and not types.isMutable(existing) and existing:kind() == KIND.class then
						existing:setMetatable(metatable)
						bound = existing
					else
						bound = types.withMetatable(metatable, metatable)
					end
				elseif held and metatable and held:kind() == KIND.object then
					-- `setmetatable({}, Class)` is the literal with the class's `__index` beside it,
					-- and the object being given the metatable is the instance: keeping its type in
					-- place makes the value read the same in every round, and the reads it does not
					-- carry itself are answered through `__index` when they are asked for.
					if held:metatable() == nil then held:setMetatable(metatable) end
					bound = held:metatable() == metatable and held or types.withMetatable(held, metatable)
				else
					bound = held and metatable and types.withMetatable(held, metatable)
				end
				if bound then
					---@type lye.Type?
					local cached = inferCtx.cache[node]
					if cached and types.isMutable(cached) then types.promote(cached, bound) end
					inferCtx.callTypes[node] = bound
					inferCtx.cache[node] = nil
				end
			elseif signature and signature.generics and next(signature.generics) then
				interesting = true
				local returned = signature.returns and signature.returns.type
				local bindings = {}
				for index = 1, argCount do
					local argIdx = tree:argAt(node, index)
					local wanted = signature.params[index]
					local actual = infer.at(inferCtx, argIdx)
					if wanted and wanted.type and actual then
						infer.bind(parseType(wanted.type), actual,
						signature.generics, bindings)
					end
				end
				if returned then
					---@type string
					local genericText = returned
					if returned:sub(-3) == "..." then
						genericText = (returned:sub(1, -4):gsub("%s+$", ""))
					end
					-- A binding from the arguments beats the name's own limit, which is what is
					-- left when nothing was bound: `math.max(1, 2)` is a number either way.
					local fallback = withGenerics(signature.generics, signature.constraints, resolve)
					bindingsNow, fallbackNow = bindings, fallback
					local substituted = types.parse(genericText, boundResolver)
					bindingsNow, fallbackNow = nil, nil
					-- What was cached before the binding was known has to be recomputed.
					if substituted then
						local cached = inferCtx.cache[node]
						if cached and types.isMutable(cached) then
							types.promote(cached, substituted)
						end
						inferCtx.callTypes[node] = substituted
						inferCtx.cache[node] = nil
						-- A declaration reading this call was typed from the answer it had before
						-- the arguments bound its variables: `local first = unpack(list)` kept the
						-- bare `T`. Only that unsettled answer is replaced: a call whose result the
						-- solver already worked out for itself — `local f = assert(x)` is x without
						-- nil — is narrower than what the signature alone can say, and overwriting
						-- it with the binding would put the nil back.
						local reading = variablesReadingValue(node)
						if reading then
							for _, variable in ipairs(reading) do
								local held = variable.initializer
								if held == nil or types.isMutable(held) or held:kind() == KIND.unknown
								or types.isSymbolic(held) then
									variable.initializer = substituted
									variable.pending = true
									ctx.callsChanged = true
									if deps then shadow.touch(variable) end
									for read = 1, tree:nodeCount() do
										if readsName(variable.name, read) then inferCtx.cache[read] = nil end
									end
								end
							end
						end
					end
				end
			end
			if collected and interesting then collected[#collected + 1] = node end
		end
	end
	if collected then ctx.boundCalls = collected end
	end
	phaseAt = markPhase(counters, "tyCalls", phaseAt)
	-- `local a, b = unpack(list)` gives every name the spread's type. The model links one
	-- value to a statement, so the names after the first would otherwise have none.
	local spreads = {}
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		local declarationStart, declarationStop = declaration:start(), declaration:stop()
		if not (reused and reused(declarationStart, declarationStop)) then
			local node = declaration:valueIndex()
			local callee = node and tree:kind(node) == NODE_KIND.call and tree:callee(node) or nil
			local signature = callee and signatures[callee]
			local returned = signature and signature.returns
			local anchorIdx = declaration:anchorIndex()
			if anchorIdx and returned and returned.type and returned.type:sub(-3) == "..." then
				spreads[anchorIdx] = inferCtx.callTypes[node]
			end
		end
	end
	for _, variable in ipairs(self.variables) do
		local declaration = variable.declaration
		local anchorIdx = declaration:anchorIndex()
		local spread = anchorIdx and spreads[anchorIdx]
		if spread and not declaration:valueIndex() then
			variable.initializer = spread
			if deps then shadow.touch(variable) end
		end
	end
	-- Refinement stays in every pass: the value a second read settles here is what the narrowed
	-- reads around it need, and a test (`issues-fpflow`) reads the narrow one typeAt after the
	-- analysis, without another full walk to repair it.
	infer.refine(inferCtx, returns, "typing")
	phaseAt = markPhase(counters, "tySpreadsRefine", phaseAt)
	-- Refine may have replaced the cached answer of a value a running type was built from.
	self.flowEpoch = (self.flowEpoch or 0) + 1
	-- Refine may have replaced the cached answer of an assignment's value after the
	-- assignment was typed. Only an unknown a condition narrowed is stale here; rewriting every
	-- settled assignment would disturb multi-value positions and call results.
	local assignmentsChanged = false
	-- This refresh hands a value refinement found to the assignment that read it. A pass that
	-- retypes names against the settled values already reads them, and a second read re-derives
	-- them; only the full walk needs the hand-off between its own typing and returning phases.
	if not (isSecondRead or isSettle) then
	for _, variable in ipairs(self.variables) do
		for _, assignment in ipairs(variable.assignments) do
			if types.isNarrowed(assignment.type) then
				local cached = assignment.valueIdx and infer.valuesAt(inferCtx,
				assignment.valueIdx, assignment.valuePosition or 1)
				if cached and cached:kind() ~= KIND.unknown and not types.isMutable(cached) then
					assignmentsChanged = true
					assignment.type = cached
					if deps then shadow.touch(variable) end
				end
			end
		end
	end
	end
	-- Return expressions were inferred before that refresh too. Read them again now that
	-- the names they depend on have their final values.
	if assignmentsChanged then
		for index in pairs(inferCtx.fnTypes) do
			---@cast index integer
			local body = tree:body(index)
			if body ~= nil then inferCtx.cache[body] = nil end
			for _, statement in ipairs(ctx.returnsOf[index] or {}) do
				for child = 1, tree:childCount(statement) do
					inferCtx.cache[tree:childAt(statement, child)] = nil
				end
			end
			local fnType = inferCtx.fnTypes[index]
			local values, spread = typing.inferredValuesOf(ctx, index)
			if values[1] then
				fnType:setReturns(values[1])
				fnType:setValues(values)
				fnType:setAlternatives(typing.inferredAlternativesOf(ctx, index))
				if spread ~= nil then fnType:setFlag(FLAG.SPREAD, true) end
			end
		end
	end
	-- The table a generic `for` walks may only have become knowable once the names it reads
	-- settled; its loop variables are claimed again here.
	claimLoops(ctx, reused)
	-- A call typed before its callee's body settled still holds the unknown the first
	-- pass cached, while the callable now names a result. Rebind those calls, and let the
	-- caller type the declarations reading them once more.
	-- A call typed before its callee's body settled is rebound by the next full walk; a second
	-- read of a few names has no new callable answer to hand it.
	if not isSecondRead then
	for index = 1, tree:kindCount(NODE_KIND.call) do
		local node = tree:kindAt(NODE_KIND.call, index)
		local cached = inferCtx.cache[node]
		if cached and (types.isMutable(cached) or cached:kind() == KIND.unknown) then
			---@type lye.Type?
			local calleeType = infer.calleeTypeOf(inferCtx, node)
			---@type lye.Type?
			local known = inferCtx.callTypes[node]
			if known == nil and calleeType ~= nil and types.isFn(calleeType) then
				known = infer.boundReturn(inferCtx, node, calleeType)
			end
			if known ~= nil and known:kind() ~= KIND.unknown and not types.isMutable(known) then
				inferCtx.cache[node] = known
				ctx.callsChanged = true
				for _, variable in ipairs(self.variables) do
					if variable.declaration:valueIndex() == node
					and (variable.declaration:valuePosition() or 1) == 1 then
						variable.initializer = known
						variable.pending = true
						if deps then shadow.touch(variable) end
					end
				end
			end
		end
	end
	end
	phaseAt = markPhase(counters, "tyTail", phaseAt)
	if counters then counters.typeAllCalls = (counters.typeAllCalls or 0) + 1 end
end

--- The callback a call expects is the body it is written with. A function literal passed
--- straight to `table.sort`, `string.gsub`, `pcall` or a project's own signature has
--- parameters the signature already names, and every `function(a, b)` written for one would
--- otherwise be `any`: `a < b` and `c:upper()` would be uses of a value nothing is known
--- about. The literal's unannotated parameters take the expected types, and the callable the
--- literal stands for keeps them, so a later check reads the same signature the call did.
--- Runs after the first typing pass, because the argument a variable is written as — the
--- element type of `list` — has to be known before `T` can be bound to it. Returns whether
--- anything changed, so the caller can type the bodies again.
---@param ctx lye.analyzer.TypingContext
---@param only table<lye.analyzer.Variable, boolean>?
---@param reused fun(start: integer, stop: integer): boolean?
---@return boolean changed
function typing.contextualize(ctx, only, reused)
	local tree, self, inferCtx = ctx.tree, ctx.self, ctx.inferCtx
	local changed = false

	--- The callable member of an expected type: many callbacks are written optional, and a
	--- union says the same signature as the member that is there.
	---@param expected lye.Type?
	local function callableOf(expected)
		if not expected then return nil end
		if expected:kind() == KIND.fn then return expected end
		if expected:kind() == KIND.union then
			for index = 1, expected:memberCount() do
				local member = expected:memberAt(index)
				if member:kind() == KIND.fn then return member end
			end
		end
	end

	--- A function passed by name is still the body the call expects: `local handler = function(req) …`
	--- or `local function handler(req) …` then `serve({ handler = handler })`. Looking through
	--- the name lets the signature reach the parameter the same way it does for a literal.
	---@param node integer?
	local function bodyOf(node)
		if not node then return nil end
		local kind = tree:kind(node)
		if kind == NODE_KIND["function"] then return node end
		local name = kind == NODE_KIND.prefix and not tree:field(node) and tree:callee(node) or nil
		if not name then return nil end
		local nodeStart = tree:start(node)
		local scope = ctx.scopeAt(self, nodeStart)
		local variable = ctx.lookupIn(scope, name, nodeStart)
		local declaration = variable and variable.declaration
		local valueIdx = declaration and declaration:valueIndex()
		if valueIdx and tree:kind(valueIdx) == NODE_KIND["function"] then return valueIdx end
		return nil
	end

	---@param fnNode integer
	---@param expected lye.Type
	local function apply(fnNode, expected)
		local fnType = inferCtx.fnTypes[fnNode]
		or infer.at(inferCtx, fnNode)
		if not fnType or not types.isFn(fnType) then return end
		local params = {}
		for index = 1, tree:parameterCount(fnNode) do
			local paramStart = tree:declaration(tree:parameterIdAt(fnNode, index)):start()
			local variable = self.byStart[paramStart]
			local wanted = expected:paramAt(index)
			if not wanted and expected:isVariadic() then wanted = expected:variadic() end
			---@type lye.Type?
			local declared = variable and variable.declared
			if variable and not variable.declaredExplicit then
				-- `function` and `fun(x: any)` name no type for the parameter. Binding the
				-- literal to a settled `any` would report every use in its body, but the
				-- writer declared nothing; keep it a mutable unknown like an unannotated
				-- parameter.
				if wanted and wanted:kind() == KIND.any then wanted = types.mutable() end
				if wanted then
					declared = wanted
					-- A callable the writer typed is a promise about the body, so its call sites
					-- must not widen the parameter and the assignment check must compare against
					-- the signature that was written.
					variable.isContextual = true
				elseif declared ~= nil and types.isMutable(declared) then
					-- The body already reads this placeholder. A fresh one is the same answer to
					-- every reader, and replacing it would report a change that did not happen:
					-- the contextualize loop then retyped the whole document once more, up to its
					-- cap, for nothing.
					declared = variable.declared
				elseif declared == nil or declared:kind() == KIND.any then
					declared = types.mutable()
				end
				if variable.declared ~= declared then
					changed = true
					variable.declared = declared
					variable.pending = true
					if deps then shadow.touch(variable) end
					-- A read of the parameter was typed before this signature arrived; the
					-- cache holds the `any` it had then, and the body has to see the new type.
					-- An expression built on the read keeps its own answer too — `req.path` cached
					-- the `any` of a receiver that is now `Req` — so the parents are read again as
					-- well, up to the body that owns them.
					local reads = ctx.nodeReads and ctx.nodeReads[variable.name]
					for _, read in ipairs(reads or {}) do
						inferCtx.cache[read] = nil
						local node = tree:parent(read)
						while node ~= nil and tree:kind(node) ~= NODE_KIND["function"] do
							inferCtx.cache[node] = nil
							node = tree:parent(node)
						end
					end
				end
			end
			params[index] = declared or types.mutable()
		end
		fnType:setParams(params)
		-- The signature is the one that was written, so a call to this body is checked against
		-- it rather than passed a value nothing is known about.
		fnType:setFlag(FLAG.HAS_INFERRED_PARAMS, false)
		fnType:setVariadic(expected:variadic())
		fnType:setFlag(FLAG.VARIADIC, tree:is(fnNode, NODE_FLAG.VARIADIC))
	end

	-- A function written as a result is typed by the result the enclosing declaration
	-- promised: `---@return fun(text: string)` over `return function(text) … end` gives
	-- `text` its string even though no call hands the literal its signature.
	for index = 1, tree:kindCount(NODE_KIND.returnStmt) do
		local node = tree:kindAt(NODE_KIND.returnStmt, index)
		local valueIdx = tree:childCount(node) >= 1 and tree:childAt(node, 1) or nil
		local value = valueIdx
		if value and tree:kind(value) == NODE_KIND["function"]
			and not (reused and reused(tree:start(value), tree:stop(value))) then
			local nodeStart, nodeStop = tree:start(node), tree:stop(node)
			local owner, ownerStart
			for fnIndex = 1, tree:kindCount(NODE_KIND["function"]) do
				local fn = tree:kindAt(NODE_KIND["function"], fnIndex)
				local fnStart, fnStop = tree:start(fn), tree:stop(fn)
				if fnStart <= nodeStart and fnStop >= nodeStop
				and (owner == nil or (ownerStart ~= nil and fnStart > ownerStart)) then
					owner, ownerStart = fn, fnStart
				end
			end
			local fnType = owner and inferCtx.fnTypes[owner]
			---@type lye.Type?
			local expected
			if fnType ~= nil then expected = callableOf(fnType:returns()) end
			if expected ~= nil then apply(value, expected) end
		end
	end

	--- The parameter types a pattern call hands its replacement function, and the written
	--- argument that function fills: `s:gsub(p, f)` writes it second, `string.gsub(s, p, f)`
	--- third. Nil when the call is not a `gsub` or its pattern is not written out.
	---@param node integer
	---@param argCount integer
	---@return lye.Type[]? params
	---@return integer? argument
	local function captureParameters(node, argCount)
		local target = tree:target(node)
		local field = tree:field(node)
		if not field and target then field = tree:field(target) end
		local subject = field and field:match("([%w_]+)$")
		if subject ~= "gsub" then return nil end
		local atIndex = tree:is(node, NODE_FLAG.METHOD) and 1 or 2
		if atIndex > argCount then return nil end
		local at = tree:argAt(node, atIndex)
		local literal = tree:kind(at) == NODE_KIND.string and tree:value(at) or nil
		if type(literal) ~= "string" then return nil end
		return pattern.parameters(subject, literal), atIndex + 1
	end

	for index = 1, tree:kindCount(NODE_KIND.call) do
		local node = tree:kindAt(NODE_KIND.call, index)
		if not (reused and reused(tree:start(node), tree:stop(node))) then
			local argCount = tree:argCount(node)
			-- Only a call that has a function body written into it has anything to type here.
			-- Walking every call for a callback that is not there was most of a full check.
			local hasBody = false
			for argIndex = 1, argCount do
				local argument = tree:argAt(node, argIndex)
				if bodyOf(argument) then
					hasBody = true
					break
				end
				if tree:kind(argument) == NODE_KIND.table and tree:mapCount(argument) > 0 then
					for mapIndex = 1, tree:mapCount(argument) do
						if bodyOf(tree:mapValue(argument, mapIndex)) then
							hasBody = true
							break
						end
					end
					if hasBody then break end
				end
			end
			if not hasBody then goto continue_call end
			---@type lye.Type?
			local calleeType = infer.calleeTypeOf(inferCtx, node)
			if calleeType and types.isFn(calleeType) then
				local paramCount = calleeType:paramCount()
				-- A receiver written with `:` occupies the first parameter when the callable
				-- is a plain function (`s:gsub(pattern, repl)` is `string.gsub(s, pattern,
				-- repl)`); a method declared on a class already leaves it out.
				local shift = 0
				if tree:is(node, NODE_FLAG.METHOD) then
					---@type lye.Type?
					local receiver = infer.at(inferCtx, tree:target(node))
					local first = calleeType:paramAt(1)
					if first and receiver and types.satisfies(receiver, first) then shift = 1 end
				end
				---@type table<string, lye.Type>
				local bindings = {}
				---@type table<string, boolean>?
				local generics = types.booleanMapOf(calleeType:generics())
				if generics ~= nil and next(generics) then
					for argIndex = 1, argCount do
						local argIdx = tree:argAt(node, argIndex)
						local wanted = calleeType:paramAt(argIndex + shift) or calleeType:variadic()
						local actual = infer.at(inferCtx, argIdx)
						if wanted and actual then
							infer.bindArgument(inferCtx, wanted, actual, argIdx, generics,
							types.booleanMapOf(calleeType:consts()), bindings)
						end
					end
					-- A name no argument binds yet — `list` is still the table a loop is filling —
					-- says nothing about the callback. Left in, the literal `T` would become the
					-- parameter's type and every use of it would be reported against a name no
					-- caller can satisfy; `any` keeps the parameter open (`apply` reads it as a
					-- placeholder) until a later round binds the name.
					for name in pairs(generics) do
						if bindings[name] == nil then
							bindings[name] = types.ANY_TYPE
							ctx.unboundGenerics = true
						end
					end
				end
				for argIndex = 1, argCount do
					local argIdx = tree:argAt(node, argIndex)
					local argument = argIdx
					if bodyOf(argument) or tree:kind(argument) == NODE_KIND.table then
						local wanted = calleeType:paramAt(argIndex + shift)
						if not wanted and calleeType:isVariadic() and argIndex + shift > paramCount then
							wanted = calleeType:variadic()
						end
						if wanted and next(bindings) then
							wanted = types.substitute(wanted, bindings)
						end
						local argumentBody = bodyOf(argument)
						if argumentBody then
							local expected = callableOf(wanted)
							-- `gsub(s, pattern, function(c) … end)` hands its callback the pattern's
							-- captures, which the declaration can only spell as the union of every
							-- capture: a pattern with one capture is handed one string. The pattern
							-- written at the call is what says which.
							local captureParams, captureSubject = captureParameters(node, argCount)
							if expected and captureParams and argIndex == captureSubject then
								expected = types.fn(captureParams, expected:returns())
							end
							if expected then apply(argumentBody, expected) end
						elseif wanted then
							-- A table written for an options shape gives its function fields
							-- the signatures the shape names: `new(view, { onMessage = function(m) … end })`
							-- types `m` from `Options.onMessage`.
							local mapCount = tree:mapCount(argument)
							for mapIndex = 1, mapCount do
								local field = tree:mapName(argument, mapIndex)
								local functionNode = bodyOf(tree:mapValue(argument, mapIndex))
								local fieldType = field and types.fieldOf(wanted, field)
								local callable = fieldType and callableOf(fieldType)
								if functionNode and callable then
									---@cast callable lye.Type
									apply(functionNode, callable)
								end
							end
						end
					end
				end
			end
			::continue_call::
		end
	end
	-- A table annotated with a shape gives its function fields the field's signature:
	-- `---@type Def local def = { impl = function(x) ... end }` types `x` from `Def.impl`.
	for _, variable in ipairs(self.variables) do
		local declared = variable.declared
		local valueIdx = variable.declaration:valueIndex()
		local value = valueIdx
		if declared and value and tree:kind(value) == NODE_KIND.table then
			for mapIndex = 1, tree:mapCount(value) do
				local field = tree:mapName(value, mapIndex)
				local functionNode = tree:mapValue(value, mapIndex)
				---@type lye.Type?
				local expected = field and types.fieldOf(declared, field)
				---@type lye.Type?
				local callable = expected and callableOf(expected)
				if functionNode and tree:kind(functionNode) == NODE_KIND["function"] and callable then
					---@cast callable lye.Type
					apply(functionNode, callable)
				end
			end
		end
	end
	-- A local declared with a callable type gives the body a later assignment hands it the
	-- parameters that type names: nothing calls through the written signature, so the annotation
	-- is the only source of them. A function written for a field is typed by the field's own
	-- signature instead, which also accounts for the receiver.
	for _, variable in ipairs(self.variables) do
		if variable.declaration:qualifier() == "local" then
			local declared = variable.declared
			local callable = declared and callableOf(declared)
			if callable then
				for _, assignment in ipairs(variable.assignments) do
					local at = assignment.valueIdx
					if at and tree:kind(at) == NODE_KIND["function"]
						and not (reused and reused(tree:start(at), tree:stop(at))) then
						apply(at, callable)
					end
				end
			end
		end
	end
	return changed
end

--- The predicate the return inference asks: whether one statement cannot come back. Kept on the
--- typing module so the analysis setup does not have to name the raising pass itself.
---@param self lye.analyzer.Result
---@return fun(node: integer): boolean
function typing.raisesOf(self)
	return function(node) return raising.raises(self, node) end
end

return typing
