--[[
Recursive typing over the arena: a node's type comes from its operands.

Memoised per arena index, and a node kind nothing understands yields a mutable unknown, not a guess.
]]

local types = require("lye-doc.type")
local KIND = types.KIND
local FLAG = types.FLAG
local pattern = require("lye-doc.pattern")
local ast = require("lye-parser.ast")
local shadow = require("lye-analyzer.shadow")
local names = require("lye-analyzer.names")
local NODE_KIND, NODE_FLAG, STR = ast.KIND, ast.FLAG, ast.STR

-- A number literal written with a `ULL`/`LL` suffix is cdata at runtime, not a Lua number:
-- `0xffffffffffffffffULL` has no Lua number that holds it. One shared type is enough, and it
-- is a C number — arithmetic on it stays cdata — that also stands where any cdata is wanted.
local CDATA_LITERAL = types.classType("ffi.cnum*", {}, {}, { types.classType("ffi.cdata*") })

local infer = {}

---@class lye.infer.Context
---@field tree lye.Tree
---@field typeOfName fun(name: string, offset: integer): lye.Type
---@field typeOfField fun(base: lye.Type, baseName: string?, field: string, offset: integer): lye.Type?
---@field returns table<string, lye.Type>
---@field returnsSpread table<string, boolean>? names whose definition returns `T ...`
---@field cache table<integer, lye.Type> what each node was typed as, by arena index
---@field mutables integer[] the nodes whose cached type is a placeholder still, in cache order
---@field mutableOrdinal table<integer, integer>? the position of each mutable node in that list
---@field fnTypes table<integer, lye.Type> one callable per function node, filled from its body
---@field callTypes table<integer, lye.Type> what a generic call was bound to, by node
---@field callValues table<integer, lye.Type[]> every value a call gives, when more than its signature says
---@field building table<integer, boolean> the nodes being typed now, so a self-reach ends
---@field modules (fun(name: string, at: integer?): lye.Type?)? what `require("name")` is, when the caller can say
---@field foldedArm fun(node: integer): integer? the arm a platform comparison leaves the node, when it decides one
---@field foldedLiterals table<string, true>? the literal spellings the target narrowed an expression to
---@field isBuiltin fun(name: string, offset: integer): boolean? whether a name resolves to the standard library's, not a local
---@field ctypes fun(node: integer): lye.Type? what a call naming a C type is worth
---@field overloadResult fun(node: integer, position: integer): lye.Type? the matching overload's value, for a definition
---@field varargAt table<integer, lye.Type> the `...` type of each literal `...`, by node index
---@field narrowed table<integer, boolean>? the reads narrowed while a condition was read
---@field casts table<integer, lye.Type|{ exclude: lye.Type }>? an inline cast written beside an expression, by node index
---@field mutableSet table<integer, boolean>? nodes whose cached type is a mutable placeholder
---@field tableFieldOwner table<integer, integer>? the table a field node was read from
---@field tableElementOwner table<integer, integer>? the list literal whose last positional element a node is
---@field memberPlaceholders table<lye.Type, table<string, lye.Type>>? one placeholder per member read of an unknown value, by base handle
---@field children table<integer, integer[]>? children by parent node index
---@field softCallees table<lye.Type, boolean>? callables whose parameters only call sites gave them
---@field shadow lye.shadow.Session? the dependency record, nil when refinement is not driven by it

--- The type a literal kind stands for. The parser records what a table field holds as the kind
--- of the value, and only some of those kinds are types: a field holding a call or a sum is a
--- node whose type typing works out separately, so it stays unknown here.
---@param kind string?
local function literalType(kind)
	if kind == "string" then return types.STRING end
	if kind == "number" then return types.NUMBER end
	if kind == "boolean" or kind == "true" or kind == "false" then return types.BOOLEAN end
	if kind == "nil" then return types.NIL_TYPE end
	if kind == "table" then return types.TABLE end
	if kind == "function" then return types.FUNCTION end
	return types.mutable()
end

--- What a string reads a field from. Lua gives every string the `string` table as its metatable's
--- `__index`, which is measurable — `getmetatable("").__index == string` — so `s:sub(2)` calls
--- `string.sub(s, 2)` and `s.len` is a function. A type library cannot know that, because it is how
--- the environment is arranged rather than what a string is, and this is the layer that knows the
--- environment.
---@param ctx lye.infer.Context
---@param base lye.Type
---@param field string?
---@param start integer
local function stringFieldOf(ctx, base, field, start)
	if not field or not ctx.typeOfName or not types.mayBe(base, KIND.string) then return nil end
	local library = ctx.typeOfName("string", start)
	if not library then return nil end
	return types.fieldOf(library, field)
end

--- Whether a cached type is an unknown a condition narrowed. It is not an answer that settles by
--- promotion — the fact it carries is about a value that may still be unknown — so the read is
--- worked out again once that value is known. The type algebra owns the answer, because a stored
--- table shape must ask the same question.
local isNarrowed = types.isNarrowed

--- Remember that the target narrowed an expression to a literal. A comparison against another
--- platform's spelling is a guard for the targets this analysis is not reading, not a mistake:
--- `"linux"` is this target's answer, not every value the program can hold. The spellings are kept
--- per analysis and the comparison check reads them.
---@param ctx lye.infer.Context
---@param held lye.Type
function infer.noteFold(ctx, held)
	local literals = ctx.foldedLiterals
	if not literals then return end
	local widened = types.widenLiteral(held)
	if widened ~= held then literals[types.display(held)] = true end
end

