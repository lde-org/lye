--[[
	What an analysis reports: the promises a document makes about itself, checked against the code.

	Every check runs after the typing rounds, when both sides of its comparison are known.
]]

local types = require("lye-doc.type")
local KIND = types.KIND
local FLAG = types.FLAG
--- A kind's name, for the message that names what a value is: `nil`, `number`, `fn`.
local KIND_NAME = {}
for name, kind in pairs(KIND) do
	if kind ~= KIND.invalid then KIND_NAME[kind] = name end
end
local ast = require("lye-parser.ast")
local NODE_KIND, NODE_FLAG, STR = ast.KIND, ast.FLAG, ast.STR
local memo = require("lye-analyzer.memo")
local diagnostic = require("lye-analyzer.diagnostic")
local infer = require("lye-analyzer.infer")
local names = require("lye-analyzer.names")
local annotations = require("lye-analyzer.annotations")
local typing = require("lye-analyzer.typing")
local writtenNameOf = names.writtenNameOf
local isNeverNumeric, callLabel = annotations.isNeverNumeric, annotations.callLabel

--- Everything the checks share, all of it built by `analyzer.analyze` before it calls this.
---@class lye.analyzer.CheckContext
---@field prepared lye.analyzer.Prelude? the definitions, when the caller built them
---@field tree lye.Tree
---@field self lye.analyzer.Result
---@field signatures table<string, lye.analyzer.Signature>
---@field returns table<string, lye.Type>
---@field resolve fun(text: string): lye.Type?
---@field inferCtx lye.infer.Context the memoising context `infer` reads
---@field callbackReturns table<integer, lye.Type>
---@field byDeclaration table<integer, lye.analyzer.Variable>
---@field declarationAt fun(id: integer): lye.Declaration
---@field functionNodes integer[] every function body in the document
---@field functionAt fun(self: lye.analyzer.Result, offset: integer): lye.analyzer.FunctionSpan?
---@field bodyOwner table<integer, integer> the declaration each body implements
---@field annotatedBodies table<integer, boolean> the bodies whose declaration was annotated
---@field receiverTypeOf fun(text: string, offset: integer): lye.Type?
---@field declaredHere fun(held: lye.Type, field: string): boolean
---@field inferredValuesOf fun(index: integer): lye.Type[]
---@field inferredReturnOf fun(index: integer): lye.Type?
---@field typingContext lye.analyzer.TypingContext the context a body's per-path result is read with
---@field signatureTypeOf fun(declaration: lye.Declaration, signature: lye.analyzer.Signature): lye.Type
---@field scopeAt fun(self: lye.analyzer.Result, offset: integer): lye.analyzer.Scope
---@field lookupIn fun(scope: lye.analyzer.Scope, name: string, offset: integer): lye.analyzer.Variable?
---@field typeAt fun(self: lye.analyzer.Result, variable: lye.analyzer.Variable, offset: integer): lye.Type
---@field checkTypes table<integer, lye.Type> the type each name node was read as during the checks
---@field declaredField fun(held: lye.Type, field: string): lye.Type?
---@field inheritedField fun(held: lye.Type, field: string): lye.Type?
---@field assignments { name: string, at: integer, valueIdx: integer, valuePosition: integer? }[]
---@field reusedSpan fun(from: integer, to: integer): boolean?
---@field nodes integer[]? the nodes outside reused items, when most of the document is reused
---@field nodesOf fun(kind: integer): integer[] the nodes of one kind, restricted to the same
---@field arithmetic table<string, boolean>
---@field counters table<string, number>? the phase timings, when the caller asked for them

local checks = {}

--- Whether a span belongs to an item whose cached result is being reused. Its diagnostics were
--- produced by the analysis that cached it and are copied from there; running the check again
--- would either duplicate them or report a stale one.
---@param ctx lye.analyzer.CheckContext
---@param start integer
---@param stop integer
local function reused(ctx, start, stop)
	return ctx.reusedSpan ~= nil and ctx.reusedSpan(start, stop) == true
end

--- Whether a value is `any`, or a union one of whose members is. `any` names every operation, so
--- the type rules allow using it; `unsafe-any` is the optional rule that still reports the use.
---@param held lye.Type?
local function settledAny(held)
	if not held then return false end
	local kind = held:kind()
	if kind == KIND.any then return true end
	if kind == KIND.union then
		for index = 1, held:memberCount() do
			if settledAny(held:memberAt(index)) then return true end
		end
	end
	return false
end

--- Report an `any` value stored in, or handed to, a place that named a type. The finding is a
--- hint until a workspace gives `unsafe-any` a severity; `directives` keeps it off by default.
---@param self lye.analyzer.Result
---@param declared lye.Type? the type the destination named
---@param actual lye.Type? the value written there
---@param start integer
---@param stop integer
local function noteUnsafeAny(self, declared, actual, start, stop)
	if settledAny(actual) and not settledAny(declared) then
		diagnostic.add(self, diagnostic.UNSAFE_ANY, start, stop, 3, "unsafe-any")
	end
end

--- Whether a signature belongs to a declaration. Handles compare by id and tree, and a
--- synthetic declaration is an analyzer record with the same method surface, so the ids are
--- what say it either way.
---@param left lye.Declaration?
---@param right lye.Declaration?
local function sameDeclaration(left, right)
	if left == nil or right == nil then return left == right end
	return left:index() == right:index()
end

--- The type an expression has now. A plain name is read through its variable, because inference
--- may have cached the placeholder it held before an assignment settled: `x = nil` inside
--- `if x then` leaves the node cache with the narrowed type while `typeAt` knows the write.
--- A prefix node answers the same type every time it is asked during the checks: typing has
--- settled, and no check writes to a type, so the name is read through the flow once. The passes
--- overlap heavily — the target of an index is also an operand or a call's callee — and each used
--- to walk the flow again for the same node.
---@param ctx lye.analyzer.CheckContext
---@param index integer?
local function typeOfNode(ctx, index)
	if not index then return nil end
	local tree = ctx.tree
	if tree:kind(index) == NODE_KIND.prefix then
		local cached = ctx.checkTypes[index]
		if cached then return cached end
		local callee = tree:callee(index)
		if callee then
			local start = tree:start(index)
			local variable = ctx.lookupIn(ctx.scopeAt(ctx.self, start), callee, start)
			if variable then
				local held = ctx.typeAt(ctx.self, variable, start)
				ctx.checkTypes[index] = held
				return held
			end
		end
	end
	return infer.at(ctx.inferCtx, index)
end

--- A type written `fun(...):...` is the permissive callable written the long way: every parameter
--- it names is `any`, it takes any number of them and it gives back `any` — which is exactly what
--- the name `function` says. A hint rather than a warning, because what it means is right and it is
--- only longer; and the same hint for the inline spelling a definition file uses.
---@param ctx lye.analyzer.CheckContext
local function anyFunctionHints(ctx)
	local self, tree, resolve = ctx.self, ctx.tree, ctx.resolve

	---@param text string?
	---@param start integer?
	---@param stop integer?
	local function check(text, start, stop)
		-- `function` itself is the answer, not the question: the name stands for the same callable
		-- and is what a reader of the hint is being asked to write.
		if not text or not start or text == "function" then return end
		---@cast start integer
		---@cast stop integer
		-- Only the spelling: `Foo` where `---@alias Foo fun(...):...` says the same callable is a
		-- name for it, and the name is what the reader is owed. The check is also what keeps this
		-- cheap — the annotations of a document are mostly names and literals.
		if not text:match("^%s*%(?%s*fu?n%s*%(") then return end
		local held = memo.parse(text, resolve)
		if held and types.isAnyFn(held) then
			diagnostic.add(self, string.format("`%s` is identical to `function`", text), start, stop, 3, "redundant-function")
		end
	end

	for _, annotation in ipairs(self.doc and self.doc.annotations or {}) do
		-- An `---@overload` is the one place a function type cannot be written as a name: it
		-- describes a call shape — `fun(...):...` says every call fits — and `function` says
		-- nothing about shape, so the advice would not apply.
		if annotation.tag ~= "overload" and not reused(ctx, annotation.start, annotation.stop) then
			check(annotation.type, annotation.typeStart or annotation.start,
				annotation.typeStop or annotation.stop)
		end
	end
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		if not reused(ctx, declaration:start(), declaration:stop()) then
			check(declaration:inlineType(), declaration:inlineTypeStart(), declaration:inlineTypeStop())
		end
	end
	for _, node in ipairs(ctx.functionNodes or {}) do
		if not reused(ctx, tree:start(node), tree:stop(node)) then
			check(tree:inlineReturns(node), tree:inlineReturnsStart(node), tree:inlineReturnsStop(node))
			check(tree:inlineVariadic(node), tree:inlineVariadicStart(node), tree:inlineVariadicStop(node))
		end
	end
end

--- Names in a written type are left unresolved: an alias is judged where it is written, not again at
--- every use of its name.
local function unresolved() return nil end

--- `any` and a bare `table` are types that say nothing. `any` turns checking off for every value that
--- passes through it, and `table` names neither keys nor values, so a read of it is as blind as `any`.
--- Both are errors by default; a workspace that wants them anyway lowers the code in its policy. A
--- definition file is exempt: it describes a library someone else wrote, whose API may really take
--- anything, and is not the code being held to the rule.
---@param ctx lye.analyzer.CheckContext
local function looseTypes(ctx)
	local self, tree = ctx.self, ctx.tree
	if self.isDefinition then return end

	--- The loose members a parsed type holds anywhere inside it. Field and parameter names are keys
	--- of the parsed tables, not types, so `{ any: number }` and `fun(table: T)` do not count.
	---@param held lye.Type
	---@param found { any: boolean?, table: boolean? }
	---@param seen table<lye.Type, boolean>
	local function collect(held, found, seen)
		if seen[held] then return end
		seen[held] = true
		local kind = held:kind()
		if kind == KIND.any then found.any = true end
		if kind == KIND.table then found.table = true end
		-- A written bare `table` holds `any`, but the writer wrote `table`: one finding, not two.
		if held == types.LOOSE_TABLE then
			found.table = true
			return
		end
		if kind == KIND.union or kind == KIND.intersection then
			for index = 1, held:memberCount() do collect(held:memberAt(index), found, seen) end
		elseif kind == KIND.array or kind == KIND.length or kind == KIND.keyof then
			collect(held:element(), found, seen)
		elseif kind == KIND.indexed then
			collect(held:object(), found, seen)
			collect(held:indexKey(), found, seen)
		elseif kind == KIND.conditional then
			collect(held:check(), found, seen)
			collect(held:extends(), found, seen)
			local thenType, elseType = held:thenType(), held:elseType()
			if thenType then collect(thenType, found, seen) end
			if elseType then collect(elseType, found, seen) end
			local bindings = types.typeMapOf(held:bindings())
			if bindings then
				for _, binding in pairs(bindings) do collect(binding, found, seen) end
			end
		elseif kind == KIND.mapped then
			collect(held:source(), found, seen)
			collect(held:mappedValue(), found, seen)
		elseif kind == KIND.operation then
			collect(held:left(), found, seen)
			collect(held:right(), found, seen)
		elseif kind == KIND.fn then
			for index = 1, held:paramCount() do collect(held:paramAt(index), found, seen) end
			for index = 1, held:valueCount() do collect(held:valueAt(index), found, seen) end
			for index = 1, held:overloadCount() do collect(held:overloadAt(index), found, seen) end
			local returns, variadic = held:returns(), held:variadic()
			if returns then collect(returns, found, seen) end
			if variadic then collect(variadic, found, seen) end
			local metatable = held:metatable()
			if metatable then collect(metatable, found, seen) end
		elseif kind == KIND.template then
			for index = 1, held:partCount() do
				local part = held:partAt(index)
				if type(part) ~= "string" then collect(part, found, seen) end
			end
		elseif kind == KIND.object or kind == KIND.class then
			local fields = held:fields()
			if fields then
				for _, field in pairs(fields) do collect(field, found, seen) end
			end
			local indexed = held:indexed()
			if indexed then
				if indexed.keyType then collect(indexed.keyType, found, seen) end
				if indexed.type then collect(indexed.type, found, seen) end
			end
			local metatable = held:metatable()
			if metatable then collect(metatable, found, seen) end
			if kind == KIND.class then
				for index = 1, held:argCount() do collect(held:argAt(index), found, seen) end
				for index = 1, held:parentCount() do collect(held:parentAt(index), found, seen) end
				local operators = types.typeMapOf(held:operators())
				if operators then
					for _, operator in pairs(operators) do collect(operator, found, seen) end
				end
			end
		end
		local alternatives = types.typeListsOf(held:alternatives())
		if alternatives then
			for _, list in ipairs(alternatives) do
				for _, value in ipairs(list) do collect(value, found, seen) end
			end
		end
		local literalFields = types.typeMapOf(held:literalFields())
		if literalFields then
			for _, value in pairs(literalFields) do collect(value, found, seen) end
		end
		local widenedFields = types.typeMapOf(held:widenedFields())
		if widenedFields then
			for _, value in pairs(widenedFields) do collect(value, found, seen) end
		end
		local addedFields = types.typeMapOf(held:addedFields())
		if addedFields then
			for _, value in pairs(addedFields) do collect(value, found, seen) end
		end
		local raw = held:raw()
		if types.isType(raw) then collect(raw, found, seen) end
	end

	---@param text string?
	---@param start integer?
	---@param stop integer?
	local function check(text, start, stop)
		if not text or not start then return end
		---@cast start integer
		---@cast stop integer
		-- Most written types mention neither word, and parsing is the expensive part.
		local mentionsAny = text:find("%f[%w_]any%f[^%w_]") ~= nil
		local mentionsTable = text:find("%f[%w_]table%f[^%w_]") ~= nil
		if not mentionsAny and not mentionsTable then return end
		local held = types.parse(text, unresolved)
		if not held then return end
		---@type { any: boolean?, table: boolean? }
		local found = {}
		collect(held, found, {})
		if found.any then
			diagnostic.add(self, "`any` turns off checking; write the type, or `unknown` when it is not known",
				start, stop, 1, "no-any")
		end
		if found.table then
			diagnostic.add(self, "`table` says nothing about keys or values; write `table<K, V>`, a shape or a class",
				start, stop, 1, "plain-table")
		end
	end

	for _, annotation in ipairs(self.doc and self.doc.annotations or {}) do
		if not reused(ctx, annotation.start, annotation.stop) then
			check(annotation.type, annotation.typeStart or annotation.start,
				annotation.typeStop or annotation.stop)
		end
	end
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		if not reused(ctx, declaration:start(), declaration:stop()) then
			check(declaration:inlineType(), declaration:inlineTypeStart(), declaration:inlineTypeStop())
		end
	end
	for _, node in ipairs(ctx.functionNodes or {}) do
		if not reused(ctx, tree:start(node), tree:stop(node)) then
			check(tree:inlineReturns(node), tree:inlineReturnsStart(node), tree:inlineReturnsStop(node))
			check(tree:inlineVariadic(node), tree:inlineVariadicStart(node), tree:inlineVariadicStop(node))
		end
	end
