--[[
	What the `---@` lines above a declaration say, and the signature they make of it.

	Built once and read by every call site, so reading them is a pass of its own.
]]

local lexer = require("lye-lexer")
local KIND = lexer.KIND
local ast = require("lye-parser.ast")
local NODE_KIND = ast.KIND
local FLAG = ast.FLAG
local doc = require("lye-doc")
local types = require("lye-doc.type")
local TYPE_KIND = types.KIND
local memo = require("lye-analyzer.memo")
local names = require("lye-analyzer.names")
local targetName = names.targetName

--- The values one `@return` line names, as text, in order. A function type has commas of its
--- own in the values it returns — `fun():integer, V` is one value, not two — while a plain
--- `---@return A, B` names two.
---@param annotation lye.doc.Annotation?
local function returnValues(annotation)
	if not annotation then return nil end
	if annotation.values then return annotation.values end
	local text = annotation.type
	if not text then return nil end
	if text:match("^%s*fu?n%s*[%(<]") or text:match("^%s*function%s*%(") then return { text } end
	return types.splitValues(text)
end

--- The values a `@return` name, as text, in order. Several `---@return` lines are one
--- signature's values in order; the synthetic annotation carries the flattened list.
---@param annotation lye.doc.Annotation?
---@return string[]?
local function annotationValues(annotation)
	if not annotation then return nil end
	if annotation.values then return annotation.values end
	return returnValues(annotation)
end

--- A type arithmetic cannot work on at all. `any`, an unresolved name and a class are not:
--- whatever they hold may have a metamethod, which is what makes `cdata + 1` and a vector class
--- work, so nothing is claimed about them. A string value is an extern too, but it is a string
--- rather than a name to resolve, so it is as non-numeric as a written string type.
---@param type lye.Type
local function isNeverNumeric(type)
	if types.stringValueOf(type) then return true end
	local kind = type:kind()
	if kind == TYPE_KIND.union then
		local count = type:memberCount()
		if count == 0 then return false end
		for index = 1, count do
			if not isNeverNumeric(type:memberAt(index)) then return false end
		end
		return true
	end
	return kind ~= TYPE_KIND.number and kind ~= TYPE_KIND.any and kind ~= TYPE_KIND.unknown
		and kind ~= TYPE_KIND.extern and kind ~= TYPE_KIND.class
end

---@param kind string?
---@param returns table<string, lye.Type>?
local function kindToType(kind, returns)
	if kind == "string" then return types.STRING end
	if kind == "number" then return types.NUMBER end
	if kind == "boolean" then return types.BOOLEAN end
	if kind == "function" then return types.FUNCTION end
	if kind == "table" then return types.TABLE end
	if kind == "nil" then return types.NIL_TYPE end
	if kind == "true" or kind == "false" or kind == "boolean" then return types.BOOLEAN end
	-- A declared return type, keyed by the callee name.
	if returns and returns[kind] then return returns[kind] end
	return types.mutable()
end

--- Every assignment, as `name`, the offset it happened at, and the arena index of the value.
--- The tree supplies all three, so nothing is recovered by scanning spans. A name past the last
--- expression of the statement records which value of it the name takes.
--- The span and the anchor are kept beside those: a definition file types a global with a
--- `---@type` above it, and reading that annotation is the same question a declaration asks.
--- A compound assignment (`i += x`) also keeps the operator it names and its target, because the
--- value the name receives is `i + x` rather than the right side alone.
---@param tree lye.Tree
---@return { name: string, at: integer, stop: integer, anchorIdx: integer?, valueIdx: integer, valuePosition: integer?, op: string?, targetIdx: integer? }[]
local function collectAssignments(tree)
	local found = {}
	for node = 1, tree:nodeCount() do
		if tree:kind(node) == NODE_KIND.assignment then
			local valueIdx = tree:valueIndex(node)
			if valueIdx then
				local at, stop = tree:start(node), tree:stop(node)
				local anchor = tree:anchorIndex(node)
				local op = tree:op(node)
				---@type string?
				local compoundOp
				if op ~= nil and op ~= "=" then compoundOp = op end
				local compoundTarget = compoundOp and tree:target(node) or nil
				local targetCount = tree:targetCount(node)
				if targetCount >= 0 then
					local valueCount = tree:targetValueCount(node)
					local positionCount = tree:targetPositionCount(node)
					for index = 1, targetCount do
						local target = tree:targetAt(node, index)
						local name = targetName(tree, target)
						if name then
							found[#found + 1] = {
								name = name, at = at, stop = stop, anchorIdx = anchor,
								valueIdx = index <= valueCount and tree:targetValueAt(node, index) or valueIdx,
								valuePosition = index <= positionCount and tree:targetPositionAt(node, index) or 1,
								op = compoundOp, targetIdx = compoundTarget,
							}
						end
					end
				else
					local name = targetName(tree, tree:target(node))
					if name then
						found[#found + 1] = {
							name = name, at = at, stop = stop, anchorIdx = anchor, valueIdx = valueIdx,
							op = compoundOp, targetIdx = compoundTarget,
						}
					end
				end
			end
		end
	end
	return found
