--[[
	What each condition asserts, and where that holds.

	A fact covers the region its guarded block covers, and is cut where something could have changed
	what it is about.
]]

local types = require("lye-doc.type")
local KIND = types.KIND
local ast = require("lye-parser.ast")
local NODE_KIND, NODE_FLAG, STR = ast.KIND, ast.FLAG, ast.STR
local memo = require("lye-analyzer.memo")
local names = require("lye-analyzer.names")
local raising = require("lye-analyzer.raising")
local writtenNameOf, readSubject, readTypeSubject, callName =
	names.writtenNameOf, names.readSubject, names.readTypeSubject, names.callName

local CONJUNCTIONS = { ["and"] = true, ["&&"] = true }
local DISJUNCTIONS = { ["or"] = true, ["||"] = true }
local NEGATIONS = { ["not"] = true, ["!"] = true }

-- What `type()` can answer. A comparison against anything else is a mistake, not a narrowing:
-- LuaJIT's `type` returns one of these strings and adds `"cdata"` to the standard set.
local TYPE_NAMES = {
	["nil"] = true, number = true, string = true, boolean = true, table = true,
	["function"] = true, thread = true, userdata = true, cdata = true,
}

--- The type a `type(x) == "T"` test names. A bare `table` is the strict table the test proves,
--- not the written `table` (a map of anything): narrowing a list or a record with the loose map
--- would replace its element and field types with `any`, while the test only says the value is
--- a table. A cdata is not the bare name either: lye defines it as the `ffi.cdata*` class, which
--- is what a value known to be a cdata has to be handed as.
---@param runtime string
---@param resolve fun(text: string): lye.Type?
---@return lye.Type?
local function runtimeType(runtime, resolve)
	if runtime == "table" then return types.TABLE end
	local written = runtime == "cdata" and "ffi.cdata*" or runtime
	return types.parse(written, resolve) or types.parse(written)
end

--- The argument a predicate names, when the call passes it.
---@param tree lye.Tree
---@param node integer
---@param signature lye.analyzer.Signature
---@param predicate lye.analyzer.Predicate
local function predicateArg(tree, node, signature, predicate)
	local target
	for index, annotation in ipairs(signature.params) do
		if annotation.name == predicate.param then target = index end
	end
	return target and target <= tree:argCount(node) and tree:argAt(node, target) or nil
end

--- The argument a predicate proves something about, and the parameter it names.
--- `v is T` narrows where the call's value is truthy; `v is -T` narrows to what is *not* a T,
--- which holds wherever the call returned at all.
---@param tree lye.Tree
---@param node integer
---@param signature lye.analyzer.Signature
---@param predicate lye.analyzer.Predicate
---@return string? name
---@return string? field
local function predicateSubject(tree, node, signature, predicate)
	local argIdx = predicateArg(tree, node, signature, predicate)
	---@cast argIdx integer?
	local name, field = argIdx and readSubject(tree, argIdx)
	---@cast name string?
	---@cast field string?
	return name, field
end

--- The argument a predicate on a callable names, after a method call's receiver is mapped.
---@param tree lye.Tree
---@param node integer
---@param fnType lye.Type
---@param predicate { param: string, index: integer?, type: string, negated: boolean }
local function predicateArgOf(tree, node, fnType, predicate)
	local index = predicate.index
	if not index then return nil end
	local argCount = tree:argCount(node)
	if tree:is(node, NODE_FLAG.METHOD) then
		local keepsReceiver = predicate.param == "self"
			or (fnType:isReceiverParam() and not fnType:implicitSelf())
			or (fnType:isMethod() and not fnType:implicitSelf())
		if keepsReceiver then
			if index == 1 then return tree:target(node) end
			return index - 1 <= argCount and tree:argAt(node, index - 1) or nil
		end
		return index <= argCount and tree:argAt(node, index) or nil
	end
	return index <= argCount and tree:argAt(node, index) or nil
end

--- The argument a predicate proves something about, for a call through a field or a method. A `.`
--- call passes its arguments as written. A `:` call hands its receiver to the first parameter when
--- the callable keeps that parameter in its list — a signature written `fun(self: P, x)` or a
--- definition declared with `:` — and `implicitSelf` says when it does not. A predicate that names
--- `self` is about the receiver whichever shape the callable has.
---@param tree lye.Tree
---@param node integer
---@param fnType lye.Type
---@param predicate { param: string, index: integer?, type: string, negated: boolean }
---@return string? name
---@return string? field
local function predicateSubjectOf(tree, node, fnType, predicate)
	local argIdx = predicateArgOf(tree, node, fnType, predicate)
	---@cast argIdx integer?
	local name, field = argIdx and readSubject(tree, argIdx)
	---@cast name string?
	---@cast field string?
	return name, field
end

--- What a predicate says about its subject. The kind is a reading of the predicate alone, so it
--- is answered apart from the subject: whoever has a subject has a kind, without a second value
--- that may be absent.
---@param predicate lye.analyzer.Predicate
local function predicateKind(predicate)
	local excludesNil = predicate.type == "nil"
	if predicate.negated then return excludesNil and "notnil" or "nottype" end
	return excludesNil and "nil" or "type"
end

--- Whether a negated predicate takes the falsy values out and nothing else: the call does not come
--- back unless the argument is truthy, which is what TypeScript writes as `asserts value`. What the
--- call proves can then be read from the argument expression itself, so `truthy(x ~= nil)` narrows
--- the way `if x ~= nil` does.
---@param predicate lye.analyzer.Predicate
local function predicateExcludesFalsy(predicate)
	if not predicate.negated then return false end
	local written = (predicate.type or ""):gsub("%s+", "")
	return written == "nil" or written == "false|nil" or written == "nil|false"
end

--- What a condition asserts, read from the arena. Only forms that say something definite are
--- recognised; anything else narrows nothing, which is safer than guessing.
---
--- `invert` says the assertion holds where the expression is *false*, which is how an `else`
--- and a `not` are read. Every shape below states its own inversion, so nothing else has to.
--- The value a comparison is about, when it is a name with one field on it. A fact carries a name
--- and a field, so `a.b.c` cannot be said with one: `readSubject` reads the first two and would
--- claim something false about `a.b`. Worse than losing the fact, that claim is a contradiction —
--- no member's `b` is the string compared against — and a contradiction throws away every narrowing
--- gathered before it, which is how a guard three lines up stopped holding.
---@param tree lye.Tree
---@param idx integer?
local function oneFieldOn(tree, idx)
	if not idx or tree:kind(idx) ~= NODE_KIND.index then return false end
	local field = tree:field(idx)
	-- `t["k"]` is a field of `t` exactly as `t.k` is; only a computed key is not one.
	if not field and tree:is(idx, NODE_FLAG.DYNAMIC) then
		local key = tree:key(idx)
		if key and tree:kind(key) == NODE_KIND.string then
			local value = tree:value(key)
			if type(value) == "string" then field = value end
		end
	end
	if not field then return false end
	local base = tree:target(idx)
	if not base or tree:kind(base) ~= NODE_KIND.prefix then return false end
	return tree:calleeId(base) ~= 0 or tree:group(base) ~= nil
end