end

---@param ctx lye.analyzer.CheckContext
local function returnHints(ctx)
	-- Explicit return annotations on exported functions are public API documentation. A local helper
	-- that is not exported is different: its annotation is a line kept in step with the body for
	-- nothing, and it should be reported by default. The environment variable forces the audit for
	-- every function, exported or not. The inferred values below are still recorded either way:
	-- hover and signature help read them.
	local forceHints = os.getenv("LYE_REDUNDANT_RETURNS") == "1"
	local tree, self = ctx.tree, ctx.self
	local signatures = ctx.signatures
	local resolve = ctx.resolve
	local inferredValuesOf = ctx.inferredValuesOf

	-- Where each `---@return` line is written, so a declaration can be asked how many describe it.
	-- A function returning two values writes two, and the first of them agreeing with the body is
	-- not a line to drop: the second moves up into its place and every caller then reads the wrong
	-- value, which is what deleting the `---@return string` above `---@return number excluded` did
	-- to `makeMainLua`.
	---@type integer[]
	local written = {}
	for _, annotation in ipairs(self.doc and self.doc.annotations or {}) do
		if annotation.tag == "return" then written[#written + 1] = annotation.start end
	end
	table.sort(written)

	---@param declaration lye.Declaration
	---@param previous lye.Declaration?
	local function returnsWritten(declaration, previous)
		local from, count = previous and previous:stop() or 0, 0
		local start = declaration:start()
		for _, writtenStart in ipairs(written) do
			if writtenStart > from and writtenStart < start then count = count + 1 end
		end
		return count
	end

	--- The local functions that become part of the module's surface. A `return helper` or a
	--- write to a field is public; one that is only called inside the file is not. Collected in
	--- one walk: asking this per local declaration was the declarations times the nodes.
	---@type table<string, boolean>
	local exportedNames = {}
	for index = 1, tree:kindCount(NODE_KIND.returnStmt) do
		local node = tree:kindAt(NODE_KIND.returnStmt, index)
		for child = 1, tree:childCount(node) do
			local value = tree:childAt(node, child)
			local name = tree:kind(value) == NODE_KIND.prefix and tree:callee(value) or nil
			if name then exportedNames[name] = true end
		end
	end
	for index = 1, tree:kindCount(NODE_KIND.assignment) do
		local node = tree:kindAt(NODE_KIND.assignment, index)
		local valueIdx = tree:valueIndex(node)
		if valueIdx then
			local valueName = tree:kind(valueIdx) == NODE_KIND.prefix and tree:callee(valueIdx) or nil
			local target = tree:target(node)
			local targetKind = target and tree:kind(target) or nil
			if valueName and target and (targetKind == NODE_KIND.index or targetKind == NODE_KIND.prefix) then
				exportedNames[valueName] = true
			end
		end
	end

	local previous
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		local declarationName = declaration:name()
		---@type lye.analyzer.Signature?
		local signature
		if declarationName then signature = signatures[declarationName] end
		-- A signature keyed by a name belongs to the declaration it was read from: another
		-- declaration that happens to use the same name does not get to settle its return.
		local owned = signature ~= nil and sameDeclaration(signature.declaration, declaration)
		---@cast signature lye.analyzer.Signature
		local annotation = owned and signature.returns
		local held = annotation and annotation.type and memo.parse(annotation.type, resolve)
		local valueIdx = declaration:valueIndex()
		if owned and valueIdx ~= nil
			and not reused(ctx, declaration:start(), declaration:stop()) then
			local values = inferredValuesOf(valueIdx)
			signature.inferred = values[1]
			-- Nothing written down, so what a reader is shown is what the body gives back — all of
			-- it, not only the value a call in an expression is worth.
			if not signature.values then signature.inferredValues = values end
		end
		if forceHints or (declaration:qualifier() == "local" and not exportedNames[declarationName or ""]) then
		-- An annotation that says exactly what the body says is a line kept in step with the code
		-- for nothing. A hint rather than a warning, since a written signature is often what a
		-- reader wants. Only a lone one: with a second line below it, the line is a position. The
		-- annotation may hang above a prose line and so sit outside the item it describes: that
		-- finding was not cached with the item and is reported here.
		local inferred = owned and signature.inferred
		-- One value only: `---@return number, string` is one signature, and its first half agreeing
		-- says nothing about the second. The shape has to match too, not just what it prints.
		-- A generic function's return is part of its contract: `---@return T` says what every call
		-- gets for the variable it bound, and the body's own inference of that variable is not a
		-- simpler spelling of the same promise.
		local generic = owned and signature.generics and next(signature.generics) ~= nil
		-- The line may carry more than its first type: `---@return A, B` names several values,
		-- and `---@return T name` or a trailing description is text the body does not infer.
		-- Dropping such a line loses what the body never said, so only a line whose whole body
		-- is the one type it declares is the redundant one.
		---@type table<string, string>?
		local extras
		if annotation then extras = annotation.extras end
		local single = not generic and annotation and annotation.type
			and annotation.values == nil
			and (annotation.comment == nil or annotation.comment == "")
			and (extras == nil or next(extras) == nil)
			and annotation.text == annotation.typeText
			and #types.splitValues(annotation.type) == 1
			and returnsWritten(declaration, previous) == 1
		-- `---@return never` is the declaration a reader and every other file need: a body that
		-- raises infers it too, but the line is what says so where the body is not written. It is
		-- never the line to drop.
		local saysNever = types.isType(held) and held:kind() == KIND.never
		if single and held and inferred and not saysNever then
			---@cast held lye.Type
			---@cast inferred lye.Type
			if (held == inferred or (held:kind() == inferred:kind()
				and types.display(held) == types.display(inferred)))
				and not reused(ctx, annotation.start, annotation.stop) then
				diagnostic.add(self, string.format("`---@return %s` says what the body already infers", annotation.type), annotation.start, annotation.stop, 3, "redundant-return")
			end
		end
		end
		previous = declaration
	end

	-- A fixed type does not evolve, so every assignment is checked against it, each reported on its
	-- own span. A `const` name is reported where it is written rather than quietly changing.
end

---@param ctx lye.analyzer.CheckContext
local function constWrites(ctx)
	for _, variable in ipairs(ctx.self.variables) do
		local declaration = variable.declaration
		if declaration:isConst()
			and not reused(ctx, declaration:start(), declaration:stop()) then
			for _, assignment in ipairs(variable.assignments) do
				diagnostic.add(ctx.self, string.format("`%s` is const, so it cannot be assigned to", variable.name),
					assignment.at, assignment.at + #variable.name - 1, nil, "const")
			end
		end
	end

end

--- The type a generic declaration promises its body: its variables stand for what the call may
--- bind them to, so checking the body against one guessed use would either pin it to that use or
--- report a correct generic implementation. A constrained name is checked as its constraint; an
--- unconstrained one is unknown, which the body may be anything that fits.
---@param declared lye.Type
---@param resolve fun(text: string): lye.Type?
---@return lye.Type bodyType
---@return table<string, lye.Type>? bindings the names stand for, so the body is read the same way
local function bodyTypeOf(declared, resolve)
	local generics = declared:kind() == KIND.fn and types.booleanMapOf(declared:generics()) or nil
	if not generics then return declared end
	local constraints = types.stringMapOf(declared:constraints())
	local bindings = {}
	for name in pairs(generics) do
		local constraint = constraints and constraints[name]
		local held = constraint and types.parse(constraint, resolve)
		bindings[name] = held or types.UNKNOWN_TYPE
	end
	return types.substitute(declared, bindings), bindings
end

--- Whether a value is a table constructor written empty. It says nothing about what the table
--- will hold, so it meets any table-shaped promise however a later write through the same name
--- grows the literal's own type: `self.pending = {}` is an empty list at the assignment even
--- after `self.pending[#self.pending + 1] = …` below it.
---@param tree lye.Tree
---@param index integer?
---@return boolean
local function isEmptyTableConstructor(tree, index)
	if not index or tree:kind(index) ~= NODE_KIND.table then return false end
	-- A list the parser never built answers -1; either count is empty.
	return tree:fieldCount(index) <= 0 and tree:mapCount(index) <= 0
		and tree:elementCount(index) <= 0
end

--- A value read the way its declaration describes it. The body kept the generic names the
--- declaration stands for (inside `num` a `T` is the constraint it was given), so the value is
--- read with the same bindings, or `fn(number) -> number` is compared against `fn(T) -> T`. A `:`
--- method's body may carry `self` as its first parameter while the annotation leaves the receiver
--- implicit, so a leading receiver is stripped when the value has one parameter more than the
--- annotation. Module level rather than a closure made per checked variable, which the trace
--- compiler aborted on.
---@param held lye.Type
---@param genericBindings table<string, lye.Type>?
---@param declaration lye.Declaration
---@param declaredParams integer
local function withoutReceiver(held, genericBindings, declaration, declaredParams)
	if genericBindings then held = types.substitute(held, genericBindings) end
	local declarationName = declaration:name()
	if declarationName and declarationName:find(":", 1, true) and types.isFn(held)
		and held:paramCount() > declaredParams then
		local params = {}
		local count = held:paramCount()
		for index = 2, count do params[#params + 1] = held:paramAt(index) end
		return types.fn(params, held:returns(), held:isVariadic(), held:isSpread(),
			held:variadic())
	end
	return held
end

---@param ctx lye.analyzer.CheckContext
local function declaredMismatches(ctx)
	local tree, self = ctx.tree, ctx.self
	-- A definition file's annotations are the library it describes, not a promise about a body:
	-- `---@return true?` over `function file:close() end` is the whole of the function.
	if self.isDefinition then return end
	for _, variable in ipairs(self.variables) do
		-- A name starting with `_` is a discard: what is written to it is not meant to be read, so
		-- the type it happens to have — often a loop's own index — is not a promise to check against.
		-- A parameter has no initializer to compare with: the type it declares is its value, and
		-- the placeholder beside it is the typing pass's, not a written one.
		local declared = variable.declared
		-- A field is not a local with an initializer: its synthetic variable carries the method
		-- body, and the field's own signature is checked where the field is written. Comparing
		-- that body as a stored value reported every method whose body returns nothing.
		local declaration = variable.declaration
		if declared ~= nil and variable.qualifier ~= "param" and variable.qualifier ~= "field"
			and not variable.name:match("^_")
			and not reused(ctx, declaration:start(), declaration:stop()) then
			---@cast declared lye.Type
			local genericBindings
			declared, genericBindings = bodyTypeOf(declared, ctx.resolve)
			-- A `:` method's body carries `self` as its first parameter while the annotation that
			-- describes it leaves the receiver implicit. Line the two up before comparing them, or
			-- every correctly written method is a function with one parameter too many.
			local declaredParams = types.isFn(declared) and declared:paramCount() or 0
			-- `---@class Foo` above `local Foo = ...` declares the class and its prototype table at
			-- once: the table names the class, it is not an instance of it. Its fields are the
			-- ones LuaLS and every Lua class writes (`__index`, constructor markers), and the
			-- instance fields are filled by `setmetatable` on a value this name never holds.
			local declaredName = declared:kind() == KIND.class and declared:name() or nil
			local className = declaredName and declaredName:match("([%w_]+)$")
			local declaresOwnClass = className == variable.name
			-- A class declared above the local that defines its value is that local's
			-- definition, not a contract about the initializer: `---@class ClicksApp` over
			-- `local app = wonderland.app(...)` says what the app is built into, and the fields
			-- and methods written below complete it. Comparing the constructor's answer with the
			-- finished class reports the program for building it in the shape its own annotation
			-- named. `---@type C` is the spelling that makes the initializer a promise.
			local definesOwnClass = declaresOwnClass or variable.declaredOwnClass == true
			-- A declaration with no value writes no initializer: the annotation is the value, and
			-- the placeholder beside it is the typing pass's, not a promise about a written one.
			if declaration:valueIndex() ~= nil and not definesOwnClass then
				local valueIdx = declaration:valueIndex()
				---@cast valueIdx integer
				noteUnsafeAny(self, declared, variable.initializer,
					tree:start(valueIdx), tree:stop(valueIdx))
				local held = withoutReceiver(variable.initializer, genericBindings, declaration, declaredParams)
				-- A body's returns are checked one path at a time only where the joined answer
				-- does not fit. The joined callable is what typing settled; a path read here can
				-- be less precise than it (an empty `json.array()` still growing, a helper whose
				-- generic only the call binds), and that is not a body contradicting its promise.
				-- A path whose branch narrowed a literal is the one that saves a joined answer
				-- that lost the literal: when every settled path fits, the result list is the
				-- promise, and the callable comparison keeps its message and its parameters.
				if types.isFn(held) and types.isFn(declared)
				and tree:kind(valueIdx) == NODE_KIND["function"] then
					-- A callable that wrote no result has no result to contradict.
					local promise = declared:returns()
					local joined = held:returns()
					if promise and promise:kind() ~= KIND.void and joined
					and types.strictMismatch(promise, joined, "the result") then
						local contradicted = false
						for _, value in ipairs(typing.returnedValuesOf(ctx.typingContext, valueIdx)) do
							-- The body kept a generic name the declaration stands for, so the path
							-- is read with the same bindings the callable was.
							if genericBindings then value = types.substitute(value, genericBindings) end
							if not types.isSettledUnknown(value) and not types.isMutable(value)
							and types.strictMismatch(promise, value, "the result") then
								contradicted = true
								break
							end
						end
						if not contradicted then
							local settled = types.copy(held)
							if settled ~= nil then
								settled:setReturns(promise)
								held = settled
							end
						end
					end
				end
				local message = types.strictMismatch(declared, held, variable.name)
				if message then
					diagnostic.add(self, message, declaration:start(), declaration:stop(), nil, "type")
				end
			end
			for _, assignment in ipairs(variable.assignments) do
				local assigned = types.strictMismatch(declared,
					withoutReceiver(assignment.type, genericBindings, declaration, declaredParams), variable.name)
				if assigned then
					local valueIdx = assignment.valueIdx
					diagnostic.add(self, assigned, valueIdx and tree:start(valueIdx) or assignment.at,
						valueIdx and tree:stop(valueIdx) or assignment.at, nil, "type")
				elseif assignment.valueIdx then
					noteUnsafeAny(self, declared, assignment.type,
						tree:start(assignment.valueIdx), tree:stop(assignment.valueIdx))
				end
			end
		end
	end

	--- Whether the write is on the table a class is *built* on rather than on a value of it.
	--- `---@class lde.Package` above `local Package = {}` declares the class and its table at once,
	--- and `Package.Config = require(...)` is how that table gets its fields — the same thing a
	--- method declaration does, written as an assignment. A value *of* the class still has only the
	--- fields the class names: `local one = Package.open(dir)` may not grow a field nobody declared.
end

---@param ctx lye.analyzer.CheckContext
local function fieldWrites(ctx)
	local tree, self = ctx.tree, ctx.self
	local inferCtx = ctx.inferCtx
	local byDeclaration = ctx.byDeclaration
	local receiverTypeOf, declaredHere = ctx.receiverTypeOf, ctx.declaredHere
	local declaredField = ctx.declaredField
	---@param held lye.Type
	---@param base string?
	local function buildsItsOwnClass(held, base)
		-- A class is named with its namespace, and the table it is built on carries the last part of its
		-- name. Either spelling counts.
		local name = held:name()
		return base ~= nil and name ~= nil and (name == base or name:match("%.([%w_]+)$") == base)
	end

	--- Whether the class itself writes the field down: a `---@field` above it or an index
	--- signature that names every key. A field only a write learned is on the type but is not a
	--- promise, so a later write joins it rather than being measured against it.
	---@param held lye.Type
	---@param field string
	---@return boolean
	local function classDeclares(held, field)
		local indexed = held:indexed()
		if indexed and (indexed.key == "string" or indexed.key == "any") then return true end
		local raw = held:raw()
		if type(raw) ~= "table" then return false end
		local fields = raw.fields
		if type(fields) ~= "table" then return false end
		for _, declared in ipairs(fields) do
			if type(declared) == "table" and declared.name == field then return true end
		end
		return false
	end

	--- The type a written value has at its assignment. A name is read through its variable at
	--- this offset, because inference may have cached the placeholder it held before the
	--- assignment settled.
	---@param valueIdx integer?
	---@param position integer
	local function assignedTypeOf(valueIdx, position)
		if not valueIdx then return nil end
		-- A literal written empty is the table a later write grows, not the shape it grew into:
		-- the value the assignment wrote has no fields yet, so the declared type is the promise
		-- it has to meet.
		if isEmptyTableConstructor(tree, valueIdx) then return types.LOOSE_TABLE end
		local value = valueIdx
		local actual
		if tree:kind(value) == NODE_KIND.prefix then
			local callee = tree:callee(value)
			if callee then
				local start = tree:start(value)
				local variable = ctx.lookupIn(ctx.scopeAt(self, start), callee, start)
				if variable then actual = ctx.typeAt(self, variable, start) end
			end
		end
		actual = actual or (position > 1
			and infer.valuesAt(inferCtx, valueIdx, position)) or infer.at(inferCtx, valueIdx)
		if tree:kind(value) == NODE_KIND["function"] then
			-- A bare `function` value says nothing about its parameters, so the signature is read
			-- off the body: the parameters it declares and what it hands back.
			local params = {}
			for index = 1, tree:parameterCount(value) do
				local paramId = tree:parameterIdAt(value, index)
				local param = tree:declaration(paramId)
				local name = param:name()
				if name ~= "self" then
					local variable = byDeclaration[paramId]
					params[#params + 1] = (variable and variable.declared) or types.ANY_TYPE
				end
			end
			-- The body's own value is only the fallback: a function with `return` statements
			-- hands back what those return, which `inferredReturnOf` knows and the last statement
			-- of the block does not.
			local returned = ctx.inferredReturnOf(value) or types.VOID
			actual = types.fn(params, returned, tree:is(value, NODE_FLAG.VARIADIC))
		end
		return actual
	end

	-- A value with a type does not grow fields nobody declared, and a function written for a field has
	-- to be the function that field says it is: what was written does not fit what the type said.
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.assignment)) do
		local nodeStart, nodeStop = tree:start(node), tree:stop(node)
		if not reused(ctx, nodeStart, nodeStop) then
		-- A statement may write several fields at once, and each target takes its own value: the
		-- second name of `t.a, t.b = f()` is the second value of the call, not the first.
		local targetCount = tree:targetCount(node)
		if targetCount < 0 then targetCount = 1 end
		for targetIndex = 1, targetCount do
			local targetIdx = tree:targetCount(node) >= 0 and tree:targetAt(node, targetIndex)
				or tree:target(node)
			---@type integer?
			local target = targetIdx
			---@type string?
			local field
			---@type string?
			local base
			if target ~= nil and tree:kind(target) == NODE_KIND.index then
				field = tree:field(target)
				if field ~= nil then
					base = writtenNameOf(tree, tree:target(target))
					---@cast base string?
				end
			end
			---@type lye.Type?
			local held
			if base ~= nil then held = receiverTypeOf(base, nodeStart) end
			---@cast field string
			-- Only a class says what its fields are; a table built field by field is typed by what was put
			-- into it. `Foo.__index = Foo` is how a class is built, so the metatable keys are left alone.
			local metatable = type(field) == "string" and field:sub(1, 2) == "__"
			-- A write can be redirected by the metatable, which is what makes a read-only or computed table
			-- possible. The write lands in the `__newindex` value and has to fit it.
			local newindex = held and types.metamethod(held, "__newindex")
			-- Where the write lands: the value itself, the `__newindex` table when the value does not
			-- carry the field, and nowhere at all when a `__newindex` function computes the write.
			---@type lye.Type?
			local destination
			local heldKind = held and held:kind()
			if held and heldKind == KIND.class then
				destination = held
				if newindex and not held:field(field) then
					-- `and nil or` would keep the function here: a `__newindex` function computes the
					-- write, so there is no field to check it against.
					if types.isFn(newindex) then
						destination = nil
					else
						destination = newindex
					end
				end
			end
			local valueIdx = tree:targetValueCount(node) >= targetIndex
				and tree:targetValueAt(node, targetIndex) or tree:valueIndex(node)
			local position = tree:targetPositionCount(node) >= targetIndex
				and tree:targetPositionAt(node, targetIndex) or 1
			local value = valueIdx
			local buildsOwn = held ~= nil and buildsItsOwnClass(held, base)
			if target ~= nil and held and heldKind == KIND.class and not metatable and not declaredHere(held, field)
				and destination ~= nil then
				---@cast destination lye.Type
				-- A field the learning pass put on the class from an earlier write is not a
				-- declared promise: checking this write against the type those writes combined
				-- into makes the check depend on source order after the constructor.
				local wanted = classDeclares(destination, field)
					and declaredField(destination, field)
					or (ctx.inheritedField and ctx.inheritedField(destination, field))
				if not wanted then
					-- A field already on the class was learned from a write; this one joins it.
					-- A class's own table is where its code builds it: a field it does not name is
					-- added by this write rather than refused, and the learning pass has already
					-- put it there. What the class does name is a promise the write has to keep,
					-- whichever spelling of the table it is written through.
					if destination:field(field) == nil and not buildsOwn then
						diagnostic.add(self, string.format("`%s` is not a field of %s", field,
								destination:name() or types.display(destination)),
							tree:start(target), tree:stop(target), nil, "missing-field")
					end
				elseif value then
					local actual = assignedTypeOf(valueIdx, position)
					local expected = wanted
					-- The field's signature names the receiver and the value written for it does not,
					-- which is every method: line them up before they are compared.
					if actual and types.isFn(actual) and types.isFn(wanted)
						and wanted:paramCount() == actual:paramCount() + 1
						and not types.mismatch(wanted:paramAt(1), held, "self") then
						local rest = {}
						local wantedCount = wanted:paramCount()
						for index = 2, wantedCount do rest[index - 1] = wanted:paramAt(index) end
						expected = types.fn(rest, wanted:returns(), wanted:isVariadic())
					end
					local message = actual and types.strictMismatch(expected, actual, field)
					if message then
						diagnostic.add(self, message, tree:start(value), tree:stop(value), nil, "type")
					elseif actual then
						noteUnsafeAny(self, expected, actual, tree:start(value), tree:stop(value))
					end
				end
			elseif target ~= nil and held and heldKind == KIND.object and not metatable and newindex == nil then
				-- A shape written in an annotation is a promise about its fields, the same way a
				-- class is. Only the annotation counts: a table a local built itself may grow.
				local variable = base and ctx.lookupIn(ctx.scopeAt(self, nodeStart), base, nodeStart)
				local declared = variable and variable.declared
				if declared and declared:kind() == KIND.object and not declared:metatable() then
					local wanted = declaredField(declared, field)
					local indexed = declared:indexed()
					local isShape = next(declared:fields() or {}) ~= nil
					if not wanted and indexed and indexed.key == "string" then wanted = indexed.type end
					if not wanted and isShape and not indexed then
						diagnostic.add(self, string.format("`%s` is not a field of %s", field,
								types.display(declared)),
							tree:start(target), tree:stop(target), nil, "missing-field")
					elseif wanted and value then
						local actual = assignedTypeOf(valueIdx, position)
						local message = actual and types.strictMismatch(wanted, actual, field)
						if message then
							diagnostic.add(self, message, tree:start(value), tree:stop(value), nil, "type")
						elseif actual then
							noteUnsafeAny(self, wanted, actual, tree:start(value), tree:stop(value))
						end
					end
				end
			end
		end
		end
	end

	-- A field a class keeps to itself is read only from that class, or, when it is protected,
	-- from a class that extends it. The read is judged against the method it sits in.
end

---@param ctx lye.analyzer.CheckContext
local function metatableChecks(ctx)
	local tree, self = ctx.tree, ctx.self
	local resolve, inferCtx = ctx.resolve, ctx.inferCtx
	local bodyOwner = ctx.bodyOwner
	-- Only an index node can read a field, so the parser's list of them is the walk: it is built
	-- once and shared, where walking every node in the document asked the kind of every node and
	-- allocated the list that held them.
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.index)) do
		local nodeStart, nodeStop = tree:start(node), tree:stop(node)
		if not reused(ctx, nodeStart, nodeStop) then
		local field = tree:field(node)
		if field and not tree:is(node, NODE_FLAG.METHOD) then
			local targetType = infer.at(inferCtx, tree:target(node))
			if targetType and targetType:kind() == KIND.class then
				local visibility = (targetType:visibility() or {})[field]
				if visibility == "private" or visibility == "protected" then
					-- The body the read is written in is the innermost function literal holding
					-- it, which the flow's span cache answers for an offset. Scanning every
					-- function of the document per reported read was quadratic on a file whose
					-- functions are many.
					local span = ctx.functionAt(self, nodeStart)
					local ownerId = span and bodyOwner[span.id] or nil
					local declaration = ownerId and ctx.declarationAt and ctx.declarationAt(ownerId) or nil
					local declarationName = declaration and declaration:name() or nil
					local inside = declarationName and declarationName:match("^([%w_%.]+)%s*[%.:]") or nil
					-- A class is often named with its package while its methods are written on the
					-- local table: `---@class lupa.Assets` over `local Assets = {}` is read by
					-- `function Assets:image()`, and that is the same class.
					local typeName = targetType:name()
					local short = typeName and typeName:match("([^%.]+)$")
					local allowed = inside == typeName or (inside ~= nil and inside == short)
					if not allowed and visibility == "protected" and inside ~= nil then
						---@cast inside string
						local ownType = resolve(inside)
						if not ownType and short and typeName then
							-- The same package prefix names the subclass: `lupa.Savings` for
							-- `function Savings:check()`.
							local prefix = typeName:match("^(.*%.)")
							if prefix then ownType = resolve(prefix .. inside) end
						end
						allowed = ownType ~= nil and types.satisfies(ownType, targetType)
					end
					if not allowed then
						diagnostic.add(self, string.format("'%s' is %s to %s", field, visibility,
								typeName), nodeStart, nodeStop, nil, "visibility")
					end
				end
			end
		end
		end
	end

	-- A call that never comes back makes what follows it in the same block dead. The statements of a
	-- block are the arena's unparented nodes, so a nested body is its own list.