end

--- Every assertion a guard makes about the region it guards. A conjunction asserts both of
--- its operands, and by De Morgan a disjunction asserts both only where it fails, which is
--- what narrows the `else` of `if x == nil or x == "" then`. The other two combinations say
--- nothing definite, so they assert nothing rather than guessing.
--- Whether a fact still says something about a read at an offset. A fact about a field is cut where
--- something could disturb it, but a read written inside the disturbing call's own arguments is
--- evaluated before that call runs, so the cut does not apply to it: `ipairs(shape.params)` is the
--- very read the fact was gathered for.
--- Whether a scope is the same as another or encloses it: a write in `outer` has happened for
--- every read in `inner`, whatever the branches between them did.
---@param outer lye.analyzer.Scope
---@param inner lye.analyzer.Scope
---@return boolean
local function enclosesScope(outer, inner)
	local at = inner
	while at do
		if at == outer then return true end
		at = at.parent
	end
	return false
end

---@param fact lye.analyzer.Narrowing
---@param offset integer
---@param scope lye.analyzer.Scope? the scope the read is written in
local function factHolds(fact, offset, scope)
	if offset < fact.start then return false end
	-- A write the read's scope cannot follow did not happen on the way here: the two branches of
	-- one `if` are never both entered, so a write in the clause the read is not in leaves the fact
	-- alone. Any other pair of scopes may have run in sequence.
	if scope and fact.disturbance and fact.disturbanceScope
	and not enclosesScope(fact.disturbanceScope, scope)
	and not enclosesScope(scope, fact.disturbanceScope) then
		return offset <= (fact.holdStop or fact.stop)
	end
	if fact.disturbance and offset >= fact.disturbance and offset <= (fact.disturbanceStop or 0) then
		return true
	end
	return offset <= fact.stop
end

--- Whether a blank line sits between two offsets: the same rule a reader applies when deciding
--- which declaration a comment block belongs to.
---@param source string?
---@param stop integer
---@param start integer
local function blankBetween(source, stop, start)
	if not source then return false end
	local between = source:sub(stop + 1, start - 1)
	return select(2, between:gsub("\n", "")) > 1
end

--- The byte span a declaration's own annotations live in: the comment lines immediately above
--- it, and nothing further back. Every line of a doc block is its own comment token, so the block
--- is the run of comment tokens ending where the declaration begins.
---@param tree lye.Tree
---@param anchorIdx integer? the token the declaration's name was written at
---@return integer? start
---@return integer? stop
local function annotationSpan(tree, anchorIdx)
	if not anchorIdx then return nil end

	local tokens, source = tree.tokens.arena, tree.source
	local first, index = nil, anchorIdx - 1
	while index >= 1 and tokens[index].kind == KIND.comment do
		-- A blank line ends the block. Without this a doc block left behind by an edit attaches to
		-- whatever declaration happens to come next: a `---@return` written for a function that
		-- moved away becomes the signature of the one below it, and the body then contradicts an
		-- annotation nobody wrote for it.
		if first and blankBetween(source, tokens[index].stop, tokens[first].start) then break end
		first = index
		index -= 1
	end
	if not first then return nil end
	-- And the block has to reach the declaration: what is written above a blank line describes
	-- nothing, and a declaration taking it anyway is how a class left behind by an edit became the
	-- type of whatever was written next. Only the last line of the block is checked, because the
	-- lines above it are the same block.
	if blankBetween(source, tokens[anchorIdx - 1].stop, tokens[anchorIdx].start) then return nil end
	return tokens[first].start, tokens[anchorIdx - 1].stop