--- Remember where a placeholder was cached: refinement reads those nodes again, and a walk of
--- every node to find them costs more than the list does.
---@param ctx lye.infer.Context
---@param idx integer
---@param value lye.Type
local function cache(ctx, idx, value)
	ctx.cache[idx] = value
	if isNarrowed(value) then
		-- A narrowed unknown is read again from the value it narrows rather than promoted in
		-- place: what the condition ruled out only means something once that value is known, and
		-- the fact has to be applied to what it turned out to be.
		local list = ctx.narrowed
		if list == nil then
			list = {}
			ctx.narrowed = list
		end
		list[idx] = true
	elseif value:isMutable() then
		-- One entry per node: a placeholder is read again and again while it is unknown, and a
		-- list carrying every read made refinement walk the arena once per read.
		local seen = ctx.mutableSet
		if seen == nil then
			seen = {}
			ctx.mutableSet = seen
		end
		if not seen[idx] then
			seen[idx] = true
			local list = ctx.mutables
			list[#list + 1] = idx
			local ordinals = ctx.mutableOrdinal
			if ordinals == nil then
				ordinals = {}
				ctx.mutableOrdinal = ordinals
			end
			ordinals[idx] = #list
		end
	end
	return value
end

--- The placeholder for a read of a member of a value that is not known yet. Every read of the
--- same member of the same unsettled unknown settles to the same type when that value settles,
--- and an unknown has no fields a write could make a read before it differ from the same read
--- after it, so one promise per (base row, member) is the same promise. Refinement reads a
--- placeholder again every round; without this it made a new row each time.
---@param ctx lye.infer.Context
---@param base lye.Type
---@param field string?
---@return lye.Type
local function memberPlaceholder(ctx, base, field)
	if field == nil then return types.mutable() end
	-- Keyed by the handle, not its row id: a collection hands a freed id to another row, and a
	-- compaction rewrites the handle in place, so only the handle keeps naming the same value.
	local byBase = ctx.memberPlaceholders
	if byBase == nil then
		byBase = setmetatable({}, { __mode = "k" })
		ctx.memberPlaceholders = byBase
	end
	local byField = byBase[base]
	if byField == nil then
		byField = {}
		byBase[base] = byField
	end
	local held = byField[field]
	if held == nil then
		held = types.mutable()
		byField[field] = held
	end
	return held
end

--- The identity of a value a type names exactly, or nil when it names a family. Used to match an
--- overload parameter written `"*a"` against the argument actually written: lye deliberately lets
--- any string satisfy a string literal, which is right for annotations and wrong for choosing
--- between overloads.
---@param type lye.Type
local function literalKey(type)
	local kind = type:kind()
	if kind == KIND.number and type:value() ~= nil then return "n:" .. tostring(type:value()) end
	if kind == KIND.boolean and type:value() ~= nil then return "b:" .. tostring(type:value()) end
	if kind == KIND.extern then
		local name = type:name()
		if name then
			local first, last = name:sub(1, 1), name:sub(-1)
			if (first == '"' or first == "'") and last == first then return "s:" .. name end
		end
	end
end

--- Whether an argument cannot be the shape a chosen overload names. A parameter that names one
--- of the shape's own variables accepts the argument: the call is what gives the variable its type,
--- so the list `T[]` is bound from the list the call passes rather than compared with it.
---@param wanted lye.Type
---@param actual lye.Type
---@param generics table<string, boolean>?
local function overloadMismatch(wanted, actual, generics)
	if generics and types.mentions(wanted, generics) then return nil end
	if wanted:kind() == KIND.union then
		for index = 1, wanted:memberCount() do
			if not overloadMismatch(wanted:memberAt(index), actual, generics) then return nil end
		end
		return "argument"
	end
	local key = literalKey(wanted)
	if key then
		if literalKey(actual) == key then return nil end
		return "argument"
	end
	return types.mismatch(wanted, actual, "argument")
end

--- The argument's type as the call wrote it: a string literal is the one string it spells, which
--- is what an overload parameter names.
---@param ctx lye.infer.Context
---@param idx integer
---@param valueOf fun(ctx: lye.infer.Context, idx: integer): lye.Type
local function argumentValue(ctx, idx, valueOf)
	local tree = ctx.tree
	if tree:kind(idx) == NODE_KIND.string then
		local value = tree:value(idx)
		return types.stringValue(type(value) == "string" and value or "")
	end
	return valueOf(ctx, idx)
end

--- How exact a parameter is: a literal names one value, a union of literals names a few, and a
--- type names a family. The most specific shape a call fits is the one whose answer it gets.
---@param wanted lye.Type
---@return integer
local function specificity(wanted)
	if literalKey(wanted) then return 2 end
	if wanted:kind() == KIND.union then
		for index = 1, wanted:memberCount() do
			if literalKey(wanted:memberAt(index)) then return 1 end
		end
	end
	return 0
end

--- The overload a call fits, when its callee carries overloads. A shape matches when the receiver
--- and every argument fit its parameters, every parameter the call leaves out is optional, and it
--- is not handed more values than it declares; the most specific match decides the return, so
--- `read("*a")` prefers the `"*a"` shape over a generic `string` one.
---@param ctx lye.infer.Context
---@param node integer
---@param calleeType lye.Type
---@param valueOf fun(ctx: lye.infer.Context, idx: integer): lye.Type
local function overloadOf(ctx, node, calleeType, valueOf)
	local shapes = calleeType:overloads()
	if not shapes then return nil end
	local tree = ctx.tree
	local argCount = tree:argCount(node)
	if argCount < 0 then argCount = 0 end
	-- A last argument that expands may hand the call more values than are written, so the check
	-- for a parameter left out waits for a call whose arguments are all written out.
	local trailingExpands = ast.trailingExpands(tree, node)
	local receiver
	local target = tree:target(node)
	if tree:is(node, NODE_FLAG.METHOD) and target then receiver = valueOf(ctx, target) end
	-- A method is only called on a value that is there, so an optional receiver is narrowed for
	-- the shape it is matched against.
	if receiver ~= nil then
		---@cast receiver lye.Type
		receiver = types.narrowTruthiness(receiver, true) or receiver
	end

	local best, bestScore
	for _, shape in ipairs(shapes or {}) do
		local fits = true
		local shift = 0
		local score = 0
		local shapeGenerics = types.booleanMapOf(shape:generics())
		if receiver ~= nil then
			---@cast receiver lye.Type
			local wanted = shape:paramAt(1)
			if wanted == nil then
				shift = 1
			elseif not overloadMismatch(wanted, receiver, shapeGenerics) then
				shift = 1
				score += specificity(wanted)
			else
				fits = false
			end
		end
		if fits then
			local paramCount = shape:paramCount()
			local count = argCount + (receiver ~= nil and paramCount >= 1 and 1 or 0)
			if not shape:isVariadic() and count > paramCount then fits = false end
			if fits and not trailingExpands then
				for index = count + 1, paramCount do
					local wanted = shape:paramAt(index)
					if wanted ~= nil and not types.isOptionalParameter(wanted) then
						fits = false
						break
					end
				end
			end
		end
		if fits then
			for index = 1, argCount do
				local argIdx = tree:argAt(node, index)
				local wanted = shape:paramAt(index + shift)
				if not wanted and shape:isVariadic() and index + shift > shape:paramCount() then
					wanted = shape:variadic()
				end
				if wanted ~= nil then
					---@cast wanted lye.Type
					if overloadMismatch(wanted, argumentValue(ctx, argIdx, valueOf), shapeGenerics) then
						fits = false
						break
					end
					score += specificity(wanted)
				end
			end
		end
		if fits and (not best or (bestScore ~= nil and score > bestScore)) then
			best, bestScore = shape, score
		end
	end
	return best
end

--- What an overload shape's generic variables are bound to at this call. It is the same walk a
--- generic primary signature uses, but the shape's parameter list is the one to match: `read("*a")`
--- and `pcall(f)` pick their own signatures' names.
---@param ctx lye.infer.Context
---@param node integer
---@param shape lye.Type
---@param valueOf fun(ctx: lye.infer.Context, idx: integer): lye.Type
---@return table<string, lye.Type>
local function overloadBindings(ctx, node, shape, valueOf)
	local bindings = {}
	local generics = types.booleanMapOf(shape:generics())
	if not generics or not next(generics) then return bindings end
	local tree = ctx.tree
	local argCount = tree:argCount(node)
	for index = 1, argCount do
		local argIdx = tree:argAt(node, index)
		local wanted = shape:paramAt(index)
		local actual = wanted and valueOf(ctx, argIdx)
		if wanted and actual then infer.bind(wanted, actual, generics, bindings) end
	end
	return bindings
end

--- The element type a list value already names, when it has one: an `array`, or an object with an
--- integer index signature.
---@param actual lye.Type
local function listElementOf(actual)
	local kind = actual:kind()
	if kind == KIND.array then return actual:element() end
	if kind == KIND.object then
		local indexed = actual:indexed()
		if indexed and (indexed.key == "integer" or indexed.key == "number") then return indexed.type end
	end
end

--- The shape a generic call is read with: the overload its arguments fit, or the signature.
---@param ctx lye.infer.Context
---@param node integer
---@param calleeType lye.Type
---@param valueOf fun(ctx: lye.infer.Context, idx: integer): lye.Type
local function callShape(ctx, node, calleeType, valueOf)
	return overloadOf(ctx, node, calleeType, valueOf) or calleeType
end

--- How many positions a `:` call's receiver fills before the written arguments, for a shape.
--- The call's own syntax says whether a receiver is passed, and the shape says whether its first
--- parameter is that receiver; neither is guessed from how many arguments happen to be written.
--- A `:` call leaving out a trailing optional argument has one parameter more than written
--- arguments and is still a method, while a plain call with the same count is not one.
---@param ctx lye.infer.Context
---@param node integer
---@param shape lye.Type
---@return integer
local function receiverShift(ctx, node, shape)
	local tree = ctx.tree
	if not tree:is(node, NODE_FLAG.METHOD) then return 0 end
	-- A method declaration's own parameters were built without the receiver, so the first written
	-- argument is its first parameter. Everything else spells the receiver first.
	return shape:implicitSelf() and 0 or 1
end

--- Grow the empty table a call hands to a generic list parameter, the way `list[#list + 1] = value`
--- grows one: `---@generic T ---@param list T[] ---@param value T` given `push({}, 5)` makes the
--- table a `number[]`. Only a table this document inferred and that still has no element type is
--- touched; an annotated list is the annotation's promise, shared with every reader of it. The
--- answer says whether a table changed, so the settle pass can read the names again.
---@param ctx lye.infer.Context
---@param node integer a call
---@return boolean changed
function infer.bindGenericLists(ctx, node)
	local calleeType = infer.calleeTypeOf(ctx, node)
	if not calleeType or not types.isFn(calleeType) then return false end
	local tree = ctx.tree
	local valueOf = function(c, idx) return infer.at(c, idx) end
	local shape = callShape(ctx, node, calleeType, valueOf)
	local generics = types.booleanMapOf(shape:generics())
	if not generics or not next(generics) then return false end
	local shift = receiverShift(ctx, node, shape)
	local argCount = tree:argCount(node)
	---@type { actual: lye.Type, name: string, kind: integer }[]
	local pending = {}
	---@type table<string, lye.Type>
	local bindings = {}
	local consts = types.booleanMapOf(shape:consts())
	for index = 1, argCount do
		local argIdx = tree:argAt(node, index)
		local wanted = shape:paramAt(index + shift)
		if not wanted and shape:isVariadic() and index + shift > shape:paramCount() then
			wanted = shape:variadic()
		end
		local actual = wanted and infer.at(ctx, argIdx) or nil
		if wanted and actual then
			local elementName
			if wanted:kind() == KIND.array then
				local element = wanted:element()
				local name = element:kind() == KIND.extern and element:name() or nil
				if name and generics[name] ~= nil then elementName = name end
			end
			if elementName then
				local kind = actual:kind()
				local indexed = kind == KIND.object and actual:indexed() or nil
				if kind == KIND.array then
					pending[#pending + 1] = { actual = actual, name = elementName, kind = 1 }
				elseif indexed ~= nil and (indexed.key == "integer" or indexed.key == "number") then
					pending[#pending + 1] = { actual = actual, name = elementName, kind = 2 }
				elseif indexed == nil and kind == KIND.object and actual:isInferred()
				and actual:fieldCount() == 0 then
					pending[#pending + 1] = { actual = actual, name = elementName, kind = 3 }
				end
			end
			infer.bindArgument(ctx, wanted, actual, argIdx, generics, consts, bindings)
		end
	end
	local changed = false
	for _, entry in ipairs(pending) do
		local held = bindings[entry.name]
		if held ~= nil and not types.isMutable(held)
		and held:kind() ~= KIND.unknown and held:kind() ~= KIND["nil"] then
			local value = types.widenLiteral(held)
			if entry.kind == 3 then
				entry.actual:setIndexed("integer", types.NUMBER, value)
				changed = true
			elseif entry.kind == 1 then
				local was = entry.actual:element()
				local combined = types.combine(was, value)
				if types.display(combined) ~= types.display(was) then
					entry.actual:setElement(combined)
					changed = true
				end
			else
				local indexed = entry.actual:indexed()
				if indexed ~= nil then
					local combined = types.combine(indexed.type, value)
					if types.display(combined) ~= types.display(indexed.type) then
						entry.actual:setIndexed(indexed.key, indexed.keyType, combined)
						changed = true
					end
				end
			end
		end
	end
	return changed
end

--- The argument a generic list call cannot take. `push(xs, "a")` for
--- `---@generic T ---@param list T[] ---@param value T` writes a string into a list of numbers, and
--- the parameter of type `T` is what the list's own element type says it must be. The list knows
--- the type; the variable is a reading of it, not a licence to widen the list.
---@param ctx lye.infer.Context
---@param node integer
---@return { arg: integer, wanted: lye.Type, actual: lye.Type }?
function infer.genericListMismatch(ctx, node)
	local calleeType = infer.calleeTypeOf(ctx, node)
	if not calleeType or not types.isFn(calleeType) then return nil end
	local tree = ctx.tree
	local valueOf = function(c, idx) return infer.at(c, idx) end
	local shape = callShape(ctx, node, calleeType, valueOf)
	local generics = types.booleanMapOf(shape:generics())
	if not generics or not next(generics) then return nil end
	local shift = receiverShift(ctx, node, shape)
	local argCount = tree:argCount(node)
	-- The element types the list arguments already name, by the variable they belong to.
	---@type table<string, lye.Type>
	local elements = {}
	for index = 1, argCount do
		local wanted = shape:paramAt(index + shift)
		local argIdx = tree:argAt(node, index)
		local actual = wanted and infer.at(ctx, argIdx) or nil
		if wanted and actual and wanted:kind() == KIND.array then
			local element = wanted:element()
			local name = element:kind() == KIND.extern and element:name() or nil
			if name and generics[name] ~= nil and elements[name] == nil then
				local held = listElementOf(actual)
				if held ~= nil then elements[name] = held end
			end
		end
	end
	for name, element in pairs(elements) do
		for index = 1, argCount do
			local wanted = shape:paramAt(index + shift)
			if wanted and wanted:kind() == KIND.extern and wanted:name() == name then
				local argIdx = tree:argAt(node, index)
				local actual = infer.at(ctx, argIdx)
				local kind = actual and actual:kind()
				if actual and not types.isMutable(actual)
				and kind ~= KIND.any and kind ~= KIND.unknown and kind ~= KIND["nil"]
				and not types.satisfies(actual, element) then
					return { arg = argIdx, wanted = element, actual = actual }
				end
			end
		end
	end
	return nil
end

--- The dotted name a node is written with, `string.byte` for a field of a prefix. The
--- definitions are keyed by the name a call spells, and a `.` call has no `callee` of its own.
---@param tree lye.Tree
---@param node integer
local function writtenCallName(tree, node)
	local callee = tree:callee(node)
	if callee then return callee end
	local target = tree:target(node)
	if not target then return nil end
	local base = writtenCallName(tree, target)
	local field = tree:field(node)
	if field then return base and (base .. "." .. field) or nil end
	return base
end

--- Whether a standard name is the standard library's at this offset, rather than a local the
--- file declares with the same name. A context built without the analyzer's scopes treats every
--- standard name as the builtin, which is what every earlier inference meant.
---@param ctx lye.infer.Context
---@param name string
---@param offset integer
local function builtinName(ctx, name, offset)
	return ctx.isBuiltin == nil or ctx.isBuiltin(name, offset) ~= false
end

--- What `assert(x)` hands back: `x` with nil and false removed, or nil when the node is not a
--- call to the builtin `assert`. A placeholder is handed back as it is: `assert` returns the very
--- value its argument holds, and narrowing a type nobody knows yet would settle the caller's copy
--- as unknown before refinement fills the placeholder in.
---@param ctx lye.infer.Context
---@param idx integer
---@return lye.Type?
function infer.assertResult(ctx, idx)
	local tree = ctx.tree
	if tree:kind(idx) ~= NODE_KIND.call or tree:calleeId(idx) ~= STR.assert then return nil end
	if tree:argCount(idx) < 1 or not builtinName(ctx, "assert", tree:start(idx)) then return nil end
	-- The first value of the argument, not its tuple: `assert(f())` hands back what `f` returned
	-- first, and the rest of `f`'s values were only arguments to `assert`.
	local held = infer.valuesAt(ctx, tree:argAt(idx, 1), 1)
	if held == nil or types.isMutable(held) then return held end
	local present = types.excludeType(held, types.NIL_TYPE)
	return (present and types.narrowTruthiness(present, true)) or present or held
end

--- The number an index expression spells, when it is written as one: `1` or `-1`.
---@param ctx lye.infer.Context
---@param node integer?
local function writtenIndex(ctx, node)
	if not node then return nil end
	local tree = ctx.tree
	local kind = tree:kind(node)
	if kind == NODE_KIND.number then
		local value = tree:value(node)
		if type(value) == "number" then return value end
	end
	if kind == NODE_KIND.unary and tree:opId(node) == STR["-"] then
		local operand = tree:operand(node)
		if operand and tree:kind(operand) == NODE_KIND.number then
			local value = tree:value(operand)
			if type(value) == "number" then return -value end
		end
	end
	return nil
end

--- How many values a list of expressions gives: every one but the last gives one, and the last
--- gives all of them when it is a call or `...`. Nil says the last one's arity is not known yet.
---@param ctx lye.infer.Context
---@param list integer[]?
local function listCount(ctx, list)
	if not list or #list == 0 then return 0 end
	local last = infer.valueCountOf(ctx, list[#list])
	if last == nil then return nil end
	return #list - 1 + last
end

--- Which expression a value list takes its `position`-th value from, and which value of that
--- expression it is. Only the last expression expands, which is Lua's rule for returns, table
--- constructors and arguments alike.
---@param ctx lye.infer.Context
---@param list integer[]?
---@param position integer
---@return integer? idx
---@return integer? at
local function listSource(ctx, list, position)
	if not list then return nil end
	for index, valueIdx in ipairs(list) do
		if index < #list then
			if position == index then return valueIdx, 1 end
		else
			return valueIdx, position - index + 1
		end
	end
end

--- How many values `select(index, ...)` gives, when the answer can be known.
---@param ctx lye.infer.Context
---@param node integer
local function selectCount(ctx, node)
	local tree = ctx.tree
	local argCount = tree:argCount(node)
	if argCount < 1 then return 0 end
	local first = tree:argAt(node, 1)
	if tree:kind(first) == NODE_KIND.string then return 1 end
	local index = writtenIndex(ctx, first)
	if index == nil then return nil end
	local list = {}
	for at = 2, argCount do list[#list + 1] = tree:argAt(node, at) end
	local total = listCount(ctx, list)
	if total == nil then return nil end
	if index >= 1 then
		if total == math.huge then return math.huge end
		return math.max(total - index + 1, 0)
	end
	if total == math.huge then return math.huge end
	return math.min(-index, total)
end

--- Which expression `select(index, ...)` takes its `position`-th result from.
---@param ctx lye.infer.Context
---@param node integer
---@param position integer
---@return integer? idx
---@return integer? at
---@return boolean? known false when the arguments' arity is not known yet
local function selectSource(ctx, node, position)
	local tree = ctx.tree
	local argCount = tree:argCount(node)
	if argCount < 1 then return nil, nil, true end
	local first = tree:argAt(node, 1)
	if tree:kind(first) == NODE_KIND.string then return nil, nil, true end
	local index = writtenIndex(ctx, first)
	if index == nil then return nil, nil, nil end
	local list = {}
	for at = 2, argCount do list[#list + 1] = tree:argAt(node, at) end
	local total = listCount(ctx, list)
	if total == nil then return nil, nil, false end
	local start
	if index >= 1 then
		start = index
	else
		-- A negative index counts from the end, which an open-ended argument does not have. Its
		-- own type is what any of the values is, so that is the answer.
		if total == math.huge then
			local last = list[#list]
			return last, position, true
		end
		start = total + index + 1
	end
	local at = start + position - 1
	if at < 1 then return nil, nil, true end
	if total ~= math.huge and at > total then return nil, nil, true end
	local idx, which = listSource(ctx, list, at)
	return idx, which, true
end

--- How many values an expression gives at the end of a value list, when that many can be known.
--- A parenthesised expression is cut down to one, `...` is open-ended, and a call gives what its
--- callee declares. Nil says the callee is not known well enough yet, and the caller keeps the
--- one value it already had.
---@param ctx lye.infer.Context
---@param idx integer?
---@return integer? count
function infer.valueCountOf(ctx, idx)
	if not idx then return nil end
	local tree = ctx.tree
	if tree:is(idx, NODE_FLAG.GROUPED) then return 1 end
	local kind = tree:kind(idx)
	if kind == NODE_KIND.literal then
		if tree:text(idx) == "..." then return math.huge end
		return 1
	end
	if kind ~= NODE_KIND.call then return 1 end
	local start = tree:start(idx)
	if tree:calleeId(idx) == STR.select and builtinName(ctx, "select", start) then
		return selectCount(ctx, idx)
	end
	local callValues = ctx.callValues[idx]
	if callValues then return #callValues end
	local called = writtenCallName(tree, idx)
	if called == "assert" and tree:argCount(idx) == 1
	and builtinName(ctx, "assert", start) then
		return infer.valueCountOf(ctx, tree:argAt(idx, 1))
	end
	local calleeType = infer.calleeTypeOf(ctx, idx)
	if calleeType and types.isFn(calleeType) then
		local overload = overloadOf(ctx, idx, calleeType, infer.at)
		if overload then
			if overload:isSpread() then return math.huge end
			local overloadValues = overload:valueCount()
			if overloadValues > 0 then return overloadValues end
		end
		if calleeType:isSpread() then return math.huge end
		local calleeValues = calleeType:valueCount()
		if calleeValues > 0 then return calleeValues end
		-- A function whose body has not been read yet returns a mutable unknown; its arity is not
		-- one value, it is an answer later rounds have.
		local returns = calleeType:returns()
		if types.isAnyFn(calleeType) or types.isMutable(returns)
		or (returns and returns:kind() == KIND.unknown) then
			return nil
		end
		return 1
	end
	return nil
end

--- Fold one element of a table literal into the element type read so far. A closure over the
--- running element type would make `of` a parent prototype, and LuaJIT emits `UCLO` before every
--- return of a parent — each of `of`'s returns then aborts the trace that inlines it.
---@param elementType lye.Type?
---@param held lye.Type?
local function combineElement(elementType, held)
	if held == nil then return elementType end
	-- An array's elements are values a name can be given later and rewritten, so a literal
	-- number is the family it belongs to, the way an unannotated local widens on a write.
	held = types.widenLiteral(held)
	if elementType ~= nil then return types.combine(elementType, held) end
	return held
end

--- Fold one element into the literals the constructor wrote, without widening them. The widened
--- element is what a write and `pairs` see; this answers the narrower question a declared element
--- union asks — `{ "dir", "file" }` is made of the two strings, not of `string`.
---@param elementType lye.Type?
---@param held lye.Type?
local function combineLiteralElement(elementType, held)
	if held == nil then return elementType end
	if elementType ~= nil then return types.combine(elementType, held) end
	return held
end

---@type fun(ctx: lye.infer.Context, idx: integer?): lye.Type
local of

---@param ctx lye.infer.Context
---@param idx integer?
local function computeOf(ctx, idx)
	if not idx then return types.mutable() end
	local cached = ctx.cache[idx]
	if cached then return cached end

	local tree = ctx.tree

	-- A cast written beside the expression stands for it: `f --[[@as Vec]].x` reads `f` as a Vec,
	-- which is the only way to say what a value is where nothing declares it.
	local casts = ctx.casts
	local cast = casts and casts[idx]
	if casts ~= nil and cast ~= nil then
		---@cast cast lye.Type|{ exclude: lye.Type }
		-- A positive cast is the type itself; a negative one is a record beside it, so reading
		-- `exclude` from a handle would find the metatype's `exclude` method.
		local exclude
		if not types.isType(cast) and type(cast) == "table" then exclude = cast.exclude end
		if types.isType(exclude) then
			-- `x ---@cast x -T` keeps what the expression already was, without T. Read by asking
			-- for the expression's own type with the cast set aside, which is why it is removed
			-- for the call and put back after: asking again would find the cast and not end.
			casts[idx] = nil
			local held = of(ctx, idx)
			casts[idx] = cast
			cast = types.excludeType(held, exclude) or held
		elseif types.isType(cast) and cast:kind() == KIND.intersection then
			-- `x ---@cast x x & Y` augments the expression: the intersection keeps the fields the
			-- value's own type learned by assignment, which the cast's class-name member does not
			-- carry. Read with the cast set aside, then intersected.
			casts[idx] = nil
			local held = of(ctx, idx)
			casts[idx] = cast
			if held ~= nil and held:kind() == KIND.class then
				-- The cast's class name resolves to the batch declaration; the value's class is
				-- the one the declaring file's analysis grew. The two are one class, so give the
				-- declaration the fields the value learned before intersecting.
				for index = 1, cast:memberCount() do
					local member = cast:memberAt(index)
					if member:kind() == KIND.class and member:name() == held:name() then
						for _, name, field in held:eachField() do
							---@cast field lye.Type
							---@type lye.Type?
							local existing = type(name) == "string" and member:field(name) or nil
							if type(name) == "string" and (existing == nil
							or ((types.isSettledUnknown(existing) or types.isMutable(existing))
								and not types.isSettledUnknown(field))) then
								member:setField(name, field)
							end
						end
					end
				end
			end
			if held ~= nil and held:kind() ~= KIND.unknown then
				cast = types.intersection({ held, cast })
			end
		end
		---@cast cast lye.Type
		return cache(ctx, idx, cast)
	end

	local result
	local kind = tree:kind(idx)

	if kind == NODE_KIND.number then
		-- A literal is the number it spells: `local n = 2149` is 2149, which fits `number`
		-- wherever a number is wanted and reads back as what was written.
		local value = tree:value(idx)
		if type(value) == "number" then
			result = types.numberValue(value, tree:text(idx))
		elseif value == nil then
			-- The lexer records no value for a suffixed literal precisely because it is not a
			-- Lua number; it is the cdata type the suffix makes.
			result = CDATA_LITERAL
		else
			result = types.NUMBER
		end
	elseif kind == NODE_KIND.string then
		-- A literal is the string it spells, the way a number literal is its number: `local s =
		-- "x"` is `"x"` until something writes another value, and `"w"` fits a union of the
		-- strings a parameter accepts. A table field written as one already reads the same way.
		local value = tree:value(idx)
		result = type(value) == "string" and types.stringValue(value) or types.STRING
	elseif kind == NODE_KIND.literal then
		-- A boolean literal is the value it spells, the way a number literal is its number: that is
		-- what a discriminant is compared against when a tagged union is built in code.
		-- `...` is emitted as a literal too, and reading it as a boolean made every vararg the
		-- value `false`: `{ ... }` held `false`, the second name of `for _, v in ipairs({ ... })`
		-- was declared `false`, and every use of it was reported as a value that was not one.
		local text = tree:text(idx)
		if text == "..." then
			result = (ctx.varargAt and ctx.varargAt[idx]) or types.ANY_TYPE
		else
			result = text == "nil" and types.NIL_TYPE or types.booleanValue(text == "true")
		end
	elseif kind == NODE_KIND.table then
		-- A literal can hold itself, directly or through a name, and the field being typed is then
		-- the literal being built. Nothing is known about it yet, which is what a mutable unknown
		-- says; without this the walk would not end.
		if ctx.building[idx] then return types.mutable() end
		ctx.building[idx] = true
		-- A literal keeps its shape: the elements give an element type, so `{ "x", "y" }` is a
		-- list of strings rather than a bare table, and naming any of them narrows from it. The
		-- last element is in a value list, so a call or `...` there gives every value it has:
		-- `{ two() }` holds what both results hold, not only the first.
		local elementCount = tree:elementCount(idx)
		local elementType
		local literalElementType
		---@type lye.Type[]
		local positions = {}
		for index = 1, elementCount do
			local elementIdx = tree:elementAt(idx, index)
			local held = of(ctx, elementIdx)
			if held ~= nil then positions[index] = held end
			if index == elementCount then
				local count = infer.valueCountOf(ctx, elementIdx)
				if count ~= nil and count > 1 then
					local last = count == math.huge and 1 or count
					for at = 1, last do
						local value = at == 1 and held or infer.valuesAt(ctx, elementIdx, at)
						elementType = combineElement(elementType, value)
						literalElementType = combineLiteralElement(literalElementType, value)
					end
				else
					elementType = combineElement(elementType, held)
					literalElementType = combineLiteralElement(literalElementType, held)
				end
			else
				elementType = combineElement(elementType, held)
				literalElementType = combineLiteralElement(literalElementType, held)
			end
		end

		-- A computed key writes the literal's index signature, which the name map does not hold:
		-- `{ [KIND.union] = { SLOT.members }, ... }` is a map keyed by those expressions. Its key
		-- type is the union of the key expressions' types and its value type the union of the
		-- values, so `pairs` reads one of each and a numeric key lets `#`/`ipairs` see the list.
		local indexKey, indexValue, literalIndexValue, computedKeyType
		if elementType ~= nil then indexKey, indexValue = "integer", elementType end
		for fieldIndex = 1, tree:fieldCount(idx) do
			if tree:fieldKind(idx, fieldIndex) == "key" then
				local keyIdx = tree:fieldKey(idx, fieldIndex)
				local valueIdx = tree:fieldValue(idx, fieldIndex)
				-- A string literal key is a named field the map already holds.
				if keyIdx ~= nil and valueIdx ~= nil and tree:kind(keyIdx) ~= NODE_KIND.string then
					local keyType = of(ctx, keyIdx)
					local held = of(ctx, valueIdx)
					if keyType ~= nil and held ~= nil then
						local numeric = types.satisfies(keyType, types.NUMBER)
						local textual = types.satisfies(keyType, types.STRING)
						local word = numeric and not textual and "integer"
							or (textual and not numeric and "string") or "any"
						-- A literal mixing a number key and a string key is keyed by either.
						indexKey = indexKey == nil and word or (indexKey == word and word or "any")
						local valueType = types.widenLiteral(held)
						indexValue = indexValue and types.combine(indexValue, valueType) or valueType
						-- The literal the key wrote is kept beside the widened signature, the way a
						-- named field's is: the map is fixed to what was written until something
						-- non-literal is stored.
						literalIndexValue = literalIndexValue and types.combine(literalIndexValue, held) or held
						computedKeyType = computedKeyType and types.combine(computedKeyType, keyType)
							or keyType
					end
				end
			end
		end
		local indexKeyType
		if computedKeyType ~= nil then
			indexKeyType = elementType ~= nil and types.combine(types.NUMBER, computedKeyType)
				or computedKeyType
		end
		local indexed = indexKey and { key = indexKey, keyType = indexKeyType, type = indexValue } or nil

		local mapCount = tree:mapCount(idx)
		if mapCount < 0 then
			-- `{}` has no shape *yet*, and the shape it grows belongs to this literal alone: a
			-- module is written `local M = {}` and given its fields below, so the type cannot be
			-- the shared `table` every other literal would then be given fields on.
			if computedKeyType ~= nil then
				-- The literal's keys are computed, so the map is its whole shape: there is no
				-- name map to read, and the index signature is what a read, `#` and `pairs` answer.
				result = types.object({}, indexed)
				result:setFlag(FLAG.INFERRED, true)
			elseif elementType ~= nil then
				---@cast elementType lye.Type
				result = types.array(elementType)
				-- The solver read this list from a constructor, so a write through any reference to
				-- it may grow its element type; an annotation's list is a promise and untouched.
				result:setFlag(FLAG.INFERRED, true)
				-- A tuple written as a bare list keeps what each position holds: `{ "a", pageA }`
				-- is not a list of `"a"|fn` at every index when the index was written down.
				if #positions > 0 then
					local varied = false
					for index = 1, #positions do
						if types.display(positions[index]) ~= types.display(elementType) then
							varied = true
							break
						end
					end
					if varied then result:setPositions(positions) end
				end
			else
				result = types.object({})
				-- The shape is the solver's reading of a constructor, not a declaration: an empty
				-- literal is a container whose fields a program adds, and a union member holding
				-- it differs from a declared shape.
				result:setFlag(FLAG.INFERRED, true)
			end
		else
			---@type table<string, lye.Type>
			local fields = {}
			local literals
			for mapIndex = 1, mapCount do
				-- The value itself when the parser kept its node, so a field holding a name or a
				-- nested table is that type rather than the kind of thing it looked like.
				local name = tree:mapName(idx, mapIndex)
				local valueIdx = tree:mapValue(idx, mapIndex)
				if name ~= nil and valueIdx ~= nil then
					local held = of(ctx, valueIdx)
					-- A field of an inferred shape is a mutable location, so the literal a
					-- constructor spells is the family it belongs to: `{ n = 0 }` is `{ n: number }`.
					-- A value read from a name is not a fresh literal and keeps its type: a loop
					-- name over `{ "a", "b" }` is still `"a" | "b"` when written into a field.
					local valueKind = tree:kind(valueIdx)
					local fresh = valueKind ~= NODE_KIND.index and valueKind ~= NODE_KIND.call
						and not (valueKind == NODE_KIND.prefix and tree:calleeId(valueIdx) ~= 0
							and tree:group(valueIdx) == nil)
					---@type lye.Type
					local fieldType = held
					if fresh then
						fieldType = types.widenLiteral(held)
						if fieldType ~= held then
							literals = literals or {}
							-- The literal is what the constructor wrote, and a check against a
							-- declared literal union may read it: a call with `{ kind = "home" }`
							-- is that value, even though the field widens for later writes.
							literals[name] = held
						end
					end
					fields[name] = fieldType
				elseif name ~= nil then
					---@cast mapIndex integer
					fields[name] = literalType(tree:mapKind(idx, mapIndex))
				end
			end
			result = types.object(fields, computedKeyType ~= nil and indexed
				or (elementType and { key = "integer", type = elementType } or nil))
			result:setLiteralFields(literals)
			-- A list written as a tuple — `{ "a", pageA, 1 }` — is not one thing at every position.
			-- The array it is typed as keeps its element type for writes and `pairs`; the positions
			-- beside it are what a written index reads.
			if elementType ~= nil and #positions > 0 then
				local varied = false
				for index = 1, #positions do
					if types.display(positions[index]) ~= types.display(elementType) then
						varied = true
						break
					end
				end
				if varied then result:setPositions(positions) end
			end
			-- The solver read this shape from a constructor. A declared or annotated shape is a
			-- promise about every field; this one is a reading of one object a program built, so a
			-- union of them can hold a field only some carry and still be a valid object.
			result:setFlag(FLAG.INFERRED, true)
		end
		-- What the constructor wrote at its index signature, before the widening above: a declared
		-- element union is compared with these values rather than with the family they widen to.
		local literalIndexed = literalElementType
		if literalIndexValue ~= nil then
			literalIndexed = literalIndexed and types.combine(literalIndexed, literalIndexValue)
				or literalIndexValue
		end
		if literalIndexed ~= nil then result:setLiteralIndexed(literalIndexed) end
		ctx.building[idx] = nil
	elseif kind == NODE_KIND["function"] then
		-- One callable per function node: its return type is filled in from its own body, so it
		-- cannot be the shared one every literal starts as.
		result = ctx.fnTypes[idx]
		if not result then
			result = types.fn({}, types.ANY_TYPE, true)
			ctx.fnTypes[idx] = result
		end
	elseif kind == NODE_KIND.prefix then
		-- A prefix is either a grouped expression, which keeps the inner type, or a bare
		-- name that never received a suffix.
		local group = tree:group(idx)
		local callee = tree:callee(idx)
		if group then
			result = of(ctx, group)
		elseif callee then
			result = ctx.typeOfName(callee, tree:start(idx))
		else
			result = types.mutable()
		end
	elseif kind == NODE_KIND.binary then
		-- `jit.os == "Windows" and x` with the comparison settled is `x` or the comparison itself,
		-- and the arm it does not run is no part of the program. The type is that arm's.
		local folded = ctx.foldedArm and ctx.foldedArm(idx)
		if folded then
			result = of(ctx, folded)
			infer.noteFold(ctx, result)
		else
			result = types.binaryResult(tree:op(idx) or "", of(ctx, tree:left(idx)), of(ctx, tree:right(idx)))
		end
	elseif kind == NODE_KIND.unary then
		result = types.unaryResult(tree:op(idx) or "not", of(ctx, tree:operand(idx)))
	elseif kind == NODE_KIND.ternary then
		-- A `?:` a platform comparison decides has one arm for this target, and its type is that
		-- arm's: combining the other would add a value nothing can produce.
		local folded = ctx.foldedArm and ctx.foldedArm(idx)
		if folded then
			result = of(ctx, folded)
			infer.noteFold(ctx, result)
		else
			result = types.combine(of(ctx, tree:right(idx)), of(ctx, tree:alternative(idx)))
		end
	elseif kind == NODE_KIND.index then
		-- A field read goes through the analyzer when it has a hook: a condition on `config.name`
		-- narrows it for what follows, until something could have changed it.
		local target = tree:target(idx)
		local base = of(ctx, target)
		local dynamic = tree:is(idx, NODE_FLAG.DYNAMIC)
		local start = tree:start(idx)
		local field = tree:field(idx)
		-- A key written as a string literal names a field: `m["x"]` is `m.x`, and the named field
		-- has to be read before the integer signature a list literal also carries — otherwise a
		-- table holding both reads "x" as an element.
		if field == nil and dynamic then
			local key = tree:key(idx)
			if key and tree:kind(key) == NODE_KIND.string then
				local value = tree:value(key)
				if type(value) == "string" then field = value end
			end
		end
		-- Reading a field of a value nothing is known about yet is not an answer: `local a, b = f()`
		-- with `f` still unsettled made `a[1]` a string, and refinement never revisited it because
		-- a string is settled. A placeholder is worked out again once the value it reads has
		-- settled. A narrowed unknown is still `unknown`, so the read below already answers with
		-- a placeholder and the field is not claimed for a value nothing is known about.
		if types.isMutable(base) then
			return cache(ctx, idx, memberPlaceholder(ctx, base, field))
		end
		-- A literal-keyed read is a field read of a name: a condition on `u["finish"]` narrows
		-- `u.finish` and the writes to it, exactly as the dot form does. The name is the whole
		-- written chain, so `a.b.c` reads `c` from the type of `a.b` and the condition that
		-- mentioned the path still applies.
		local baseName = (not dynamic or field ~= nil) and target and names.writtenNameOf(tree, target) or nil
		---@cast field string
		result = not dynamic and stringFieldOf(ctx, base, field, start)
		or ctx.typeOfField and ctx.typeOfField(base, baseName, field, start)
		or types.indexResult(base, field)
		-- A read of a member of a value that is not known yet is a promise, not an answer; every
		-- such read of the same member settles to the same type when the value settles, so they
		-- share one row. A narrowed read keeps its own: what the condition ruled out belongs to
		-- that read alone.
		if field ~= nil and base:kind() == KIND.unknown and types.isMutable(result)
		and not types.isNarrowed(result) then
			result = memberPlaceholder(ctx, base, field)
		end
		-- A constructor's table literal gives the instance fields that a method reads through
		-- `self`; the literal may be typed before those writes are learned, so a read of a field
		-- the shape does not have yet is a placeholder rather than a settled nil, and the refine
		-- pass reads it again once the writes have landed. Only `self` reads: a missing field of
		-- any other value is the nil it reads at runtime.
		if field ~= nil and result:kind() == KIND["nil"] and baseName == "self"
			and types.isInferredShape(base) then
			result = memberPlaceholder(ctx, base, field)
		end
		-- Reading a method off the value it belongs to hands back the function Lua stores: nothing
		-- binds its receiver there, so the value keeps it as the first parameter. Only a `:` call
		-- fills that parameter itself, and a `:` call's callee is read through the target.
		if field ~= nil then result = types.withReceiver(base, result) end
		-- A `?.` read of a value that may be nil is that value's field or nil: it does not fail,
		-- so the result is optional the way the access is.
		-- A guarded chain — `s?.:lower():find(…)` — gives nothing when the value it starts from is
		-- absent, and every later access in it runs only when its receiver is there.
		if tree:inSafeChain(idx) then result = types.union({ result, types.NIL_TYPE }) end
	elseif kind == NODE_KIND.call then
		-- `require("a.b")` is the module that file returns: asking the caller for it is what turns a
		-- path into a type, and the caller is whoever can read the file.
		-- A C type named by a string is known before the program runs: `ffi.new("Vec")` is a Vec
		-- whose members came from the `ffi.cdef` in the same file, so the constructor is typed
		-- rather than a bare cdata.
		local calleeId = tree:calleeId(idx)
		local start = tree:start(idx)
		local argCount = tree:argCount(idx)
		if ctx.ctypes then
			local held = ctx.ctypes(idx)
			if held then
				-- A call whose result the analyzer worked out is also what a reader asks for at
				-- this node: `ffi.new("Vec").x` is read through the call, not through a variable.
				ctx.callTypes[idx] = held
				return cache(ctx, idx, held)
			end
		end
		if ctx.overloadResult then
			local held = ctx.overloadResult(idx, 1)
			if held then
				ctx.callTypes[idx] = held
				return cache(ctx, idx, held)
			end
		end
		-- `assert(x)` hands back `x`, and by returning it has said that `x` was neither nil nor
		-- false: `local found = assert(source:find(...))` is how Lua writes "this is there", so
		-- reading the call as an optional `number` made the next line a mistake the `assert` had
		-- already ruled out. The call raises when the value was absent, so nil and false are
		-- removed and what is left is the truthy set the argument was.
		local asserted = infer.assertResult(ctx, idx)
		if asserted ~= nil then
			ctx.callTypes[idx] = asserted
			return cache(ctx, idx, asserted)
		end
		if calleeId == STR.require and ctx.modules and argCount >= 1 then
			local argument = tree:argAt(idx, 1)
			if tree:kind(argument) == NODE_KIND.string then
				local name = tree:value(argument)
				if type(name) == "string" then
					local held = ctx.modules(name, start)
					if held then
						-- A completion or hover after `require("ffi")` asks the call node what it is,
						-- and `callTypes` is how the analyzer publishes that.
						ctx.callTypes[idx] = held
						return cache(ctx, idx, held)
					end
				end
			end
		end

		-- `select("#", ...)` is how many values the rest of the call gave, and `select(n, ...)`
		-- is the nth of them: the language's own way of working with a tuple, which the type of
		-- `...` otherwise cannot express.
		if calleeId == STR.select and builtinName(ctx, "select", start) and argCount >= 1 then
			local first = tree:argAt(idx, 1)
			if tree:kind(first) == NODE_KIND.string and tree:value(first) == "#" then
				result = types.NUMBER
				return cache(ctx, idx, result)
			end
			local index = writtenIndex(ctx, first)
			if index ~= nil then
				local source, at, known = selectSource(ctx, idx, 1)
				if source ~= nil and at ~= nil then
					result = at > 1 and infer.valuesAt(ctx, source, at) or of(ctx, source)
				elseif known == false then
					-- The arguments' last value is a call whose arity is not known yet. Answering
					-- nil would make `local second = select(2, two())` a nil for good, so the
					-- round that reads it again is the one that gets the value.
					return types.UNKNOWN_TYPE
				else
					result = types.NIL_TYPE
				end
				ctx.callTypes[idx] = result
				return cache(ctx, idx, result)
			end
			-- A computed index selects any of the values, so the second argument's own type is the
			-- honest answer; `select(i, ...)` in a generic loop reads the varargs' annotation.
			if argCount >= 2 then
				result = of(ctx, tree:argAt(idx, 2))
				return cache(ctx, idx, result)
			end
		end

		-- `pcall` and `xpcall` hand back the function's own results when it succeeds, after the
		-- status. The definitions can only write `any` for the rest, and a caller then cannot use
		-- what it just called. Reading the callable's results here is what makes the common
		-- `local ok, value = pcall(decode, text)` usable.
		if (calleeId == STR.pcall or calleeId == STR.xpcall) and argCount >= 1 then
			local called = of(ctx, tree:argAt(idx, 1))
			if types.isFn(called) then
				-- The results after the status are read by `valuesAt` when they are wanted: the
				-- function's body may be typed after this call, and caching the answer here froze
				-- `local ok, value = pcall(f)` as an unknown value.
				result = types.BOOLEAN
				return cache(ctx, idx, result)
			end
		end

		-- A pattern call is typed from the pattern written at the call site: `s:match("(%d+)")`
		-- is a string, not the `any ...` the definitions can only write for a capture. The
		-- pattern module already knows the values; reading it here keeps a name bound to the
		-- call from staying `any` through every later use.
		if argCount >= 0 then
			local target = tree:target(idx)
			local field = tree:field(idx)
			if not field and target then field = tree:field(target) end
			local subject = field and field:match("([%w_]+)$")
			local atIndex = tree:is(idx, NODE_FLAG.METHOD) and 1 or 2
			local at = subject and pattern.CALLS[subject] and atIndex <= argCount
				and tree:argAt(idx, atIndex) or nil
			if subject and at then
				local literal = tree:kind(at) == NODE_KIND.string and tree:value(at) or nil
				if type(literal) == "string" then
					local values = pattern.values(subject, literal)
					if values then
						ctx.callValues[idx] = values
						ctx.callTypes[idx] = values[1]
						return cache(ctx, idx, values[1])
					end
				end
			end
		end

		-- A call yields what its callee returns, whether that came from an annotation or from the
		-- callee's own body. While that is still unknown the answer is a mutable unknown, so the
		-- refinement pass can fill it in rather than this being cached as settled.
		-- A result the generic pass worked out from the arguments beats anything inferred by name.
		local bound = ctx.callTypes[idx]
		local calleeType = not bound and infer.calleeTypeOf(ctx, idx)
		local overload = calleeType and overloadOf(ctx, idx, calleeType, of)
		if bound then
			result = bound
		elseif overload then
			-- The shape this call fits says what it gives back; the primary signature may only be
			-- able to say `any` because the arguments decide.
			result = overload:returns() or types.ANY_TYPE
			local bindings = overloadBindings(ctx, idx, overload, of)
			if next(bindings) then result = types.substitute(result, bindings) end
			ctx.callTypes[idx] = result
		elseif calleeType and calleeType:kind() == KIND.any then
			-- TypeScript's rule: calling a value of `any` gives `any` for the result, not a
			-- settled `unknown` that reports a use of a library whose annotation said nothing.
			result = types.ANY_TYPE
		elseif calleeType and types.isAnyFn(calleeType) then
			-- A callable that says nothing about itself — a bare `function`, or one whose own type
			-- has not been worked out yet — returns nothing this round can name. A mutable unknown
			-- says exactly that, and the second round replaces it once the callee is known.
			result = types.mutable()
		elseif calleeType and types.isFn(calleeType) then
			-- A signature with parameters of its own — `fn<T>(x: T) -> T` — binds them from the
			-- arguments of this call, so a string gives a string and a number a number.
			local generics = types.booleanMapOf(calleeType:generics())
			if generics and next(generics) then
				result = infer.boundReturn(ctx, idx, calleeType)
			else
				result = calleeType:returns()
			end
		else
			local callee = tree:callee(idx) or ""
			local known = ctx.returns[callee]
			if ctx.shadow ~= nil then ctx.shadow:readReturn(callee, known) end
			result = known or types.mutable()
		end
		-- A guarded call — `f?.()`, `obj?.:method()` — gives nothing when the value is absent.
		-- A guarded chain — `s?.:lower():find(…)` — gives nothing when the value it starts from is
		-- absent, and every later access in it runs only when its receiver is there.
		if tree:inSafeChain(idx) then result = types.union({ result, types.NIL_TYPE }) end
	else
		result = types.mutable()
	end

	return cache(ctx, idx, result)
end

--- `of` with dependency recording. A cached answer is an input to whoever asks for it; a computed
--- one is its own record when refinement may revisit it, and an input to its parent either way.
--- Recording off (`LYE_DEPS=0`) takes the plain path.
---@param ctx lye.infer.Context
---@param idx integer?
---@return lye.Type
function of(ctx, idx)
	if not idx then return types.mutable() end
	local session = ctx.shadow
	if session == nil then return computeOf(ctx, idx) end
	local cached = ctx.cache[idx]
	if cached then
		session:readCache(idx, cached)
		return cached
	end
	session:enter(idx)
	local value = computeOf(ctx, idx)
	session:leave(ctx, idx, value)
	return value
end

---@param tree lye.Tree
---@param typeOfName fun(name: string, offset: integer): lye.Type
---@param returns table<string, lye.Type>?
---@param typeOfField fun(base: lye.Type, baseName: string?, field: string, offset: integer): lye.Type?
---@param modules (fun(name: string, at: integer?): lye.Type?)?
---@param ctypes fun(node: integer): lye.Type?
---@return lye.infer.Context
function infer.context(tree, typeOfName, returns, typeOfField, modules, ctypes)
	return {
		tree = tree, typeOfName = typeOfName, returns = returns or {}, typeOfField = typeOfField,
		cache = {}, mutables = {}, narrowed = {}, fnTypes = {},
		callTypes = {},
		callValues = {},
		varargAt = {},
		building = {},
		modules = modules,
		ctypes = ctypes,
		shadow = nil,
	}
end

--- The callback an analysis hands inference for `require`: a module the platform comparison at
--- `at` proves cannot run answers nothing, and an answer is remembered in the caller's maps.
--- Built where inference lives so the parameters carry the same types as `lye.infer.Context.modules`.
---@param mods fun(name: string, at: integer?): lye.Type? what the caller answers for a module
---@param state lye.platform.State the target the comparisons are read against
---@param required table<string, boolean> the names handed to the callback, filled in place
---@param moduleTypes table<string, lye.Type> the answers, filled in place
---@return fun(name: string, at: integer?): lye.Type?
function infer.moduleLookupOf(mods, state, required, moduleTypes)
	---@param name string
	---@param at integer?
	---@return lye.Type?
	local function lookup(name, at)
		if at and state:covers(at) then return nil end
		required[name] = true
		local held = mods(name)
		if held ~= nil then moduleTypes[name] = held end
		return held
	end
	return lookup
end

--- The module a `pcall(require, "name")` call guards, as the value its second result holds. It is
--- always `unknown`: the caller asked for the failure to be caught, so the import is optional and
--- nothing may be read from it without narrowing, and this analysis never loads the module — not
--- even when it exists, because a guarded import says the module may not be installed. A shape
--- that is not this one answers nil, leaving the call to the ordinary `pcall` rules.
---@param ctx lye.infer.Context
---@param node integer
---@return lye.Type? value
function infer.guardedRequireValue(ctx, node)
	local tree = ctx.tree
	local calleeId = tree:calleeId(node)
	if calleeId ~= STR.pcall and calleeId ~= STR.xpcall then return nil end
	local argCount = tree:argCount(node)
	if argCount < 2 then return nil end
	local first = tree:argAt(node, 1)
	if not first or tree:kind(first) ~= NODE_KIND.prefix or tree:calleeId(first) ~= STR.require then
		return nil
	end
	-- `xpcall(require, handler, "name")` puts the handler before the module name, so the first
	-- string argument after the callable is the name. The name is read to know the shape, not to
	-- resolve it: `ctx.modules` is never asked, so the module adds no dependency edge.
	for index = 2, argCount do
		local argument = tree:argAt(node, index)
		if tree:kind(argument) == NODE_KIND.string then
			return types.UNKNOWN_TYPE
		end
	end
	return nil
end

--- The result a call's arguments bind a generic callable to. A variable nothing bounds is the
--- unknown TypeScript makes it: leaving the name itself in the answer leaked a bare `T` into every
--- caller of `array()` — a type that fits nothing and appears nowhere in the source.
---@param ctx lye.infer.Context
---@param node integer
---@param callee lye.Type
---@return lye.Type
function infer.boundReturn(ctx, node, callee)
	local returned = callee:returns()
	local generics = types.booleanMapOf(callee:generics())
	if not generics or not next(generics) then return returned end
	local tree = ctx.tree
	---@type table<string, lye.Type>
	local bindings = {}
	local argCount = tree:argCount(node)
	-- A method's own parameters leave the receiver out; a plain library function written
	-- `gsub(s, pattern, …)` keeps it in first. The call's syntax and the shape's markers decide.
	local shift = receiverShift(ctx, node, callee)
	for index = 1, argCount do
		local argIdx = tree:argAt(node, index)
		local wanted = callee:paramAt(index + shift)
		local actual = wanted and infer.at(ctx, argIdx) or nil
		if wanted and actual then
			infer.bindArgument(ctx, wanted, actual, argIdx, generics,
				types.booleanMapOf(callee:consts()), bindings)
		end
	end
	for name in pairs(generics) do
		if bindings[name] == nil then bindings[name] = types.UNKNOWN_TYPE end
	end
	return types.substitute(returned, bindings)
end

--- The type of the expression at an arena index.
---@param ctx lye.infer.Context
---@param idx integer?
---@return lye.Type
function infer.at(ctx, idx)
	return of(ctx, idx)
end

--- The values an expression gives where several are wanted. Lua asks this of the last expression
--- of an assignment and of every expression of a `return`: `local a, b = f()` takes both from `f`,
--- and a literal gives its one value and nothing after it. A call whose values are not known answers
--- `unknown` rather than nil, so a callee that returns several values for a reason this round has
--- not worked out yet is not reported as returning nothing.
---@param ctx lye.infer.Context
---@param idx integer?
---@param position integer which value is wanted, 1 for the first
---@return lye.Type
function infer.valuesAt(ctx, idx, position)
	if position <= 1 then return of(ctx, idx) end
	if not idx then return types.NIL_TYPE end
	local tree = ctx.tree
	-- Parentheses cut a value list down to one value: `local a, b = (f())` gives b nothing.
	if tree:is(idx, NODE_FLAG.GROUPED) then return types.NIL_TYPE end
	local kind = tree:kind(idx)
	-- `...` stands for however many values the caller passed, so every position is the vararg
	-- type; `{ ... }` and `return ...` read it once per value they are asked for.
	if kind == NODE_KIND.literal and tree:text(idx) == "..." then return of(ctx, idx) end
	if kind ~= NODE_KIND.call then return types.NIL_TYPE end
	local start = tree:start(idx)
	local calleeId = tree:calleeId(idx)
	local argCount = tree:argCount(idx)
	-- `select(n, ...)` returns every value from the nth on, so its own results are the argument
	-- list's values at the positions after n.
	if calleeId == STR.select and builtinName(ctx, "select", start) and argCount >= 0 then
		if argCount >= 1 and tree:kind(tree:argAt(idx, 1)) == NODE_KIND.string then
			return types.NIL_TYPE
		end
		local source, at, known = selectSource(ctx, idx, position)
		if source ~= nil and at ~= nil then
			return at > 1 and infer.valuesAt(ctx, source, at) or of(ctx, source)
		end
		return known == false and types.UNKNOWN_TYPE or types.NIL_TYPE
	end
	-- The name a definition is reached by: a plain call writes it as its callee, a dotted one
	-- (`string.byte`) as the field of the prefix it targets.
	local called = writtenCallName(tree, idx)
	-- `assert(f())` is `f()` with its nil removed: the engine hands every value through, so the
	-- second and later results are the first argument's own second and later results.
	if called == "assert" and argCount == 1
	and builtinName(ctx, "assert", start) then
		return infer.valuesAt(ctx, tree:argAt(idx, 1), position)
	end
	-- What this very call gives back, when the analyzer worked it out from something the signature
	-- cannot know — a pattern written at the call site, most of all.
	local callValues = ctx.callValues[idx]
	if callValues then return callValues[position] or types.NIL_TYPE end
	-- A definition written `---@return T ...` gives every value after the first that T, so
	-- `local a, b, c = string.byte(data, 1, 3)` types all three as the integer they are.
	if called and ctx.returnsSpread and ctx.returnsSpread[called] then
		local known = ctx.returns[called]
		if ctx.shadow ~= nil then ctx.shadow:readReturn(called, known) end
		return known or types.mutable()
	end
	-- `pcall` and `xpcall` give the status and then what the function gave. The callable's own
	-- result is read here rather than only where the call was typed: the literal's body may have
	-- been typed after that.
	if (calleeId == STR.pcall or calleeId == STR.xpcall) and position > 1 and argCount >= 1 then
		local guarded = infer.guardedRequireValue(ctx, idx)
		if guarded ~= nil then
			if position == 2 then return guarded end
			return nil
		end
		-- `pcall(require, "module")` gives that module's value as its second result when the
		-- guarded shape above did not answer: the call the status guards is the require itself,
		-- not a function value.
		local firstArg = tree:argAt(idx, 1)
		if position == 2 and tree:kind(firstArg) == NODE_KIND.call then
			local targetName = writtenCallName(tree, firstArg)
			if targetName == "require" then return of(ctx, firstArg) end
		end
		local called = of(ctx, firstArg)
		if called and called:kind() == KIND.union then
			for index = 1, called:memberCount() do
				local member = called:memberAt(index)
				if types.isFn(member) then called = member break end
			end
		end
		if types.isFn(called) then
			local valueCount = called:valueCount()
			local value
			if valueCount > 0 then
				if position - 1 <= valueCount then value = called:valueAt(position - 1) end
			elseif position - 1 == 1 then
				value = called:returns()
			end
			if not value and called:isSpread() then value = called:returns() end
			if value then
				-- A function that gives nothing back still gives the error object when the call
				-- fails, so the value after the status is never `void`: it is the error, which
				-- can be anything the program raised.
				if value:kind() == KIND.void then return types.ANY_TYPE end
				-- The call `pcall` forwards its arguments to: `pcall(id, 1)` called `id` with `1`,
				-- so the variable `id` declares is bound by that argument. Without this the
				-- answer was the bare `T` the signature was written with.
				local calledGenerics = called:generics()
				if calledGenerics and next(calledGenerics) then
					local bindings = {}
					for index = 1, called:paramCount() do
						local at = index + 1
						if at <= argCount then
							local argIdx = tree:argAt(idx, at)
							infer.bindArgument(ctx, called:paramAt(index), of(ctx, argIdx), argIdx,
								calledGenerics, called:consts(), bindings)
						end
					end
					for name in pairs(calledGenerics) do
						---@cast name string
						-- Nothing was handed the name, and one left unbound would leak the
						-- variable itself out of the call: a value nothing is known about says
						-- the same on the caller's side without claiming anything.
						if bindings[name] == nil then bindings[name] = types.ANY_TYPE end
					end
					value = types.substitute(value, bindings)
				end
				return value
			end
		end
	end
	-- A pattern written at the call is read here rather than left to a later pass: a name is typed
	-- the first time round, and a value that only arrives in the second never reaches it.
	if argCount >= 0 then
		-- The field a dotted call is written with is on the node it targets — `string.find(s, p)`
		-- is an index of `string` — and only a method call carries it itself.
		local target = tree:target(idx)
		local field = tree:field(idx)
		if not field and target then field = tree:field(target) end
		local subject = field and field:match("([%w_]+)$")
		local atIndex = tree:is(idx, NODE_FLAG.METHOD) and 1 or 2
		local at = subject and pattern.CALLS[subject] and atIndex <= argCount
			and tree:argAt(idx, atIndex) or nil
		if subject and at then
			local literal = tree:kind(at) == NODE_KIND.string and tree:value(at) or nil
			if type(literal) == "string" then
				local values = pattern.values(subject, literal)
				if values and values[position] then return values[position] end
			end
		end
	end
	local calleeType = infer.calleeTypeOf(ctx, idx)
	-- Every result of calling `any` is `any`, the later ones included: a wrapper declared
	-- `---@return any` must not make `local ok, err = pkg:run()` bind `err` as `unknown`.
	if calleeType and calleeType:kind() == KIND.any then return types.ANY_TYPE end
	if calleeType and types.isFn(calleeType) then
		-- The chosen overload's own result list comes first: `pcall(f)`'s success shape is
		-- `boolean, T`, and T belongs to that shape rather than to the primary signature.
		local overload = overloadOf(ctx, idx, calleeType, of)
		local overloadCount = overload and overload:valueCount() or 0
		if overload and overloadCount > 0 then
			local value = overload:valueAt(position)
			or (overload:isSpread() and overload:valueAt(overloadCount))
			if value then
				local bindings = overloadBindings(ctx, idx, overload, of)
				if next(bindings) then value = types.substitute(value, bindings) end
				-- The success shape of `pcall` is the called function's result; one that returns
				-- nothing leaves only the error object, so the slot is not `void`.
				if value:kind() == KIND.void
				and (calleeId == STR.pcall or calleeId == STR.xpcall) then
					return types.ANY_TYPE
				end
				return value
			end
		end
		-- Several values written down: `---@return A, B` gives A first and B second, and a body
		-- that returns two values is read the same way. A name of the signature's own binds from
		-- this call, so the second value is as substituted as the first.
		local valueCount = calleeType:valueCount()
		if valueCount > 0 then
			-- A spread gives every value after the last one it names, so a position past the list
			-- still has the type of that last value rather than nil.
			local value = calleeType:valueAt(position)
			or (calleeType:isSpread() and calleeType:valueAt(valueCount))
			if not value then return types.NIL_TYPE end
			local generics = types.booleanMapOf(calleeType:generics())
			if generics and next(generics) then
				local bindings = {}
				for index = 1, argCount do
					local argIdx = tree:argAt(idx, index)
					local wanted = calleeType:paramAt(index)
					local actual = of(ctx, argIdx)
					if wanted and actual then
						infer.bindArgument(ctx, wanted, actual, argIdx, generics,
						types.booleanMapOf(calleeType:consts()), bindings)
					end
				end
				return types.substitute(value, bindings)
			end
			return value
		end
		-- `---@return T...` gives every value after the ones it names, so there is no end to reach:
		-- what the call itself was bound to is what the second name is too.
		if calleeType:isSpread() then return ctx.callTypes[idx] or of(ctx, idx) end
	end
	return types.UNKNOWN_TYPE
end

--- The type a call's callee holds. A plain call names one; a method call names none, and calls
--- the field its target carries, which is where the signature is.
---@param ctx lye.infer.Context
---@param node integer
---@return lye.Type?
function infer.calleeTypeOf(ctx, node)
	-- What is being called: an index node for `math.floor(...)`, the object for a method call, and
	-- the name itself for a plain call. The target is asked first because `math.floor(...)` has a
	-- callee of `math`, which is the class and not the function.
	local tree = ctx.tree
	local target = tree:target(node)
	if target then
		local targetType = of(ctx, target)
		-- Calling a field of `any` — `pkg:run()` or `pkg.run()` — is untyped in every respect:
		-- the read and the call are one operation, and what comes back is `any` rather than a
		-- settled `unknown` that would report a use of a library the annotation said nothing about.
		if targetType and targetType:kind() == KIND.any then return types.ANY_TYPE end
		local field = tree:field(node)
		if field then
			local held = stringFieldOf(ctx, targetType, field, tree:start(node))
			or types.indexResult(targetType, field)
			-- A `:` call fills the receiver from its target, so it reads the method as stored. A
			-- `.` call writes every argument itself, the receiver first, so the value it calls
			-- keeps that parameter.
			if tree:is(node, NODE_FLAG.METHOD) then return held end
			return types.withReceiver(targetType, held)
		end
		if types.isFn(targetType) then return targetType end
		-- A table with a `__call` metamethod can be called: Lua runs the metamethod, with the
		-- table itself as its first argument.
		local callable = types.metamethod(targetType, "__call")
		if callable then return callable end
	end
	local callee = tree:callee(node)
	return callee and ctx.typeOfName(callee, tree:start(node)) or nil
end

--- The parameter list a callable declares, as one string: two `---@overload` shapes with the
--- same key are the same call shape, so what they give back differs. A generic variable is not
--- part of the key, since both shapes bind it from the same arguments.
---@param shape lye.Type
---@return string
local function signatureKey(shape)
	local parts = {}
	for index = 1, shape:paramCount() do
		parts[index] = types.display(shape:paramAt(index))
	end
	local key = table.concat(parts, ",")
	if shape:isVariadic() then
		local variadic = shape:variadic()
		key = key .. "|..." .. (variadic and types.display(variadic) or "")
	end
	return key
end

--- The values a callable declares, as one list a position can be read from.
---@param shape lye.Type
---@param bindings table<string, lye.Type>?
local function declaredValues(shape, bindings)
	---@type lye.analyzer.ValueList
	local list = {}
	local written = shape:valueCount()
	if written > 0 then
		for index = 1, written do
			local value = shape:valueAt(index)
			list[index] = bindings and types.substitute(value, bindings) or value
		end
		if shape:isSpread() then list.spread = written end
	else
		local value = shape:returns() or types.UNKNOWN_TYPE
		list[1] = bindings and types.substitute(value, bindings) or value
		if shape:isSpread() then list.spread = 1 end
	end
	-- A callable that gives nothing back is `void` where its one value would be. `pcall`'s
	-- success result is still there to be read, and an error can be anything.
	if #list == 1 and list[1]:kind() == KIND.void then list[1] = types.ANY_TYPE end
	return list
end

--- What a call's generic variables bind to at this call, read from its positional arguments.
---@param ctx lye.infer.Context
---@param node integer
---@param shape lye.Type
---@param valueOf fun(ctx: lye.infer.Context, idx: integer): lye.Type
---@return table<string, lye.Type>
local function primaryBindings(ctx, node, shape, valueOf)
	local bindings = {}
	local generics = types.booleanMapOf(shape:generics())
	-- Only a shape that names variables needs binding, and a caller that asks otherwise gets the
	-- empty bindings the substitution does nothing with.
	if not generics or not next(generics) then return bindings end
	local tree = ctx.tree
	local argCount = tree:argCount(node)
	for index = 1, argCount do
		local argIdx = tree:argAt(node, index)
		local wanted = shape:paramAt(index)
		local actual = wanted and valueOf(ctx, argIdx)
		if wanted and actual then
			infer.bindArgument(ctx, wanted, actual, argIdx, generics, types.booleanMapOf(shape:consts()), bindings)
		end
	end
	return bindings
end

--- The alternative result lists a callable gives, when its several `return`s — or its several
--- same-shaped `---@overload`s — are different answers rather than independent positions.
--- A name destructured from such a call reads its position from the list that matches what the
--- other names were narrowed to, which is what makes `local at, to = spanOf(...)` correlate.
---@param ctx lye.infer.Context
---@param node integer
---@param calleeType lye.Type
---@param valueOf fun(ctx: lye.infer.Context, idx: integer): lye.Type
local function alternativesOf(ctx, node, calleeType, valueOf)
	if not types.isFn(calleeType) then return nil end
	local chosen = overloadOf(ctx, node, calleeType, valueOf)
	if chosen then
		-- Only shapes with the same parameter list can be alternatives: which one a call takes is
		-- decided by its arguments, and shapes the arguments do not separate are the ones whose
		-- result lists are correlated. The primary signature joins them when it is the same shape.
		local key = signatureKey(chosen)
		---@type { shape: lye.Type, main: boolean? }[]
		local group = {}
		if signatureKey(calleeType) == key then group[#group + 1] = { shape = calleeType, main = true } end
		local overloads = calleeType:overloads() or {}
		for _, shape in ipairs(overloads) do
			if signatureKey(shape) == key then group[#group + 1] = { shape = shape } end
		end
		if #group < 2 then return nil end
		---@type lye.analyzer.ValueList[]
		local lists = {}
		for _, entry in ipairs(group) do
			local shape = entry.shape
			local bindings
			local generics = types.booleanMapOf(shape:generics())
			if generics and next(generics) then
				bindings = entry.main and primaryBindings(ctx, node, shape, valueOf)
					or overloadBindings(ctx, node, shape, valueOf)
			end
			lists[#lists + 1] = declaredValues(shape, bindings)
		end
		return lists
	end
	local alternatives = calleeType:alternatives()
	if not alternatives or #alternatives < 2 then return nil end
	local bindings
	local calleeGenerics = types.booleanMapOf(calleeType:generics())
	if calleeGenerics and next(calleeGenerics) then
		bindings = primaryBindings(ctx, node, calleeType, valueOf)
	end
	---@type lye.analyzer.ValueList[]
	local lists = {}
	for _, values in ipairs(alternatives) do
		---@type lye.analyzer.ValueList
		local list = {}
		for index, value in ipairs(values) do
			list[index] = bindings and types.substitute(value, bindings) or value
		end
		if values.spread then list.spread = values.spread end
		lists[#lists + 1] = list
	end
	return lists
end

--- The alternative value lists a callable stores, kept as they are so each list's `spread`
--- survives the read. The arena keeps them opaque, so a value that is not a list of lists says nil.
---@param value unknown
---@return lye.analyzer.ValueList[]?
local function valueListsOf(value)
	if type(value) ~= "table" then return nil end
	for index = 1, #value do
		if type(value[index]) ~= "table" then return nil end
	end
	return value
end

--- One list of a `pcall` success: the status, then the called function's own values.
---@param values lye.analyzer.ValueList
---@param bindings table<string, lye.Type>?
local function successList(values, bindings)
	---@type lye.analyzer.ValueList
	local list = {}
	list[1] = types.booleanValue(true)
	for index, value in ipairs(values) do
		list[index + 1] = bindings and types.substitute(value, bindings) or value
	end
	if values.spread then list.spread = values.spread + 1 end
	return list
end

--- The alternative value lists a call gives: a function body's several `return`s, same-shaped
--- overloads, or the success/failure pair `pcall` hands back. Nil when the call's positions are
--- independent, which is every call whose callee is not known or has a single answer.
---@param ctx lye.infer.Context
---@param node integer
---@return lye.analyzer.ValueList[]?
function infer.callAlternatives(ctx, node)
	local tree = ctx.tree
	if tree:kind(node) ~= NODE_KIND.call then return nil end
	local calleeId = tree:calleeId(node)
	local argCount = tree:argCount(node)
	-- `pcall` and `xpcall`: the values after the status are the called function's own, and the
	-- failure branch gives the error object, which can be anything the program raised.
	if (calleeId == STR.pcall or calleeId == STR.xpcall) and argCount >= 1 then
		local guarded = infer.guardedRequireValue(ctx, node)
		if guarded ~= nil then
			---@type lye.analyzer.ValueList
			local success = {}
			success[1] = types.booleanValue(true)
			success[2] = guarded
			-- The other answer is the error `require` raises, which is a string. It is not `any`:
			-- that would absorb the `unknown` a missing module gives, and then the value is
			-- unreadable without narrowing rather than visibly unknown.
			---@type lye.analyzer.ValueList
			local failure = {}
			failure[1] = types.booleanValue(false)
			failure[2] = types.STRING
			return { success, failure }
		end
		local firstArg = tree:argAt(node, 1)
		local called = of(ctx, firstArg)
		if called and called:kind() == KIND.union then
			for index = 1, called:memberCount() do
				local member = called:memberAt(index)
				if types.isFn(member) then called = member break end
			end
		end
		---@type lye.Type?
		local callable = types.isFn(called) and called or nil
		if callable == nil then
			-- `pcall(require, "module")` guards the require itself: its result is the second value.
			if tree:kind(firstArg) ~= NODE_KIND.call then return nil end
			---@type lye.analyzer.ValueList
			local success = {}
			success[1] = types.booleanValue(true)
			success[2] = called or types.mutable()
			---@type lye.analyzer.ValueList
			local failure = {}
			failure[1] = types.booleanValue(false)
			failure[2] = types.ANY_TYPE
			---@type lye.analyzer.ValueList[]
			local lists = { success, failure }
			return lists
		end
		---@cast callable lye.Type
		---@type table<string, lye.Type>?
		local bindings
		local callableGenerics = types.booleanMapOf(callable:generics())
		if callableGenerics and next(callableGenerics) then
			bindings = {}
			for index = 1, callable:paramCount() do
				local at = index + 1
				if at <= argCount then
					local argIdx = tree:argAt(node, at)
					infer.bindArgument(ctx, callable:paramAt(index), of(ctx, argIdx), argIdx,
						callableGenerics, types.booleanMapOf(callable:consts()), bindings)
				end
			end
			for name in pairs(callableGenerics) do
				---@cast name string
				if bindings[name] == nil then bindings[name] = types.ANY_TYPE end
			end
		end
		---@type lye.analyzer.ValueList[]
		local lists = {}
		local alternatives = valueListsOf(callable:alternatives())
		if alternatives and #alternatives > 0 then
			for _, values in ipairs(alternatives) do
				lists[#lists + 1] = successList(values, bindings)
			end
		else
			lists[1] = successList(declaredValues(callable), bindings)
		end
		---@type lye.analyzer.ValueList
		local failure = {}
		failure[1] = types.booleanValue(false)
		failure[2] = types.ANY_TYPE
		lists[#lists + 1] = failure
		return lists
	end
	-- A pattern call's answers are correlated by the pattern: a successful `match` gives every
	-- capture, a failed one none, and `find` reports the two positions before its captures. The
	-- words a declaration has for each position are separate values, so this is the only place
	-- that says which values arrive together.
	if argCount >= 0 then
		local target = tree:target(node)
		local field = tree:field(node)
		if not field and target then field = tree:field(target) end
		local subject = field and field:match("([%w_]+)$")
		local atIndex = tree:is(node, NODE_FLAG.METHOD) and 1 or 2
		local at = subject and atIndex <= argCount and tree:argAt(node, atIndex) or nil
		if subject and at then
			local literal = tree:kind(at) == NODE_KIND.string and tree:value(at) or nil
			if type(literal) == "string" then
				local answers = pattern.answers(subject, literal)
				if answers then
					-- A pattern's answers are plain arrays: they belong to `lye-doc`, which has no
					-- `ValueList` to build. Each becomes one here, so a caller reads the same
					-- spread-capable list every other call gives.
					---@type lye.analyzer.ValueList[]
					local lists = {}
					for _, values in ipairs(answers) do
						---@type lye.analyzer.ValueList
						local list = {}
						for index, value in ipairs(values) do list[index] = value end
						lists[#lists + 1] = list
					end
					return lists
				end
			end
		end
	end
	local calleeType = infer.calleeTypeOf(ctx, node)
	if not calleeType then return nil end
	return alternativesOf(ctx, node, calleeType, of)
end

--- The literal type the argument at `idx` spells, when it is written as one. A string literal is
--- usually widened to `string` for inference, but a `const` parameter asks for the value itself.
---@param ctx lye.infer.Context
---@param idx integer?
local function literalTypeOf(ctx, idx)
	if not idx then return nil end
	local tree = ctx.tree
	local kind = tree:kind(idx)
	if kind == NODE_KIND.string then
		local value = tree:value(idx)
		return types.stringValue(type(value) == "string" and value or "")
	end
	if kind == NODE_KIND.number then
		local value = tree:value(idx)
		if type(value) == "number" then return types.numberValue(value, tree:text(idx)) end
	end
	if kind == NODE_KIND.literal then
		local text = tree:text(idx)
		if text == "true" then return types.booleanValue(true) end
		if text == "false" then return types.booleanValue(false) end
	end
end

--- Bind one argument to a signature's parameters, giving a `const` variable the literal the call
--- wrote rather than the widened type inference gives a string.
---@param ctx lye.infer.Context
---@param pattern lye.Type?
---@param actual lye.Type?
---@param idx integer
---@param generics table<string, boolean>
---@param consts table<string, boolean>?
---@param bindings table<string, lye.Type>
function infer.bindArgument(ctx, pattern, actual, idx, generics, consts, bindings)
	local patternName = pattern and pattern:kind() == KIND.extern and pattern:name()
	if patternName and consts and consts[patternName] then
		local literal = literalTypeOf(ctx, idx)
		if literal then
			bindings[patternName] = literal
			return
		end
	end
	infer.bind(pattern, actual, generics, bindings)
end

--- Bind every type variable a pattern names to `any`, because the argument handed to it is
--- `any`. TypeScript's rule: inference from `any` gives `any`, so `ipairs(data.units)` with
--- `units: any` has a loop variable that is `any` rather than a name nothing was bound to. Only
--- the names the pattern mentions take part; a variable the signature does not mention there is
--- still unbound, and stays `unknown`.
---@param pattern lye.Type
---@param generics table<string, boolean>
---@param bindings table<string, lye.Type>
---@param seen table<number, boolean>
local function bindAny(pattern, generics, bindings, seen)
	local key = types.key(pattern)
	if seen[key] then return end
	seen[key] = true
	local kind = pattern:kind()
	if kind == KIND.extern then
		local name = pattern:name()
		if name and generics[name] ~= nil then bindings[name] = types.ANY_TYPE end
	elseif kind == KIND.union or kind == KIND.intersection then
		for index = 1, pattern:memberCount() do
			bindAny(pattern:memberAt(index), generics, bindings, seen)
		end
	elseif kind == KIND.array then
		bindAny(pattern:element(), generics, bindings, seen)
	elseif kind == KIND.fn then
		for index = 1, pattern:paramCount() do
			bindAny(pattern:paramAt(index), generics, bindings, seen)
		end
		bindAny(pattern:returns(), generics, bindings, seen)
	elseif kind == KIND.keyof then
		bindAny(pattern:element(), generics, bindings, seen)
	elseif kind == KIND.indexed then
		bindAny(pattern:object(), generics, bindings, seen)
		bindAny(pattern:indexKey(), generics, bindings, seen)
	elseif kind == KIND.object or kind == KIND.class then
		for index = 1, pattern:fieldCount() do
			local _, held = pattern:fieldAt(index)
			bindAny(held, generics, bindings, seen)
		end
		local indexed = pattern:indexed()
		if indexed then
			if indexed.keyType then bindAny(indexed.keyType, generics, bindings, seen) end
			bindAny(indexed.type, generics, bindings, seen)
		end
		if kind == KIND.class then
			for index = 1, pattern:argCount() do
				bindAny(pattern:argAt(index), generics, bindings, seen)
			end
		end
	end
end

--- Match a written type against the type of the argument it was given, recording what each
--- generic name holds. This is what turns `---@param item T` and `id(5)` into `T = number`.
---@param pattern lye.Type? the parameter's type, as written
---@param actual lye.Type? the argument's type
---@param generics table<string, boolean> the names the function declares
---@param bindings table<string, lye.Type> what has been learned, filled in place
function infer.bind(pattern, actual, generics, bindings)
	if not pattern or not actual then return end
	pattern = pattern --[[@as lye.Type]]
	actual = actual --[[@as lye.Type]]
	-- An `any` argument is evidence for every variable the pattern names: TypeScript infers `any`
	-- rather than leaving the name unbound, which is what kept `ipairs(data.units)`'s loop
	-- variable unknown when `units` was `any`.
	if actual:kind() == KIND.any then
		bindAny(pattern, generics, bindings, {})
		return
	end
	if pattern:kind() == KIND.union then
		-- `---@param metatable? T` writes the type variable as one member of a union. A member that
		-- names no variable and already accepts the argument decides it, so `string|T` given a
		-- string leaves T alone. A data shape that names one cannot decide it that way: `T[]`
		-- accepts any list while T is unbound, and taking that for an answer left `T[]?` given an
		-- `integer[]` with T unbound and the call's result a list of unknown. A callback member
		-- (`comp?: fun(a: T, b: T)`) still decides by fitting: an unannotated callback's parameters
		-- are what the call will hand it, not evidence of what T is.
		---@type lye.Type[]
		local variables = {}
		---@type lye.Type[]
		local concrete = {}
		for index = 1, pattern:memberCount() do
			local member = pattern:memberAt(index)
			local mentioned = {} ---@type table<string, lye.Type>
			if member:kind() ~= KIND.fn then bindAny(member, generics, mentioned, {}) end
			if next(mentioned) then
				variables[#variables + 1] = member
			else
				concrete[#concrete + 1] = member
			end
		end
		if #variables == 0 then return end
		---@param value lye.Type
		local function acceptedByConcrete(value)
			for _, member in ipairs(concrete) do
				if types.satisfies(value, member) then return true end
			end
			return false
		end
		-- An argument that is itself a union binds through the members no concrete member takes:
		-- `T[]?` given an `integer[]?` reads T from the `integer[]`, not from the nil.
		local remaining = actual
		if actual:kind() == KIND.union then
			---@type lye.Type[]
			local kept = {}
			for index = 1, actual:memberCount() do
				local member = actual:memberAt(index)
				if not acceptedByConcrete(member) then kept[#kept + 1] = member end
			end
			if #kept == 0 then return end
			remaining = #kept == 1 and kept[1] or types.union(kept)
		elseif acceptedByConcrete(actual) then
			return
		end
		-- Among several members with variables, the one of the argument's own kind reads it
		-- (`T|T[]` given a list binds through `T[]`); a bare variable takes anything else.
		local chosen
		for _, member in ipairs(variables) do
			if member:kind() ~= KIND.extern and member:kind() == remaining:kind() then
				chosen = member
				break
			end
		end
		if chosen == nil then
			for _, member in ipairs(variables) do
				if member:kind() == KIND.extern then
					chosen = member
					break
				end
			end
		end
		infer.bind(chosen or variables[1], remaining, generics, bindings)
		return
	end
	local patternName = pattern:kind() == KIND.extern and pattern:name()
	if patternName and generics[patternName] ~= nil then
		-- Every argument that names the variable takes part: `same(1, "s")` for
		-- `fun<T>(a: T, b: T): T` is a union of both, not the first one. Taking only the first
		-- claim made the second argument silently wrong and the result narrower than the call.
		local held = bindings[patternName]
		if held == nil then
			bindings[patternName] = actual
		elseif held ~= actual and types.display(held) ~= types.display(actual) then
			bindings[patternName] = types.combine(held, actual)
		end
		return
	end
	if pattern:kind() == KIND.array then
		-- A list written `T[]` and one written `{ [integer]: T }` are the same shape, and a
		-- `table.sort(names, …)` argument is typed the second way by inference.
		local actualKind = actual:kind()
		if actualKind == KIND.array then
			return infer.bind(pattern:element(), actual:element(), generics, bindings)
		elseif actualKind == KIND.object then
			local indexed = actual:indexed()
			if indexed and (indexed.key == "integer" or indexed.key == "number") then
				return infer.bind(pattern:element(), indexed.type, generics, bindings)
			end
		end
		return
	end
	if pattern:kind() == KIND.fn and actual:kind() == KIND.fn then
		for index = 1, pattern:paramCount() do
			local actualParam = actual:paramAt(index)
			-- An unannotated callback parameter has no type of its own: what inference gives it
			-- is a reading of the callback's body, and handing that reading back as the call's
			-- argument makes the body decide the type it is checked against. `function(v) return
			-- #v end` was read as `string|table`, which bound `T` and widened a string list.
			-- Such a parameter says nothing, so it takes no part in binding.
			if actualParam and not types.isOpaque(actualParam) and not types.isMutable(actualParam) then
				infer.bind(pattern:paramAt(index), actualParam, generics, bindings)
			end
		end
		return infer.bind(pattern:returns(), actual:returns(), generics, bindings)
	end
	if pattern:kind() == KIND.class then
		-- A class carries its arguments, so `Box<T>` given `Box<number>` binds from them. Matching
		-- the fields instead would read the class's own substitution once per field — the same
		-- answer repeated — and a variable named only in the arguments would not bind at all.
		-- A class of another name is nominal and says nothing; an object literal is accepted
		-- structurally, so it falls through to the field walk below.
		if actual:kind() == KIND.class then
			if pattern:name() ~= actual:name() then return end
			for index = 1, pattern:argCount() do
				local actualArg = actual:argAt(index)
				if actualArg then
					infer.bind(pattern:argAt(index), actualArg, generics, bindings)
				end
			end
			return
		end
		if actual:kind() ~= KIND.object then return end
	end
	if pattern:kind() ~= KIND.object and pattern:kind() ~= KIND.class then return end
	local actualKind = actual:kind()
	if actualKind == KIND.object or actualKind == KIND.class then
		for name, field in pairs(pattern:fields() or {}) do
			local actualField = actual:field(name)
			if actualField then
				infer.bind(field, actualField, generics, bindings)
			end
		end
	end
	local patternIndexed = pattern:indexed()
	if patternIndexed then
		-- The name the index signature's key type is, when it is one of the function's variables:
		-- `fun<K, V>(t: table<K, V>)` written with an object literal has string keys.
		local key = patternIndexed.key
		local keyName
		if type(key) == "string" and generics[key] ~= nil then
			keyName = key
		end
		-- A list of T matches an array, and a table that carries an index signature.
		if actualKind == KIND.array then
			infer.bind(patternIndexed.type, actual:element(), generics, bindings)
			if keyName then bindings[keyName] = types.NUMBER end
		elseif actualKind == KIND.object then
			local actualIndexed = actual:indexed()
			if actualIndexed then
				infer.bind(patternIndexed.type, actualIndexed.type, generics, bindings)
				if keyName then
					bindings[keyName] = actualIndexed.key == "string" and types.STRING or types.NUMBER
				end
			else
				local actualFields = actual:fields()
				if actualFields and next(actualFields) then
					-- An object literal has no index signature to read; its keys are the field names,
					-- and what the index holds is every value it has. `keys({ a = 1 })` is a
					-- `string[]` for `fun<K, V>(t: table<K, V>): K[]`.
					local value
					for _, field in pairs(actualFields) do
						value = value ~= nil and types.combine(value, field) or field
					end
					if value ~= nil then
						infer.bind(patternIndexed.type, value, generics, bindings)
						if keyName then bindings[keyName] = types.STRING end
					end
				end
			end
		end
	end
end

--- Whether typing reached a verdict for this node, which is what refinement waits on.
---@param ctx lye.infer.Context
---@param idx integer
function infer.isResolved(ctx, idx)
	local cached = ctx.cache[idx]
	return cached ~= nil and cached:kind() ~= KIND.unknown
end

--- Promote anything still unknown that a known type now contradicts. A mutable unknown is a
--- promise that a later pass may learn more, so this is where that promise is kept.
---@param ctx lye.infer.Context
---@param returns table<string, lye.Type>
---@param label string? the round this call belongs to, for the shadow log
function infer.refine(ctx, returns, label)
	local tree = ctx.tree
	local mutables = ctx.mutables
	-- The record says which placeholders something they were built from moved under. Those are the
	-- ones worked again; a placeholder whose inputs all stand gives the same answer it already has.
	local session = ctx.shadow
	local isFiltered = session ~= nil and not session.verify and shadow.switched
	---@type table<integer, boolean>
	local dirty
	if session ~= nil then
		session:beforeRefine(ctx, label)
		if isFiltered then dirty = session:staleSet(ctx) end
	end
	local started = shadow.metricsEnabled and os.clock() or nil
	local examined, recomputed, rebuiltTables = 0, 0, 0
	-- Only the nodes holding a placeholder are read again; every other node has an answer that
	-- cannot change. A table literal whose fields were read before the value settled is the other
	-- case, and table literals are a fraction of the nodes.
	local count = #mutables
	--- Work one placeholder out again.
	---@param node integer
	---@param cached lye.Type
	local function revisit(node, cached)
		-- Every call, not only the ones that name their callee: a method call is filled in the
		-- same way, and leaving it out cached its result as unknown for good.
		if tree:kind(node) == NODE_KIND.call then
			-- `assert(x)` returns `x`, which is not what the definition's generic `T` binds to:
			-- reading the special case again keeps the argument's placeholder until it settles.
			local asserted = infer.assertResult(ctx, node)
			if asserted ~= nil then
				if not types.isMutable(asserted) then types.promote(cached, asserted) end
				return
			end
			-- An annotated return, or one the callee's own body has now settled.
			local callee = tree:callee(node)
			local known = callee and returns[callee]
			local calleeType = infer.calleeTypeOf(ctx, node)
			if calleeType and types.isFn(calleeType) and not types.isAnyFn(calleeType) then
				known = infer.boundReturn(ctx, node, calleeType)
			end
			if known then types.promote(cached, known) end
		else
			-- Anything else is a function of what it is built from: `local x = p.x` read the
			-- field while `p` was still unknown, so it is worked out again now that the names
			-- it reads have settled. Children come first in the arena, so a parent sees them.
			ctx.cache[node] = nil
			local fresh = of(ctx, node)
			if types.isMutable(cached) then
				if fresh:kind() ~= KIND.unknown then types.promote(cached, fresh) end
				ctx.cache[node] = cached
			else
				-- The placeholder settled while the pass ran, from another reader of the same
				-- value: this read is the one just worked out, which may be narrower — a
				-- `dir` under `if dir then` is a string, and keeping the settled placeholder
				-- here would throw that narrowing away.
				ctx.cache[node] = fresh
			end
		end
	end
	if isFiltered then
		-- The shadow set in the order the placeholders were cached, which is the order their
		-- children were worked out in.
		---@type integer[]
		local order = {}
		local ordinals = ctx.mutableOrdinal
		for node in pairs(dirty) do
			local cached = ctx.cache[node]
			if cached ~= nil and types.isMutable(cached) then
				order[#order + 1] = node
			end
		end
		if #order > 1 then
			table.sort(order, function(left, right)
				return (ordinals and ordinals[left] or left) < (ordinals and ordinals[right] or right)
			end)
		end
		for _, node in ipairs(order) do
			examined += 1
			recomputed += 1
			revisit(node, ctx.cache[node])
		end
	else
		for at = 1, count do
			local node = mutables[at]
			local cached = ctx.cache[node]
			if cached and types.isMutable(cached) then
				examined += 1
				recomputed += 1
				revisit(node, cached)
			end
		end
	end

	-- `held and held.field` caches an unknown narrowed by the guard while `held` was still a
	-- placeholder, and that fact is not something promotion fills in: `self.doc and
	-- self.doc.annotations` kept an unknown element type long after `self.doc` settled. Only the
	-- reads recorded when they were cached are read again, in arena order so what a node was
	-- built from is fresh first.
	local narrowed = ctx.narrowed
	if narrowed ~= nil and next(narrowed) ~= nil then
		local order = {}
		for index in pairs(narrowed) do order[#order + 1] = index end
		table.sort(order)
		-- A read that is narrowed again from the settled names belongs to the next pass, not this
		-- one, so the list it lands in is a fresh one.
		ctx.narrowed = {}
		for _, index in ipairs(order) do
			local cached = ctx.cache[index]
			if cached and isNarrowed(cached) and (not isFiltered or dirty[index]) then
				examined += 1
				shadow.countNarrowed(1)
				ctx.cache[index] = nil
				of(ctx, index)
			end
		end
	end

	-- A field read while the value it read was unsettled was cached without the narrowing the
	-- conditions around it ask for: `{ archive = dir }` under `if dir then` kept a `string?` even
	-- after `dir` settled. Only a table holding one of those reads is worked out again; the rest
	-- of the table literals hold answers that cannot have changed.
	-- Nothing is read again when no node holds a placeholder and no narrowed read was recorded,
	-- which is the common case for a file whose literals never meet an unsettled value.
	local hasStale = (dirty ~= nil and next(dirty) ~= nil)
		or (ctx.narrowed ~= nil and next(ctx.narrowed) ~= nil)
	if not isFiltered then
		hasStale = count > 0 or (ctx.narrowed ~= nil and next(ctx.narrowed) ~= nil)
	end
	-- Which table declares each node as one of its fields, indexed once per analysis.
	local owner = ctx.tableFieldOwner
	if owner == nil and hasStale then
		owner = {}
		for at = 1, tree:kindCount(NODE_KIND.table) do
			local tableIndex = tree:kindAt(NODE_KIND.table, at)
			local mapCount = tree:mapCount(tableIndex)
			for mapIndex = 1, mapCount do
				owner[tree:mapValue(tableIndex, mapIndex)] = tableIndex
			end
		end
		ctx.tableFieldOwner = owner
	end
	if hasStale and owner ~= nil and next(owner) ~= nil then
		-- The tables whose values were built from a placeholder or a narrowing of one: walking
		-- each such node's parents marks the literals it is written into, however deeply.
		local stale = {}
		for index in pairs(ctx.narrowed or {}) do stale[index] = true end
		if isFiltered then
			for index in pairs(dirty) do stale[index] = true end
		else
			for position = 1, #mutables do stale[mutables[position]] = true end
		end
		local tables = {}
		for index in pairs(stale) do
			local node = index
			while node ~= nil do
				local tableIndex = owner[node]
				if tableIndex ~= nil then tables[tableIndex] = true end
				node = tree:parent(node)
			end
		end
		-- The children each dirty value is worked out from, indexed once: clearing the value node
		-- alone is not enough, `{ a = xs and xs[1] }` cached the narrowing of the placeholder for
		-- `xs` below it.
		local children = ctx.children
		if children == nil then
			children = {}
			for child = 1, tree:nodeCount() do
				local parent = tree:parent(child)
				if parent then
					local list = children[parent]
					if not list then
						list = {}
						children[parent] = list
					end
					list[#list + 1] = child
				end
			end
			ctx.children = children
		end
		for tableIndex in pairs(tables) do
			local cached = ctx.cache[tableIndex]
			if cached and not types.isMutable(cached) and cached:kind() == KIND.object then
				local mapCount = tree:mapCount(tableIndex)
				if mapCount >= 0 then
					examined += 1
					rebuiltTables += 1
					-- Clear only the descendants of the values that changed.
					local stack = {}
					for mapIndex = 1, mapCount do stack[#stack + 1] = tree:mapValue(tableIndex, mapIndex) end
					while #stack > 0 do
						local index = stack[#stack]
						stack[#stack] = nil
						ctx.cache[index] = nil
						for _, child in ipairs(children[index] or {}) do stack[#stack + 1] = child end
					end
					for mapIndex = 1, mapCount do
						local name = tree:mapName(tableIndex, mapIndex)
						local valueIdx = tree:mapValue(tableIndex, mapIndex)
						ctx.cache[valueIdx] = nil
						local fresh = of(ctx, valueIdx)
						if name ~= nil and fresh and fresh:kind() ~= KIND.unknown then
							cached:setField(name, fresh)
						end
					end
				end
			end
		end
	end

	-- A list literal whose last positional element was a placeholder is read again once the value
	-- it came from settled: `{ two() }` holds every result the call gives, and the first pass only
	-- knew the first. The rebuilt shape is copied into the type the reads already hold, so the
	-- widened element type reaches them without replacing the table every read points at.
	local elementOwner = ctx.tableElementOwner
	if elementOwner == nil and hasStale then
		elementOwner = {}
		for at = 1, tree:kindCount(NODE_KIND.table) do
			local tableIndex = tree:kindAt(NODE_KIND.table, at)
			local elementCount = tree:elementCount(tableIndex)
			if elementCount > 0 then
				elementOwner[tree:elementAt(tableIndex, elementCount)] = tableIndex
			end
		end
		ctx.tableElementOwner = elementOwner
	end
	if hasStale and elementOwner ~= nil then
		local rebuilt = {}
		if isFiltered then
			for index in pairs(dirty) do
				local tableIndex = elementOwner[index]
				if tableIndex ~= nil then rebuilt[tableIndex] = true end
			end
		else
			for position = 1, count do
				local tableIndex = elementOwner[mutables[position]]
				if tableIndex ~= nil then rebuilt[tableIndex] = true end
			end
		end
		for tableIndex in pairs(rebuilt) do
			local cached = ctx.cache[tableIndex]
			if cached ~= nil and not types.isMutable(cached) and cached:kind() == KIND.array then
				examined += 1
				rebuiltTables += 1
				ctx.cache[tableIndex] = nil
				local fresh = of(ctx, tableIndex)
				ctx.cache[tableIndex] = cached
				if fresh ~= nil and fresh ~= cached and fresh:kind() == KIND.array then
					cached:setElement(fresh:element())
					local indexed = fresh:indexed()
					cached:setIndexed(indexed and indexed.key or nil,
						indexed and indexed.keyType or nil, indexed and indexed.type or nil)
					cached:setFlag(FLAG.INFERRED, fresh:isInferred())
				end
			end
		end
	end
	if started ~= nil then shadow.countRefine(examined, recomputed, rebuiltTables, os.clock() - started) end
	if session ~= nil then session:afterRefine(ctx, label) end
	if shadow.dumpEnabled then shadow.dumpRefine(ctx, label) end
end

return infer