end

---@param ctx lye.analyzer.CheckContext
local function deadCode(ctx)
	local tree, self = ctx.tree, ctx.self
	local inferCtx = ctx.inferCtx
	local scopeAt = ctx.scopeAt
	---@type table<lye.analyzer.Scope, integer[]>
	local dead = {}
	-- The chunk's statements are listed by the parser, so the walk is over statements rather than
	-- over every node in the document, and the scope is asked once per statement.
	for index = 1, tree:topLevelCount() do
		local node = tree:topLevelAt(index)
		-- A reused item's dead-code findings travelled with its cached result; only the statement
		-- this edit touched can add or remove one.
		if not reused(ctx, tree:start(node), tree:stop(node)) then
		local nodeStart = tree:start(node)
		local scope = scopeAt(self, nodeStart)
		---@type integer[]?
		local list = dead[scope]
		if not list then
			list = {}
			dead[scope] = list
		end
		list[#list + 1] = node
		end
	end
	--- The call a statement ends on, when that call never comes back: `error("x")`, and also
	--- `local value = error("x")`, whose declaration never finishes either.
	---@param node integer
	local function neverStatement(node)
		local kind = tree:kind(node)
		local call
		if kind == NODE_KIND.call then
			call = node
		elseif kind == NODE_KIND.localName or kind == NODE_KIND.assignment then
			local valueIdx = tree:valueIndex(node)
			if not valueIdx then
				local count = tree:childCount(node)
				valueIdx = count >= 1 and tree:childAt(node, count) or nil
			end
			if not valueIdx or tree:kind(valueIdx) ~= NODE_KIND.call then return nil end
			call = valueIdx
		else
			return nil
		end
		if infer.at(inferCtx, call):kind() ~= KIND.never then return nil end
		return callLabel(tree, call)
	end

	-- One comparator for every scope's list: a function made per scope inside this loop was one
	-- the trace compiler aborts on, and the order only needs the statements' start offsets.
	local starts = {}
	---@param left integer
	---@param right integer
	local function startOrder(left, right) return starts[left] < starts[right] end
	for _, list in pairs(dead) do
		for _, node in ipairs(list) do starts[node] = tree:start(node) end
		table.sort(list, startOrder)
		---@type string?
		local stopped
		---@type integer?
		local stopping
		for _, node in ipairs(list) do
			if not reused(ctx, tree:start(node), tree:stop(node)) then
			-- What cannot run is what comes *after* the call that never comes back. The call itself is
			-- not it, and a block lists a statement more than once — the call, and whatever the arena
			-- holds over the same span — so being a different node is not enough: the statement has to
			-- begin past the end of the one that stopped. Reading it by node identity reported the
			-- `error(...)` call as the thing that could not run, which is the opposite of true.
			if stopped ~= nil and stopping ~= nil then
				---@cast stopped string
				---@cast stopping integer
				if tree:start(node) > tree:stop(stopping) then
					diagnostic.add(self, string.format("%s never returns, so this cannot run", stopped),
						tree:start(node), tree:stop(node), 1, "dead-code")
					break
				end
			end
			stopped = neverStatement(node)
			stopping = stopped and node or nil
			end
		end
	end

	-- Arithmetic on a type that can never be a number cannot work at all, so it is an error rather
	-- than a guess — `"3" * 2` is exactly the case a reader should be told about.
end

---@param ctx lye.analyzer.CheckContext
local function arithmeticChecks(ctx)
	local tree, self = ctx.tree, ctx.self
	local ARITHMETIC = ctx.arithmetic
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.binary)) do
		local nodeStart, nodeStop = tree:start(node), tree:stop(node)
		if not reused(ctx, nodeStart, nodeStop) then
		local op = tree:op(node)
		if op and ARITHMETIC[op] then
			local leftIdx, rightIdx = tree:left(node), tree:right(node)
			local left = typeOfNode(ctx, leftIdx)
			local right = typeOfNode(ctx, rightIdx)
			-- A type that answers this operator with a metamethod decides what the operands may be, so the
			-- metamethod's parameters are what is checked.
			local metamethod = left and right and types.metamethodFor(op, left, right)
			if metamethod then
				-- A binary operator written with one parameter names the *other* operand:
				-- `---@operator add(number): number` is `self + number` or `number + self`, so the
				-- operand that declared the operator is the class itself and the parameter is what
				-- the operand written beside it has to be.
				local single = metamethod:paramCount() == 1
				local name = types.metamethodName(op)
				local onLeft = name ~= nil and left ~= nil and types.metamethod(left, name) == metamethod
				for position = 1, 2 do
					local operand = position == 1 and leftIdx or rightIdx
					---@type lye.Type?
					local wanted
					if single then
						local other = onLeft and 2 or 1
						if position == other then wanted = metamethod:paramAt(1) end
					else
						wanted = metamethod:paramAt(position)
					end
					---@type lye.Type?
					local actual = position == 1 and left or right
					if operand and wanted and actual and types.mismatch(wanted, actual, op) then
						diagnostic.add(self, string.format("'%s' takes %s on the %s, but this is %s", op,
								types.display(wanted), position == 1 and "left" or "right",
								types.display(actual)), tree:start(operand), tree:stop(operand), 1, "operator")
					end
				end
			else
				for position = 1, 2 do
					local operand = position == 1 and leftIdx or rightIdx
					local operandType = operand and typeOfNode(ctx, operand)
					if operandType and isNeverNumeric(operandType) then
						diagnostic.add(self, string.format("'%s' needs numbers, but this is a %s",
								op, types.display(types.widenLiteral(operandType))),
							tree:start(operand), tree:stop(operand), 1, "operator")
					end
				end
			end
		end
		end
	end

	-- An index with a computed key asks a value what it holds there. A class that declares an index
	-- signature answers — `size[1]` on a `size_t` is the mistake the C types exist to catch.