end

--- The prose a declaration carries, as markdown, or nil when it carries none. The `---@` lines are
--- left out: they are the signature, which a reader is shown separately, and a line of `---` is a
--- paragraph break.
---@param tree lye.Tree
---@param anchorIdx integer? the token the declaration's name was written at
local function documentationOf(tree, anchorIdx)
	if not anchorIdx then return nil end

	-- The comment block is the run of comment tokens immediately above the statement, so it is
	-- walked rather than searched: looking through every token in the file for the ones that fall
	-- before the declaration made this cost the file size for each declaration in it.
	local tokens, texts = tree.tokens.arena, tree.tokens.texts
	local source = tree.source
	local lines = {}
	local index, first = anchorIdx - 1, nil
	while index >= 1 and tokens[index].kind == KIND.comment do
		-- The same rule the signature is read under: a blank line ends the block, so a description
		-- that belongs to something else does not turn up in this hover.
		if first and blankBetween(source, tokens[index].stop, tokens[first].start) then break end
		first = index
		local written = texts[index]
		-- Only a triple-dash line is documentation. A `--` comment is a note to whoever reads
		-- the code, and a divider of dashes is a divider: putting either in a description is
		-- how an unrelated remark turns up in a hover.
		if written:match("^%-%-%-[^%-@]") or written:match("^%-%-%-$") then
			table.insert(lines, 1, (written:gsub("^%-%-%-%s?", "")))
		end
		index -= 1
	end
	while #lines > 0 and lines[#lines]:match("^%s*$") do
		table.remove(lines)
	end
	if #lines == 0 then return nil end
	return table.concat(lines, "\n")
end

--- Whether an annotation is written after code on its line. `local names = {} ---@type string[]`
--- is the other spelling of the same thing, and it says what *that* line's declaration is — reading it
--- as the annotation above the next declaration typed `names` as a plain table and the next name as a
--- list of strings.
---@param tree lye.Tree
---@param annotation lye.doc.Annotation
---@return boolean
local function trailsCode(tree, annotation)
	local source = tree.source
	if not source then return false end
	-- Walked back to the newline rather than taken as a slice: copying the file up to every
	-- annotation made analysing a 2331-line file four times slower.
	local at = annotation.start - 1
	while at >= 1 do
		local char = source:sub(at, at)
		if char == "\n" then return false end
		if char ~= " " and char ~= "\t" and char ~= "\r" then return true end
		at -= 1
	end
	return false
end

--- Whether the text between two offsets stays on one line.
---@param tree lye.Tree
---@param from integer
---@param to integer
local function sameLine(tree, from, to)
	local source = tree.source
	return source == nil or not source:sub(from, to):find("\n", 1, true)
end