---@param tree lye.Tree
---@param idx integer? arena index of the condition expression, absent when there is none
---@param invert boolean
---@param signatures table<string, lye.analyzer.Signature>
---@param resolve fun(text: string): lye.Type?
---@param isTypeCall fun(callIdx: integer): boolean whether the call is the global `type`
---@param calleeOf (fun(node: integer): { param: string, index: integer?, type: string, negated: boolean }[]?, lye.Type?)? what a call through a field proves, answered once typing has settled; nil before that
---@return lye.analyzer.Condition?
local function readCondition(tree, idx, invert, signatures, resolve, isTypeCall, calleeOf)
	if not idx then return nil end
	local nodeKind = tree:kind(idx)

	-- `if isString(x) then`: a call whose declaration carries a predicate proves something about
	-- the argument it names. The negative form is read as a statement instead, since it holds
	-- wherever the call came back rather than only where its value is truthy.
	local callee = nodeKind == NODE_KIND.call and tree:callee(idx) or nil
	if nodeKind == NODE_KIND.call and (callee ~= nil or calleeOf ~= nil) then
		local signature = signatures[callee]
		local predicate = signature and signature.predicates and signature.predicates[1]
		---@type lye.Type?
		local fnType
		if predicate == nil and calleeOf ~= nil and callee == nil then
			-- A field or a method has no name to look a signature up by: the callable the field
			-- holds is asked instead, and it carries the predicates its declaration wrote.
			local predicates, held = calleeOf(idx)
			predicate = predicates and predicates[1]
			fnType = held
		end
		if not predicate or predicate.negated then return nil end
		local name, field
		if fnType ~= nil then
			name, field = predicateSubjectOf(tree, idx, fnType, predicate)
		else
			name, field = predicateSubject(tree, idx, signature, predicate)
		end
		if not name then return nil end
		local kind = predicateKind(predicate)
		local wanted = not invert
		if kind == "type" or kind == "nottype" then
			if not wanted then kind = kind == "type" and "nottype" or "type" end
		elseif not wanted then
			kind = kind == "nil" and "notnil" or "nil"
		end
		-- A predicate kept on a callable outlives one analysis — a module's type travels between
		-- them — so the type it names is read through the memo rather than stored beside it. A
		-- signature's predicate is parsed through the file's resolver for the same reason: the
		-- name may be the file's own class or alias, not only a builtin.
		---@type lye.Type?
		local held = memo.parse(predicate.type, resolve)
		return {
			name = name, field = field, kind = kind, wantTruthy = wanted,
			typeName = predicate.type, type = held, fromCallee = fnType ~= nil,
			-- A declared guard is a promise rather than a `type(x) == "T"` test: its subject keeps
			-- what it already is and the guard's type is intersected in, never put in its place.
			guard = true,
		}
	end

	if nodeKind == NODE_KIND.prefix or nodeKind == NODE_KIND.index then
		local name, field = readSubject(tree, idx)
		---@cast name string?
		---@cast field string?
		if not name then return nil end
		return { name = name, field = field, kind = "truthy", wantTruthy = not invert }
	end

	if nodeKind == NODE_KIND.binary then
		local op = tree:op(idx)
		if op ~= "==" and op ~= "~=" and op ~= "!=" then return nil end
		local isEqual = op == "=="
		local left, right = tree:left(idx), tree:right(idx)

		-- `x == nil`, and `x ~= nil` where the negation flips which branch keeps what.
		local subjectIdx = left and tree:kind(left) == NODE_KIND.literal
			and tree:text(left) == "nil" and right or left
		local other = subjectIdx == left and right or left
		if other and tree:kind(other) == NODE_KIND.literal and tree:text(other) == "nil" then
			local name, field = readSubject(tree, subjectIdx)
			---@cast name string?
			---@cast field string?
			if not name then return nil end
			local excludesNil = isEqual == invert
			return {
				name = name, field = field, kind = excludesNil and "notnil" or "nil",
				wantTruthy = excludesNil,
			}
		end

		-- `type(x) == "T"`: a call to `type` compared against a string literal. A local named
		-- `type` is the writer's own function, so only the global builtin proves anything.
		for _, pair in ipairs({ { left, right }, { right, left } }) do
			local callIdx, literal = pair[1], pair[2]
			---@cast callIdx integer?
			---@cast literal integer?
			local name, field = readTypeSubject(tree, callIdx)
			---@cast name string?
			---@cast field string?
			local runtime = literal and tree:kind(literal) == NODE_KIND.string
				and tree:value(literal) or nil
			if name and callIdx and isTypeCall(callIdx) and runtime ~= nil then
				-- `"f"` is not something `type` can return, so it proves nothing about the value.
				---@cast runtime string
				if not TYPE_NAMES[runtime] then return nil end
				local held = runtimeType(runtime, resolve)
				local wantsType = isEqual ~= invert
				return {
					name = name, field = field, kind = wantsType and "type" or "nottype",
					wantTruthy = wantsType, type = held, typeName = runtime,
				}
			end
		end

		-- `x == true` and `x == 1`: a name compared against a literal narrows the name itself.
		-- An unknown is the union of every type, so this is what turns it into one of them; an
		-- `any` is left alone, because nothing can prove what it is.
		for _, pair in ipairs({ { left, right }, { right, left } }) do
			local subjectIdx, literal = pair[1], pair[2]
			---@cast subjectIdx integer?
			---@cast literal integer?
			local literalKind = literal and tree:kind(literal)
			if subjectIdx and literal and not oneFieldOn(tree, subjectIdx)
				and (literalKind == NODE_KIND.string or literalKind == NODE_KIND.number
					or (literalKind == NODE_KIND.literal
						and (tree:text(literal) == "true" or tree:text(literal) == "false"))) then
				local name, field = readSubject(tree, subjectIdx)
				---@cast name string?
				---@cast field string?
				local source = tree.source
				local text = source and literal and source:sub(tree:start(literal), tree:stop(literal)) or nil
				local written = text and types.parse(text)
				if name and written then
					local wants = isEqual ~= invert
					return {
						name = name, field = field, kind = wants and "type" or "nottype",
						wantTruthy = wants, type = written,
					}
				end
			end
		end

		-- `x.kind == "fn"`: a field compared against a value, which is how a tagged union is read.
		-- `if type.variant ~= "fn" then return false end` says the rest of the block holds a `fn`,
		-- and what that rules out is every member that cannot hold the value.
		for _, pair in ipairs({ { left, right }, { right, left } }) do
			local subjectIdx, literal = pair[1], pair[2]
			---@cast subjectIdx integer?
			---@cast literal integer?
			local literalKind = literal and tree:kind(literal)
			-- A boolean literal is a discriminant as much as a string or number one is: `ok: true`
			-- and `ok: false` members are told apart by `parsed.ok`, and a `nil` field never
			-- equals `true`.
			if literal and subjectIdx
				and (literalKind == NODE_KIND.string or literalKind == NODE_KIND.number
					or (literalKind == NODE_KIND.literal
						and (tree:text(literal) == "true" or tree:text(literal) == "false")))
				and oneFieldOn(tree, subjectIdx) then
				local name, field = readSubject(tree, subjectIdx)
				---@cast name string?
				---@cast field string?
				local source = tree.source
				local text = source and source:sub(tree:start(literal), tree:stop(literal)) or nil
				local written = text and types.parse(text)
				if name and field and written then
					local wants = isEqual ~= invert
					return {
						name = name, field = field, kind = wants and "field" or "notfield",
						wantTruthy = wants, type = written,
					}
				end
			end
		end
	end
end

--- The order a scope's facts for one name are read in: by where each starts, then by the order it
--- was added. A module function so every scope's sort uses the same one, rather than making a
--- closure per list, which the trace compiler cannot record.
---@param left { start: integer, order: integer? }
---@param right { start: integer, order: integer? }
local function factBefore(left, right)
	if left.start ~= right.start then return left.start < right.start end
	return (left.order or 0) < (right.order or 0)
end