end

---@param ctx lye.analyzer.CheckContext
local function indexedReads(ctx)
	local tree, self = ctx.tree, ctx.self
	local inferCtx = ctx.inferCtx
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.index)) do
		if not reused(ctx, tree:start(node), tree:stop(node)) then
		local target = tree:target(node)
		local keyIdx = tree:key(node)
		if tree:is(node, NODE_FLAG.DYNAMIC) and target and keyIdx then
			local base = infer.at(inferCtx, target)
			local key = infer.at(inferCtx, keyIdx)
			-- A value whose metatable answers `__index`/`__newindex` can be indexed whatever its
			-- class declares: `lua.Table` is written `argTbl[0] = v` for that very reason, and the
			-- metamethod is the class saying it holds things at keys.
			local parent = tree:parent(node)
			local isWrite = parent and tree:kind(parent) == NODE_KIND.assignment
				and tree:target(parent) == node
			local answers = base and types.metamethod(base, isWrite and "__newindex" or "__index")
			-- C memory is read with a number: `int[2][1]` and `p[0]` are what the pointers and
			-- arrays a cdef declares are for, and the engine allows the index.
			if base and base:kind() == KIND.class and not base:indexed() and not answers
				and not types.isCData(base)
				and key and key:kind() == KIND.number then
				diagnostic.add(self, string.format("%s cannot be indexed by a number", types.describe(base)),
					tree:start(keyIdx), tree:stop(keyIdx), nil, "index")
			end
		end
		end
	end

	-- A reference is a node that names something: a bare name, a call target, an index base.
	-- The arena has one for each, so this never has to decide whether a name token is a use.
end