--- The `@param` and `@return` annotations of a declaration, in order. They are the ones in the
--- block above it, so a `@param` written for one function is never read as another's.
---@param tree lye.Tree
---@param file lye.doc.File
---@param start integer the offset the declaration opens at
---@param anchorIdx integer? the token the declaration's name was written at
---@return lye.doc.Annotation[] params
---@return lye.doc.Annotation? returns
---@return table<string, boolean> generics name to whether it stands for a sequence
---@return table<string, string> constraints what a generic name is limited to, by name
---@return lye.analyzer.Predicate[] predicates what the call narrows
local function signatureOf(tree, file, start, anchorIdx)
	local params, generics, constraints, predicates, overloads = {}, {}, {}, {}, {}
	-- The markers that describe how the callable is used rather than what it takes or gives:
	-- `---@deprecated` and `---@nodiscard` are about the call site, and `---@async` about what a
	-- caller may do with the result.
	local flags = {}
	---@type lye.doc.Annotation[]
	local returns = {}
	local spanStart = annotationSpan(tree, anchorIdx)
	if not spanStart then
		return params, nil, generics, constraints, predicates, overloads, flags
	end

	-- Annotations are in source order, so the ones in the block end where the declaration starts.
	local annotations = file.annotations
	local low, high = 1, #annotations
	while low <= high do
		local mid = math.floor((low + high) / 2)
		if annotations[mid].start < start then low = mid + 1 else high = mid - 1 end
	end

	for index = high, 1, -1 do
		local annotation = annotations[index]
		if annotation.start < spanStart then break end
		if annotation.tag == "param" then
			table.insert(params, 1, annotation)
		elseif annotation.tag == "generic" then
			-- `---@generic T` names one type; a marker on either side (`T...` or `...T`) says it
			-- stands for any number of them; `T: table` limits it to what follows the colon. The
			-- whole body is read, since a line may name several: `---@generic T: table, V`.
			for _, part in ipairs(doc.classes.splitList(annotation.text or "")) do
				local name, isVariadic = part, false
				local colon = name:find(":", 1, true)
				if colon then
					constraints[(name:sub(1, colon - 1):gsub("%s+$", ""))] =
						(name:sub(colon + 1):gsub("^%s+", ""))
					name = name:sub(1, colon - 1)
				end
				name = name:gsub("%s+$", "")
				if name:sub(-3) == "..." then
					name, isVariadic = name:sub(1, -4), true
				elseif name:sub(1, 3) == "..." then
					name, isVariadic = name:sub(4), true
				end
				if name ~= "" then generics[name] = isVariadic end
			end
		elseif annotation.tag == "return" then
			-- `---@return v is -nil` says what the call proves about a parameter rather than what
			-- it returns, so it is read apart. Everything else about a return is unchanged:
			-- walking back, the first one written is the last met, and it is the value
			-- `local x = f()` takes; a further `@return` says what follows it.
			-- A parameter name may carry `_`, and the doc layer already keeps the whole word
			-- (`^[%w_]+%s+is%s+`). Matching only `%w` read `some_value is Thing` as a return type
			-- named `some_value`, so a predicate on any underscored name was silently dropped.
			local param, rest = (annotation.type or ""):match("^([%w_]+)%s+is%s+(.+)$")
			if param then
				local negated = rest:sub(1, 1) == "-"
				predicates[#predicates + 1] = {
					param = param,
					type = ((negated and rest:sub(2) or rest):gsub("^%s+", "")),
					negated = negated,
				}
			else
				-- Reading backwards, so each earlier line goes in front of the ones gathered: a
				-- second `---@return` is another value after the first, not a replacement for it.
				table.insert(returns, 1, annotation)
			end
		elseif annotation.tag == "overload" then
			-- `---@overload fun(opt?: "collect")` is another shape the call may take, written as a
			-- signature rather than as parameters. Reading the first one only would report every
			-- call that uses another, which is what `debug.getinfo(1, "S")` and `collectgarbage`
			-- are: one entry with six overloads. Walking backwards, each earlier line goes in
			-- front, so the shapes keep the order their reader wrote them in.
			if annotation.type then table.insert(overloads, 1, annotation.type) end
		elseif annotation.tag == "type" or annotation.tag == "class" then
			break
		elseif annotation.tag == "deprecated" or annotation.tag == "nodiscard"
			or annotation.tag == "async" then
			flags[annotation.tag] = true
		end
	end
	local returned = returns[1]
	if #returns > 1 then
		-- One signature can name several values, and `---@return A` followed by `---@return B`
		-- writes the same two values that `---@return A, B` does. Keep the first line as the
		-- annotation a caller sees, and carry every value beside it.
		local values = {}
		for _, annotation in ipairs(returns) do
			for _, text in ipairs(returnValues(annotation) or {}) do
				values[#values + 1] = text
			end
		end
		returned = {
			tag = "return", type = returns[1].type, typeText = returns[1].typeText,
			start = returns[1].start, stop = returns[#returns].stop, values = values,
		}
	end
	return params, returned, generics, constraints, predicates, overloads, flags
end

--- The resolver for a function that declares generics. Keeping the closure creation in its own
--- function leaves `withGenerics` without a child prototype: a parent emits `UCLO` before every
--- return, and the callers' traces aborted at the common no-generics return.
---@param generics table<string, boolean>
---@param constraints table<string, string>?
---@param resolve fun(text: string): lye.Type?
---@param preserve boolean?
local function genericResolver(generics, constraints, resolve, preserve)
	return function(text)
		-- Membership, not truth: a generic that is not variadic is recorded as `false`.
		if generics[text] ~= nil then
			local constraint = constraints and constraints[text]
			if preserve then
				-- The variable stays itself so a call can bind it, but it carries what it was
				-- limited to: `---@generic T: Entry` makes a `T` value an `Entry` where one is
				-- taken, without giving up that the call may have bound a subtype.
				local held = types.extern(text)
				local bound = constraint and memo.parse(constraint, resolve)
				if bound then held:setBound(bound) end
				return held
			end
			local held = constraint and memo.parse(constraint, resolve)
			if held then return held end
			return types.UNKNOWN_TYPE
		end
		return resolve(text)
	end
end

-- The resolver made for one signature's generics, constraints and base resolver, in each mode. A
-- signature keeps those tables for its whole life, so the closure is made once rather than per
-- call site: making a function each time was the commonest trace abort in a check. Keys are weak
-- so a signature or a document's resolver that is gone takes its entries with it, and the
-- resolvers themselves are held weakly too: each one keeps its generics, constraints and base
-- resolver as upvalues, and a weak-keyed table whose value reaches its own key never lets it go.
-- A resolver the collector took is made again on the next ask.
local WEAK_KEYS = { __mode = "k" }
local WEAK_VALUES = { __mode = "v" }
local NO_CONSTRAINTS = {}
---@type table<table<string, boolean>, table<table, table<fun(text: string): lye.Type?, (fun(text: string): lye.Type?)[]>>>
local resolvers = setmetatable({}, WEAK_KEYS)

--- A generic name is a type variable, not a name to look up: `---@generic T` says the function
--- works for any T, so a reader that has none to offer sees unknown rather than a mismatch
--- against `T` itself. A constrained name stands for what it is limited to, so an argument is
--- checked against that.
---@param generics table<string, boolean>?
---@param constraints table<string, string>?
---@param resolve fun(text: string): lye.Type?
---@param preserve boolean? keep a generic as the type variable it is rather than as its limit,
--- for the signature a declaration itself carries: a caller binds its own copy of `T`, while a
--- call site with nothing to offer still checks against the constraint.
local function withGenerics(generics, constraints, resolve, preserve)
	if not generics or not next(generics) then return resolve end
	local key = constraints or NO_CONSTRAINTS
	local byConstraints = resolvers[generics]
	if not byConstraints then
		byConstraints = setmetatable({}, WEAK_KEYS)
		resolvers[generics] = byConstraints
	end
	local byResolve = byConstraints[key]
	if not byResolve then
		byResolve = setmetatable({}, WEAK_KEYS)
		byConstraints[key] = byResolve
	end
	local pair = byResolve[resolve]
	if not pair then
		pair = setmetatable({}, WEAK_VALUES)
		byResolve[resolve] = pair
	end
	local slot = preserve and 2 or 1
	local held = pair[slot]
	if not held then
		held = genericResolver(generics, constraints, resolve, preserve)
		pair[slot] = held
	end
	return held
end

--- The type a `@param` gives a parameter, matched by the name the annotation carries. An
--- annotation that names nothing cannot be matched to one parameter over another.
---@param params lye.doc.Annotation[]?
---@param name string
---@param resolve fun(text: string): lye.Type?
local function paramTypeOf(params, name, resolve)
	if not params then return nil end
	for _, annotation in ipairs(params) do
		if annotation.name == name and annotation.type then
			return memo.parse(annotation.type, resolve)
		end
	end
end

--- How a call is written, for a message: `id`, `math.floor`, `Point.new`.
---@param tree lye.Tree
---@param node integer
local function callLabel(tree, node)
	local field = tree:field(node)
	if field then
		local target = tree:target(node)
		return (target and callLabel(tree, target) or "call") ..
			(tree:is(node, FLAG.METHOD) and ":" or ".") .. field
	end
	local target = tree:target(node)
	if target then return callLabel(tree, target) end
	return tree:callee(node) or "call"
end

local annotations = {}
annotations.annotationValues = annotationValues
annotations.returnValues = returnValues
annotations.isNeverNumeric = isNeverNumeric
annotations.blankBetween = blankBetween
annotations.annotationSpan = annotationSpan
annotations.documentationOf = documentationOf
annotations.trailsCode = trailsCode
annotations.sameLine = sameLine
annotations.collectAssignments = collectAssignments
annotations.factHolds = factHolds
annotations.kindToType = kindToType
annotations.withGenerics = withGenerics
annotations.signatureOf = signatureOf
annotations.paramTypeOf = paramTypeOf
annotations.callLabel = callLabel
return annotations