--- Whether two conditions say the same thing about the same subject: a branch reached through
--- either of them may rely on what they share.
---@param left lye.analyzer.Condition
---@param right lye.analyzer.Condition
---@return boolean
local function sameCondition(left, right)
	if left.name ~= right.name or left.field ~= right.field or left.kind ~= right.kind then
		return false
	end
	-- Two alternatives lists are the same claim only when they are the same list: comparing the
	-- fields of a disjunction would make unrelated ones look equal.
	if left.kind == "any" then return false end
	if left.kind == "type" or left.kind == "nottype"
		or left.kind == "field" or left.kind == "notfield" then
		local leftName = left.typeName or (left.type and types.display(left.type))
		local rightName = right.typeName or (right.type and types.display(right.type))
		return leftName ~= nil and leftName == rightName
	end
	return left.wantTruthy == right.wantTruthy
end

--- The alternatives a negated conjunction leaves, as one fact when they all speak about the same
--- name and one of them is about a field. `not (a and b)` is satisfied by either negation, so what
--- the branch keeps is the union of what each one keeps, not the intersection; only this mix needs
--- that, because a name test and a field test cannot be written as one fact of the ordinary list.
--- A side that proves nothing leaves the disjunction partly unknown, and a side holding several
--- facts is a conjunction of its own, which a flat list of alternatives cannot spell: both are
--- left unnarrowed rather than guessed at.
---@param left lye.analyzer.Condition[]
---@param right lye.analyzer.Condition[]
---@return lye.analyzer.Condition?
local function alternativesOf(left, right)
	if #left ~= 1 or #right ~= 1 then return nil end
	local alternatives = {}
	local name
	---@param held lye.analyzer.Condition
	local function add(held)
		if name ~= nil and held.name ~= name then return false end
		name = held.name
		alternatives[#alternatives + 1] = held
		return true
	end
	local first, second = left[1], right[1]
	---@type lye.analyzer.Condition[]
	local flattened = { first }
	if first.kind == "any" and first.alternatives then flattened = first.alternatives end
	for _, held in ipairs(flattened) do
		if not add(held) then return nil end
	end
	flattened = { second }
	if second.kind == "any" and second.alternatives then flattened = second.alternatives end
	for _, held in ipairs(flattened) do
		if not add(held) then return nil end
	end
	if #alternatives == 0 then return nil end
	-- Only a mix of a name test and a field test needs the union: each alone is either a fact the
	-- ordinary list already carries or a shape the field reader handles by itself, and widening
	-- those to a union would change answers the bug does not touch.
	local hasField, hasName = false, false
	for _, alternative in ipairs(alternatives) do
		if alternative.field then hasField = true else hasName = true end
	end
	if not (hasField and hasName) then return nil end
	---@cast name string
	return { name = name, kind = "any", wantTruthy = false, alternatives = alternatives }
end

--- Whether an expression is written as a value that is always truthy, so `A and expr` fails
--- exactly when `A` does. Only literals qualify: a number, a string, a table constructor, a
--- function, and `true`. A name may be anything, so it is not one.
---@param tree lye.Tree
---@param idx integer?
local function truthyConstant(tree, idx)
	if not idx then return false end
	local kind = tree:kind(idx)
	if kind == NODE_KIND.number or kind == NODE_KIND.string or kind == NODE_KIND.table
		or kind == NODE_KIND["function"] then return true end
	return kind == NODE_KIND.literal and tree:text(idx) == "true"
end

---@param tree lye.Tree
---@param conditionIdx integer? arena index of the guarding expression
---@param invert boolean the assertions hold where the condition is false
---@param signatures table<string, lye.analyzer.Signature>
---@param resolve fun(text: string): lye.Type?
---@param isTypeCall fun(callIdx: integer): boolean whether the call is the global `type`
---@param calleeOf (fun(node: integer): { param: string, index: integer?, type: string, negated: boolean }[]?, lye.Type?)? what a call through a field proves, answered once typing has settled; nil before that
---@return lye.analyzer.Condition[]
local function readConditions(tree, conditionIdx, invert, signatures, resolve, isTypeCall, calleeOf)
	if not conditionIdx then return {} end
	-- A `not` flips which truth of the rest of the condition guards the region. It is unwrapped
	-- here rather than on a leaf, because this level has to break a conjunction or a disjunction
	-- into its operands: `not (a and b)` is the negation of each side, which a leaf reader
	-- cannot see.
	if tree:kind(conditionIdx) == NODE_KIND.unary and NEGATIONS[tree:op(conditionIdx)] then
		return readConditions(tree, tree:operand(conditionIdx), not invert, signatures, resolve, isTypeCall, calleeOf)
	end
	local op = tree:kind(conditionIdx) == NODE_KIND.binary and tree:op(conditionIdx) or nil
	local isConjunction, isDisjunction = CONJUNCTIONS[op] == true, DISJUNCTIONS[op] == true
	if isDisjunction and not invert then
		local left = readConditions(tree, tree:left(conditionIdx), false, signatures, resolve, isTypeCall, calleeOf)
		local right = readConditions(tree, tree:right(conditionIdx), false, signatures, resolve, isTypeCall, calleeOf)
		-- `type(v) == "string" or type(v) == "number"` is true when the value is either, so the
		-- branch knows the union rather than one member of it.
		if #left == 1 and #right == 1 then
			local first, second = left[1], right[1]
			-- A literal equality on a name is a `type` fact and on a dotted read a `field` one;
			-- either way the branch knows the union of the literals, so `a.tag == "private" or
			-- a.tag == "public"` narrows the field to those two rather than to the last one tried.
			local literal = (first.kind == "type" or first.kind == "field") and first.kind == second.kind
			if literal and first.type and second.type
				and first.name == second.name and first.field == second.field then
				return { {
					name = first.name, field = first.field, kind = first.kind, wantTruthy = true,
					type = types.union({ first.type, second.type }),
				} }
			end
		end
		-- Otherwise the branch knows what both sides prove: `(c and c.dir) or (c and c.kind ==
		-- "clone")` is reached with `c` there whichever side was true, and a fact only one side
		-- states would be a guess about the other.
		local facts = {}
		for _, held in ipairs(left) do
			for _, other in ipairs(right) do
				if sameCondition(held, other) then
					facts[#facts + 1] = held
					break
				end
			end
		end
		return facts
	end
	if isConjunction or isDisjunction then
		-- A negated conjunction is a disjunction of the two negations: the branch keeps what
		-- either side keeps. That is a union of narrowings, not a list of facts applied in turn.
		if isConjunction and invert then
			local left = readConditions(tree, tree:left(conditionIdx), true,
				signatures, resolve, isTypeCall, calleeOf)
			local right = readConditions(tree, tree:right(conditionIdx), true,
				signatures, resolve, isTypeCall, calleeOf)
			-- A truthy literal cancels its side: `not (x == nil and 1)` holds exactly when `x ~= nil`,
			-- because the literal can never be the false one. Without this the only shape read was
			-- a name test paired with a field test about the same name, so the guard that reads
			-- `x == nil and default or x + 1` narrowed nothing and the right operand read `x` as nil.
			if #right == 0 and truthyConstant(tree, tree:right(conditionIdx)) then return left end
			if #left == 0 and truthyConstant(tree, tree:left(conditionIdx)) then return right end
			local any = alternativesOf(left, right)
			return any and { any } or {}
		end
		-- Only one of the two keeps asserting the same operands once inverted.
		if invert ~= isDisjunction then return {} end
		local conditions = readConditions(tree, tree:left(conditionIdx), invert,
			signatures, resolve, isTypeCall, calleeOf)
		for _, condition in ipairs(readConditions(tree, tree:right(conditionIdx), invert,
			signatures, resolve, isTypeCall, calleeOf)) do
			conditions[#conditions + 1] = condition
		end
		return conditions
	end
	local condition = readCondition(tree, conditionIdx, invert, signatures, resolve, isTypeCall, calleeOf)
	if not condition then return {} end
	return { condition }
end

--- Whether a call is the global `type`: a writer's own `local function type(v)` says nothing about
--- what a condition proves. The scopes carry no declarations yet, so the parser's own list is read:
--- a declaration of the name covers the block it is written in, and a read above it still sees the
--- builtin. Exported so the flow solver inverts a condition with the same rule.
---@param tree lye.Tree
---@return fun(callIdx: integer): boolean
local function typeCallTest(tree)
	---@type { from: integer, stop: integer }[]
	local declarations = {}
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		if declaration:name() == "type" then
			local stop, from = math.huge, declaration:start()
			for scopeIndex = 1, tree:scopeCount() do
				local scope = tree:scopeAt(scopeIndex)
				local scopeStart, scopeStop = scope:start(), scope:stop()
				if scopeStart <= from and from <= scopeStop and scopeStop < stop then
					stop = scopeStop
				end
			end
			declarations[#declarations + 1] = { from = from, stop = stop }
		end
	end
	return function(callIdx)
		if not callIdx or tree:kind(callIdx) ~= NODE_KIND.call or tree:calleeId(callIdx) ~= STR.type then
			return false
		end
		local offset = tree:start(callIdx)
		for _, declared in ipairs(declarations) do
			if declared.from <= offset and offset <= declared.stop then return false end
		end
		return true
	end
end

--- Every condition that narrows, from `if`, `while` and `repeat`.
---
--- A fact holds over the region its guarded block covers, so a construct nested inside that
--- block narrows further on top of what already holds: facts intersect by applying in turn,
--- outermost region first. A `while` condition holds throughout its body, since the body only
--- runs while it is true. A `repeat` condition is tested after the body, so it cannot hold on
--- the first pass; the inverse is asserted over the body instead, which a nil comparison makes
--- sound from the second pass on.
--- Facts are attached to the scope each condition guards, so typing walks outwards from where
--- a name is read and only ever sees the conditions that cover it.
---@param tree lye.Tree
---@param byRecord table<integer, lye.analyzer.Scope> parser scope id -> analyzer scope
---@param signatures table<string, lye.analyzer.Signature>
---@param resolve fun(text: string): lye.Type?
---@param annotations lye.doc.Annotation[]?
---@param root lye.analyzer.Scope the whole file's scope, which a top-level fact belongs to
---@param result lye.analyzer.Result? the analysis, so a call known to raise reads as leaving
local function collectNarrowing(tree, byRecord, signatures, resolve, annotations, root, result)
	---@type lye.Scope[]
	local ordered = {}
	for index = 1, tree:scopeCount() do ordered[#ordered + 1] = tree:scopeAt(index) end
	table.sort(ordered, function(a, b) return a:start() < b:start() end)

	--- The innermost scope holding an offset: the block a statement is written in. The scopes a
	--- file opens are parser records, and the root is the analyzer's own; the parser records are
	--- mapped to the analyzer scopes through `byRecord`, which holds one for every record.
	---@param offset integer
	local function scopeAtOffset(offset)
		local low, high = 1, #ordered
		while low <= high do
			local mid = math.floor((low + high) / 2)
			if ordered[mid]:start() <= offset then low = mid + 1 else high = mid - 1 end
		end
		for index = high, 1, -1 do
			local scope = ordered[index]
			if scope:stop() >= offset then return byRecord[scope:index()] end
		end
		return root
	end

	-- `type` is only the builtin when nothing in scope declares that name, which the parser's own
	-- list answers; the flow solver reads the same rule when it inverts a condition.
	local isTypeCall = typeCallTest(tree)

	-- `local t = type(value)` gives `t` the answer a later `t == "number"` tests. The branch is
	-- about `value`, so a condition on the alias is retargeted to the value it describes; this is
	-- how `type` narrows through a named local, which is the shape most writers use.
	---@type table<string, { at: integer, name: string?, field: string? }[]>
	local typeAliases = {}
	---@param name string
	---@param at integer
	local function forgetAlias(name, at)
		---@type { at: integer, name: string?, field: string? }[]?
		local list = typeAliases[name]
		if list then list[#list + 1] = { at = at } end
	end
	---@param name string
	---@param argIdx integer?
	---@param at integer
	local function rememberAlias(name, argIdx, at)
		local subject, field = readSubject(tree, argIdx)
		---@cast subject string?
		---@cast field string?
		if not subject then return end
		---@type { at: integer, name: string?, field: string? }[]?
		local list = typeAliases[name]
		if not list then
			list = {}
			typeAliases[name] = list
		end
		list[#list + 1] = { at = at, name = subject, field = field }
	end
	---@param value integer?
	local function valueIsTypeCall(value)
		if value and tree:kind(value) == NODE_KIND.call and tree:calleeId(value) == STR.type
			and tree:argCount(value) >= 1 and isTypeCall(value) then
			return tree:argAt(value, 1)
		end
		return nil
	end
	-- A name that holds a condition is a condition: `local ok = x ~= nil` makes `if ok` say what
	-- the test said and `if not ok` the opposite. Only the name is remembered; the expression is
	-- read again with the branch's own truth, so a conjunction, a disjunction and a `not` keep the
	-- meaning they were written with instead of being flattened here.
	---@type table<string, { at: integer, scope: lye.analyzer.Scope?, valueIdx: integer? }[]>
	local conditionAliases = {}
	--- Whether a write in one scope can have run before a read in another. Two clauses of one
	--- `if` are never both entered, so a write in the clause the read is not in never happened;
	--- every other pair of scopes can run in sequence.
	---@param writeScope lye.analyzer.Scope
	---@param readScope lye.analyzer.Scope
	---@return boolean
	local function reachesScope(writeScope, readScope)
		local at = readScope
		while at do
			if at == writeScope then return true end
			at = at.parent
		end
		at = writeScope
		while at do
			if at == readScope then return true end
			at = at.parent
		end
		return false
	end
	---@param name string
	---@param valueIdx integer?
	---@param at integer
	local function rememberCondition(name, valueIdx, at)
		local list = conditionAliases[name]
		if not list then
			list = {}
			conditionAliases[name] = list
		end
		-- A value that asserts nothing ends the alias rather than naming a condition nobody wrote.
		-- Either truth is worth remembering: a conjunction asserts its operands where it is true,
		-- and a disjunction asserts theirs where it is false. The scope is kept so a write in a
		-- branch that cannot reach a later read does not end the alias there.
		local writeScope = scopeAtOffset(at)
		local entry = { at = at, scope = writeScope }
		if valueIdx and (#readConditions(tree, valueIdx, false, signatures, resolve, isTypeCall) > 0
			or #readConditions(tree, valueIdx, true, signatures, resolve, isTypeCall) > 0) then
			entry.valueIdx = valueIdx
		end
		list[#list + 1] = entry
	end
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		local valueIdx = declaration:valueIndex()
		local name = declaration:name()
		---@cast name string
		local start = declaration:start()
		local argIdx = valueIsTypeCall(valueIdx)
		if argIdx then
			rememberAlias(name, argIdx, start)
		else
			forgetAlias(name, start)
		end
		rememberCondition(name, valueIdx, start)
	end
	for index = 1, tree:kindCount(NODE_KIND.assignment) do
		local node = tree:kindAt(NODE_KIND.assignment, index)
		local valueIdx = tree:valueIndex(node)
		local name = writtenNameOf(tree, tree:target(node))
		if name then
			local start = tree:start(node)
			local argIdx = valueIsTypeCall(valueIdx)
			if argIdx then
				rememberAlias(name, argIdx, start)
			else
				forgetAlias(name, start)
			end
			rememberCondition(name, valueIdx, start)
		end
	end
	---@param name string
	---@param at integer
	---@param record lye.analyzer.Scope
	local function conditionAliasAt(name, at, record)
		local list = conditionAliases[name]
		local readScope = record
		local chosen
		for _, entry in ipairs(list or {}) do
			-- Strictly before: a write that starts where the fact starts is the statement the fact
			-- guards, and its right-hand side reads the value the write is about to replace.
			if entry.at < at and entry.scope and readScope and reachesScope(entry.scope, readScope)
			and (not chosen or entry.at > chosen.at) then
				chosen = entry
			end
		end
		return chosen and chosen.valueIdx or nil
	end
	---@param name string
	---@param at integer
	local function aliasAt(name, at)
		local list = typeAliases[name]
		local chosen
		for _, entry in ipairs(list or {}) do
			if entry.at <= at and (not chosen or entry.at > chosen.at) then chosen = entry end
		end
		return chosen
	end

	-- Every write through a name, keyed by the fact path it could change: `a.b.c = v` is the
	-- root `a` with the path `b.c`. Gathered once and sorted, so a fact finds the first one
	-- after it by bisection rather than by walking the arena — which is what made a file with
	-- many conditions cost the square of its size. A call is not a disturbance: the callee may
	-- hold the same table, but the property a fact is about keeps its value until Lua code
	-- writes that path, and assuming a callee writes it would end every guard at the next call.
	---@type { start: integer, stop: integer, name: string, field: string? }[]
	local interfering = {}
	for node = 1, tree:nodeCount() do
		local kind = tree:kind(node)
		local nodeStart, nodeStop = tree:start(node), tree:stop(node)
		if kind == NODE_KIND.assignment then
			local targetIdx = tree:target(node)
			if targetIdx ~= nil then
				local target = targetIdx
				local base = target
				local field
				if tree:field(target) then
					base = tree:target(target)
					field = tree:field(target)
				end
				-- A write to `a.b.c` disturbs the fact about that path, which is keyed by the
				-- root name `a` and the field `b.c`.
				local written = base and writtenNameOf(tree, base) or nil
				local root, prefix
				if written then root, prefix = written:match("^([%w_]+)%.?(.*)$") end
				if root and prefix then
					local path = field
					if prefix ~= "" and field then path = prefix .. "." .. field end
					interfering[#interfering + 1] = {
						start = nodeStart, stop = nodeStop, name = root, field = path,
					}
				end
			end
		end
	end
	table.sort(interfering, function(left, right) return left.start < right.start end)

	--- Whether a write to `written` changes what a fact about `field` says. A write to the path
	--- itself replaces the value the fact is about; a write to a prefix of it replaces the object
	--- the path is reached through, so both end the fact. A write to a field *of* that value does
	--- not: the value the fact narrowed is the same value, and only its contents changed.
	---@param written string? the path a write targets, nil for the name itself
	---@param field string the path a fact is about
	---@return boolean
	local function writeChanges(written, field)
		if written == nil or written == field then return true end
		return field:sub(1, #written + 1) == written .. "."
	end

	--- The first offset at or after `from` where a write could disturb the path, or nil. The
	--- span of that write comes back too, because a read written *inside* it is a read that
	--- happens before the write does.
	---@param from integer
	---@param until_ integer
	---@param name string
	---@param field string?
	---@return integer? start
	---@return integer? stop
	local function firstDisturbance(from, until_, name, field)
		local low, high, best = 1, #interfering, nil
		while low <= high do
			local mid = math.floor((low + high) / 2)
			if interfering[mid].start >= from then
				best = mid
				high = mid - 1
			else
				low = mid + 1
			end
		end
		while best and best <= #interfering do
			local node = interfering[best]
			if node.start > until_ then return nil end
			-- A write at a fact's own offset is a real write: a block's scope opens on its first
			-- statement, and the fact it guards starts where that statement does.
			-- A write disturbs a fact on the same path or an extension of it, and a write to a
			-- prefix of the path disturbs it too: `a = other` replaces the object `a.b` was
			-- reached through, while `a.b.x = 1` leaves the value `a.b` holds alone. A fact
			-- about the name itself is only disturbed by a write to the name.
			local hit
			if field then
				hit = node.name == name and writeChanges(node.field, field)
			else
				hit = node.name == name and node.field == nil
			end
			if hit then return node.start, node.stop end
			best = best + 1
		end
		return nil
	end

	--- The last direct write to the field a guard tests inside its own clause, when nothing
	--- after it can disturb that field. A clause that falls through after storing a value leaves
	--- the guard holding past the `if`, whether it ran or was skipped. The value's type is not
	--- known while conditions are gathered, so the fact remembers the write and the field reader
	--- checks it before applying.
	---@param scope lye.analyzer.Scope
	---@param condition lye.analyzer.Condition
	---@return integer? at
	local function directFieldWrite(scope, condition)
		local found
		for _, node in ipairs(interfering) do
			if node.name == condition.name
			and node.field == condition.field and scopeAtOffset(node.start) == scope then
				found = node
			end
		end
		if not found then return nil end
		if firstDisturbance((found.stop or found.start) + 1, scope.stop,
			condition.name, condition.field) then
			return nil
		end
		return found.start
	end

	-- Facts are applied in the order they were gathered. A `---@cast` written above a guard has to
	-- be applied before the guard's fact, not after it: the cast says what the value is from the
	-- directive on, and a later test narrows that. Gathering order is not source order — casts and
	-- assertions are gathered after the `if`s — so each fact remembers the order it was added in
	-- and the lists are sorted by where they start, insertion order breaking ties.
	local factOrder = 0
	---@param condition lye.analyzer.Condition
	---@param record lye.analyzer.Scope
	---@param from integer?
	---@param until_ integer?
	---@param depth integer?
	local function add(condition, record, from, until_, depth)
		local start = from or record.start
		depth = depth or 0
		-- A name standing for a condition asserts that condition with the truth the branch asks
		-- for: `local ok = x ~= nil` makes `if ok` say `x ~= nil` and `if not ok` say `x == nil`.
		if depth < 3 and condition.field == nil and condition.kind == "truthy" then
			local valueIdx = conditionAliasAt(condition.name, start, record)
			-- The expression that defines the alias is not read under it: `first = first or next`
			-- would make its own right operand run with `next` falsy, which is circular. The alias
			-- says what the *name* holds, not what the value it stores holds.
			if valueIdx then
				local valueStart, valueStop = tree:start(valueIdx), tree:stop(valueIdx)
				if not (start >= valueStart and start <= valueStop) then
					for _, one in ipairs(readConditions(tree, valueIdx, not condition.wantTruthy,
						signatures, resolve, isTypeCall)) do
						if one.name ~= condition.name then add(one, record, from, until_, depth + 1) end
					end
				end
			end
		end
		-- A condition on a `t = type(value)` alias is a condition on `value`.
		if condition.kind == "type" or condition.kind == "nottype" then
			local alias = aliasAt(condition.name, start)
			local writtenKind = condition.type and condition.type:kind()
			local written = condition.type and writtenKind == KIND.extern
				and type(condition.type:name()) == "string" and condition.type:name() or nil
			local first, last = written and written:sub(1, 1), written and written:sub(-1)
			if alias and alias.name and written and (first == '"' or first == "'") and last == first then
				local runtime = written:sub(2, -2)
				if TYPE_NAMES[runtime] then
					local held = runtimeType(runtime, resolve)
					if held then
						condition = {
							name = alias.name, field = alias.field, kind = condition.kind,
							wantTruthy = condition.wantTruthy, typeName = runtime, type = held,
						}
					end
				end
			end
		end
		local guarded = record.facts
		local list = guarded[condition.name]
		if not list then
			list = {}
			guarded[condition.name] = list
		end
		local stop = until_ or record.stop
		-- The end the fact would have without the disturbance. A read the write cannot reach is
		-- still inside it: `if x then if c then x = nil else x:upper() end end` writes `x` in a
		-- clause the read's own branch never entered, so the fact holds there.
		local holdStop = stop
		local disturbanceScope
		-- A fact about a field holds only until a write can change what it was about: a write to
		-- that path, to an extension of it, or to a prefix of it. When the disturbance is found,
		-- its own span comes with it — a read written *inside* the assignment is evaluated before
		-- the write runs, and `current = current.parent` must still see `current.parent` from the
		-- fact. Cutting the span here and remembering the disturbance is the whole invalidation.
		local disturbance, disturbanceStop
		if condition.kind == "any" and condition.alternatives then
			-- The fact reads either path, so a write to either one makes it stale. The earliest
			-- such write is the end.
			for _, alternative in ipairs(condition.alternatives) do
				local at, atStop = firstDisturbance(start, stop, condition.name, alternative.field)
				if at and (not disturbance or at < disturbance) then
					disturbance, disturbanceStop = at, atStop
				end
			end
			if disturbance then stop = disturbanceStop or disturbance end
		elseif condition.field then
			disturbance, disturbanceStop = firstDisturbance(start, stop, condition.name, condition.field)
			if disturbance then
				-- An assignment evaluates its value before it writes. A fact on `current.parent`
				-- still holds while `current = current.parent` reads the right-hand side; cutting
				-- at the assignment's start made the recursive scope walk lose its narrowed type.
				stop = disturbanceStop or disturbance
			end
		else
			-- A fact about a name is true until the name is written again: `if cur then cur =
			-- cur.next` does not make `cur` a `Node` below the write. The assignment's own span is
			-- kept, because its right-hand side is read before the write happens.
			disturbance, disturbanceStop = firstDisturbance(start, stop, condition.name, nil)
			if disturbance then stop = disturbanceStop or disturbance end
		end
		if disturbance then
			disturbanceScope = scopeAtOffset(disturbance)
		end
		factOrder += 1
		list[#list + 1] = {
			name = condition.name, field = condition.field, kind = condition.kind, order = factOrder,
			wantTruthy = condition.wantTruthy, typeName = condition.typeName,
			type = condition.type, guard = condition.guard, start = start, stop = stop,
			alternatives = condition.alternatives,
			disturbance = disturbance, disturbanceStop = disturbanceStop,
			holdStop = holdStop, disturbanceScope = disturbanceScope, write = condition.write,
			-- A write after this start means a closure defined here may read the name after the
			-- write: the fact cannot be carried into it.
			openWrite = not condition.field and disturbance or nil,
		}
	end


	--- The scopes inside a span. They are contiguous in start order, so bisection finds the
	--- first of them instead of every construct walking every scope in the document.
	---@param nodeStart integer
	---@param nodeStop integer
	---@return lye.analyzer.Scope[]
	local function scopesIn(nodeStart, nodeStop)
		local low, high = 1, #ordered
		while low <= high do
			local mid = math.floor((low + high) / 2)
			if ordered[mid]:start() < nodeStart then low = mid + 1 else high = mid - 1 end
		end
		local found = {}
		for index = low, #ordered do
			local scope = ordered[index]
			local scopeStart, scopeStop = scope:start(), scope:stop()
			if scopeStart > nodeStop then break end
			if scopeStop <= nodeStop then found[#found + 1] = byRecord[scope:index()] end
		end
		return found
	end

	--- The clauses of an `if`, in source order and outermost only: an `if` nested in one of
	--- them is its own construct, and its conditions are none of this one's business.
	---@param nodeStart integer
	---@param nodeStop integer
	---@return lye.analyzer.Scope[]
	local function clausesOf(nodeStart, nodeStop)
		local clauses = {}
		for _, scope in ipairs(scopesIn(nodeStart, nodeStop)) do
			-- Only `if` clauses carry a branch; a `do` block or a body has none.
			local outer = clauses[#clauses]
			if scope.branch and (not outer or scope.start >= outer.stop) then
				clauses[#clauses + 1] = scope
			end
		end
		return clauses
	end

	--- The scope whose body a `while` or `repeat` condition guards: the one carrying the
	--- condition, which opens before anything inside it does.
	---@param nodeStart integer
	---@param nodeStop integer
	local function guardedScope(nodeStart, nodeStop)
		local guarded
		for _, scope in ipairs(scopesIn(nodeStart, nodeStop)) do
			if scope.conditionIdx and (not guarded or scope.start < guarded.start) then
				guarded = scope
			end
		end
		return guarded
	end

	-- The last statement written directly in each clause, by the offset the clause ends at. A
	-- statement nested inside a later construct is not the one that decides whether the clause
	-- reaches its end: `if x then if y then return end end` still falls through, and reading its
	-- `return` as the block's made the code past the `if` read as unreachable.
	---@type table<integer, integer>
	local clauseLast = {}
	for node = 1, tree:nodeCount() do
		if tree:kind(node) == NODE_KIND["if"] then
			local thenStop, thenCount = tree:thenStop(node), tree:thenBodyCount(node)
			if thenStop and thenCount > 0 then clauseLast[thenStop] = tree:thenBodyAt(node, thenCount) end
			for clause = 1, tree:elseIfCount(node) do
				local clauseStop, clauseCount = tree:elseIfBodyStop(node, clause),
					tree:elseIfBodyCount(node, clause)
				if clauseStop and clauseCount > 0 then
					clauseLast[clauseStop] = tree:elseIfBodyAt(node, clause, clauseCount)
				end
			end
		end
	end

	--- The names whose body always raises, so a call of one is a call that cannot come back.
	---@type table<string, boolean>?
	local raisingNames = result and raising.of(result).names or nil

	--- Whether a call cannot come back: its declaration says `never`, which is how `error` is
	--- written in the definitions, or its body always raises, which is read from the statements.
	---@param signature lye.analyzer.Signature?
	---@param called string? the name the call writes
	local function declaresNever(signature, called)
		local written = signature and signature.returns and signature.returns.type
		if written ~= nil and (written:gsub("%s+", "")) == "never" then return true end
		return called ~= nil and raisingNames ~= nil and raisingNames[called] == true
	end

	--- Whether a block can reach its end. `return`, `break` and `goto` leave it, and a call that
	--- never comes back does too, so a clause ending in one passes nothing on.
	---@param scope lye.analyzer.Scope
	---@return boolean
	local function fallsThrough(scope)
		local last = clauseLast[scope.stop]
		if not last then return true end
		local kind = tree:kind(last)
		if kind == NODE_KIND.returnStmt or kind == NODE_KIND.breakStmt
			or kind == NODE_KIND.gotoStmt then
			return false
		end
		if kind == NODE_KIND.call then
			local called = callName(tree, last) or tree:callee(last)
			if called and declaresNever(signatures[called], called) then return false end
		end
		return true
	end

	-- The facts every construct that guards a region proves: the right operand of `and` and
	-- `or`, the branches of a ternary, and the bodies `if`, `while` and `repeat` guard.
	-- `calleeOf` answers what a call through a field proves; the first pass has
	-- none, because a field's type is not known until typing has settled, and a later pass adds
	-- the facts only those calls prove.
	---@param calleeOf (fun(node: integer): { param: string, index: integer?, type: string, negated: boolean }[]?, lye.Type?)?
	local function collectConditions(calleeOf)
		local onlyCallee = calleeOf ~= nil
		---@param condition lye.analyzer.Condition
		local function keep(condition)
			return not onlyCallee or condition.fromCallee == true
		end

		--- The facts a falsy `and` leaves for its right operand: `type(x) == "table" and x or ...`
		--- runs the `or` side when that `and` is falsy, and `x` is then the member the type test
		--- excluded. Both falsy paths are kept for a name they both speak about — the type the
		--- test rules out and the falsy part of the value — and applied together, which leaves
		--- the member both can hold.
		---@param node integer an `and`
		---@return lye.analyzer.Condition[]
		local function invertedConjunction(node)
			local left = readConditions(tree, tree:left(node), true, signatures, resolve,
				isTypeCall, calleeOf)
			local right = readConditions(tree, tree:right(node), true, signatures, resolve,
				isTypeCall, calleeOf)
			---@type table<string, lye.analyzer.Condition>
			local bySubject = {}
			for _, condition in ipairs(left) do
				bySubject[(condition.name or "") .. "\0" .. (condition.field or "")] = condition
			end
			local facts = {}
			for _, condition in ipairs(right) do
				local first = bySubject[(condition.name or "") .. "\0" .. (condition.field or "")]
				if first then
					facts[#facts + 1] = first
					facts[#facts + 1] = condition
				end
			end
			return facts
		end

		-- `inner and types.array(inner)` reads the name because it is known there: the right operand
		-- of an `and` only runs when the left one was truthy, and of an `or` only when it was
		-- falsy. The fact covers the right operand alone, which is what its own span says.
		for node = 1, tree:nodeCount() do
			if tree:kind(node) == NODE_KIND.binary then
				local op = tree:op(node)
				if op == "and" or op == "or" then
					local left, right = tree:left(node), tree:right(node)
					local scope = left and scopeAtOffset(tree:stop(left))
					if scope and right then
						---@type lye.analyzer.Condition[]
						local conditions
						if op == "or" and tree:kind(left) == NODE_KIND.binary
						and CONJUNCTIONS[tree:op(left) or ""] then
							conditions = invertedConjunction(left --[[@as integer]])
							-- Pairing only works when both sides of the conjunction speak about one
							-- name. A truthy literal needs no pairing: `x == nil and 1` is false
							-- exactly when `x ~= nil`, so the other side's negation is the fact.
							if #conditions == 0 then
								conditions = readConditions(tree, left --[[@as integer]], true,
									signatures, resolve, isTypeCall, calleeOf)
							end
						else
							conditions = readConditions(tree, left, op == "or",
								signatures, resolve, isTypeCall, calleeOf)
						end
						for _, condition in ipairs(conditions) do
							if keep(condition) then
								-- The fact holds while the right operand runs, so it starts where that
								-- operand starts. Starting at the left operand's own `stop` covered its
								-- name: a prefix node's span is a point, so `opts or {}` read the left
								-- `opts` as already falsy.
								add(condition, scope, tree:start(right), tree:stop(node))
							end
						end
					end
				end
			end
		end

		-- `cond ? a : b` runs each branch under the opposite truth of the condition, the way `and`
		-- and `or` do. The condition opens no scope of its own, so the fact is attached to the scope
		-- holding the branch and covers the branch's own span.
		for node = 1, tree:nodeCount() do
			if tree:kind(node) == NODE_KIND.ternary then
				local condition = tree:left(node)
				local thenBranch, elseBranch = tree:right(node), tree:alternative(node)
				if condition and thenBranch then
					local scope = scopeAtOffset(tree:start(thenBranch))
					if scope then
						for _, held in ipairs(readConditions(tree, condition, false,
							signatures, resolve, isTypeCall, calleeOf)) do
							if keep(held) then
								add(held, scope, tree:start(thenBranch), tree:stop(thenBranch))
							end
						end
					end
				end
				if condition and elseBranch then
					local scope = scopeAtOffset(tree:start(elseBranch))
					if scope then
						for _, held in ipairs(readConditions(tree, condition, true,
							signatures, resolve, isTypeCall, calleeOf)) do
							if keep(held) then
								add(held, scope, tree:start(elseBranch), tree:stop(elseBranch))
							end
						end
					end
				end
			end
		end

		for node = 1, tree:nodeCount() do
			local kind = tree:kind(node)
			if kind == NODE_KIND["if"] then
				-- Each branch also knows every earlier condition is false, which is what narrows
				-- `elseif` and `else` bodies.
				---@type integer[]
				local knownIdxs = {}
				local nodeStart, nodeStop = tree:start(node), tree:stop(node)
				local clauses = clausesOf(nodeStart, nodeStop)
				local singleClause = #clauses == 1 and clauses[1] or nil
				for _, scope in ipairs(clauses) do
					-- An `elseif` tests its condition outside the clause's own body. Reaching the
					-- test means every earlier condition was false, so their negations guard the
					-- condition too, not only the body the clause scope holds.
					local conditionIdx = scope.conditionIdx
					if conditionIdx and #knownIdxs > 0 then
						local testScope = scopeAtOffset(tree:start(conditionIdx))
						if testScope then
							local conditionStart, conditionStop =
								tree:start(conditionIdx), tree:stop(conditionIdx)
							for _, knownIdx in ipairs(knownIdxs) do
								for _, condition in ipairs(readConditions(tree, knownIdx, true,
									signatures, resolve, isTypeCall, calleeOf)) do
									if keep(condition) then
										add(condition, testScope, conditionStart, conditionStop)
									end
								end
							end
						end
					end
					for _, knownIdx in ipairs(knownIdxs) do
						for _, condition in ipairs(readConditions(tree, knownIdx, true,
							signatures, resolve, isTypeCall, calleeOf)) do
							if keep(condition) then add(condition, scope) end
						end
					end
					for _, condition in ipairs(readConditions(tree, scope.conditionIdx, false,
						signatures, resolve, isTypeCall, calleeOf)) do
						if keep(condition) then add(condition, scope) end
					end
					-- A clause that cannot fall through leaves its own condition false afterwards:
					-- the code past the `if` is only reached when the condition was false, since the
					-- other way in ends in `return`, `break` or a call that never comes back. This is
					-- what narrows `if not handle then error("...") end` for the rest of the block.
					local enclosing = scope.branch ~= "else" and not fallsThrough(scope)
					and scopeAtOffset(nodeStop)
					if enclosing then
						for _, condition in ipairs(readConditions(tree, scope.conditionIdx, true,
							signatures, resolve, isTypeCall, calleeOf)) do
							if keep(condition) then add(condition, enclosing, nodeStop) end
						end
					end
					-- A lone `then` clause that directly writes the field its own guard read makes
					-- the guarded truth hold past the `if` too: the clause ran and stored a value,
					-- or it was skipped because the field was already truthy. Both `self.w` and
					-- `not self.w` read as a truthy condition; `self.w == nil` is the nil kind.
					if scope == singleClause and scope.branch == "then" and fallsThrough(scope) then
						local after = scopeAtOffset(nodeStop)
						if after and scope.conditionIdx then
							for _, condition in ipairs(readConditions(tree, scope.conditionIdx, true,
								signatures, resolve, isTypeCall, calleeOf)) do
								local guarded = condition.kind == "notnil"
									or (condition.kind == "truthy" and condition.wantTruthy)
								if keep(condition) and condition.field and guarded then
									local writeAt = directFieldWrite(scope, condition)
									if writeAt then
										condition.write = writeAt
										add(condition, after, nodeStop)
									end
								end
							end
						end
					end
					local conditionIdx = scope.conditionIdx
					if conditionIdx then
						---@cast conditionIdx integer
						knownIdxs[#knownIdxs + 1] = conditionIdx
					end
				end
			elseif kind == NODE_KIND["while"] or kind == NODE_KIND["repeat"] then
				local scope = guardedScope(tree:start(node), tree:stop(node))
				-- `repeat` tests after the body, so only a nil comparison is worth asserting.
				local isInverted = kind == NODE_KIND["repeat"]
				if scope then
					for _, condition in ipairs(readConditions(tree, scope.conditionIdx, isInverted,
						signatures, resolve, isTypeCall, calleeOf)) do
						if keep(condition) then
							if not isInverted or condition.kind == "nil" or condition.kind == "notnil" then
								add(condition, scope)
							end
						end
					end
				end
			end
		end
	end

	collectConditions(nil)

	-- `---@cast name +T`: from this line on, the name is a T. It is an unconditional assertion — a
	-- writer saying what they know and the analyzer cannot work out, which is why the directive
	-- exists — so it is applied as a fact over the rest of the scope rather than checked.
	for _, annotation in ipairs(annotations or {}) do
		if annotation.tag == "cast" then
			local written = (annotation.type or ""):gsub("^%s*", "")
			local subject, rest = written:match("^([%w_%.]+)%s*(.*)$")
			-- Which way the assertion goes, which the marker says: `+T` is the value being a T and
			-- `-T` is it not being one. Reading every cast as `+` made `---@cast query -nil` assert
			-- the value *is* nil, the opposite of taking the nil out of it.
			local marker = rest and rest:match("^%s*([%+%-])")
			local wanted = rest and (rest:gsub("^%s*[%+%-!%?]%s*", ""))
			local scope = scopeAtOffset(annotation.stop)
			local held = wanted and wanted ~= "" and memo.parse(wanted, resolve)
			if subject and held and scope then
				add({ name = subject, kind = marker == "-" and "nottype" or "cast",
					type = held, wantTruthy = true }, scope, annotation.stop)
			end
		end
	end

	-- A predicate call on its own line names what the rest of the block can rely on. What makes
	-- that sound is the negative form's meaning: the call either does not come back or it comes
	-- back with the parameter narrowed, so everything after it may rely on that. A predicate that
	-- takes the falsy values out proves whatever its argument expression proves, which is how
	-- `assert(x ~= nil)` narrows; one that excludes another type narrows the subject name alone.
	-- The positive form says nothing until its value is tested, so a discarded one narrows nothing.
	-- A call through a field is read from the callable the field holds, which the first pass does
	-- not know: it is added once typing has settled.
	---@param calleeOf (fun(node: integer): { param: string, index: integer?, type: string, negated: boolean }[]?, lye.Type?)?
	local function collectCallStatements(calleeOf)
		for node = 1, tree:nodeCount() do
			if tree:kind(node) == NODE_KIND.call then
				local callee = tree:callee(node)
				if callee ~= nil then
					if calleeOf == nil then
						local signature = signatures[callee]
						for _, predicate in ipairs(signature and signature.predicates or {}) do
							if predicate.negated then
								local scope = scopeAtOffset(tree:stop(node))
								if scope then
									if predicateExcludesFalsy(predicate) then
										-- The predicate leaves the falsy values out and nothing else, so
										-- the call proves whatever its argument expression proves: this is
										-- TypeScript's `asserts value`, and `truthy(x ~= nil)` narrows `x`
										-- the way an `if x ~= nil` does. From the end of the call, since a
										-- fact is only about what comes after it.
										local argIdx = predicateArg(tree, node, signature, predicate)
										for _, condition in ipairs(readConditions(tree, argIdx, false,
											signatures, resolve, isTypeCall, calleeOf)) do
											add(condition, scope, tree:stop(node))
										end
									else
										local name, field = predicateSubject(tree, node, signature, predicate)
										if name then
											local kind = predicateKind(predicate)
											-- Cheap to parse once: the predicate belongs to the declaration, so
											-- every call to it shares this.
											if not predicate.parsed then
												predicate.parsed = memo.parse(predicate.type, resolve)
											end
											-- From the end of the call: a fact is only about what comes after it,
											-- and a name is looked up where the fact starts, which is past the
											-- argument.
											add({ name = name, field = field, kind = kind, wantTruthy = true,
												typeName = predicate.type, type = predicate.parsed,
												guard = kind == "type" },
												scope, tree:stop(node))
										end
									end
								end
							end
						end
					end
				elseif calleeOf ~= nil then
					local predicates, fnType = calleeOf(node)
					for _, predicate in ipairs(predicates or {}) do
						if predicate.negated then
							local scope = scopeAtOffset(tree:stop(node))
							if scope then
								---@cast fnType lye.Type
								if predicateExcludesFalsy(predicate) then
									local argIdx = predicateArgOf(tree, node, fnType, predicate)
									for _, condition in ipairs(readConditions(tree, argIdx, false,
										signatures, resolve, isTypeCall, calleeOf)) do
										add(condition, scope, tree:stop(node))
									end
								elseif predicate.index then
									local name, field = predicateSubjectOf(tree, node, fnType, predicate)
									if name then
										add({ name = name, field = field, kind = predicateKind(predicate),
											wantTruthy = true, typeName = predicate.type,
											type = memo.parse(predicate.type, resolve) }, scope, tree:stop(node))
									end
								end
							end
						end
					end
				end
			end
		end
	end

	collectCallStatements(nil)

	---@param scope lye.analyzer.Scope
	local function sortFacts(scope)
		for _, list in pairs(scope.facts) do
			table.sort(list, factBefore)
		end
	end
	sortFacts(root)
	for _, record in ipairs(ordered) do
		sortFacts(byRecord[record:index()])
	end

	-- What a call through a field proves is known only once the types have settled, so the facts
	-- those calls prove are gathered in a second pass over the same constructs. It keeps only the
	-- conditions a callable's own predicate supplied: everything else was added above. The caller
	-- that runs it bumps the flow epoch, because a branch narrowed while typing has to be read
	-- again against the facts the field's type turned out to carry.
	---@param calleeOf (fun(node: integer): { param: string, index: integer?, type: string, negated: boolean }[]?, lye.Type?)?
	local function collectCalleePredicates(calleeOf)
		collectConditions(calleeOf)
		collectCallStatements(calleeOf)
		sortFacts(root)
		for _, record in ipairs(ordered) do
			sortFacts(byRecord[record:index()])
		end
	end

	return collectCalleePredicates
end

local narrow = {}
--- Every condition that narrows, and a second pass for the calls whose callee's type is not known
--- until typing has settled. The second pass is returned rather than run here.
narrow.collect = collectNarrowing
-- The flow solver reads a condition's assertion twice: once over the branch it guards, and once
-- inverted over the path that skips the branch, which is what makes a guard narrow after an `if`.
narrow.conditions = readConditions
narrow.typeCallTest = typeCallTest
-- The bodies that cannot come back, so a signature built before typing can seed a callable whose
-- body is known to raise with `never` instead of a placeholder.
narrow.raisingOf = raising.of
return narrow