---@param ctx lye.analyzer.CheckContext
local function globalNames(ctx)
	local tree, self = ctx.tree, ctx.self
	local signatures = ctx.signatures
	local scopeAt, lookupIn = ctx.scopeAt, ctx.lookupIn
	local prepared = ctx.prepared
	local globals = {}
	-- The document's own signatures are iterated here; the definitions' names are the list the
	-- prelude kept, because the table itself is reached through this one rather than copied.
	for name in pairs(signatures) do
		---@cast name string
		if not name:find("[%.:]") then globals[name] = true end
	end
	for _, variable in ipairs(self.variables) do
		if variable.qualifier == "global" or variable.qualifier == "field" then
			globals[variable.name] = true
		end
	end
	-- A name a statement assigns is a global the file makes: `_ = x` and `M = {}` both define
	-- one, and neither is a declaration the parser records. The list is the one the analysis
	-- built its variables from, not a second walk of the document.
	for _, assignment in ipairs(ctx.assignments) do globals[assignment.name] = true end
	-- The definitions declare globals of their own: `arg`, `_VERSION`, and whatever else the
	-- standard library puts in the environment.
	for name in pairs(prepared and prepared.globalNames or {}) do globals[name] = true end
	-- Every name read is recorded, including one inside an item whose result was reused: an unused
	-- local is judged by all of its readers, and the reading items may be different ones. The
	-- incremental node list holds only the dirty items, so it cannot be the walk here; the
	-- parser's list of name nodes covers the whole document and needs no arena-wide scan.
	for at = 1, tree:kindCount(NODE_KIND.prefix) do
		local node = tree:kindAt(NODE_KIND.prefix, at)
		local name = tree:callee(node)
		if name then
			local start = tree:start(node)
			local found = lookupIn(scopeAt(self, start), name, start)
			if found then
				found.references[#found.references + 1] = start
				self.byStart[start] = found
			elseif not globals[name] and not reused(ctx, start, start + #name - 1) then
				-- A name nothing declares and nothing in the definitions declares either: the reader is asking
				-- for a global that is not there. A global assigned in this file is in `self.variables`.
				-- The reference is recorded whether or not the item is reused: an unused local is
				-- judged by all of its readers, and the reading items may be different ones.
				diagnostic.add(self, string.format("undefined global `%s`", name),
					start, start + #name - 1, 2, "undefined-global")
			end
		end
	end

	-- A local nothing reads is dead weight: a warning, not a hint, because an unread name is usually
	-- a mistake. A name starting with `_` is how a writer says they meant it.
end


--- A `---@param` has to name a parameter the function takes.
---
--- A name that is not one is a typo nothing else catches: the annotation is read, the parameter it
--- was meant for keeps whatever it would have had, and every call is then checked against a
--- signature describing a parameter the body does not have.
---@param ctx lye.analyzer.CheckContext
local function paramNames(ctx)
	local tree, self = ctx.tree, ctx.self
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		local declarationName = declaration:name()
		local signature = declarationName and ctx.signatures[declarationName] or nil
		-- The signature records which declaration its annotations were read from, and a name
		-- declared twice keeps only the last: checking the others would report their annotations
		-- against the wrong body.
		if signature and sameDeclaration(signature.declaration, declaration) and #signature.params > 0 then
			local body = declaration:valueIndex()
			if body and tree:kind(body) == NODE_KIND["function"] then
				local taken = {}
				for paramIndex = 1, tree:parameterCount(body) do
					taken[tree:declaration(tree:parameterIdAt(body, paramIndex)):name()] = true
				end
				for _, annotation in ipairs(signature.params) do
					local name = annotation.name
					-- `...` is how the variadic parameter is annotated, and it has no name of its own.
					-- The annotation can hang above a prose line and sit outside the item it
					-- describes, so its own span is what decides whether it was cached.
					if name and name ~= "..." and not taken[name]
						and not reused(ctx, annotation.nameStart or annotation.start,
							annotation.nameStop or annotation.stop) then
						diagnostic.add(self, string.format("`%s` is not a parameter of this function", name),
							annotation.nameStart or annotation.start, annotation.nameStop or annotation.stop,
							nil, "unknown-param")
				end
			end
		end
		end
	end

end

---@param ctx lye.analyzer.CheckContext
local function unusedLocals(ctx)
	for _, variable in ipairs(ctx.self.variables) do
		local unused = variable.qualifier == "local" and #variable.references == 0
			and not variable.name:match("^_")
		if unused then
			local declaration = variable.declaration
			if not ctx.self.isDefinition then
				diagnostic.add(ctx.self, string.format("unused local `%s`", variable.name),
					declaration:start(), declaration:stop(), 2, "unused-local")
			end
		end
	end

	-- The same field written by an assignment rather than declared. A callback's result crosses back
	-- into C, so a body that gives the wrong thing is reported against the signature it was cast to.
end

---@param ctx lye.analyzer.CheckContext
local function callbackReturns(ctx)
	local tree, self = ctx.tree, ctx.self
	local callbackReturns = ctx.callbackReturns
	local inferredReturnOf = ctx.inferredReturnOf
	local annotatedBodies = ctx.annotatedBodies
	for index, promised in pairs(callbackReturns) do
		---@cast index integer
		if not reused(ctx, tree:start(index), tree:stop(index)) then
		local inferred = inferredReturnOf(index)
		local gives = inferred and inferred ~= types.VOID
		local promisedKind = promised:kind()
		if not gives and promisedKind ~= KIND["nil"] and promisedKind ~= KIND.void then
			if not annotatedBodies[index] then
				self.diagnostics[#self.diagnostics + 1] = {
					message = string.format(
						"the C signature says this returns %s, but nothing is returned",
						types.display(promised)),
					severity = 1,
					start = tree:start(index), stop = tree:stop(index),
				}
			end
		elseif gives and promisedKind ~= KIND["nil"] and promisedKind ~= KIND.void then
			-- A callback the C says returns nothing may still return a value: the engine discards
			-- it, so there is nothing to be wrong about.
			---@cast inferred lye.Type
			local message = types.strictMismatch(promised, inferred, "the result")
			if message then
				self.diagnostics[#self.diagnostics + 1] = {
					message = message, severity = 1,
					start = tree:start(index), stop = tree:stop(index),
				}
			end
		end
		end
	end

	-- What this file gives a caller: a top-level `return { ... }` is what a module is, and its type
	-- is what `require("this.file")` means elsewhere. Read after typing, so its names are settled.

	-- The module's own type, published so a `require` of this file resolves to it. Typed after the
	-- rounds, like every other read, so the names it is built from are settled.
end

--- What this file gives a caller: a top-level `return { ... }` is what a module is, and its type
--- is what `require("this.file")` means elsewhere. Read after typing, so its names are settled.
---@param ctx lye.analyzer.CheckContext
local function moduleExport(ctx)
	local tree = ctx.tree
	for index = 1, tree:kindCount(NODE_KIND.returnStmt) do
		local node = tree:kindAt(NODE_KIND.returnStmt, index)
		-- Top level means the scope it is written in is the file's own: `parent` says which node was
		-- being built, which a statement inside a function body also answers with the root.
		if ctx.scopeAt(ctx.self, tree:start(node)) == ctx.self.root and not ctx.self.module then
			local firstIdx = tree:childCount(node) >= 1 and tree:childAt(node, 1) or nil
			if firstIdx ~= nil then
				-- A definition file returns the table it declares, and that table is the class the
				-- annotations describe: `bit = {}` followed by `return bit` is `bitlib`. The
				-- analyzer's own typing of a global declaration is an object it grows from
				-- assignments, not the class, so the definitions' answer is asked first.
				local name = tree:kind(firstIdx) == NODE_KIND.prefix and tree:callee(firstIdx) or nil
				-- Only a definition file's global backing table is the class: a document's own
				-- `local bit = {}` shadows the library and must answer as the value it built.
				local className = ctx.self.isDefinition and name
					and ctx.prepared and ctx.prepared.globals and ctx.prepared.globals[name]
				local classType = className and ctx.resolve(className)
				local held = classType or infer.at(ctx.inferCtx, firstIdx)
				-- A function written onto the table carries its annotation on the declaration, not
				-- in the callable the body built. The table the body grew holds the inferred one,
				-- and a caller requiring this file read the body's type as the contract: a
				-- `---@return boolean` over a body returning `1 + 1` became `2` on the other side.
				-- `className` is `false` rather than nil when the file declares no class, so a
				-- `classType == nil` test here skipped every ordinary document.
				if not classType and name ~= nil and held ~= nil and held:kind() == KIND.object then
					---@cast name string
					---@cast held lye.Type
					local fields, rewritten = {}, false
					for field, fieldType in pairs(held:fields() or {}) do
						---@cast field string
						fields[field] = fieldType
						local signature = ctx.signatures[name .. "." .. field]
							or ctx.signatures[name .. ":" .. field]
						local declaration = signature and signature.declaration
						local variable = declaration and ctx.byDeclaration[declaration:index()]
						local declared = variable and variable.declared
						if declared == nil and signature ~= nil and declaration ~= nil
							and (#signature.params > 0 or signature.returns ~= nil) then
							-- A field function's contract is the `@param`/`@return` block above it,
							-- not only what its body happened to do: another file reads these values.
							declared = ctx.signatureTypeOf(declaration, signature)
						end
						-- A field function the annotations name only parameters for has no declared
						-- callable of its own; the body's settled one is the contract then. Its
						-- result still has to cross the module boundary: a body that always raises
						-- exports `never`, not the unknown the field was written as.
						if declared == nil and signature ~= nil and declaration ~= nil
							and signature.returns == nil and types.isFn(fieldType) then
							declared = fieldType
						end
						-- The block above the field function is its contract, `@param` and
						-- `@return` both: a caller in another file reads these values. A signature
						-- that names parameters but no result promises nothing about one, so the
						-- body's settled result is published in a copy of the callable.
						local hasResult = signature ~= nil and signature.returns ~= nil
						if declared ~= nil and types.isFn(declared) then
							local settled = declared:returns()
							if not hasResult
							and (settled == nil or types.isMutable(settled) or settled:kind() == KIND.unknown) then
								local valueIdx = declaration and declaration:valueIndex()
								local values = valueIdx and ctx.inferredValuesOf(valueIdx) or nil
								local inferred = values and values[1] or nil
								if inferred ~= nil and not types.isMutable(inferred) then
									local published = types.copy(declared)
									if published ~= nil then
										published:setReturns(inferred)
										if values ~= nil and #values > 1 then
											local list = {}
											for index, value in ipairs(values) do list[index] = value end
											published:setValues(list)
										end
										declared = published
									end
								end
							end
							fields[field] = declared
							rewritten = true
						end
					end
					if rewritten then
						-- A rewritten contract is still the shape the module's table constructor
						-- built: the write map and the learned-field set are what say which fields a
						-- value is guaranteed to have, and a fresh object without them reads every
						-- module field as possibly nil.
						local isInferred = held:isInferred()
						local added, writes = held:addedFields(), held:fieldWrites()
						local literals, widened = held:literalFields(), held:widenedFields()
						local rebuilt = types.object(fields, held:indexed())
						rebuilt:setFlag(FLAG.INFERRED, isInferred)
						if type(added) == "table" then rebuilt:setAddedFields(added) end
						if type(writes) == "table" then rebuilt:setFieldWrites(writes) end
						if type(literals) == "table" then rebuilt:setLiteralFields(literals) end
						if type(widened) == "table" then rebuilt:setWidenedFields(widened) end
						held = rebuilt
					end
				end
				ctx.self.module = held
			end
		end
end
end


checks.moduleExport = moduleExport

--- A value nothing is known about, or `any`. Both may be used by the type rules, but a use the
--- analysis cannot check is what `unknownUses` reports: an error for `unknown`, and `unsafe-any`
--- for `any`. Returning or storing either is not a use.
---@param held lye.Type?
local function settledUnknown(held)
	if not held then return false end
	---@cast held lye.Type
	local kind = held:kind()
	if kind == KIND.union then
		for index = 1, held:memberCount() do
			if settledUnknown(held:memberAt(index)) then return true end
		end
		return false
	end
	if kind == KIND.any then return true end
	if kind ~= KIND.unknown then return false end
	return not types.isMutable(held)
end

--- The values a type can be when it is written as one or more string literals, or nil when it
--- names a wider family. `type()` returns such a union, and comparing it with anything outside it
--- cannot be true.
---@param held lye.Type?
---@return table<string, boolean>?
local function literalStrings(held)
	if not held then return nil end
	---@param member lye.Type
	local function one(member)
		if member:kind() ~= KIND.extern then return nil end
		local name = member:name()
		if type(name) ~= "string" then return nil end
		local first, last = name:sub(1, 1), name:sub(-1)
		if (first == '"' or first == "'") and last == first then return types.display(member) end
	end
	if held:kind() == KIND.union then
		local out = {}
		for index = 1, held:memberCount() do
			local written = one(held:memberAt(index))
			if not written then return nil end
			out[written] = true
		end
		return out
	end
	local written = one(held)
	return written and { [written] = true } or nil
end

--- A string literal compared against a union of string literals must be one of them. The case that
--- matters is `type(x) == "f"`: `type` can only answer one of its named results, so the comparison
--- is a mistake rather than a test that is simply false.
---@param ctx lye.analyzer.CheckContext
local function comparisonChecks(ctx)
	local tree, self, inferCtx = ctx.tree, ctx.self, ctx.inferCtx
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.binary)) do
		if not reused(ctx, tree:start(node), tree:stop(node)) then
		local op = tree:op(node)
		if op == "==" or op == "~=" or op == "!=" then
			local left, right = tree:left(node), tree:right(node)
			local literal, other, otherIdx
			if left and tree:kind(left) == NODE_KIND.string then
				literal, other, otherIdx = left, right, right
			elseif right and tree:kind(right) == NODE_KIND.string then
				literal, other, otherIdx = right, left, left
			end
			if literal and tree:value(literal) and other and otherIdx then
				-- A name is read through its variable: inference may have cached the placeholder it
				-- had before the variable settled, and an earlier pass saw only one of its writes.
				---@type lye.Type?
				local held
				if tree:kind(other) == NODE_KIND.prefix then
					local callee = tree:callee(other)
					if callee then
						local start = tree:start(other)
						local variable = ctx.lookupIn(ctx.scopeAt(self, start), callee, start)
						if variable then held = ctx.typeAt(self, variable, start) end
					end
				end
				local allowed = literalStrings(held or infer.at(inferCtx, otherIdx))
				-- A guard around the read narrows the value in this branch, and the comparison then
				-- asks whether the literal is one the *field* can be, not one this branch left of
				-- it: after `if x.variant == "number"` the other members are gone from the narrowed
				-- union, and comparing against one of them is dead code rather than a type error.
				-- The declared type of the base answers it, and a field of a union is the union of
				-- that field over its members — `fieldOf` stops at the first member that has it.
				local otherField = tree:kind(other) == NODE_KIND.index and tree:field(other) or nil
				local otherTarget = otherField and tree:target(other) or nil
				if allowed and otherField and otherTarget then
					local named = tree:kind(otherTarget) == NODE_KIND.prefix and tree:callee(otherTarget) or nil
					local variable = named and (function()
						local start = tree:start(otherTarget)
						return ctx.lookupIn(ctx.scopeAt(self, start), named, start)
					end)() or nil
					local declared = variable and variable.declared
					-- An optional base still has the field on the values it does hold; the nil is
					-- the absent value, and what the comparison asks about is what a reader has.
					local present = declared and (types.excludeType(declared, types.NIL_TYPE) or declared)
					local fieldType = present and types.indexResult(present, otherField)
					local every = fieldType and literalStrings(fieldType)
					if every then
						for value in pairs(every) do allowed[value] = true end
					end
				end
				if allowed then
					local value = tree:value(literal)
					---@cast value string
					local written = types.display(types.stringValue(value))
					-- Every spelling the value can be is one the target narrowed an expression to:
					-- the value is the analysis target's answer, and comparing it against another
					-- platform's spelling guards the targets this analysis is not reading.
					local isFoldedSpelling = false
					local folded = inferCtx.foldedLiterals
					if folded and next(folded) ~= nil then
						isFoldedSpelling = true
						for spelling in pairs(allowed) do
							if not folded[spelling] then
								isFoldedSpelling = false
								break
							end
						end
					end
					if not allowed[written] and not isFoldedSpelling then
						local isTypeCall = tree:kind(other) == NODE_KIND.call
							and tree:calleeId(other) == STR.type
						local message = isTypeCall
							and string.format("%s is not a type `type` can return", written)
							or string.format("%s is not one of the values this comparison allows", written)
						diagnostic.add(self, message, tree:start(literal), tree:stop(literal), 1, "type")
					end
				end
			end
		end
		end
	end
end

--- Whether a type can be nil. `void` is the absence of a value in the same way, and a union may
--- hold either member.
---@param held lye.Type?
---@return boolean
local function mayBeNil(held)
	if not held then return false end
	local kind = held:kind()
	if kind == KIND["nil"] or kind == KIND.void then return true end
	if kind == KIND.union then
		for index = 1, held:memberCount() do
			if mayBeNil(held:memberAt(index)) then return true end
		end
	end
	return false
end

--- Whether every value of a type is nil, so an access cannot be guarded by a value being there.
---@param held lye.Type?
local function isNil(held)
	if held == nil then return false end
	local kind = held:kind()
	return kind == KIND["nil"] or kind == KIND.void
end

--- Whether a type is a string: the `string` family or one string value, which is what a literal is.
---@param held lye.Type?
local function isStringish(held)
	return held ~= nil and (held:kind() == KIND.string or types.stringValueOf(held) ~= nil)
end

-- The values each operator takes when no metamethod answers for it. `..` and the comparisons
-- accept numbers and strings, `#` takes a length, and unary `-` converts a numeric string.
local CONCAT_KINDS = { [KIND.number] = true, [KIND.string] = true }
local COMPARE_KINDS = { [KIND.number] = true, [KIND.string] = true }
local LENGTH_KINDS = { [KIND.string] = true, [KIND.table] = true, [KIND.object] = true, [KIND.array] = true }
local NEGATE_KINDS = { [KIND.number] = true, [KIND.string] = true }
local COMPARISONS = { ["<"] = true, ["<="] = true, [">"] = true, [">="] = true }
local NUMBER_KINDS = { [KIND.number] = true }
local PASSES_NIL = { ["and"] = true, ["or"] = true, ["=="] = true, ["~="] = true, ["!="] = true, ["??"] = true }

--- Whether a value can never be what an operator takes. A union is only never when every member
--- is; `any`, an unsettled unknown, a named external and a class may stand for a metamethod, and
--- nothing is claimed about them.
---@param held lye.Type
---@param kinds table<integer, boolean> the kind ids the operator takes
local function neverOneOf(held, kinds)
	local kind = held:kind()
	if kind == KIND.union then
		local count = held:memberCount()
		if count == 0 then return false end
		for index = 1, count do
			if not neverOneOf(held:memberAt(index), kinds) then return false end
		end
		return true
	end
	-- A string value is a string, and one that spells a number is also what arithmetic coerces.
	local value = types.stringValueOf(held)
	if value ~= nil then
		return kinds[KIND.string] ~= true and not (kinds[KIND.number] and tonumber(value) ~= nil)
	end
	if kind == KIND.any or kind == KIND.unknown or kind == KIND.extern
		or kind == KIND.class or kind == KIND.intersection or kind == KIND.never then
		return false
	end
	return kinds[kind] ~= true
end

--- The kind a comparison decides between, when the value has one: `<` compares two numbers or
--- two strings, and any other pairing needs a metamethod.
---@param held lye.Type
---@return string?
local function compareKind(held)
	if held:kind() == KIND.number then return "number" end
	if isStringish(held) then return "string" end
end

--- What a value is, for an operator message: "a number", "a table", "nil". A literal type
--- prints as its own value, which reads wrong in "this is 5".
---@param held lye.Type
---@return string
local function operatorKind(held)
	local kind = held:kind()
	if kind == KIND["nil"] or kind == KIND.void then return "nil" end
	if kind == KIND.table or kind == KIND.object or kind == KIND.array then return "a table" end
	if isStringish(held) then return "a string" end
	if kind == KIND.number then return "a number" end
	if kind == KIND.boolean then return "a boolean" end
	if kind == KIND.fn then return "a function" end
	return types.display(held)
end

--- Operators on values that can never take them, and operands that may be absent. Arithmetic
--- has its own check; this covers concatenation, the comparisons, the unary operators and the
--- compound assignments, all of which can fail before a value is ever read.
---@param ctx lye.analyzer.CheckContext
local function operatorChecks(ctx)
	local tree, self = ctx.tree, ctx.self
	local ARITHMETIC = ctx.arithmetic

	---@param op string
	---@param operand integer
	---@param held lye.Type
	---@param takes string
	local function reportOperand(op, operand, held, takes)
		if reused(ctx, tree:start(operand), tree:stop(operand)) then return end
		diagnostic.add(self, string.format("'%s' needs %s, but this is %s", op, takes, operatorKind(held)),
			tree:start(operand), tree:stop(operand), 1, "operator")
	end

	--- A value that may be absent fails the operator before it computes anything. The nil-read
	--- diagnostic is the one a field read on an optional already uses.
	---@param operandIdx integer?
	---@param held lye.Type?
	local function reportOptional(operandIdx, held)
		if not held or not mayBeNil(held) or isNil(held) or types.isOpaque(held) then return end
		local operand = operandIdx
		if not operand or tree:is(operand, NODE_FLAG.SAFE) then return end
		-- A read on an optional base is reported by `nilReads`, which owns the target as well.
		local kind = tree:kind(operand)
		if kind == NODE_KIND.index or kind == NODE_KIND.call then
			local target = tree:target(operand)
			local base = target and typeOfNode(ctx, target)
			if base and mayBeNil(base) and not types.isOpaque(base) then return end
		end
		if reused(ctx, tree:start(operand), tree:stop(operand)) then return end
		diagnostic.add(self, "this value may be nil", tree:start(operand), tree:stop(operand), 1, "nil-read")
	end

	for _, node in ipairs(ctx.nodesOf(NODE_KIND.binary)) do
		local op = tree:op(node)
		local nodeStart, nodeStop = tree:start(node), tree:stop(node)
		if op and not reused(ctx, nodeStart, nodeStop) then
			local leftIdx, rightIdx = tree:left(node), tree:right(node)
			local left = typeOfNode(ctx, leftIdx)
			local right = typeOfNode(ctx, rightIdx)
			if left and right then
				if not PASSES_NIL[op] then
					reportOptional(leftIdx, left)
					reportOptional(rightIdx, right)
				end
				local metamethod
				if op == ".." then
					metamethod = types.metamethodFor("..", left, right)
				elseif COMPARISONS[op] then
					metamethod = types.metamethodFor(op, left, right)
					-- `a > b` is `b < a` and `a >= b` is `b <= a`: Lua asks the right operand's
					-- metamethod first, so the operands swap for those spellings.
					if metamethod == nil and op == ">" then metamethod = types.metamethodFor("<", right, left) end
					if metamethod == nil and op == ">=" then metamethod = types.metamethodFor("<=", right, left) end
				end
				if metamethod == nil then
					if op == ".." then
						local leftNode, rightNode = leftIdx, rightIdx
						local leftBad = leftNode and neverOneOf(left, CONCAT_KINDS)
						local rightBad = rightNode and neverOneOf(right, CONCAT_KINDS)
						if leftBad then
							reportOperand(op, leftNode, left, "strings or numbers")
						elseif rightBad then
							reportOperand(op, rightNode, right, "strings or numbers")
						end
					elseif COMPARISONS[op] then
						local leftKind, rightKind = compareKind(left), compareKind(right)
						local bad
						if leftKind and rightKind then
							bad = leftKind ~= rightKind
						elseif leftKind then
							bad = neverOneOf(right, COMPARE_KINDS)
						elseif rightKind then
							bad = neverOneOf(left, COMPARE_KINDS)
						else
							bad = neverOneOf(left, COMPARE_KINDS) and neverOneOf(right, COMPARE_KINDS)
						end
						if bad then
							diagnostic.add(self, string.format(
								"'%s' needs two numbers or two strings, but this compares %s with %s",
								op, types.display(types.widenLiteral(left)), types.display(types.widenLiteral(right))),
								nodeStart, nodeStop, 1, "operator")
						end
					end
				end
			end
		end
	end

	for _, node in ipairs(ctx.nodesOf(NODE_KIND.unary)) do
		local op = tree:op(node)
		if (op == "#" or op == "-") and not reused(ctx, tree:start(node), tree:stop(node)) then
			---@cast op string
			local operandIdx = tree:operand(node)
			local held = typeOfNode(ctx, operandIdx)
			local operand = operandIdx
			if held and operand then
				local metamethod = types.metamethodFor(op == "-" and "unary-" or "#", held, held)
				if not metamethod then
					if mayBeNil(held) and not isNil(held) then
						reportOptional(operandIdx, held)
					elseif neverOneOf(held, op == "#" and LENGTH_KINDS or NEGATE_KINDS) then
						reportOperand(op, operand, held, op == "#" and "a table or a string" or "a number")
					end
				end
			end
		end
	end

	-- `x += y` computes `x + y` and stores it back, so the operator's rules are the ones the
	-- binary form has. The parser writes the assignment with the operator it names, and the
	-- target is the left operand.
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.assignment)) do
		local written = tree:op(node)
		if written and written ~= "=" and not reused(ctx, tree:start(node), tree:stop(node)) then
			local op = written:sub(1, -2)
			---@cast op string
			local targetIdx, valueIdx = tree:target(node), tree:valueIndex(node)
			local target, value = targetIdx, valueIdx
			if target and value and (ARITHMETIC[op] or op == "..") then
				local left, right = typeOfNode(ctx, targetIdx), typeOfNode(ctx, valueIdx)
				if left and right then
					reportOptional(targetIdx, left)
					reportOptional(valueIdx, right)
					local metamethod = types.metamethodFor(op, left, right)
					if not metamethod then
						if op == ".." then
							if neverOneOf(left, CONCAT_KINDS) then
								reportOperand(op, target, left, "strings or numbers")
							elseif neverOneOf(right, CONCAT_KINDS) then
								reportOperand(op, value, right, "strings or numbers")
							end
						elseif neverOneOf(right, NUMBER_KINDS) then
							reportOperand(op, value, right, "numbers")
						elseif neverOneOf(left, NUMBER_KINDS) then
							reportOperand(op, target, left, "numbers")
						end
					end
				end
			end
		end
	end
end

--- Reading a field of a value that may be absent, or calling one, fails at runtime. The checker
--- reads the type the value has there: a name narrowed by a guard or a write is not optional at
--- the read. `?.` is the access that says the absence is allowed, and its result is optional in turn.
---@param ctx lye.analyzer.CheckContext
local function nilReads(ctx)
	local tree, self = ctx.tree, ctx.self

	---@param node integer
	---@param target lye.Type
	local function report(node, target)
		if reused(ctx, tree:start(node), tree:stop(node)) then return end
		local message = isNil(target) and "this value is nil" or "this value may be nil"
		diagnostic.add(self, message, tree:start(node), tree:stop(node), 1, "nil-read")
	end

	---@param node integer
	local function check(node)
		local targetIdx = tree:target(node)
		if not tree:inSafeChain(node) and targetIdx then
			local target = typeOfNode(ctx, targetIdx)
			if target and mayBeNil(target) and not types.isOpaque(target) then report(node, target) end
		end
	end

	-- A target read is an index or a call; the parser lists both kinds, so the walk is over them
	-- rather than over every node in the document.
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.index)) do check(node) end
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.call)) do check(node) end
end

--- A value that is not a function and answers no `__call` cannot be called; a value with no
--- `__index` cannot be indexed. A class, a named external, an `any` and an unknown may carry the
--- metamethod or stand for anything, so only the primitives and the plain tables are reported.
---@param held lye.Type
local function notCallable(held)
	if types.isFn(held) or types.metamethod(held, "__call") then return false end
	local kind = held:kind()
	return kind == KIND["nil"] or kind == KIND.void or kind == KIND.number or isStringish(held)
		or kind == KIND.boolean or kind == KIND.table or kind == KIND.object or kind == KIND.array
end

---@param held lye.Type
local function notIndexable(held)
	if types.metamethod(held, "__index") or types.metamethod(held, "__newindex") then return false end
	local kind = held:kind()
	return kind == KIND["nil"] or kind == KIND.void or kind == KIND.number or kind == KIND.boolean
end

--- The type named in a message: "nil", "a number", "a table".
---@param held lye.Type
local function accessKind(held)
	local kind = held:kind()
	if kind == KIND["nil"] or kind == KIND.void then return "nil" end
	if kind == KIND.object or kind == KIND.array or kind == KIND.table then return "a table" end
	if isStringish(held) then return "a string" end
	if kind == KIND.number then return "a number" end
	if kind == KIND.boolean then return "a boolean" end
	local name = KIND_NAME[kind]
	return name and ("a " .. name) or types.display(held)
end

--- `5()`, `false.x`, `local a = nil; a()`: an operation the value cannot answer. A method call
--- is not checked against its receiver, because the callable is the field the receiver answers
--- with, and calling a value of an unknown type is `unknownUses`'s report.
---@param ctx lye.analyzer.CheckContext
local function accessChecks(ctx)
	local tree, self, inferCtx = ctx.tree, ctx.self, ctx.inferCtx

	---@param node integer
	---@param message string
	local function report(node, message)
		if reused(ctx, tree:start(node), tree:stop(node)) then return end
		local code = tree:kind(node) == NODE_KIND.call and "call" or "index"
		diagnostic.add(self, message, tree:start(node), tree:stop(node), 1, code)
	end

	for _, node in ipairs(ctx.nodesOf(NODE_KIND.call)) do
		local targetIdx = tree:target(node)
		if not tree:is(node, NODE_FLAG.SAFE) and targetIdx then
			-- A field call is the field the target answers with; a plain call is the target
			-- itself, which `calleeTypeOf` reports as nil when it is not callable at all.
			local field = tree:field(node)
			local callee
			if field then
				local base = typeOfNode(ctx, targetIdx)
				-- A `:` call has no index node for its method name, so the receiver's own
				-- indexability is asked here; `b:upper()` would fail before it could call.
				if base and notIndexable(base) then
					report(node, string.format("cannot index %s", accessKind(base)))
				end
				-- A string answers fields through the library, not through a value: without the
				-- definitions nothing is known about them, and with them the missing-field check
				-- names the one that is not there.
				if isStringish(base) then callee = nil
				else
					callee = infer.calleeTypeOf(inferCtx, node)
					-- A field the receiver does not have is the missing-field check's report, and
					-- calling the nil it reads as says the same thing a second time.
					if callee and isNil(callee) and base and types.fieldOf(base, field) == nil then
						callee = nil
					end
				end
			else
				callee = typeOfNode(ctx, targetIdx)
			end
			if callee and notCallable(callee) then
				report(node, string.format("cannot call %s", accessKind(callee)))
			end
		end
	end

	for _, node in ipairs(ctx.nodesOf(NODE_KIND.index)) do
		local targetIdx = tree:target(node)
		if not tree:is(node, NODE_FLAG.SAFE) and targetIdx then
			local target = typeOfNode(ctx, targetIdx)
			local parent = tree:parent(node)
			local isWrite = parent ~= nil and tree:kind(parent) == NODE_KIND.assignment
				and tree:target(parent) == node
			-- A read through a name that may be absent is the nil-read check's report; a write (or
			-- a value that is not a name) has no such check.
			local named = tree:kind(targetIdx) == NODE_KIND.prefix and tree:calleeId(targetIdx) ~= 0
			local nilHandled = isNil(target) and not isWrite and named
			local nilReported = target ~= nil and notIndexable(target)
				and (not isNil(target) or not nilHandled)
			if nilReported then
				report(node, string.format("cannot index %s", accessKind(target --[[@as lye.Type]])))
			elseif isStringish(target) and isWrite then
				-- A string's metatable answers reads; it has no `__newindex`, so a write fails.
				report(node, "cannot index a string")
			elseif target ~= nil then
				-- A written key of the other family is outside the index signature: `ffi.array`
				-- and `table<number, T>` are indexed by a number, so `a["0"]` is the runtime
				-- error the annotation already said would happen. Only a key whose type is
				-- settled here is judged; one that may be either is not a contradiction.
				local keyIdx = tree:key(node)
				local key = keyIdx and typeOfNode(ctx, keyIdx) or nil
				local targetKind = target:kind()
				-- A constructor's signature is a reading of the keys it happens to hold, and a
				-- string key that names one of its fields is that field; only a value whose index
				-- family was declared is a promise the key can contradict.
				local declared = targetKind == KIND.class or not target:isInferred()
				local indexed = declared and (targetKind == KIND.class or targetKind == KIND.object
					or targetKind == KIND.array) and target:indexed() or nil
				if key ~= nil and indexed ~= nil then
					local keyText
					if keyIdx ~= nil and tree:kind(keyIdx) == NODE_KIND.string then
						local written = tree:value(keyIdx)
						if type(written) == "string" then keyText = written end
					end
					local named = keyText ~= nil and types.fieldOf(target, keyText) ~= nil
					local keyKind = indexed.key
					-- Only a numeric index is a promise Lua's own tables are not: a string key on
					-- `ffi.array` or a declared `table<number, T>` is a key the value cannot hold.
					-- The other direction is legal Lua for any table, so it is not reported.
					if not named and (keyKind == "integer" or keyKind == "number")
					and types.satisfies(key, types.STRING)
					and not types.satisfies(key, types.NUMBER) then
						report(node, string.format("cannot index %s with a string", types.display(target)))
					end
				end
			end
		end
	end
end

--- The table a string's metatable sends a field read to. A document may be read with definitions
--- that do not declare it, and then nothing is known about the fields a string has.
---@param ctx lye.analyzer.CheckContext
local function stringLibrary(ctx)
	local library = ctx.resolve("string")
	if library then
		local kind = library:kind()
		if kind == KIND.class or kind == KIND.object then return library end
	end
end

--- Whether an object-shaped member declares the field a read asks for. An index signature of
--- string keys answers for every name, and `nil` is not a shape that can answer.
---@param member lye.Type
---@param field string
---@param depth integer? how many metatables were followed already
local function fieldKnown(member, field, depth)
	depth = depth or 0
	if depth > 8 then return nil end
	local kind = member:kind()
	if kind == KIND["nil"] then return nil end
	-- A table literal with no shape yet is a table being built: a read of a field it does not
	-- name says nothing about the field not existing.
	if types.isUnknownShape(member) then return nil end
	if kind == KIND.intersection then
		local unknown
		for index = 1, member:memberCount() do
			local known = fieldKnown(member:memberAt(index), field, depth + 1)
			if known == true then return true end
			if known == nil then unknown = true end
		end
		return unknown and nil or false
	end
	if kind == KIND.object then
		if member:field(field) then return true end
		-- A map is a lookup, not a shape: a name read from it is one of the keys it holds.
		local indexed = member:indexed()
		if indexed ~= nil then return true end
		-- A read the object does not carry goes to its metatable's `__index`; a function there
		-- answers with a value nothing here can know, so only a table can be followed.
		local metatable = member:metatable()
		if metatable then
			local metatableKind = metatable:kind()
			local index
			if metatableKind == KIND.object or metatableKind == KIND.class then
				local fields = metatable:fields()
				index = fields and fields.__index
			end
			if not index then return fieldKnown(metatable, field, depth + 1) end
			if index:kind() ~= KIND.fn then return fieldKnown(index, field, depth + 1) end
			return nil
		end
		return false
	end
	if kind == KIND.class then
		if member:field(field) then return true end
		-- A parent declared in another file is a type beside this class, not a field of it.
		for index = 1, member:parentCount() do
			if fieldKnown(member:parentAt(index), field, depth + 1) == true then return true end
		end
		-- An index signature can answer a name the class did not declare.
		local indexed = member:indexed()
		if indexed and indexed.key == "string" then return nil end
		-- A class carries the metatable a `setmetatable` gave it. Reading through its `__index`
		-- is how an instance finds the class's methods, and the answer is as knowable as the
		-- table it lands in — a metatable naming this class is the class itself.
		local metatable = member:metatable()
		if metatable and metatable ~= member then
			local metatableKind = metatable:kind()
			local index
			if metatableKind == KIND.object or metatableKind == KIND.class then
				local fields = metatable:fields()
				index = fields and fields.__index
			end
			if not index then return fieldKnown(metatable, field, depth + 1) end
			if index:kind() ~= KIND.fn then return fieldKnown(index, field, depth + 1) end
			return nil
		end
		-- A class with no fields at all is a marker or a build target; leave it open. One with a
		-- declared shape is a promise, and a write to a missing field is already reported.
		if member:fieldCount() > 0 then return false end
		return nil
	end
	return nil
end

--- Whether a shape is a plain object literal small enough to reason about. The analyzer's own
--- type descriptions are wide tagged unions; a missing-field report there is a narrowing question,
--- not a shape question, and it is left to the branch checks.
---@param member lye.Type
local function simpleShape(member)
	if member:kind() ~= KIND.object or member:field("variant") then return false end
	return member:fieldCount() <= 3
end

--- A field read on a shape that never declared it is a mistake, and so is a read on a union where
--- only some members have the field: `u.a` on `{ a: number } | { b: string }` gives `number` for a
--- value that may be the other shape. A class is checked through the fields its type already has;
--- a method declared in another file may not be in this file's class type, so a colon call is left
--- alone. A bare `table` says nothing about its members.
---@param ctx lye.analyzer.CheckContext
local function missingFieldReads(ctx)
	local tree, self, inferCtx = ctx.tree, ctx.self, ctx.inferCtx
	--- The problem a read of `field` on `target` has, or nil when the read is sound. A dot read
	--- and a colon call ask the same question of the same shape, so both paths use this answer.
	---@param target lye.Type?
	---@param field string
	---@param isCall boolean? the read is the method a colon call asks for
	---@return string? message
	local function fieldProblem(target, field, isCall)
		if isStringish(target) then
			-- A string reads its metatable's `__index` table, which is the `string` library.
			-- A name the library does not declare reads nil, so it is not a method.
			local library = stringLibrary(ctx)
			if library ~= nil and field:sub(1, 2) ~= "__" and not types.fieldOf(library, field) then
				return string.format("`%s` is not a field of string", field)
			end
			return nil
		end
		if target == nil or types.isOpaque(target) or types.isUnknownShape(target) then return nil end
		---@cast target lye.Type
		local has, missing, checkable = false, false, true
		local targetKind = target:kind()
		local isUnion = targetKind == KIND.union
		-- A union of shapes read from table constructors is a list of object literals:
		-- one member may carry a field the others do not, and a read of it is nil on
		-- the rest rather than a mistake. This is how a program builds a heterogeneous
		-- list, and TypeScript normalizes an object literal the same way. A declared
		-- union stays strict, because its members were written down as the alternatives.
		local isInferredUnion = isUnion and types.isInferredUnion(target)
		if isUnion and not isInferredUnion then
			for index = 1, target:memberCount() do
				local member = target:memberAt(index)
				local memberKind = member:kind()
				if memberKind == KIND.class then
					-- A class can grow a field from a method at runtime, and a union read
					-- is a discriminant question for the branch checks, not a shape check.
					checkable = false
					break
				end
				if memberKind ~= KIND.object and memberKind ~= KIND["nil"] then
					-- A union of callable, array, conditional, extern and object members
					-- is a description of a value, not a shape: the field may belong to
					-- whichever member the branch narrowed to.
					checkable = false
					break
				end
				if not simpleShape(member) and memberKind ~= KIND["nil"] then
					checkable = false
					break
				end
			end
		end
		if isUnion then
			if checkable and not isInferredUnion then
				for index = 1, target:memberCount() do
					local member = target:memberAt(index)
					local known = fieldKnown(member, field)
					if known == true then has = true elseif known == false then missing = true end
				end
			end
		else
			local known = fieldKnown(target, field)
			local mapped = targetKind == KIND.object and target:metatable() ~= nil
			-- A method another file declares is missing from this file's copy of the class, and a
			-- `:` call cannot tell that from a typo. Only a class the workspace index filled in is
			-- complete; a batch check has no index, and `lye.lexer.Lexer`'s methods are declared as
			-- fields the analyzer learns, not on the class type a reader resolves.
			local classKnown = targetKind ~= KIND.class or not isCall
				or (self.methodsComplete and (target:isFromDocument() or target:hasWorkspaceMethods()))
			-- A colon call is only sure of a shape the document built itself: the fields other code
			-- wrote later are learned here. A shape an annotation or a cast names is a view, and a
			-- method on it may be declared where the view cannot see.
			local shapeKnown = simpleShape(target) and (not isCall or target:isInferred())
			if known == false and (shapeKnown or (targetKind == KIND.class and classKnown) or mapped) then
				missing = true
			end
		end
		if missing and has then
			return string.format("`%s` is not a field of every member of this union", field)
		elseif missing and (targetKind == KIND.object or targetKind == KIND.class) then
			return string.format("`%s` is not a field of %s", field, types.display(target))
		end
		return nil
	end
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.index)) do
		local nodeStart, nodeStop = tree:start(node), tree:stop(node)
		local targetIdx = tree:target(node)
		if not reused(ctx, nodeStart, nodeStop) then
		local field = tree:field(node)
		if field and targetIdx and not tree:is(node, NODE_FLAG.SAFE) then
			local parent = tree:parent(node)
			local isWrite = parent and tree:kind(parent) == NODE_KIND.assignment
				and tree:target(parent) == node
			if not isWrite then
				local message = fieldProblem(infer.at(inferCtx, targetIdx), field)
				if message then diagnostic.add(self, message, nodeStart, nodeStop, 1, "missing-field") end
			end
		end
		end
	end

	-- A method call is a call node with a field, not an index node: `p:missing()` reaches the
	-- class's field table the same way a read does. A class may answer through `__index`, and a
	-- method another file declares is in the table the class was seeded with, so only a class
	-- whose table is complete and has no answer is reported.
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.call)) do
		local nodeStart, nodeStop = tree:start(node), tree:stop(node)
		local callField = tree:field(node)
		local callTarget = tree:target(node)
		if not reused(ctx, nodeStart, nodeStop) and callField and callTarget
			and not tree:is(node, NODE_FLAG.SAFE) then
			local message = fieldProblem(infer.at(inferCtx, callTarget), callField, true)
			if message then diagnostic.add(self, message, nodeStart, nodeStop, 1, "missing-field") end
		end
	end
end

--- Reading, operating on or calling an answer the analysis cannot see into is a use. `unknown`
--- is an error: nothing is known about it, so no operation can be checked. `any` names every
--- operation, so the type rules allow the use and `unsafe-any` reports it instead — off unless a
--- workspace asks. Passing one on, returning it or storing it is not one of these uses; the
--- destination's own check reports an `any` stored in a typed place.
---@param ctx lye.analyzer.CheckContext
local function unknownUses(ctx)
	-- A definition file is a declaration, not a program: its bodies are stubs and its unannotated
	-- values say nothing about a running program.
	if ctx.self.isDefinition then return end
	local tree, inferCtx, self = ctx.tree, ctx.inferCtx, ctx.self

	---@param node integer
	---@param message string
	local function reportUnknown(node, message)
		if reused(ctx, tree:start(node), tree:stop(node)) then return end
		diagnostic.add(self, message, tree:start(node), tree:stop(node), 1, "unknown")
	end

	---@param node integer
	local function reportUnsafe(node)
		if reused(ctx, tree:start(node), tree:stop(node)) then return end
		diagnostic.add(self, diagnostic.UNSAFE_ANY, tree:start(node), tree:stop(node), 3, "unsafe-any")
	end

	--- The finding one use of an opaque value gets. `unknown` is the loud one even when the other
	--- operand is `any`: a value that may be unknown cannot be used at all.
	---@param node integer
	---@param held lye.Type?
	---@param message string the finding an `unknown` would get
	local function reportUse(node, held, message)
		if types.isSettledUnknown(held) then
			reportUnknown(node, message)
		elseif settledAny(held) then
			reportUnsafe(node)
		end
	end

	-- Whether the value at a node came out of a `require` that found nothing. The import itself is
	-- reported where it is written, by the caller that knows which module paths exist; reporting
	-- every read of it as a use of an unknown value buries the file in duplicates of that one
	-- problem, for a name whose type has been answered already.
	---@param index integer?
	---@param seen table<lye.analyzer.Variable, boolean>?
	local function fromMissingModule(index, seen)
		if not index then return false end
		local node = index
		local kind = tree:kind(node)
		if kind == NODE_KIND.call then
			local callee = tree:callee(node)
			-- A bare `require` that found nothing is reported where it is written, so its every
			-- read is not one more use to report. `pcall(require, "x")` is different: the caller
			-- asked for the failure to be caught, so the import is not a fault and using the
			-- answer without checking the status is a use of an `unknown` like any other.
			return callee == "require"
		end
		if kind == NODE_KIND.index then return fromMissingModule(tree:target(node), seen) end
		if kind == NODE_KIND.prefix then
			local callee = tree:callee(node)
			if not callee then return false end
			local start = tree:start(node)
			local variable = ctx.lookupIn(ctx.scopeAt(self, start), callee, start)
			if not variable then return false end
			seen = seen or {}
			if seen[variable] then return false end
			seen[variable] = true
			local valueIdx = variable.declaration:valueIndex()
			-- A name whose declaration gave it something already known is not a missing module
			-- however it is used later; only the chain of values that came out unknown is.
			if valueIdx == nil or not settledUnknown(typeOfNode(ctx, valueIdx)) then return false end
			return fromMissingModule(valueIdx, seen)
		end
		return false
	end

	---@param node integer
	local function checkIndex(node)
		local targetIdx = tree:target(node)
		if targetIdx then
			local held = typeOfNode(ctx, targetIdx)
			if settledUnknown(held) and not fromMissingModule(targetIdx) then
				reportUse(node, held, "cannot index a value of unknown type")
			end
		end
	end

	---@param node integer
	local function checkCall(node)
		local targetIdx = tree:target(node)
		local targetNode = targetIdx
		local field = tree:field(node)
		if not field and targetNode then field = tree:field(targetNode) end
		local name = tree:callee(node)
		if not name and targetNode then name = tree:callee(targetNode) end
		local known = name and (ctx.signatures[name]
			or (ctx.prepared and ctx.prepared.globalNames and ctx.prepared.globalNames[name]))
		if field then
			-- A field call reads a method from the value it targets.
			local held = typeOfNode(ctx, targetIdx)
			if settledUnknown(held) and not fromMissingModule(targetIdx) then
				reportUse(node, held, "cannot index a value of unknown type")
			end
		elseif not known and targetIdx then
			-- A call with no field and no signature calls the value itself: `v()` where `v` is
			-- an unknown is a use; `ipairs(...)` is a declared function and is not.
			local held = typeOfNode(ctx, targetIdx)
			if settledUnknown(held) then
				reportUse(node, held, "cannot call a value of unknown type")
			end
		elseif not known and tree:callee(node) then
			local held = infer.calleeTypeOf(inferCtx, node)
			if settledUnknown(held) then
				reportUse(node, held, "cannot call a value of unknown type")
			end
		end
	end

	---@param node integer
	local function checkBinary(node)
		-- `and`/`or` are control flow and pass a value through; equality is how a value nothing
		-- is known about is narrowed, so it is a use the analysis can follow. Every other
		-- operator turns its operands into a result, which nothing can say about an unknown one.
		local op = tree:op(node)
		if op ~= "and" and op ~= "or" and op ~= "==" and op ~= "~="
			and op ~= "!=" then
			local left, right = typeOfNode(ctx, tree:left(node)), typeOfNode(ctx, tree:right(node))
			if settledUnknown(left) or settledUnknown(right) then
				-- The unknown operand is the one the message is about; `any` is reported only when
				-- neither operand is an unknown.
				local held
				if types.isSettledUnknown(left) then held = left
				elseif types.isSettledUnknown(right) then held = right
				elseif settledAny(left) then held = left
				else held = right end
				reportUse(node, held, string.format("cannot use an unknown value with `%s`", op or "an operator"))
			end
		end
	end

	---@param node integer
	local function checkUnary(node)
		local op = tree:op(node)
		if op ~= "not" then
			local held = typeOfNode(ctx, tree:operand(node))
			if settledUnknown(held) then
				reportUse(node, held, string.format("cannot use an unknown value with `%s`", op or "an operator"))
			end
		end
	end

	-- Each report is about a node of one of four kinds; the parser's lists of them are the walk.
	-- Walking every node in the document asked the kind of every node and allocated the list.
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.index)) do checkIndex(node) end
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.call)) do checkCall(node) end
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.binary)) do checkBinary(node) end
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.unary)) do checkUnary(node) end
end

--- A field the class marks `---@deprecated` is reported where it is read. A read that is the
--- target of a call is left to the call check, which reports the call itself rather than the
--- field name it is written through.
---@param ctx lye.analyzer.CheckContext
local function deprecatedReads(ctx)
	local tree, inferCtx, self = ctx.tree, ctx.inferCtx, ctx.self
	for _, node in ipairs(ctx.nodesOf(NODE_KIND.index)) do
		local field = tree:field(node)
		local targetIdx = tree:target(node)
		if field and targetIdx and not reused(ctx, tree:start(node), tree:stop(node)) then
			local parent = tree:parent(node)
			local called = parent ~= nil and tree:kind(parent) == NODE_KIND.call
				and tree:target(parent) == node
			if not called then
				local target = infer.at(inferCtx, targetIdx)
				if target and types.deprecatedField(target, field) then
					diagnostic.add(self, string.format("`%s` is deprecated", field),
						tree:start(node), tree:stop(node), 3, "deprecated")
				end
			end
		end
	end
end

--- The statements of one block node as a Lua list.
---@param tree lye.Tree
---@param node integer
---@return integer[]
local function blockStatements(tree, node)
	local count = tree:bodyCount(node)
	local list = {}
	for index = 1, count do list[index] = tree:bodyAt(node, index) end
	return list
end

--- Every `return` written in one function body, not counting the bodies declared inside it.
---@param tree lye.Tree
---@param statements integer[]?
---@param out integer[]
local function collectReturns(tree, statements, out)
	for _, node in ipairs(statements or {}) do
		local kind = tree:kind(node)
		if kind == NODE_KIND.returnStmt then
			out[#out + 1] = node
		elseif kind == NODE_KIND["if"] then
			local thenList = {}
			for index = 1, tree:thenBodyCount(node) do thenList[index] = tree:thenBodyAt(node, index) end
			collectReturns(tree, thenList, out)
			for clause = 1, tree:elseIfCount(node) do
				local body = {}
				for index = 1, tree:elseIfBodyCount(node, clause) do
					body[index] = tree:elseIfBodyAt(node, clause, index)
				end
				collectReturns(tree, body, out)
			end
			local elseList = {}
			for index = 1, tree:elseBodyCount(node) do elseList[index] = tree:elseBodyAt(node, index) end
			collectReturns(tree, elseList, out)
		elseif kind == NODE_KIND["while"] or kind == NODE_KIND["repeat"]
			or kind == NODE_KIND.forLoop or kind == NODE_KIND.doBlock then
			collectReturns(tree, blockStatements(tree, node), out)
		end
	end
end

--- Whether a statement always leaves the body before the end. `error(...)` is a `never` call and
--- an `if` needs every clause to do it, so a body ending in one cannot fall through.
---@param tree lye.Tree
---@param inferCtx lye.infer.Context
---@param node integer?
local function endsInReturn(tree, inferCtx, node)
	if not node then return false end
	local kind = tree:kind(node)
	if kind == NODE_KIND.returnStmt then return true end
	if kind == NODE_KIND.doBlock then
		local list = blockStatements(tree, node)
		local last = list[#list]
		return last ~= nil and endsInReturn(tree, inferCtx, last)
	end
	if kind == NODE_KIND["if"] then
		if tree:elseBodyCount(node) < 0 then return false end
		local thenList = {}
		for index = 1, tree:thenBodyCount(node) do thenList[index] = tree:thenBodyAt(node, index) end
		local thenLast = thenList[#thenList]
		if thenLast == nil or not endsInReturn(tree, inferCtx, thenLast) then return false end
		for clause = 1, tree:elseIfCount(node) do
			local body = {}
			for index = 1, tree:elseIfBodyCount(node, clause) do
				body[index] = tree:elseIfBodyAt(node, clause, index)
			end
			local last = body[#body]
			if last == nil or not endsInReturn(tree, inferCtx, last) then return false end
		end
		local elseList = {}
		for index = 1, tree:elseBodyCount(node) do elseList[index] = tree:elseBodyAt(node, index) end
		local elseLast = elseList[#elseList]
		return elseLast ~= nil and endsInReturn(tree, inferCtx, elseLast)
	end
	if kind == NODE_KIND.call then return infer.at(inferCtx, node):kind() == KIND.never end
	return false
end

--- Whether the last statement of a body is one whose fall-through cannot be decided: a loop may
--- run forever, return from inside it or break, and none of that is a missing return.
---@param tree lye.Tree
---@param statements integer[]?
local function endsInLoop(tree, statements)
	local last = statements and statements[#statements]
	if not last then return false end
	local kind = tree:kind(last)
	-- `do ... end` is a scoping-only wrapper: it introduces no exit path, so a loop written as the
	-- block's last statement decides the same way it would unwrapped. Reading the wrapper as a
	-- plain statement reported `do while true do return end end` as a missing return.
	if kind == NODE_KIND.doBlock then
		return endsInLoop(tree, blockStatements(tree, last))
	end
	return kind == NODE_KIND["while"] or kind == NODE_KIND["repeat"] or kind == NODE_KIND.forLoop
end

--- The return annotations promise values the body has to give back. A value typed optional, `any`
--- or `unknown` may be left out, so only the last required position is measured against.
---@param ctx lye.analyzer.CheckContext
---@param signature lye.analyzer.Signature
local function requiredReturnCount(ctx, signature)
	---@type string[]
	local values = signature.values or {}
	if #values == 0 then
		local written = signature.returns and signature.returns.type
		if written then values[1] = written end
	end
	local required = 0
	for index, text in ipairs(values) do
		local written = ((text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
		-- `T...` is zero or more values, so there is no count to demand. An unknown name is the
		-- annotation validation's report; the body is not another.
		if written:sub(-3) == "..." then break end
		local trimmed = (written:gsub("%.%.%.$", ""))
		local held = trimmed ~= "" and memo.parse(trimmed, ctx.resolve) or nil
		if held == nil then break end
		local heldKind = held:kind()
		if heldKind == KIND.extern and held:name() == trimmed and trimmed:match("^[%w_%.]+$")
			and not (signature.generics and signature.generics[trimmed] ~= nil) then break end
		-- `never` is a body that cannot come back, so there is no value to demand.
		if heldKind ~= KIND.any and heldKind ~= KIND.unknown and heldKind ~= KIND.never
			and not mayBeNil(held) then required = index end
	end
	return required
end

--- A `---@return` line is a promise about the body: it has to return, it has to return on every
--- path, and it has to return as many values as the line names.
---@param ctx lye.analyzer.CheckContext
local function returnChecks(ctx)
	if ctx.self.isDefinition then return end
	local tree, self, inferCtx = ctx.tree, ctx.self, ctx.inferCtx
	for index = 1, tree:declarationCount() do
		local declaration = tree:declarationAt(index)
		local declarationName = declaration:name()
		local signature = declarationName and ctx.signatures[declarationName] or nil
		if signature ~= nil and sameDeclaration(signature.declaration, declaration)
			and signature.returns ~= nil
			and not reused(ctx, declaration:start(), declaration:stop()) then
			local body = declaration:valueIndex()
			if body ~= nil and tree:kind(body) == NODE_KIND["function"] then
				---@cast signature lye.analyzer.Signature
				local annotation = signature.returns
				local required = annotation and requiredReturnCount(ctx, signature) or 0
				if annotation and required > 0 then
					local promised = types.display(memo.parse(annotation.type or "", ctx.resolve) or types.UNKNOWN_TYPE)
					if signature.values and #signature.values > 1 then promised = table.concat(signature.values, ", ") end
					---@type integer[]
					local returns = {}
					local statements = blockStatements(tree, body)
					collectReturns(tree, statements, returns)
					local last = statements[#statements]
					local lastNode = last
					local fallsThrough = lastNode ~= nil
						and not endsInLoop(tree, statements)
						and not endsInReturn(tree, inferCtx, lastNode)
					local endsNowhere = lastNode == nil
					if (fallsThrough or endsNowhere) and not endsInLoop(tree, statements) then
						local message
						if #returns == 0 then
							message = string.format("the annotation says this returns %s, but nothing is returned", promised)
						else
							message = string.format("the annotation says this returns %s, but not every path does", promised)
						end
						diagnostic.add(self, message, tree:start(body), tree:stop(body), 1, "missing-return")
					end
					for _, node in ipairs(returns) do
						local count = tree:childCount(node)
						if count >= 0 then
							local lastValue = count >= 1 and tree:childAt(node, count) or nil
							-- A call or `...` last in the list hands back as many values as it has:
							-- the count is not known from the call written here.
							local spread = lastValue ~= nil and (tree:kind(lastValue) == NODE_KIND.call
								or (tree:kind(lastValue) == NODE_KIND.literal
									and tree:text(lastValue) == "..."))
							if lastValue ~= nil and not spread then
								if count < required then
									diagnostic.add(self, string.format(
										"the annotation says this returns %s, but this return gives %d %s",
										promised, count, count == 1 and "value" or "values"),
										tree:start(node), tree:stop(node), 1, "missing-return")
								end
							end
						elseif required > 0 then
							diagnostic.add(self, string.format(
								"the annotation says this returns %s, but this return gives nothing", promised),
								tree:start(node), tree:stop(node), 1, "missing-return")
						end
					end
				end
			end
		end
	end
end

---@param ctx lye.analyzer.CheckContext
local CHECK_LIST = {
	{ "returnHints", returnHints }, { "anyFunctionHints", anyFunctionHints }, { "looseTypes", looseTypes },
	{ "constWrites", constWrites }, { "declaredMismatches", declaredMismatches },
	{ "fieldWrites", fieldWrites }, { "metatableChecks", metatableChecks },
	{ "deadCode", deadCode }, { "arithmeticChecks", arithmeticChecks },
	{ "operatorChecks", operatorChecks },
	{ "comparisonChecks", comparisonChecks }, { "indexedReads", indexedReads },
	{ "globalNames", globalNames }, { "paramNames", paramNames },
	{ "unusedLocals", unusedLocals }, { "callbackReturns", callbackReturns },
	{ "nilReads", nilReads }, { "accessChecks", accessChecks },
	{ "missingFieldReads", missingFieldReads },
	{ "deprecatedReads", deprecatedReads }, { "returnChecks", returnChecks },
	{ "unknownUses", unknownUses },
}

---@param ctx lye.analyzer.CheckContext
function checks.report(ctx)
	local counters = ctx.counters
	for _, entry in ipairs(CHECK_LIST) do
		if counters then
			local started = os.clock()
			entry[2](ctx)
			counters["check_" .. entry[1]] = os.clock() - started
		else
			entry[2](ctx)
		end
	end
end

return checks
