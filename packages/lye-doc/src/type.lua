--[[
	Type system: variants, subtyping, narrowing and display.

	A type is an FFI handle over an arena row (see `lye-doc.arena`): the kind, flags, child ids and
	literal value live in struct columns, child vectors in a shared slab, and names in the arena's
	interner. The handle is by value and dereferences through the arena, so growing the arena never
	moves a type a caller holds. `unknown` is the honest answer when inference cannot tell, and it
	satisfies everything.
]]

local arena = require("lye-doc.arena")

local types = {}

--- The arena every type in this process belongs to. A type outlives the analysis that built it
--- whenever a module interface or a declaration keeps it, so one arena is the safe lifetime until
--- a later stage copies a finished analysis out or pins it.
local shared = arena.global()

--- The shared arena's columns, bound once and rebound when an array is replaced. The type algebra
--- is the one place that is allowed to read struct-of-arrays storage directly, and it does: a kind
--- is `ROWS[id].kind`, a union member is `HANDLES[SLAB[head + i - 1]]`. That is what the arena is
--- for; going through a method for each of the thousands of member visits an analysis makes pays a
--- call and a registry lookup for an array index.
---@type ffi.cdata*
local ROWS, SLAB, STRINGS
---@type ffi.cdata*
local FIELD_SLAB
---@type lye.Type[]
local HANDLES
--- `struct lye_type_vector[]`: one (head, count, cap) header per vector slot a kind keeps. A
--- row's `vecBase` is the first of its block, 0 when its kind keeps none; headers 0..2 are
--- permanently empty, so a kind with no block reads as an empty slot without a branch.
---@type ffi.cdata*
local VECTORS
---@type ffi.array<ffi.uint32_t>
local FIELD_HEADS, FIELD_COUNTS
---@type table<string, integer>
local STRING_IDS

local STRING_PART = arena.STRING_PART
local MAX_ID = 0x7fffffff

-- Where a slot sits in its kind's block: union/intersection members, function parameters, class
-- arguments and template parts are first; a function's values and a class's parents are second,
-- and a function's overloads third. A site reads one of these only after testing the kind.
local MEMBERS_AT, PARAMS_AT, VALUES_AT = 0, 0, 1
local ARGS_AT, PARTS_AT = 0, 0

---@param held lye.type.Arena
local function bindColumns(held)
	-- The algorithms here only ever walk the shared arena; a second arena (a later stage's
	-- per-analysis one) must not steal the bindings from it.
	if held ~= shared then return end
	ROWS, SLAB, STRINGS = held.rows, held.slab, held.strings
	STRING_IDS = held.stringIds
	HANDLES, VECTORS = held.handles, held.vectors
	FIELD_SLAB, FIELD_HEADS, FIELD_COUNTS = held.fieldSlab, held.fieldMapHeads, held.fieldMapCounts
end
bindColumns(shared)
arena.onGrow = bindColumns

--- The name id of a field, or nil when no type ever used that name. The interner is compacted in
--- place, and it is bound with the columns all the same: `onGrow` runs at the end of every
--- collection, so a lookup never reads the ids of a sweep the arena has already rewritten.
---@param name string
---@return integer?
local function nameIdOf(name)
	return STRING_IDS[name]
end

--- The field at a sorted position of a row's map, as a handle. The binary search is written out
--- because `t:field` is asked once per member of every tagged union an analysis narrows.
---@param id integer
---@param nameId integer
local function fieldById(id, nameId)
	local map = ROWS[id].map
	local head = FIELD_HEADS[map]
	local low, high = 1, FIELD_COUNTS[map]
	while low <= high do
		local middle = bit.rshift(low + high, 1)
		local entry = FIELD_SLAB[head + middle - 1]
		local entryName = entry.name
		if entryName == nameId then return HANDLES[entry.type] end
		if entryName < nameId then low = middle + 1 else high = middle - 1 end
	end
	return nil
end

--- The union or intersection member at a position. Members are always handles; only template
--- parts carry the string bit, so this skips the test.
---@param id integer
---@param index integer
local function memberAtId(id, index)
	local row = ROWS[id]
	return HANDLES[SLAB[VECTORS[row.vecBase + MEMBERS_AT].head + index - 1]]
end

---@param id integer
---@return integer
local function memberCountOf(id)
	return VECTORS[ROWS[id].vecBase + MEMBERS_AT].count
end

--- A vector entry by slot, for the readers that need the string-bit test (template parts).
---@param id integer
---@param position integer where the slot sits in the row's kind block
---@param index integer
---@return lye.Type|string?
local function vectorEntry(id, position, index)
	local header = VECTORS[ROWS[id].vecBase + position]
	local total = header.count
	if index < 1 or index > total then return nil end
	local raw = SLAB[header.head + index - 1]
	if bit.band(raw, STRING_PART) ~= 0 then return STRINGS[bit.band(raw, MAX_ID)] end
	return HANDLES[raw]
end

--- The display cache, enabled across the checks phase. Declared here because `promote` clears it:
--- a type table is its own cache key, so promoting one changes what it renders as. A collection
--- would otherwise root every handle the cache ever showed, so it is cleared first.
---@type table<lye.Type, string>?
local displayCache

--- The `opaqueWhere` answer for a pair, across the checks phase. Every field of one shape is
--- compared against the same annotation, so a pair is walked again and again — 411 of the 459
--- walks on `arena.lua` repeat a pair already asked. The types are settled while checks run,
--- which is what lets the display cache span the same window; `promote` and a collection drop
--- this with it, because they change what a type holds.
---@type table<lye.Type, table<lye.Type, { [1]: lye.Type|false, [2]: string? }>>?
local opaqueCache

--- Rows that are the same type whenever they hold the same thing: an extern name, a number
--- literal, a union of members that cannot be rewritten. An analysis asks for the same one
--- hundreds of times, and one row instead of a thousand is what the duplicate census measured.
--- A collection frees row ids and hands them out again, so a table that outlived one could name
--- a row that now holds something else: they are cleared where the other caches are.
---@type table<string, lye.Type>
local externRows = {}
---@type table<string, lye.Type>
local numberRows = {}
---@type table<string, lye.Type>
local unionRows = {}

arena.onCollect = function()
	if displayCache then displayCache = {} end
	if opaqueCache then opaqueCache = {} end
	externRows, numberRows, unionRows = {}, {}, {}
end

--- A write to a field of a table a program built. It is kept on the shape every reference shares,
--- so a read through any name sees what was written and when it happened. The analyzer's own map
--- keeps the real `scope` and `file`; the copy the arena keeps names them by id, because a
--- reference to the analysis there would keep it, and its parse, alive with the arena.
---@class lye.doc.FieldWrite
---@field at integer the statement's start
---@field stop integer? the statement's stop, so a read inside its own right-hand side is before it
---@field valueIdx integer? the expression whose type is written
---@field valuePosition integer? which value of that expression the field takes
---@field scope unknown the analyzer scope the write is written in
---@field scopeId integer? the scope id, in the copy the arena keeps
---@field file unknown? the analysis the write belongs to
---@field fileId integer? the analysis id, in the copy the arena keeps
---@field type lye.Type? the type a `---@type` over the write names, which is what it stores

types.UNKNOWN = "unknown"
types.ANY = "any"
types.NIL = "nil"

-- The names that are a type on their own; `bool` and `void` are LuaLS's spellings for a
-- boolean and for nothing at all.
local SIMPLE = {
	number = true, string = true, boolean = true, ["nil"] = true, any = true, unknown = true,
	thread = true, userdata = true, lightuserdata = true, cdata = true, bool = true, void = true,
}

local KIND = arena.KIND
local FLAG = arena.FLAG
local bit = require("bit")

--- The kind of a type, read from its row. Inside this module the arena columns are the storage,
--- so a hot path pays one array index rather than a method call.
---@param held lye.Type
local function kindOf(held)
	return ROWS[held.id].kind
end

--- The name a kind renders as when nothing more specific describes it.
local KIND_NAME = {}
for name, kind in pairs(KIND) do
	if kind ~= KIND.invalid then KIND_NAME[kind] = name end
end

---@param kind integer
local function fresh(kind)
	return shared:newType(kind)
end

--- An `unknown` that can still be promoted: a later assignment may tell us what it is.
--- That is the difference between "not known yet" and "genuinely unknown".
---@return lye.Type
function types.mutable()
	local held = fresh(KIND.unknown)
	held:setMutable(true)
	return held
end

---@param type lye.Type?
function types.isMutable(type)
	return type ~= nil and type:isMutable()
end

--- Promote a mutable unknown to a known type, in the same row, so every holder sees it.
--- Returns whether the promotion happened.
---@param target lye.Type
---@param actual lye.Type
---@return boolean
function types.promote(target, actual)
	if not types.isMutable(target) then return false end
	if kindOf(actual) == KIND.unknown then return false end
	-- Only a promotion changes what a type renders as, so the cache is kept for the calls that
	-- asked about a placeholder already settled.
	if displayCache then displayCache = {} end
	if opaqueCache then opaqueCache = {} end
	-- Every column and every child slice is copied onto the target's row: the holder that read the
	-- placeholder sees the answer, and the placeholder keeps its id.
	shared:copyInto(target.id, actual.id)
	return true
end

--- The one row each primitive name stands for, filled once the singletons exist. A primitive
--- with no value and no flag is the same type wherever it is read, so returning the shared row
--- keeps an annotation from allocating one per parse.
---@type table<string, lye.Type>
local baseTypes = {}

---@param name string
function types.base(name)
	local held = baseTypes[name]
	if held then return held end
	local kind = KIND[name]
	if kind then return fresh(kind) end
	-- The kind set is closed: a name nothing models is a name to resolve, which is what an
	-- `extern` says.
	return types.extern(name)
end

types.NUMBER = fresh(KIND.number)
types.STRING = fresh(KIND.string)
types.BOOLEAN = fresh(KIND.boolean)
types.NIL_TYPE = fresh(KIND["nil"])
types.TABLE = fresh(KIND.table)
--- A boolean written out: `true` in a `---@field ok: true` is that value, not a name, which is
--- what makes it usable as the discriminant of a union.
---@param value boolean
function types.booleanValue(value)
	local held = fresh(KIND.boolean)
	held:setValue(value)
	return held
end

--- The number a literal spells. Without one it is any number; with one it is that number and
--- no other, which is what a `---@type 2149 | 231` a comparison can be checked against is.
--- The written spelling is part of the identity: `0x10` and `16` display differently.
---@param value number
---@param text string? the number as written, so `0x10` reads back as it was typed
function types.numberValue(value, text)
	local written = text or tostring(value)
	local held = numberRows[written]
	if held ~= nil then
		-- A spelling with two values behind it is not one literal; do not hand back the other.
		if held:value() == value then return held end
		return fresh(KIND.number)
	end
	held = fresh(KIND.number)
	held:setValue(value)
	held:setText(written)
	numberRows[written] = held
	return held
end

--- The number a type is, when it is one number rather than any.
---@param type lye.Type?
function types.numericValue(type)
	if type and kindOf(type) == KIND.number then return type:value() end
	return nil
end

--- A function that hands back no value at all: not `nil`, which a caller can read, but
--- nothing to read. Anywhere a `nil` would fit, so does this.
types.VOID = fresh(KIND.void)

--- The bottom type: a call that does not come back, as `error` does. Nothing is a `never`, and a
--- `never` is everything, so it sits under every other type in the lattice.
types.NEVER = fresh(KIND.never)

--- The closed kind enum and the flag bits: a consumer compares `t:kind() == types.KIND.union`.
types.KIND = KIND
types.FLAG = FLAG
--- The name a value's fields are found under, which is what says whether a field is a function of
--- the standard library: a string reads `string`'s fields, and a class is its own name. A value
--- that may be absent still names what it is where it is one — which is the case a `?.` is written
--- for — so a union answers with the first of its members that names something.
---@param held lye.Type?
function types.ownerOf(held)
	if not held then return nil end
	if held:kind() == KIND.union then
		for index = 1, memberCountOf(held.id) do
			---@type string?
			local owner = types.ownerOf(memberAtId(held.id, index))
			if owner then return owner end
		end
		return nil
	end
	if held:kind() == KIND.class then return held:name() end
	if held:kind() == KIND.string then return "string" end
	-- A value written as a string literal is a string: `("a b"):gsub("%s+", "-")` reads `string`'s
	-- fields the same way a variable holding one does, and the literal is not a class to be named.
	if held:kind() == KIND.extern then
		local name = held:name()
		if name and name:match("^[\"']") then return "string" end
	end
end

-- The scalar classes the definitions give a C number. A typedef of one is resolved to the class
-- itself, but the class is also reachable by the name a header wrote it with.
local C_NUMBER = {
	["ffi.cnum"] = true, ["ffi.cnum*"] = true,
	["ffi.char"] = true, ["ffi.short"] = true, ["ffi.int"] = true, ["ffi.long"] = true,
	["ffi.longlong"] = true, ["ffi.unsigned"] = true, ["ffi.ulong"] = true, ["ffi.ulonglong"] = true,
	["ffi.int8_t"] = true, ["ffi.int16_t"] = true, ["ffi.int32_t"] = true, ["ffi.int64_t"] = true,
	["ffi.uint8_t"] = true, ["ffi.uint16_t"] = true, ["ffi.uint32_t"] = true, ["ffi.uint64_t"] = true,
	["ffi.size_t"] = true, ["ffi.ssize_t"] = true, ["ffi.ptrdiff_t"] = true, ["ffi.intptr_t"] = true,
	["ffi.uintptr_t"] = true, ["ffi.float"] = true, ["ffi.double"] = true, ["ffi.wchar_t"] = true,
}

--- A class this file declares. It is nominal: `Foo<number>` is not `Foo<string>`, and a class
--- satisfies what it extends. The fields are already resolved, so reading one costs nothing.
---@param name string
---@param args lye.Type[]?
---@param fields table<string, lye.Type>?
---@param parents lye.Type[]?
---@param visibility unknown who may read each field, stored beside the row
function types.classType(name, args, fields, parents, visibility)
	local held = fresh(KIND.class)
	held:setName(name)
	held:setArgs(args or {})
	held:setFields(fields or {})
	held:setParents(parents or {})
	held:setVisibility(visibility or {})
	local cNumber = C_NUMBER[name] == true
	if not cNumber then
		for _, parent in ipairs(parents or {}) do
			if parent and (parent:isCNumber() or (parent:name() and C_NUMBER[parent:name()])) then
				cNumber = true
				break
			end
		end
	end
	if cNumber then held:setFlag(FLAG.CNUMBER, true) end
	return held
end

--- A callable. The parameters and the return type are types, so a function is as hard typed as
--- anything else: `fn(a: number) -> string` does not accept a function that takes a string.
---@param params lye.Type[]
---@param returns lye.Type
---@param isVariadic boolean? accepts any number of arguments
---@param isSpread boolean? returns a sequence, so every call result is that type
---@param variadic lye.Type? what the extra arguments have to be, from `---@param ... string`
---@return lye.Type
function types.fn(params, returns, isVariadic, isSpread, variadic)
	local held = fresh(KIND.fn)
	held:setParams(params)
	held:setReturns(returns)
	held:setFlag(FLAG.VARIADIC, isVariadic == true)
	held:setFlag(FLAG.SPREAD, isSpread == true)
	held:setVariadic(variadic)
	return held
end

--- The callable a method's value is. A method declared with `:` is stored without its receiver,
--- because a `:` call fills that parameter itself. Reading `object.method` binds nothing — Lua
--- hands back the function — so the value keeps a parameter for the object the caller passes.
--- A type that already names its receiver, and anything that is not a method, comes back as it is.
---@param receiver lye.Type the value the method was read from
---@param type lye.Type
---@return lye.Type
function types.withReceiver(receiver, type)
	if type:kind() ~= KIND.fn or not type:implicitSelf() then return type end
	local params = { receiver }
	for index = 1, type:paramCount() do params[index + 1] = type:paramAt(index) end
	local out = types.fn(params, type:returns(), type:isVariadic(), type:isSpread(), type:variadic())
	-- The result list may not exist yet: a body's answers settle after a read of its field. The
	-- copy reads the callable's list for as long as it has none of its own, rather than freezing
	-- the empty one it saw.
	local values = type:values()
	if #values > 0 then out:setValues(values) else out:setValuesFrom(type) end
	out:setSpread(type:spread())
	out:setGenerics(type:generics())
	out:setConstraints(type:constraints())
	out:setConsts(type:consts())
	-- A predicate names a parameter of the callable it was written on. The receiver now fills the
	-- position before those, so every predicate moves along with it.
	local predicates = type:predicates()
	if predicates ~= nil then
		local shifted = {}
		for position, predicate in ipairs(predicates) do
			local index = predicate.index
			shifted[position] = {
				param = predicate.param,
				index = index ~= nil and index + 1 or nil,
				type = predicate.type,
				negated = predicate.negated,
			}
		end
		out:setPredicates(shifted)
	end
	-- The receiver is a parameter the caller writes now, which is what RECEIVER says. The callable
	-- is still a method: a `:` call on the value fills that first parameter with its target.
	out:setFlag(FLAG.METHOD, true)
	out:setFlag(FLAG.RECEIVER, true)
	out:setFlag(FLAG.IMPLICIT_SELF, false)
	return out
end

---@param type lye.Type
---@return type is fn
function types.isFn(type)
	return kindOf(type) == KIND.fn
end

--- The permissive callable, the one a `function` literal has until something says otherwise.
---@param type lye.Type
---@return type is fn
function types.isAnyFn(type)
	-- A variadic function whose parameters are all `any` and whose return is `any` says nothing
	-- about how it is called, which is what `fn(...) -> ...` and a bare `function` both mean.
	if kindOf(type) ~= KIND.fn or not type:isVariadic() then return false end
	if kindOf(type:returns()) ~= KIND.any then return false end
	for index = 1, type:paramCount() do
		if kindOf(type:paramAt(index)) ~= KIND.any then return false end
	end
	return true
end
types.UNKNOWN_TYPE = fresh(KIND.unknown)
types.ANY_TYPE = fresh(KIND.any)

--- An unknown a condition narrowed. Nothing has said what the value is — no shape was seen, so
--- none is claimed — but the condition ruled some values out, and that is worth keeping: nil for
--- `x ~= nil`, nil and false for the branch `if x then` takes. Written as flags on the unknown
--- rather than as the union of the families it may be, which is what made a guard the claim that
--- a value was a number|string|table|function|true: every check that read it back reported a
--- shape the code never wrote. `unknown` is how it renders and how every check sees it.
---@param source lye.Type the unknown that was narrowed
---@param isNonNil boolean? nil ruled out
---@param isTruthy boolean? nil and false ruled out
local function narrowed(source, isNonNil, isTruthy)
	-- A narrowed unknown is a fresh row: the flags it carries are what `narrowingRank` and
	-- `isNarrowed` read back, and promotion can settle it.
	local held = fresh(KIND.unknown)
	-- A narrowed unknown may still be the placeholder it came from: the read has not settled just
	-- because a condition said something about it. The promise is kept so promotion can fill it
	-- in when it settles.
	held:setFlag(FLAG.MUTABLE, source:isMutable())
	held:setFlag(FLAG.NONNIL, isNonNil == true)
	held:setFlag(FLAG.TRUTHY, isTruthy == true)
	return held
end

--- How much a narrowed unknown rules out, so a union keeps the one that says least: 0 is an
--- unknown that rules nothing out, 1 rules out nil, 2 rules out nil and false.
---@param type lye.Type
---@return integer
local function narrowingRank(type)
	if type:flag(FLAG.TRUTHY) then return 2 end
	if type:flag(FLAG.NONNIL) then return 1 end
	return 0
end

--- Whether a value is an unknown a condition narrowed. It renders and checks as `unknown`, but
--- the fact it carries is about a value that may still settle, so the read that produced it is
--- worked out again from that value; what a condition rules out only means something once the
--- value it is about is known.
---@param type lye.Type?
---@return boolean
function types.isNarrowed(type)
	return type ~= nil and kindOf(type) == KIND.unknown
		and (type:flag(FLAG.NONNIL) or type:flag(FLAG.TRUTHY))
end

--- What a bare `function` means: `fn(...any) -> ...any`, so annotations written before
--- signatures keep working. Built here because it is made of them.
types.FUNCTION = types.fn({}, types.ANY_TYPE, true)

-- The singletons are part of the module's contract (`t:returns() == types.VOID`), so they are
-- pinned rather than kept alive only by the table holding them: a later stage may hand the arena
-- a copied analysis whose rows were reclaimed, and these must still be the same rows.
for _, singleton in ipairs({
	types.NUMBER, types.STRING, types.BOOLEAN, types.NIL_TYPE, types.TABLE,
	types.VOID, types.NEVER, types.UNKNOWN_TYPE, types.ANY_TYPE, types.FUNCTION,
}) do
	shared:pin(singleton)
end

-- The names whose row is the same wherever it is read. `table` is here because a `---@type table`
-- reaches `types.base` from the paths that do not special-case it; the loose table a bare
-- annotation means is chosen in `types.parse` before this.
baseTypes.number = types.NUMBER
baseTypes.string = types.STRING
baseTypes.boolean = types.BOOLEAN
baseTypes["nil"] = types.NIL_TYPE
baseTypes.table = types.TABLE
baseTypes.void = types.VOID
baseTypes.never = types.NEVER
baseTypes.any = types.ANY_TYPE
baseTypes.unknown = types.UNKNOWN_TYPE
for _, name in ipairs({ "thread", "userdata", "lightuserdata", "cdata", "bool" }) do
	baseTypes[name] = fresh(KIND[name])
end

---@param name string
function types.extern(name)
	local held = externRows[name]
	if held then return held end
	held = fresh(KIND.extern)
	held:setName(name)
	externRows[name] = held
	return held
end

--- A variable bound by the `extends` side of a conditional: `T extends Option<infer V> ? V : nil`.
---@param name string
function types.infer(name)
	local held = fresh(KIND.infer)
	held:setName(name)
	return held
end

---@param inner lye.Type
function types.array(inner)
	local held = fresh(KIND.array)
	held:setElement(inner)
	return held
end

--- The length of a value whose length a type can know: a table's numeric fields or a string
--- literal's bytes. An array or a bare string only says it is a number.
---@param type lye.Type
---@return lye.Type
function types.length(type)
	if type:kind() == KIND.object then
		local indexed = type:indexed()
		if indexed and (indexed.key == "integer" or indexed.key == "number") then
			return types.NUMBER
		end
		local count = 0
		while type:field(tostring(count + 1)) ~= nil do count += 1 end
		return types.numberValue(count)
	end
	if type:kind() == KIND.extern then
		local name = assert(type:name())
		local first, last = name:sub(1, 1), name:sub(-1)
		if (first == '"' or first == "'") and last == first then
			return types.numberValue(#name:sub(2, -2))
		end
	end
	if type:kind() == KIND.string or type:kind() == KIND.array then return types.NUMBER end
	if types.isSymbolic(type) then
		local held = fresh(KIND.length)
		held:setElement(type)
		return held
	end
	return types.NUMBER
end

---@param fields table<string, lye.Type>
---@param indexed { key: string, keyType: lye.Type?, type: lye.Type }? what any other key holds
function types.object(fields, indexed)
	local held = fresh(KIND.object)
	held:setFields(fields)
	if indexed then held:setIndexed(indexed.key, indexed.keyType, indexed.type) end
	return held
end

--- A written bare `table`: any key, any value, LuaLS's meaning, since a project that writes it
--- chose not to say more. It is accepted like `any` and refused by `plain-table` under `strict`.
--- It displays as `table`. `type(x) == "table"` narrows to `types.TABLE` instead, which says
--- nothing about the contents.
types.LOOSE_TABLE = types.object({}, { key = "any", type = types.ANY_TYPE })

--- The base type a literal is a value of, when it is one. A number or boolean literal carries its
--- value; a string literal is the quoted extern the parser builds. A literal is already a member of
--- its base type, so a union naming both says no more than the base.
---@param held lye.Type
local function baseOfLiteral(held)
	local row = ROWS[held.id]
	local kind = row.kind
	if kind == KIND.number and bit.band(row.flags, FLAG.HAS_VALUE) ~= 0 then return types.NUMBER end
	if kind == KIND.boolean and bit.band(row.flags, FLAG.HAS_VALUE) ~= 0 then return types.BOOLEAN end
	if kind == KIND.extern then
		local name = STRINGS[row.a]
		if type(name) == "string" then
			local first, last = name:sub(1, 1), name:sub(-1)
			if (first == '"' or first == "'") and last == first then return types.STRING end
		end
	end
end

--- Whether a type is a union of more than one string literal with no alias naming it: the finite
--- set of values a comparison can prove for a name. Widening one of its writes would throw that
--- proof away, so a name written with one keeps its literals the way an annotated name does.
---@param held lye.Type
---@return boolean
function types.isLiteralUnion(held)
	if held:kind() ~= KIND.union or held:aliasName() then return false end
	local members = held:members()
	if #members < 2 then return false end
	for _, member in ipairs(members) do
		if baseOfLiteral(member) ~= types.STRING then return false end
	end
	return true
end

--- The base type a literal belongs to, or the type itself when it is not a literal. A union is
--- widened member by member, so `0 | 1` is `number` and `"a" | nil` is `string | nil`.
---@param held lye.Type
---@return lye.Type
function types.widenLiteral(held)
	local base = baseOfLiteral(held)
	if base then return base end
	if held:kind() == KIND.union and not held:aliasName() then
		local members = {}
		for index, member in ipairs(held:members()) do members[index] = types.widenLiteral(member) end
		return types.union(members)
	end
	return held
end

local unionKey

--- A key for a shape's own structure, rather than one for what it renders as. A rendering is not
--- evidence: it is cached while shapes are still growing (a write leaves the old text behind),
--- it elides large shapes, and two different types can spell the same. A union that decided by
--- rendering kept a member that had already become the other one, and named one type twice.
--- The walk is bounded so a recursive shape ends; at the bound a member names its kind alone,
--- which can only split two members apart, never merge two that hold different things.
---@param held lye.Type
---@param depth integer
---@return string
local function shapeKey(held, depth)
	local row = ROWS[held.id]
	local kind = row.kind
	if kind == KIND.array then
		if depth <= 0 then return "A" end
		return "A[" .. shapeKey(HANDLES[row.a], depth - 1) .. "]"
	end
	if kind ~= KIND.object then return unionKey(held, depth) end
	if depth <= 0 then return "o" end
	local map = row.map
	local head, count = FIELD_HEADS[map], FIELD_COUNTS[map]
	local keyKind
	if bit.band(row.flags, FLAG.HAS_INDEXED) ~= 0 then
		local keyName = STRINGS[row.c]
		if row.d ~= 0 then
			local keyType = HANDLES[row.d]
			local keyVariant = keyType:kind()
			if keyVariant == KIND.string then keyKind = "s"
			elseif keyVariant == KIND.number then keyKind = "n"
			elseif keyVariant == KIND.any then keyKind = "a"
			else keyKind = shapeKey(keyType, depth - 1) end
		elseif keyName == "string" then keyKind = "s"
		elseif keyName == "number" or keyName == "integer" then keyKind = "n"
		elseif keyName == "any" then keyKind = "a"
		else keyKind = keyName end
	end
	local element = row.e ~= 0 and shapeKey(HANDLES[row.e], depth - 1) or "?"
	if count == 0 then
		if keyKind == nil then return KIND_NAME[KIND.table] end
		if keyKind == "n" then return "A[" .. element .. "]" end
		return "T[" .. tostring(keyKind) .. ">" .. element .. "]"
	end
	local parts = {}
	for index = 1, count do
		local entry = FIELD_SLAB[head + index - 1]
		parts[#parts + 1] = STRINGS[entry.name] .. ":" .. shapeKey(HANDLES[entry.type], depth - 1)
	end
	local indexed = keyKind ~= nil and "[" .. tostring(keyKind) .. ">" .. element .. "]" or ""
	return "o{" .. table.concat(parts, ",") .. "}" .. indexed
end

--- A cheap identity for a union member. Primitive variants are the common case and their display
--- is a string allocation; shapes are compared by the structure they hold, not the text they
--- render as. The kind is an integer (`arena.KIND`), so these are branches the JIT folds.
---@param member lye.Type
---@param depth integer?
---@return string
function unionKey(member, depth)
	depth = depth or 3
	local row = ROWS[member.id]
	local variant = row.kind
	if variant == KIND.union and row.a ~= 0 then
		local name = member:aliasName()
		if name ~= nil then return "A" .. name end
		if depth <= 0 then return "U" end
		local parts = {}
		for index = 1, memberCountOf(member.id) do
			parts[index] = unionKey(memberAtId(member.id, index), depth - 1)
		end
		table.sort(parts)
		return "U(" .. table.concat(parts, ",") .. ")"
	end
	if variant == KIND.intersection and row.a ~= 0 then
		return types.display(member)
	end
	if variant == KIND.number then
		local text = bit.band(row.flags, FLAG.HAS_TEXT) ~= 0 and STRINGS[row.a] or nil
		return "n" .. (text or tostring(member:value()))
	end
	if variant == KIND.boolean then
		if bit.band(row.flags, FLAG.HAS_VALUE) == 0 then return "b" end
		return bit.band(row.flags, FLAG.VALUE_TRUE) ~= 0 and "bt" or "bf"
	end
	if variant == KIND.extern then return "e" .. STRINGS[row.a] end
	if variant == KIND.class then return types.display(member) end
	if variant == KIND.object or variant == KIND.array then return shapeKey(member, depth) end
	if variant == KIND.string or variant == KIND["nil"] or variant == KIND.void or variant == KIND.table
		or variant == KIND.never or variant == KIND.any or variant == KIND.unknown then
		return KIND_NAME[variant]
	end
	return types.display(member)
end

--- Flatten nested unions and drop duplicates. An unknown member absorbs the whole union,
--- since `string | unknown` tells us no more than the unknown did. A narrowed unknown is still
--- an unknown, and a union keeps the one that rules the least out: `unknown | string` is the
--- unknown, and `unknown~nil | unknown` is the one that may still be nil.
--- The seen set of the union walk is scratch: it lives only for the call, and a fresh table per
--- union is one of the analysis's most frequent allocations. One table is reused instead, its
--- keys stamped with a generation so a stale key still counts as absent. The table is dropped
--- when it grows past a bound, so an editor process does not keep every key it ever saw.
---@type table<string, integer|boolean>
local unionSeen = {}
local unionSeenGeneration = 0
local unionSeenCalls = 0
local UNION_SEEN_LIMIT = 4096
local unionDepth = 0

---@param flat lye.Type[]
---@param seen table<string, integer|boolean>
---@param generation integer|boolean
---@param member lye.Type
local function unionAddNested(flat, seen, generation, member)
	local row = ROWS[member.id]
	local kind = row.kind
	if kind == KIND.union and row.a == 0 then
		local id = member.id
		for index = 1, memberCountOf(id) do
			unionAddNested(flat, seen, generation, memberAtId(id, index))
		end
		return
	end
	-- A member that cannot exist adds nothing to the set of what a value may be.
	if kind == KIND.never then return end
	local key = unionKey(member)
	if seen[key] ~= generation then
		seen[key] = generation
		flat[#flat + 1] = member
	end
end

---@param members lye.Type[]
function types.union(members)
	---@type lye.Type?
	local unknown
	-- The first of the two tops wins, as it always did; an unknown that came first is still
	-- the union's answer when an `any` follows it.
	for index = 1, #members do
		local member = members[index]
		local kind = ROWS[member.id].kind
		if kind == KIND.any then return unknown or member end
		if kind == KIND.unknown and (unknown == nil
			or narrowingRank(member) < narrowingRank(unknown)) then
			unknown = member
		end
	end
	if unknown then return unknown end

	local seen, generation
	if unionDepth == 0 then
		-- A union asked for while another is being built (a resolver can do that) takes a private
		-- set; the shared one is stamped for the outer call.
		unionSeenCalls += 1
		if unionSeenCalls > UNION_SEEN_LIMIT then
			unionSeen, unionSeenGeneration, unionSeenCalls = {}, 0, 1
		end
		unionSeenGeneration += 1
		seen, generation = unionSeen, unionSeenGeneration
		unionDepth = 1
	else
		seen, generation = {}, true
		unionDepth += 1
	end
	---@type lye.Type[]
	local flat = {}
	-- The common member is not a union, so it is folded here without a call; only a nested union
	-- pays for the walk in `unionAddNested`.
	for index = 1, #members do
		local member = members[index]
		local row = ROWS[member.id]
		local kind = row.kind
		if kind == KIND.union and row.a == 0 then
			unionAddNested(flat, seen, generation, member)
		elseif kind ~= KIND.never then
			local key = unionKey(member)
			if seen[key] ~= generation then
				seen[key] = generation
				flat[#flat + 1] = member
			end
		end
	end
	unionDepth -= 1

	-- A literal is a value of its base type, so a union that names both is the base:
	-- `20261024 | number` is number, `true | boolean` is boolean, `"s" | string` is string. Only the
	-- base absorbs a literal; literals alone keep their exact values, which is what a discriminant
	-- needs. This cannot be a general subtype sweep: a string intentionally satisfies a string
	-- literal, so `satisfies` would let the literal absorb the base in the other direction.
	local hasNumber, hasBoolean, hasString = false, false, false
	for index = 1, #flat do
		local row = ROWS[flat[index].id]
		local kind = row.kind
		local valued = bit.band(row.flags, FLAG.HAS_VALUE) ~= 0
		if kind == KIND.number and not valued then hasNumber = true
		elseif kind == KIND.boolean and not valued then hasBoolean = true
		elseif kind == KIND.string then hasString = true end
	end
	if hasNumber or hasBoolean or hasString then
		-- Compact in place: `flat` is this call's own list and no one holds it until it is
		-- returned, so a second table for the survivors was a table per literal-bearing union.
		local kept = 0
		for index = 1, #flat do
			local member = flat[index]
			local base = baseOfLiteral(member)
			if not (base and (base:kind() == KIND.number and hasNumber
				or base:kind() == KIND.boolean and hasBoolean
				or base:kind() == KIND.string and hasString)) then
				kept = kept + 1
				flat[kept] = member
			end
		end
		for index = #flat, kept + 1, -1 do flat[index] = nil end
	end
	if #flat == 0 then
		-- Every member was `never`, which adds nothing: an empty union names no value and every
		-- value fits it, which is what a `keyof` of nothing reads as.
		local held = fresh(KIND.union)
		held:setMembers(flat)
		return held
	end
	if #flat == 1 then return flat[1] end
	-- The same members in the same order spell the same union, and so far nothing writes a union
	-- after it is built — except `class.lua`, which rewrites a class member in place to the
	-- canonical class while it walks a method's types. A union holding a class is therefore made
	-- fresh every time; the rest are one row per member list.
	for index = 1, #flat do
		if ROWS[flat[index].id].kind == KIND.class then
			local held = fresh(KIND.union)
			held:setMembers(flat)
			return held
		end
	end
	local key = tostring(flat[1].id)
	for index = 2, #flat do key = key .. "," .. flat[index].id end
	local held = unionRows[key]
	if held then return held end
	held = fresh(KIND.union)
	held:setMembers(flat)
	unionRows[key] = held
	return held
end

--- Flatten an intersection, dropping the names that constrain nothing: `unknown & T` is T,
--- while `any & T` is any because `any` names every operation already. `never` absorbs everything.
---@param members lye.Type[]
---@return lye.Type
function types.intersection(members)
	---@type lye.Type[]
	local flat = {}
	---@type table<string, integer>
	local seen = {}
	---@param member lye.Type
	local function addMember(member)
		if member:kind() == KIND.intersection then
			for _, inner in ipairs(member:members()) do addMember(inner) end
			return
		end
		if member:kind() == KIND.never then
			flat = { member }
			seen = {}
			return
		end
		if member:kind() == KIND.unknown then return end
		if member:kind() == KIND.any then flat = { member }; seen = {} return end
		local key = unionKey(member)
		local found = seen[key]
		if found ~= nil then
			local existing = flat[found]
			-- The same class reached as two handles — the batch's declaration and the class the
			-- declaring file's own analysis grew — is one class. The fields one handle learned by
			-- assignment belong to the intersection; dropping the second handle lost them.
			if member:kind() == KIND.class and existing:kind() == KIND.class
			and existing:name() == member:name() then
				for _, name, held in member:eachField() do
					---@cast held lye.Type
					---@type lye.Type?
					local have = type(name) == "string" and existing:field(name) or nil
					if type(name) == "string" and (have == nil
					or ((types.isSettledUnknown(have) or types.isMutable(have))
						and not types.isSettledUnknown(held))) then
						existing:setField(name, held)
					end
				end
			end
			return
		end
		seen[key] = #flat + 1
		flat[#flat + 1] = member
	end
	for _, member in ipairs(members) do addMember(member) end
	if #flat == 0 then return types.UNKNOWN_TYPE end
	if #flat == 1 then return flat[1] end
	local held = fresh(KIND.intersection)
	held:setMembers(flat)
	return held
end

-- The rows one `isSymbolic` walk has already visited. A recursive alias is a graph, not a tree:
-- following its members back to a row already on the walk says nothing new, and without this the
-- walk of `type Node = { next: Node? }` would not end. One table is reused, its keys stamped with
-- a generation so a stale row still counts as absent.
local symbolicSeen = {} ---@type table<number, integer>
local symbolicGeneration = 0

---@param type lye.Type?
local function symbolic(type)
	if not type then return true end
	local key = type:key()
	if symbolicSeen[key] == symbolicGeneration then return false end
	symbolicSeen[key] = symbolicGeneration
	if type:kind() == KIND.extern then
		-- A quoted name is a string literal, not a name to resolve: `"a" | "b"` is a known set.
		local name = assert(type:name())
		local first, last = name:sub(1, 1), name:sub(-1)
		return not ((first == '"' or first == "'") and last == first)
	end
	if type:kind() == KIND.union or type:kind() == KIND.intersection then
		for index = 1, memberCountOf(type.id) do
			if symbolic(memberAtId(type.id, index)) then return true end
		end
		return false
	end
	if type:kind() == KIND.array then return symbolic(type:element()) end
	if type:kind() == KIND.length then return symbolic(type:element()) end
	if type:kind() == KIND.keyof then return symbolic(type:element()) end
	if type:kind() == KIND.indexed then return symbolic(type:object()) or symbolic(type:indexKey()) end
	if type:kind() == KIND.operation then return symbolic(type:left()) or symbolic(type:right()) end
	if type:kind() == KIND.conditional then return symbolic(type:check()) or symbolic(type:extends()) end
	if type:kind() == KIND.mapped then return symbolic(type:source()) end
	return false
end

--- Whether a type still contains a name nothing has resolved: a generic variable, or a name a
--- file did not declare. A conditional or a mapped shape waits for that name.
---@param type lye.Type?
---@return boolean
function types.isSymbolic(type)
	symbolicGeneration += 1
	if symbolicGeneration > 100000 then
		symbolicSeen, symbolicGeneration = {}, 1
	end
	return symbolic(type)
end

--- The keys of a value, as the union of the names it holds. An unresolved name keeps the
--- operation for the substitution that gives it a class.
---@param held lye.Type
function types.keyof(held)
	if held:kind() == KIND.union then
		local members = {}
		for index, member in ipairs(held:members()) do members[index] = types.keyof(member) end
		return types.union(members)
	end
	if held:kind() == KIND.object or held:kind() == KIND.class then
		local keys = {}
		for _, name in held:eachField() do
			if type(name) == "string" then
				local number = name:match("^%d+$") and tonumber(name)
				keys[#keys + 1] = number and types.numberValue(number) or types.stringValue(name)
			end
		end
		local indexed = held:indexed()
		if indexed then
			local key = indexed.key
			-- A key written as more than one word — `table<integer|string, V>` — names the union
			-- of those keys. Reading only the three words a signature is normally written with
			-- left the answer an empty union, which every value fits and no key can be read from.
			local keyType = indexed.keyType
			if keyType == nil then
				if key == "string" then
					keyType = types.STRING
				elseif key == "integer" or key == "number" then
					keyType = types.NUMBER
				elseif key == "any" then
					keys[#keys + 1] = types.STRING
					keys[#keys + 1] = types.NUMBER
				else
					keyType = types.parse(key)
				end
			end
			if keyType then keys[#keys + 1] = keyType end
		end
		return types.union(keys)
	end
	if held:kind() == KIND.array then return types.NUMBER end
	if held:kind() == KIND.string or types.stringValueOf(held) then return types.NUMBER end
	local operation = fresh(KIND.keyof)
	operation:setElement(held)
	return operation
end

--- The value a type holds at a key. A quoted key is a field name, a union of keys indexes each
--- member, and a `keyof` names every value the object holds. An unresolved key keeps the
--- operation, the way `keyof` does.
---@param object lye.Type
---@param key lye.Type
function types.indexedAccess(object, key)
	if object:kind() == KIND.unknown or object:kind() == KIND.any
		or key:kind() == KIND.unknown or key:kind() == KIND.any then
		return types.mutable()
	end
	if key:kind() == KIND.union then
		local members = {}
		for index, member in ipairs(key:members()) do
			members[index] = types.indexedAccess(object, member)
		end
		return types.union(members)
	end
	---@type string?
	local name
	if key:kind() == KIND.extern then
		local written = assert(key:name())
		local first, last = written:sub(1, 1), written:sub(-1)
		if (first == '"' or first == "'") and last == first then name = written:sub(2, -2) end
	end
	if name then
		-- A field of a value that is not known yet is another indexed access, not an unknown:
		-- `T[K]["value"]` must survive until the substitution gives `T[K]` a shape.
		if object:kind() == KIND.indexed or object:kind() == KIND.extern or object:kind() == KIND.keyof
			or object:kind() == KIND.mapped or object:kind() == KIND.conditional then
			local held = fresh(KIND.indexed)
			held:setObject(object)
			held:setIndexKey(key)
			return held
		end
		return types.indexResult(object, name)
	end
	if key:kind() == KIND.number then
		if object:kind() == KIND.object and key:value() ~= nil then
			local found = object:field(tostring(key:value()))
			if found then return found end
			local indexed = object:indexed()
			if indexed and indexed.key ~= "string" then return indexed.type end
			return types.NIL_TYPE
		end
		if object:kind() == KIND.object then
			local indexed = object:indexed()
			if indexed and (indexed.key == "integer" or indexed.key == "number"
				or indexed.key == "any") then
				return indexed.type
			end
		end
		if object:kind() == KIND.array then return object:element() end
		-- A pointer is read with a number: `p[0]` is the element, and `int[2][1]` written in C is
		-- how a `int *` out-parameter is handed to a call. The element a `ffi.ptr<T>` points at is
		-- the T; an opaque `ffi.cdata*` says nothing about what it holds.
		if object:kind() == KIND.class then
			if object:name() == "ffi.ptr" and object:args() and object:argAt(1) then
				return object:argAt(1)
			end
			if object:name() == "ffi.cdata*" or object:name() == "ffi.cb*"
				or object:name() == "ffi.cnum*" then
				return types.mutable()
			end
		end
	end
	if key:kind() == KIND.string then
		if object:kind() == KIND.object then
			local indexed = object:indexed()
			if indexed and (indexed.key == "string" or indexed.key == "any") then
				return indexed.type
			end
		end
		if object:kind() == KIND.class then
			local indexed = object:indexed()
			if indexed and (indexed.key == "string" or indexed.key == "any") then
				return indexed.type
			end
		end
		local held = fresh(KIND.indexed)
		held:setObject(object)
		held:setIndexKey(key)
		return held
	end
	if key:kind() == KIND.keyof then
		local values = {}
		for _, member in ipairs((object:kind() == KIND.union and object:members()) or { object }) do
			if member:kind() == KIND.object or member:kind() == KIND.class then
				for _, _, field in member:eachField() do values[#values + 1] = field end
			elseif member:kind() == KIND.array then
				values[#values + 1] = member:element()
			end
		end
		return types.union(values)
	end
	local held = fresh(KIND.indexed)
	held:setObject(object)
	held:setIndexKey(key)
	return held
end

--- One mapped shape, expanded when the source's keys are known. A value is parsed with the key
--- variable standing for the key literal, so `{ [K in "a"|"b"]: K }` holds the names.
---@param key string
---@param source lye.Type
---@param value lye.Type
function types.mapped(key, source, value)
	if types.isSymbolic(source) then
		local held = fresh(KIND.mapped)
		held:setMappedKey(key)
		held:setSource(source)
		held:setMappedValue(value)
		return held
	end
	local fields = {}
	local keys = source:kind() == KIND.union and source:members() or { source }
	for _, one in ipairs(keys) do
		if one:kind() == KIND.number and one:value() ~= nil then
			fields[tostring(one:value())] = types.substitute(value, { [key] = one })
		elseif one:kind() == KIND.extern then
			local written = assert(one:name())
			local first, last = written:sub(1, 1), written:sub(-1)
			if (first == '"' or first == "'") and last == first then
				local name = written:sub(2, -2)
				fields[name] = types.substitute(value, { [key] = one })
			end
		elseif one:kind() == KIND.string then
			-- A string index signature maps every name; a shape cannot spell them, so the mapped
			-- type stays open with that value under a string key.
			return types.object({}, { key = "string", type = value })
		end
	end
	return types.object(fields)
end

--- A template literal type: the static text around its substitutions, or the string it spells
--- when every part is known. It is a string either way; a template that names a generic stays a
--- template until the substitution arrives.
---@param parts (string|lye.Type)[]
function types.template(parts)
	local text, symbolic = "", false
	for _, part in ipairs(parts) do
		if type(part) == "string" then
			text = text .. part
		else
			local handled = false
			if part:kind() == KIND.number and part:value() ~= nil then
				text = text .. tostring(part:value())
				handled = true
			end
			if part:kind() == KIND.boolean and part:value() ~= nil then
				text = text .. tostring(part:value())
				handled = true
			end
			if part:kind() == KIND.extern then
				local name = part:name()
				if name then
					local first, last = name:sub(1, 1), name:sub(-1)
					if (first == '"' or first == "'") and last == first then
						text = text .. name:sub(2, -2)
						handled = true
					end
				end
			end
			if not handled then symbolic = true end
		end
	end
	if not symbolic then return types.stringValue(text) end
	local held = fresh(KIND.template)
	held:setParts(parts)
	return held
end

--- Conditional branches are kept as text until the condition decides which one is needed. Parsing
--- both branches eagerly made a recursive alias read its own unbound tail forever: `Length<Nil>`
--- parsed the `Length<Nil["tail"]>` it would never take. The resolver is kept beside the type
--- rather than inside it, so a type graph written to a cache is still plain data. It lives in the
--- arena's side map rather than in a table keyed by the handle: a handle is weak now, and a live
--- row whose handle was collected and made again must still find the resolver of its text.
---@param type lye.Type
local function resolverOf(type)
	local held = shared:sideOf(type.id, "conditionalResolver")
	return held --[[@as (fun(text: string): lye.Type?)?]]
end

---@type fun(type: lye.Type, bindings: table<string, lye.Type>?, seen: table<lye.Type, lye.Type>?): lye.Type
local settleConditional

--- The text a string literal type spells, or nil when the type is not one.
---@param type lye.Type?
local function literalText(type)
	if not type or type:kind() ~= KIND.extern then return nil end
	local name = assert(type:name())
	local first, last = name:sub(1, 1), name:sub(-1)
	if (first == '"' or first == "'") and last == first then return name:sub(2, -2) end
end

--- Whether a pattern names an `infer` variable anywhere.
---@param type lye.Type?
local function hasInfer(type)
	if not type then return false end
	if type:kind() == KIND.infer then return true end
	if type:kind() == KIND.class then
		for _, arg in ipairs(type:args() or {}) do if hasInfer(arg) then return true end end
		return false
	end
	if type:kind() == KIND.union or type:kind() == KIND.intersection then
		for _, member in ipairs(type:members()) do if hasInfer(member) then return true end end
		return false
	end
	if type:kind() == KIND.array then return hasInfer(type:element()) end
	if type:kind() == KIND.fn then
		for _, param in ipairs(type:params()) do if hasInfer(param) then return true end end
		return hasInfer(type:returns()) or hasInfer(type:variadic())
	end
	if type:kind() == KIND.object then
		for _, _, field in type:eachField() do if hasInfer(types.asType(field)) then return true end end
		return false
	end
	if type:kind() == KIND.template then
		for _, part in ipairs(type:parts()) do
			if types.isType(part) and hasInfer(part) then return true end
		end
		return false
	end
	return false
end

--- Match a condition's `extends` pattern against a value, binding its `infer` names.
--- A class only matches a class of the same name; its arguments are matched in order.
---@param pattern lye.Type
---@param actual lye.Type
---@param bindings table<string, lye.Type>
---@return boolean
local function matchPattern(pattern, actual, bindings)
	if pattern:kind() == KIND.infer then
		local name = pattern:name()
		local held = bindings[name]
		if held then
			return types.display(held) == types.display(actual) or types.satisfies(actual, held)
		end
		bindings[name] = actual
		return true
	end
	if pattern:kind() == KIND.union then
		for _, member in ipairs(pattern:members()) do
			local trial = {}
			for name, held in pairs(bindings) do trial[name] = held end
			if matchPattern(member, actual, trial) then
				for name, held in pairs(trial) do bindings[name] = held end
				return true
			end
		end
		return false
	end
	if pattern:kind() == KIND.class then
		if actual:kind() ~= KIND.class or actual:name() ~= pattern:name() then return false end
		if #(pattern:args() or {}) ~= #(actual:args() or {}) then return false end
		for index, arg in ipairs(pattern:args() or {}) do
			if not matchPattern(arg, actual:argAt(index), bindings) then return false end
		end
		return true
	end
	if pattern:kind() == KIND.array then
		return actual:kind() == KIND.array and matchPattern(pattern:element(), actual:element(), bindings)
	end
	if pattern:kind() == KIND.fn then
		if actual:kind() ~= KIND.fn or #pattern:params() ~= #actual:params() then return false end
		for index, param in ipairs(pattern:params()) do
			if not matchPattern(param, actual:paramAt(index), bindings) then return false end
		end
		return matchPattern(pattern:returns(), actual:returns(), bindings)
	end
	if pattern:kind() == KIND.template then
		local text = literalText(actual)
		if not text then return false end
		---@cast text string
		local at, index = 1, 1
		while index <= #pattern:parts() do
			local part = pattern:partAt(index)
			if _G.type(part) == "string" then
				if part ~= "" then
					if text:sub(at, at + #part - 1) ~= part then return false end
					at += #part
				end
				index += 1
			elseif part:kind() == KIND.infer then
				local nextPart = pattern:partAt(index + 1)
				local capture
				if _G.type(nextPart) == "string" and nextPart ~= "" then
					---@cast nextPart string
					local found = text:find(nextPart, at, true)
					if not found then return false end
					capture = text:sub(at, found - 1)
					at = found + #nextPart
					index += 2
				else
					-- A final infer takes the rest; one before another infer takes a single
					-- character, as TypeScript's matcher does.
					if index == #pattern:parts() then
						capture = text:sub(at)
						at = #text + 1
					else
						capture = text:sub(at, at)
						at += 1
					end
					index += 1
				end
				local held = bindings[part:name()]
				if held then
					if types.display(held) ~= types.display(types.stringValue(capture)) then return false end
				else
					bindings[part:name()] = types.stringValue(capture)
				end
			else
				return false
			end
		end
		return at > #text
	end
	return types.satisfies(actual, pattern)
end

--- A conditional type, evaluated as soon as both sides are known. A conditional whose check is a
--- union distributes over its members when its pattern binds an `infer`: the result is the union
--- of each member's branch.
---@param check lye.Type
---@param extends lye.Type
---@param thenType lye.Type
---@param elseType lye.Type
function types.conditional(check, extends, thenType, elseType)
	local inferred = hasInfer(extends)
	if not inferred and not types.isSymbolic(check) and not types.isSymbolic(extends) then
		return types.satisfies(check, extends) and thenType or elseType
	end
	if inferred and not types.isSymbolic(check) then
		if check:kind() == KIND.union then
			local members = {}
			for index, member in ipairs(check:members()) do
				members[index] = types.conditional(member, extends, thenType, elseType)
			end
			return types.union(members)
		end
		local bindings = {}
		if matchPattern(extends, check, bindings) then
			return types.substitute(thenType, bindings)
		end
		return elseType
	end
	local held = fresh(KIND.conditional)
	held:setCheck(check)
	held:setExtends(extends)
	held:setThenType(thenType)
	held:setElseType(elseType)
	return held
end

--- A conditional whose branches have not been read yet. Only the branch the condition selects is
--- parsed, which is what lets a recursive alias terminate instead of expanding both sides.
---@param check lye.Type
---@param extends lye.Type
---@param thenText string
---@param elseText string
---@param resolve (fun(text: string): lye.Type?)?
---@return lye.Type
function types.lazyConditional(check, extends, thenText, elseText, resolve)
	local held = fresh(KIND.conditional)
	held:setCheck(check)
	held:setExtends(extends)
	held:setThenText(thenText)
	held:setElseText(elseText)
	shared:setSide(held.id, "conditionalResolver", resolve)
	return held
end

--- Combine two types. An unknown operand contributes nothing, so evolving a variable from
--- its first assignment does not have to special-case the unknown it started as.
---@param left lye.Type
---@param right lye.Type
---@return lye.Type
function types.combine(left, right)
	-- A *mutable* unknown is a promise rather than an answer: it holds the place of a value not yet
	-- typed. Taking the other side throws the promise away and turns a guard into a contradiction.
	if types.isMutable(left) then return left end
	if types.isMutable(right) then return right end
	if left:kind() == KIND.unknown then return right end
	if right:kind() == KIND.unknown then return left end
	if types.display(left) == types.display(right) then return left end
	-- An empty table is a container waiting to be filled, so where the other side is one too it takes
	-- that shape instead of widening it. Asked of the other side, so `nil` still combines with it.
	if types.isUnknownShape(left) and types.satisfies(left, right) then return right end
	if types.isUnknownShape(right) and types.satisfies(right, left) then return left end
	return types.union({ left, right })
end

--- Whether every possible value of `type` fits `constraint`.
---@param type lye.Type
local function stringValueOf(type)
	if type:kind() ~= KIND.extern then return nil end
	local name = assert(type:name())
	local first, last = name:sub(1, 1), name:sub(-1)
	if (first == '"' or first == "'") and last == first then return name:sub(2, -2) end
end

--- The text a string literal type spells, when it is one: `"a"` gives `a`. A string value is the
--- string it names, which is what makes a literal exact in `fits` and readable by a check without
--- taking the type apart.
---@param type lye.Type?
---@return string?
function types.stringValueOf(type)
	return type and stringValueOf(type) or nil
end

--- What a list literal holds at one written position, when the list is a tuple of expressions and
--- the caller wrote the index down. A union of constructor shapes reads the position from every
--- member that has one, the way a field is read from a union of shapes. Nil for a list that does
--- not carry positions or an index past its end.
---@param type lye.Type
---@param index integer
---@return lye.Type?
function types.tupleAt(type, index)
	local kind = type:kind()
	if kind == KIND.union or kind == KIND.intersection then
		---@type lye.Type[]
		local parts = {}
		for at = 1, type:memberCount() do
			local member = type:memberAt(at)
			local held = types.tupleAt(member, index) or types.indexResult(member, nil)
			local heldKind = held:kind()
			if heldKind ~= KIND.unknown and heldKind ~= KIND.any
			and heldKind ~= KIND["nil"] then
				parts[#parts + 1] = held
			end
		end
		return #parts > 0 and types.union(parts) or nil
	end
	local positions = type:positions()
	if positions == nil then return nil end
	return positions[index]
end

--- Whether a value of this type is one of these variants, or a union holding one. This is the
--- question a builtin's fields are read with: a value that may be absent is still a string wherever
--- it is one, so `string?` reads the string library while the nil member contributes nothing.
--- `satisfies` is the wrong question there — it accepts an unknown for every constraint, so asking
--- it made every untyped name a string and read `symbol.len` off the string library.
---@param type lye.Type
---@param kind integer one of KIND
function types.mayBe(type, kind)
	if type:kind() == KIND.union then
		for index = 1, type:memberCount() do
			local member = type:memberAt(index)
			if member:kind() == kind then return true end
			-- A string value is a string: `("a b"):gsub(...)` reads the string library the same
			-- way a name typed `string` does.
			if kind == KIND.string and stringValueOf(member) then return true end
		end
		return false
	end
	if kind == KIND.string and stringValueOf(type) then return true end
	return type:kind() == kind
end

--- Whether a parameter may be left out of a call. `?` reads as a union with `nil`, and a
--- parameter whose type says absence is possible — `any`, `unknown`, `nil`, `void` — is one the
--- caller does not have to fill.
---@param held lye.Type
---@return boolean
function types.isOptionalParameter(held)
	local kind = held:kind()
	if kind == KIND.any or kind == KIND.unknown or kind == KIND["nil"] or kind == KIND.void then
		return true
	end
	if kind ~= KIND.union then return false end
	for index = 1, held:memberCount() do
		local memberKind = held:memberAt(index):kind()
		if memberKind == KIND["nil"] or memberKind == KIND.void or memberKind == KIND.any
			or memberKind == KIND.unknown then return true end
	end
	return false
end

--- How deep a comparison walks before it stops asking. A type can hold itself — a class with a
--- `---@field target lye.cdef.Type` field is one — and two of those walk each other without end.
local MAX_COMPARE_DEPTH = 64

--- The comparison itself, at a depth. Declared before the wrapper so `methodFits` can walk into it
--- without starting the count over.
---@type fun(type: lye.Type, constraint: lye.Type, depth: integer, seen: table<lye.Type, table<lye.Type, boolean>>): boolean
local fits

--- Whether a field of an inferred shape fits a declared field. The stored field is the widened
--- type a mutable location has, but the constructor wrote a literal, and a check of the value at
--- the construct (`f({ kind = "home" })`, a `---@return` literal union) reads that value: it is
--- `"home"` there, not any string. The literal is dropped as soon as the field is written, so a
--- table that was mutated is compared by its widened type alone.
---@param held lye.Type
---@param name string
---@param have lye.Type
---@param wanted lye.Type
---@param depth integer
---@param seen table<lye.Type, table<lye.Type, boolean>>
---@return boolean
local function inferredFieldFits(held, name, have, wanted, depth, seen)
	if fits(have, wanted, depth + 1, seen) then return true end
	if held:kind() ~= KIND.object or held:isInferred() ~= true then return false end
	---@type lye.Type?
	local literal
	local literals = types.typeMapOf(held:literalFields())
	if literals then literal = literals[name] end
	local widened = types.booleanMapOf(held:widenedFields())
	if widened and widened[name] then literal = nil end
	if literal ~= nil and fits(literal, wanted, depth + 1, seen) then return true end
	-- A field the table's own code writes after the constructor is part of the shape even at a
	-- check written above that write: the write exists, so the table is being built rather than
	-- missing a field, and the value it will hold is what the promise is compared against. A
	-- copied type keeps only the mark; the shape was still built by a write.
	local writeMap = types.nameSetOf(held:fieldWrites())
	local writes = writeMap and writeMap[name]
	local added = types.booleanMapOf(held:addedFields())
	local addedHere = added ~= nil and added[name] == true
	if writes or addedHere then
		local present = types.excludeType(have, types.NIL_TYPE)
		if present ~= nil and fits(present, wanted, depth + 1, seen) then return true end
	end
	-- A shape read from a constructor is a table a program built, and a field it writes may be
	-- optional where a read does not follow the write. The value the field does hold still has to
	-- fit the promise; the missing half is the read's timing, not a field the table never had.
	-- (A field the table never has at all is absent from `fields`, and is still refused above.)
	local present = types.excludeType(have, types.NIL_TYPE)
	if present ~= nil and present ~= have and fits(present, wanted, depth + 1, seen) then return true end
	return false
end

--- A method written without its receiver fits one written with it, which is how a field declared
--- `fun(self: P, label: string)` and a body declared `function p:set(label)` describe the same
--- callable. The extra parameter has to be what the method is called on, or it is not a receiver.
---@param have lye.Type
---@param wanted lye.Type
---@param owner lye.Type the class the field belongs to
---@param depth integer
---@param seen table<lye.Type, table<lye.Type, boolean>>
---@param bivariant boolean? accept a receiver related in either direction, as TypeScript reads a method
local function methodFits(have, wanted, owner, depth, seen, bivariant)
	if not types.isFn(have) then return false end
	-- A field written optional is that signature with `nil` beside it, and a body that is a callable
	-- fits it: the member to compare against is the signature, not the union.
	if wanted:kind() == KIND.union then
		for _, member in ipairs(wanted:members()) do
			if types.isFn(member) and methodFits(have, member, owner, depth + 1, seen, bivariant) then
				return true
			end
		end
		return false
	end
	if not types.isFn(wanted) then return false end
	if #wanted:params() ~= #have:params() + 1 then return false end
	local receiver = wanted:paramAt(1)
	-- A value's method is called on a value of the class that declares it, so the receiver the
	-- target names and the owning class need only be related one way — TypeScript checks method
	-- parameters bivariantly for exactly this. The other parameters stay contravariant.
	if not fits(receiver, owner, depth + 1, seen)
		and not (bivariant and fits(owner, receiver, depth + 1, seen)) then
		return false
	end
	local rest = {}
	for index = 2, #wanted:params() do rest[#rest + 1] = wanted:paramAt(index) end
	return fits(have, types.fn(rest, wanted:returns(), wanted:isVariadic(), wanted:isSpread(), wanted:variadic()),
		depth + 1, seen)
end

--- The literal a constructor's field actually holds. An inferred shape widens a value its
--- constructor spelled — `{ kind = "home" }` stores `string` — and keeps the literal beside the
--- field for exactly the check that wants it; a write of a non-literal clears that record.
---@param type lye.Type a shape inferred from a constructor
---@param name string
---@param have lye.Type the widened field
local function literalTagOf(type, name, have)
	local literals = types.typeMapOf(type:literalFields())
	if not literals then return have end
	local literal = literals[name]
	if not literal then return have end
	local widened = types.booleanMapOf(type:widenedFields())
	if widened and widened[name] then return have end
	return literal
end

--- Whether every literal a constructor's tag may hold fits some member of a union of shapes.
--- `{ kind = cond and "folders" or "home" }` is one of the union's tables, though no single member
--- accepts the union tag as a whole. Only a shape a constructor built distributes: a declared
--- shape naming a union tag says the object may be either, and handing it to a member's reader
--- would let a write mean something the source never said.
---@param type lye.Type
---@param constraint lye.Type
---@param depth integer
---@param seen table<lye.Type, table<lye.Type, boolean>>
---@return boolean
local function distributesOverUnion(type, constraint, depth, seen)
	if type:kind() ~= KIND.object or type:isInferred() ~= true then return false end
	-- A literal is a whole value of the object only when a shape describes the rest of it.
	for index = 1, constraint:memberCount() do
		local member = constraint:memberAt(index)
		if member:kind() ~= KIND.object and member:kind() ~= KIND.class then return false end
	end
	for findex = 1, type:fieldCount() do
		local name, have = type:fieldAt(findex)
		local tag = literalTagOf(type, name, have)
		if tag:kind() == KIND.union and tag:memberCount() > 1 then
			local count = tag:memberCount()
			local allLiterals = true
			for index = 1, count do
				if baseOfLiteral(tag:memberAt(index)) == nil then
					allLiterals = false
					break
				end
			end
			if allLiterals then
				for index = 1, count do
					-- The copy is the shape with this one literal in the tag: the other fields keep
					-- the literals their own constructor recorded, so a second tag distributes too.
					local split = assert(types.copy(type))
					split:setField(name, tag:memberAt(index))
					if not fits(split, constraint, depth + 1, seen) then return false end
				end
				return true
			end
		end
	end
	return false
end

--- Whether every possible value of `type` fits `constraint`. A mutable unknown is a placeholder,
--- not a commitment: the comparison never promotes it, so a question that comes back false has
--- left both operands as it found them. A caller that means to learn the answer calls `promote`.
---@param type lye.Type
---@param constraint lye.Type
function types.satisfies(type, constraint)
	return fits(type, constraint, 0, {})
end

--- A struct a cdef declared, as opposed to a pointer, an array, or a scalar: a constructor may
--- leave its fields out and the engine zeroes them.
---@param candidate lye.Type?
local function isCObject(candidate)
	if not candidate or candidate:kind() ~= KIND.class then return false end
	local name = candidate:name()
	if name == "ffi.cdata*" or name == "ffi.ptr" or name == "ffi.array"
		or name == "ffi.cb*" or name == "ffi.cnum" or name == "ffi.cnum*" then
		return false
	end
	for _, parent in ipairs(candidate:parents() or {}) do
		if parent:kind() == KIND.class and parent:name() == "ffi.cdata*" then return true end
	end
	return false
end

--- The required data fields a class shape asks for and an object literal does not carry. A
--- method is not counted: it comes from the metatable the literal is given, as `setmetatable`
--- does. An empty literal is exactly the case a call has to refuse, where a declaration may be
--- building its table over several statements.
---@param constraint lye.Type
---@param actual lye.Type
---@return string[] missing
function types.missingRequiredFields(constraint, actual)
	local missing = {}
	if constraint:kind() ~= KIND.class or actual:kind() ~= KIND.object then return missing end
	-- A bare `table` may hold every field; nothing written says one is absent.
	if actual == types.LOOSE_TABLE then return missing end
	-- A C struct is built by a constructor that zeroes what the table leaves out.
	if isCObject(constraint) then return missing end
	for _, name, wanted in constraint:eachField() do
		local fieldType = types.asType(wanted)
		if type(name) == "string" and fieldType ~= nil
			and not types.isFn(fieldType) and actual:field(name) == nil
			and not types.satisfies(types.NIL_TYPE, fieldType) then
			missing[#missing + 1] = name
		end
	end
	table.sort(missing)
	return missing
end


---@param candidate lye.Type?
local function isCNumber(candidate)
	if not candidate or candidate:kind() ~= KIND.class then return false end
	-- The tag is set once, here or when the class is built, so a class that inherits from one
	-- that inherits from `ffi.cnum*` is answered without walking the chain on every use.
	if candidate:flag(FLAG.CNUMBER) then return true end
	-- An absent tag is "not computed"; the memo below writes false and then the answer.
	local result = C_NUMBER[candidate:name()] == true
	if not result then
		for index = 1, candidate:parentCount() do
			if isCNumber(candidate:parentAt(index)) then
				result = true
				break
			end
		end
	end
	candidate:setFlag(FLAG.CNUMBER, result)
	return result
end

-- The classes that stand for C memory: a struct, a callback, an array, a pointer, a scalar.
local C_DATA = {
	["ffi.cdata*"] = true, ["ffi.ptr"] = true, ["ffi.array"] = true, ["ffi.cb*"] = true,
	["ffi.cnum"] = true, ["ffi.cnum*"] = true,
}

---@param candidate lye.Type?
function types.isCData(candidate)
	if not candidate then return false end
	if candidate:kind() == KIND.class then
		if candidate:name() and C_DATA[candidate:name()] then return true end
		for _, parent in ipairs(candidate:parents() or {}) do
			if parent:kind() == KIND.class and parent:name() and C_DATA[parent:name()] then return true end
		end
	end
	return candidate:kind() == KIND.array
end

local isCData = types.isCData

--- The element a pointer points at, when the type is one the definitions spell.
---@param candidate lye.Type?
local function pointerTarget(candidate)
	if candidate and candidate:kind() == KIND.class and candidate:name() == "ffi.ptr" then
		return candidate:argAt(1)
	end
end

--- The type an index signature's key names: `[string]` and `[integer]` are the keys a value is
--- written with, and `[any]` accepts either.
---@param key string
local function indexKeyType(key)
	if key == "string" then return types.STRING end
	if key == "integer" or key == "number" then return types.NUMBER end
	if key == "any" then return types.ANY_TYPE end
end

--- The comparison's rules, at a depth. The wrapper records the pair being compared, so a pair
--- asked again only because it holds itself finds the assumption it is being worked out for.
---@param type lye.Type
---@param constraint lye.Type
---@param depth integer
---@param seen table<lye.Type, table<lye.Type, boolean>>
local function compareFits(type, constraint, depth, seen)

	-- A boolean written out is that value too, which is what a discriminant is compared against.
	-- `any` fits every constraint, a literal one included: that is the whole promise of `any`, and
	-- TypeScript reads it the same way.
	if constraint:kind() == KIND.boolean and constraint:value() ~= nil then
		return type:kind() == KIND.any
			or (type:kind() == KIND.boolean and type:value() == constraint:value())
	end

	-- One number is an exact value and nothing is known cannot be shown to be it: `---@return 521`
	-- asks for 521, not any number. `any` is not a value nothing is known about, it is every value,
	-- so a place that named one number still accepts it.
	if constraint:kind() == KIND.number and constraint:value() then
		return type:kind() == KIND.any
			or (type:kind() == KIND.number and type:value() == constraint:value())
	end

	if constraint:kind() == KIND.any or constraint:kind() == KIND.unknown then return true end
	if type:kind() == KIND.unknown or type:kind() == KIND.any then return true end
	-- A written bare `table` holds anything under any key, so it is accepted wherever a table is,
	-- as `any` is: a shape, a class, a list or a map. LuaLS reads it the same way; `strict` is how
	-- a project refuses the bare `table` itself.
	if type == types.LOOSE_TABLE then
		local kind = constraint:kind()
		if kind == KIND.object or kind == KIND.class or kind == KIND.array or kind == KIND.table then
			return true
		end
	end
	-- A generic variable written with a constraint is read as that constraint wherever a
	-- non-generic type is wanted: `---@generic T: Entry` promises every `T` value is an `Entry`,
	-- so a body that stores or passes one needs no cast, the way TypeScript reads a type
	-- parameter. A target that still names the variable — `T` itself, `T` in a union — takes it
	-- whole: the call may have bound a subtype, and only the variable says that.
	if type:kind() == KIND.extern then
		local bound = type:bound()
		if bound ~= nil then
			local name = type:name()
			if name ~= nil and not types.mentions(constraint, { [name] = true }) then
				return fits(bound, constraint, depth + 1, seen)
			end
		end
	end
	-- A function that gives nothing back gives nil to a caller that takes a value. A callback
	-- written `function() end` is what a handler ignoring its arguments is written as, and it
	-- fits a signature whose result is optional.
	if type:kind() == KIND.void then return fits(types.NIL_TYPE, constraint, depth + 1, seen) end

	-- A conditional with text branches is settled before the value-specific checks: `3` has to
	-- see the number the recursive expression gives, not the expression it was written as.
	if type:kind() == KIND.conditional and type:thenText() then
		local settled = types.settleConditional(type)
		if settled ~= type then return fits(settled, constraint, depth + 1, seen) end
	end
	if constraint:kind() == KIND.conditional and constraint:thenText() then
		local settled = types.settleConditional(constraint)
		if settled ~= constraint then return fits(type, settled, depth + 1, seen) end
	end

	-- A C number is a cdata the engine converts wherever a number is wanted, so refusing it would
	-- report code the engine runs. The class keeps the name it was written with, marker and all.
	if isCNumber(type) and (constraint:kind() == KIND.number or isCNumber(constraint)) then
		return true
	end

	-- And the other way: a Lua number written into a C number is converted by the engine, which is
	-- what assigning `32` to a `size_t` does. The difference shows in what a value *is*.
	if isCNumber(constraint) and (type:kind() == KIND.number or type:kind() == KIND.boolean) then
		return true
	end

	-- A C array is cdata, and the engine lets one stand where a pointer is wanted: a struct field
	-- or a function parameter written `T *` is filled by the `T[]` the caller built.
	if type:kind() == KIND.array and constraint:kind() == KIND.class and constraint:name() == "ffi.cdata*" then
		return true
	end
	-- And the other way round: a `T[]` annotation stands where a header's `ffi.array<T>` is wanted.
	if type:kind() == KIND.array and constraint:kind() == KIND.class and constraint:name() == "ffi.array"
		and constraint:args() and constraint:argAt(1) then
		return fits(type:element(), constraint:argAt(1), depth + 1, seen)
	end
	local target = pointerTarget(constraint)
	if target then
		-- Assigning nil to a pointer is assigning NULL. A Lua string is bytes rather than a
		-- pointer: the engine converts it only for a `const` pointer to an 8-bit type, which the
		-- ffi plugin writes as `string|ffi.ptr<…>` for the parameter that takes it. A pointer
		-- written without `const` takes no string, so none is accepted here.
		if type:kind() == KIND["nil"] then return true end
		if type:kind() == KIND.number and type:value() == 0 then return true end
		if type:kind() == KIND.array and fits(type:element(), target, depth + 1, seen) then return true end
		if type:kind() == KIND.class and type:name() == "ffi.ptr" then
			local held = type:argAt(1)
			if held and target:kind() == KIND.class and target:name() == "ffi.cdata*" and isCData(held) then
				return true
			end
			if held and fits(held, target, depth + 1, seen) then return true end
		end
		-- A struct is cdata, and passing one where a `void *` is wanted is how `pNext` chains.
		if type:kind() == KIND.class and isCData(type)
			and target:kind() == KIND.class and target:name() == "ffi.cdata*" then
			return true
		end
		-- The engine hands a struct value where a pointer to that same struct is wanted by
		-- taking its address: `int kevent(..., const struct kevent *changelist, ...)` is called
		-- with the `struct kevent` itself.
		if type:kind() == KIND.class and isCData(type)
			and target:kind() == KIND.class and target:name() == type:name() then
			return true
		end
		if type:kind() == KIND.class and fits(type, target, depth + 1, seen) then return true end
	end
	if constraint:kind() == KIND.class and constraint:name() == "ffi.cdata*" and isCData(type) then
		return true
	end
	-- A handle the definitions write as an opaque cdata class (`HWND`, `LPCSTR`) carries no fields
	-- and is a pointer at runtime: it stands where any pointer or any other handle is wanted, and
	-- moving one between the modules that name it its own way is what the API is built on.
	if type:kind() == KIND.class and isCData(type) and type:fieldCount() == 0
		and constraint:kind() == KIND.class
		and (constraint:name() == "ffi.ptr" or (isCData(constraint) and constraint:fieldCount() == 0)) then
		return true
	end
	-- A C callback cdata is a function at runtime: `ffi.cast("WNDPROC", fn)` hands back the
	-- pointer the engine calls, and a function that returns one is returning the callable type
	-- its annotation names.
	if constraint:kind() == KIND.fn and type:kind() == KIND.class then
		if type:name() == "ffi.cb*" then return true end
		for _, parent in ipairs(type:parents() or {}) do
			if parent:kind() == KIND.class and parent:name() == "ffi.cb*" then return true end
		end
	end
	-- The engine turns a Lua function into a C callback where a function pointer is wanted:
	-- `ffi.C.luaJIT_profile_start(L, mode, function(data, L, n, vm) ... end, nil)` is the
	-- documented way to write one. The literal is what the slot takes.
	if constraint:kind() == KIND.class and constraint:name() == "ffi.cb*" and type:kind() == KIND.fn then
		return true
	end
	-- A lightuserdata is a `void *`, and the engine passes one wherever a pointer parameter is
	-- wanted: a guest thread arrives as a lightuserdata and every raw lua_* call takes it.
	if type:kind() == KIND.lightuserdata and constraint:kind() == KIND.class
		and constraint:name() == "ffi.ptr" then
		return true
	end
	-- A pointer to a struct is read as the struct by the definitions, and an array of that struct
	-- is the same memory: `pQueueCreateInfos` takes the `VkDeviceQueueCreateInfo[]` the caller built.
	if isCObject(constraint) and type:kind() == KIND.array
		and fits(type:element(), constraint, depth + 1, seen) then
		return true
	end

	-- A quoted name is a string value rather than a name to look up, so it is one of the strings and
	-- only that same string fits it. A `never` fits every constraint, and nothing else fits a `never`.
	if type:kind() == KIND.never then return true end
	if constraint:kind() == KIND.never then return false end

	-- Returning nothing is not returning nil, but a caller cannot tell the two apart, so either
	-- spelling fits the other.
	if constraint:kind() == KIND.void then return type:kind() == KIND.void or type:kind() == KIND["nil"] end
	if type:kind() == KIND.void then return constraint:kind() == KIND["nil"] end

	local wanted = stringValueOf(constraint)
	-- A string value names one string and only that string fits it, the way a number value is
	-- exact. A value typed as any string does not fit it: `"r"|"w"` exists to say which strings
	-- a parameter takes, and `string` says it may be any of them.
	if wanted then return stringValueOf(type) == wanted end
	if constraint:kind() == KIND.string and stringValueOf(type) then return true end
	-- An intersection is every one of its members: a value fits it only when it fits each, and a
	-- value that is an intersection fits a constraint when one of its members already does.
	if constraint:kind() == KIND.intersection then
		local head, count = VECTORS[ROWS[constraint.id].vecBase + MEMBERS_AT].head, VECTORS[ROWS[constraint.id].vecBase + MEMBERS_AT].count
		for index = 1, count do
			if not fits(type, HANDLES[SLAB[head + index - 1]], depth + 1, seen) then return false end
		end
		return true
	end
	if type:kind() == KIND.intersection then
		local head, count = VECTORS[ROWS[type.id].vecBase + MEMBERS_AT].head, VECTORS[ROWS[type.id].vecBase + MEMBERS_AT].count
		for index = 1, count do
			if fits(HANDLES[SLAB[head + index - 1]], constraint, depth + 1, seen) then return true end
		end
		return false
	end
	-- The type-level operations. Their answers are strings/keys/values; when a name is still
	-- unresolved the operation is what both sides share, so it is accepted rather than guessed.
	if constraint:kind() == KIND.keyof or type:kind() == KIND.keyof then
		return type:kind() == KIND.string or type:kind() == KIND.number or type:kind() == KIND.boolean
			or type:kind() == KIND.union or type:kind() == KIND.keyof
	end
	if constraint:kind() == KIND.indexed or type:kind() == KIND.indexed then
		local wanted = constraint:kind() == KIND.indexed and constraint or nil
		local have = type:kind() == KIND.indexed and type or nil
		if wanted and have then return fits(wanted:object(), have:object(), depth + 1, seen) end
		if have then
			local value = types.indexedAccess(have:object(), have:indexKey())
			if value:kind() ~= KIND.indexed then return fits(value, constraint, depth + 1, seen) end
		end
		if wanted then
			local value = types.indexedAccess(wanted:object(), wanted:indexKey())
			if value:kind() ~= KIND.indexed then return fits(type, value, depth + 1, seen) end
		end
		return true
	end
	if constraint:kind() == KIND.conditional or type:kind() == KIND.conditional then
		local decided = constraint:kind() == KIND.conditional and constraint or type
		if decided:thenText() then
			local settled = types.settleConditional(decided)
			if settled ~= decided then
				if constraint:kind() == KIND.conditional then return fits(type, settled, depth + 1, seen) end
				return fits(settled, constraint, depth + 1, seen)
			end
		end
		local decidedCheck, decidedExtends = decided:check(), decided:extends()
		if decidedCheck and decidedExtends
			and not types.isSymbolic(decidedCheck) and not types.isSymbolic(decidedExtends) then
			local answer = types.satisfies(decidedCheck, decidedExtends)
				and decided:thenType() or decided:elseType()
			if not answer then return true end
			if constraint:kind() == KIND.conditional then return fits(type, answer, depth + 1, seen) end
			return fits(answer, constraint, depth + 1, seen)
		end
		return true
	end
	-- A type-level operation is evaluated where both operands are known. While one is still a
	-- variable it is a promise rather than a shape, so a value of any type may be what it gives.
	if constraint:kind() == KIND.operation or type:kind() == KIND.operation then
		local decided = constraint:kind() == KIND.operation and constraint or type
		if types.isSymbolic(decided) then return true end
		local value = types.operation(decided:op(), decided:left(), decided:right())
		if value ~= decided then
			if constraint:kind() == KIND.operation then return fits(type, value, depth + 1, seen) end
			return fits(value, constraint, depth + 1, seen)
		end
		return true
	end
	-- A length is known once its operand is. Like an operation, a symbolic one is a promise.
	if constraint:kind() == KIND.length or type:kind() == KIND.length then
		local decided = constraint:kind() == KIND.length and constraint or type
		if types.isSymbolic(decided) then return true end
		local value = types.length(decided:element())
		if value ~= decided then
			if constraint:kind() == KIND.length then return fits(type, value, depth + 1, seen) end
			return fits(value, constraint, depth + 1, seen)
		end
		return true
	end
	-- A mapped type is a shape once its source names keys it can enumerate. It is expanded here
	-- rather than compared as an operation: `{[K in keyof T]: number}` is a parameter's shape, and
	-- an object with a string field has to be refused by it.
	if constraint:kind() == KIND.mapped or type:kind() == KIND.mapped then
		local decided = constraint:kind() == KIND.mapped and constraint or type
		---@cast decided { key: string, source: lye.Type, value: lye.Type }
		if types.isSymbolic(decided:source()) then return true end
		local expanded = types.mapped(decided:mappedKey(), decided:source(), decided:mappedValue())
		if expanded:kind() == KIND.mapped then return true end
		if constraint:kind() == KIND.mapped then return fits(type, expanded, depth + 1, seen) end
		return fits(expanded, constraint, depth + 1, seen)
	end
	if constraint:kind() == KIND.template or type:kind() == KIND.template then
		return type:kind() == KIND.string or type:kind() == KIND.template
			or constraint:kind() == KIND.string or constraint:kind() == KIND.template
			or stringValueOf(type) ~= nil or stringValueOf(constraint) ~= nil
	end
	-- A union fits only when every member does, and this is asked first: `A|B` fits `A|B`, while
	-- the other order would ask whether one member accepts the whole union.
	if type:kind() == KIND.union then
		local head, count = VECTORS[ROWS[type.id].vecBase + MEMBERS_AT].head, VECTORS[ROWS[type.id].vecBase + MEMBERS_AT].count
		for index = 1, count do
			if not fits(HANDLES[SLAB[head + index - 1]], constraint, depth + 1, seen) then return false end
		end
		return true
	end

	if constraint:kind() == KIND.union then
		local head, count = VECTORS[ROWS[constraint.id].vecBase + MEMBERS_AT].head, VECTORS[ROWS[constraint.id].vecBase + MEMBERS_AT].count
		for index = 1, count do
			if fits(type, HANDLES[SLAB[head + index - 1]], depth + 1, seen) then return true end
		end
		-- No member takes the value as a whole. A constructor whose tag is a union of literals is
		-- one of the members on each path, so each literal is tried on its own.
		return distributesOverUnion(type, constraint, depth, seen)
	end

	-- In Lua every structured value is a table: an instance of a class, a table literal and a list
	-- all are, so all of them fit the `table` the definitions write where one is expected.
	if constraint:kind() == KIND.table then
		return type:kind() == KIND.table or type:kind() == KIND.object or type:kind() == KIND.class
			or type:kind() == KIND.array
	end

	if constraint:kind() == KIND.extern then
		-- The other direction of the same thing: a class fits a name written for it.
		local written = constraint:name()
		if type:name() == written then return true end
		if type:kind() == KIND.class then
			-- A generic spelling a file could not resolve is still the class it displays: the
			-- definitions write `ffi.ptr<ffi.cdata*>` in one file and build the class in another.
			if types.display(type) == written then return true end
			-- A name nothing resolved still stands for the class it names, so a value of a class
			-- that extends it fits: `ffi.array<…>` and `ffi.ptr<…>` are `ffi.cdata*`.
			for _, parent in ipairs(type:parents()) do
				if fits(parent, constraint, depth + 1, seen) then return true end
			end
		end
		return false
	end

	if constraint:kind() == KIND.class then
		-- A table is how a class is built, so a bare `table` fits. An object literal is a shape
		-- that says exactly what it holds: every required field of the class has to be there, or
		-- `f({})` would satisfy any class at all. A class is built in pieces on the table that
		-- declares it, and that is a `table`, not an object literal with no fields.
		if type:kind() == KIND.table then return true end
		if type:kind() == KIND.object then
			if types.isUnknownShape(type) then
				-- `local c = {}` followed by writes is how a class table is built. A literal handed
				-- to a call is checked separately: there is no later write to complete it.
				return true
			end
			local map = ROWS[constraint.id].map
			local fhead, fcount = FIELD_HEADS[map], FIELD_COUNTS[map]
			for findex = 1, fcount do
				local entry = FIELD_SLAB[fhead + findex - 1]
				local name, wanted = STRINGS[entry.name], HANDLES[entry.type]
				local have = type:field(name)
				if have then
					if not inferredFieldFits(type, name, have, wanted, depth, seen)
						and not methodFits(have, wanted, constraint, depth + 1, seen) then return false end
				elseif not types.isFn(wanted) and not isCObject(constraint)
					and not fits(types.NIL_TYPE, wanted, depth + 1, seen) then
					-- A method comes from the metatable an instance is built with, not from the
					-- literal that holds its data; a data field has to be written.
					return false
				end
			end
			return true
		end
		-- A class named after a builtin type *is* that type: `builtin.lua` declares
		-- `---@class string`, which is what makes `ffi.new("Vec")` fit the `ffi.cdecl*` extending it.
		if SIMPLE[constraint:name()] then
			return fits(type, types.base(constraint:name()), depth + 1, seen)
		end
		-- A value that fits what the class extends fits the class, but only when the parent is a
		-- builtin: `---@class ffi.cdecl*: string` is a string and a string is exactly what a
		-- parameter of it takes, while `---@class Dog: Animal` is a type of its own and does not
		-- make an Animal — or a sibling Cat — a Dog. A class parent is walked from the value's
		-- side below, where the subclass relation lives.
		for _, parent in ipairs(constraint:parents() or {}) do
			local parentKind = parent:kind()
			local isBuiltin = SIMPLE[KIND_NAME[parentKind] or ""]
				or (parentKind == KIND.class and SIMPLE[parent:name()])
			if isBuiltin and fits(type, parent, depth + 1, seen) then return true end
		end
		-- A name this document never resolved is that name's class when the class is called the
		-- same thing, and the file that declares it is what makes it the class. A generic spelling
		-- is matched the same way: an unresolved `ffi.ptr<ffi.cdata*>` is the class it displays.
		if type:kind() == KIND.extern and (type:name() == constraint:name()
			or type:name() == types.display(constraint)) then
			return true
		end
		if type:kind() ~= KIND.class then return false end
		-- A class fits a class by what it carries, not by its name: every field the target
		-- requires has to be there with a value the target's field accepts, and a field the
		-- target leaves optional need not be present. `: Parent` is folded into both classes when
		-- they are built, so inheritance is part of the shape; the walk of the value's parents is
		-- kept as a fast path for a class read from another module. A pair that holds itself — a
		-- class with a field of its own type — is assumed to fit while it is being asked, which is
		-- what the wrapper's in-progress table records.
		if type:name() == constraint:name() then
			-- A generic class is still told apart by its arguments: `Box<string>` is not
			-- `Box<number>`, and a class with no fields of its own carries the difference there.
			-- The name alone is not identity: a class another package writes under the same name
			-- is that class only when the fields it carries are the fields this one asks for.
			local argHead, argCount = VECTORS[ROWS[constraint.id].vecBase + ARGS_AT].head, VECTORS[ROWS[constraint.id].vecBase + ARGS_AT].count
			for index = 1, argCount do
				local have = (index <= VECTORS[ROWS[type.id].vecBase + ARGS_AT].count and HANDLES[SLAB[VECTORS[ROWS[type.id].vecBase + ARGS_AT].head + index - 1]])
					or types.UNKNOWN_TYPE
				if not fits(have, HANDLES[SLAB[argHead + index - 1]], depth + 1, seen) then return false end
			end
			-- The same name and arguments, with fields both reads know, is one class reached
			-- through two resolves. Its field types may still name mutable placeholders another
			-- read settles, so walking them would reject the class as its own target. Two
			-- non-empty declarations with no field in common are different classes under one
			-- name, and are compared below.
			local shared = type:fieldCount() == 0 or constraint:fieldCount() == 0
			if not shared then
				for index = 1, type:fieldCount() do
					local name = type:fieldAt(index)
					if constraint:field(name) ~= nil then shared = true break end
				end
			end
			if shared then return true end
		end
		for _, parent in ipairs(type:parents()) do
			if fits(parent, constraint, depth + 1, seen) then return true end
		end
		local cMap = ROWS[constraint.id].map
		local cHead, cCount = FIELD_HEADS[cMap], FIELD_COUNTS[cMap]
		for findex = 1, cCount do
			local entry = FIELD_SLAB[cHead + findex - 1]
			local name, wanted = STRINGS[entry.name], HANDLES[entry.type]
			local have = type:field(name)
			if have then
				-- The receiver a method written without one is read against is the class the
				-- value belongs to, not the target: an object literal takes the target's metatable,
				-- while a class value carries the methods its own class declares.
				if not fits(have, wanted, depth + 1, seen)
					and not methodFits(have, wanted, type, depth + 1, seen, true) then return false end
			elseif not fits(types.NIL_TYPE, wanted, depth + 1, seen) then
				-- A method is declared on the class like any other field, and a value of another
				-- class carries its own methods rather than the target's; only a field the target
				-- writes optional (`fun()?`) may be left out.
				return false
			end
		end
		-- An index signature the target declares is a promise about every field of the value:
		-- `---@class State: table<string, V>` accepts a class whose fields all fit `V`.
		local targetIndexed = constraint:indexed()
		if targetIndexed then
			local wantedValue = targetIndexed.type
			local key = targetIndexed.key
			if key == "string" or key == "any" then
				for findex = 1, type:fieldCount() do
					local _, held = type:fieldAt(findex)
					if not fits(held, wantedValue, depth + 1, seen) then return false end
				end
			elseif key == "integer" or key == "number" then
				for findex = 1, type:fieldCount() do
					local name, held = type:fieldAt(findex)
					if name:match("^%d+$") and not fits(held, wantedValue, depth + 1, seen) then
						return false
					end
				end
			end
			local valueIndexed = type:indexed()
			if valueIndexed and not fits(valueIndexed.type, wantedValue, depth + 1, seen) then
				return false
			end
		end
		return true
	end

	if constraint:kind() == KIND.fn then
		-- A C type constructor is a ctype whose `__call` is the function it stands for. A
		-- `---@type fun(): Vec` annotation names that call shape, so the metamethod is what fits.
		if type:kind() ~= KIND.fn then
			local call = types.metamethod(type, "__call")
			if not call or not types.isFn(call) then return false end
			type = call
		end
		-- A callable that takes anything accepts any callable, which is what a bare `function`
		-- means and what keeps unannotated literals out of trouble.
		if types.isAnyFn(constraint) then return true end
		-- A variadic constraint asks for a callable that accepts at least what it names, which a
		-- fixed signature does when its own parameters fit. Parameters past the ones a signature
		-- names are discarded by the engine, so a callable with fewer fits — `function() end` is
		-- what a handler that ignores its arguments is written as. A signature that takes *more*
		-- than the constraint hands it has to make each extra one optional: the caller omits it,
		-- and `raise(message, info?)` is a `fun(message: string)`.
		local haveCount, wantCount = VECTORS[ROWS[type.id].vecBase + PARAMS_AT].count, VECTORS[ROWS[constraint.id].vecBase + PARAMS_AT].count
		-- A method declared with `:` keeps its parameters without the receiver; a signature that
		-- spells `self` keeps it first. The two are the same callable, so the side that spells the
		-- receiver skips it and the rest line up: `{ onClick = Btn.onClick }` fits a class whose
		-- `onClick` was written `function Btn:onClick(x)`. Only a receiver actually spelled is
		-- skipped: a `fun()` that names none is not a method written the long way, and skipping a
		-- parameter it does not have read the slot before its list.
		local haveSkip, wantSkip = 0, 0
		if constraint:implicitSelf() and not type:implicitSelf() and haveCount >= 1
		and (type:isMethod() or type:isReceiverParam()) then
			haveSkip = 1
		elseif type:implicitSelf() and not constraint:implicitSelf() and wantCount >= 1
		and (constraint:isMethod() or constraint:isReceiverParam()) then
			wantSkip = 1
		end
		local haveRest, wantRest = haveCount - haveSkip, wantCount - wantSkip
		if not type:isVariadic() and not constraint:isVariadic() and haveRest > wantRest then
			local head = VECTORS[ROWS[type.id].vecBase + PARAMS_AT].head + haveSkip
			for index = wantRest + 1, haveRest do
				if not fits(types.NIL_TYPE, HANDLES[SLAB[head + index - 1]], depth + 1, seen) then return false end
			end
		end
		local wantHead = VECTORS[ROWS[constraint.id].vecBase + PARAMS_AT].head + wantSkip
		local haveHead = VECTORS[ROWS[type.id].vecBase + PARAMS_AT].head + haveSkip
		for index = 1, wantRest do
			local wanted = HANDLES[SLAB[wantHead + index - 1]]
			local have = (index <= haveRest and HANDLES[SLAB[haveHead + index - 1]]) or types.UNKNOWN_TYPE
			-- Contravariant: the value has to accept what the constraint will pass it. This is a
			-- promise about what the callee's body receives, not a value being passed, so the
			-- lattice's loose `fits(unknown, X)` rule cannot stand in for it: a target that says
			-- `unknown` may hand the body anything, and a value whose parameter is narrower than
			-- that cannot serve. `any` is the permissive spelling and accepts either way.
			if have:kind() == KIND.extern and stringValueOf(have) == nil then
				-- A parameter written only as a type variable — a generic function's own `T`, or
				-- the name a contextual read gave an unannotated callback before the call bound
				-- it — is instantiated per call rather than promising one concrete type, so it
				-- accepts what the target passes. A variable that was written with a limit is
				-- still held to it; only the spelled `unknown` is the strict promise above.
				local bound = types.asType(have:bound())
				if bound ~= nil and not fits(wanted, bound, depth + 1, seen) then return false end
			else
				if wanted:kind() == KIND.unknown and have:kind() ~= KIND.unknown
				and have:kind() ~= KIND.any then
					return false
				end
				if not fits(wanted, have, depth + 1, seen) then return false end
			end
		end
		-- A value-returning callable is assignable where a callable that gives nothing is wanted:
		-- the caller of the constraint ignores the extra results, and only what it may hand in
		-- matters. This is what makes `function() return id end` fit `fun()` without saying that
		-- calling such a `fun()` gives anything but nothing.
		if constraint:returns():kind() == KIND.void then return true end
		return fits(type:returns(), constraint:returns(), depth + 1, seen)
	end

	if constraint:kind() == KIND.array then
		-- A cdef's `ffi.array<T>` and an annotation's `T[]` are the same list: the header wrote
		-- the C array, the annotation writes the Lua one.
		if type:kind() == KIND.class and type:name() == "ffi.array" and type:args() and type:argAt(1) then
			return fits(type:argAt(1), constraint:element(), depth + 1, seen)
		end
		-- `local names = {}` declares a list before it holds anything, so a table fits.
		if types.isUnknownShape(type) then return true end
		-- A list literal is an object with an integer index, so whichever way the list was written,
		-- the elements are what has to fit.
		if type:kind() == KIND.object then
			local indexed = type:indexed()
			if indexed and (indexed.key == "integer" or indexed.key == "number") then
				if fits(indexed.type, constraint:element(), depth + 1, seen) then return true end
				-- The elements widen for later writes, so the family a constructor wrote is
				-- `string[]`; the literals it actually holds are what a declared union accepts.
				local literals = type:isInferred() and not type:isLiteralIndexedPoisoned()
					and type:literalIndexed() or nil
				return types.isType(literals) and fits(literals, constraint:element(), depth + 1, seen)
			end
		end
		if type:kind() ~= KIND.array then return false end
		if fits(type:element(), constraint:element(), depth + 1, seen) then return true end
		local literals = type:isInferred() and not type:isLiteralIndexedPoisoned()
			and type:literalIndexed() or nil
		return types.isType(literals) and fits(literals, constraint:element(), depth + 1, seen)
	end

	if constraint:kind() == KIND.object then
		-- A bare `table` is the `any` of tables: nothing was said about what is in it, so it fits
		-- any shape — a table literal, an empty table, an array, a class. It fits nothing else,
		-- which is the whole difference from `any`.
		if type:kind() == KIND.table then return true end
		-- A list is what `{ [integer]: T }` describes, so an array fits it when its elements do
		-- and its keys are what the signature names: `{ 1, 2 }` is not a `table<string, number>`.
		if type:kind() == KIND.array then
			local indexed = constraint:indexed()
			if indexed then
				local wantedKey = indexKeyType(indexed.key)
				if wantedKey and not fits(types.NUMBER, wantedKey, depth + 1, seen) then return false end
				return fits(type:element(), indexed.type, depth + 1, seen)
			end
		end
		-- A class is a table as well, and the fields it declares are the ones a shape asks about:
		-- a class is routinely built in pieces, so a field it does not name is not held against it.
		if type:kind() == KIND.class then
			local map = ROWS[constraint.id].map
			local head, count = FIELD_HEADS[map], FIELD_COUNTS[map]
			for index = 1, count do
				local entry = FIELD_SLAB[head + index - 1]
				local have = type:field(STRINGS[entry.name])
				if have and not fits(have, HANDLES[entry.type], depth + 1, seen) then return false end
			end
			return true
		end
		if type:kind() ~= KIND.object then return false end
		-- A map's keys are part of its shape: `{ a = 1 }` has string keys and `{ 1, 2 }` integer
		-- ones, so either is refused where the signature names the other.
		local constraintIndexed = constraint:indexed()
		local wantedKey = constraintIndexed and indexKeyType(constraintIndexed.key)
		if wantedKey then
			if type:fieldCount() > 0
				and not fits(types.STRING, wantedKey, depth + 1, seen) then return false end
			local typeIndexed = type:indexed()
			local haveKey = typeIndexed and indexKeyType(typeIndexed.key)
			if haveKey and not fits(haveKey, wantedKey, depth + 1, seen) then return false end
		end
		local map = ROWS[constraint.id].map
		local head, count = FIELD_HEADS[map], FIELD_COUNTS[map]
		for index = 1, count do
			local entry = FIELD_SLAB[head + index - 1]
			local name, wanted = STRINGS[entry.name], HANDLES[entry.type]
			-- A field the literal leaves out is nil, which is what an optional field accepts:
			-- `---@field weight? number` does not ask the caller to write it down.
			local have = type:field(name) or types.NIL_TYPE
			if not inferredFieldFits(type, name, have, wanted, depth, seen) then return false end
		end
		local constraintIndexed = constraint:indexed()
		if constraintIndexed then
			local typeIndexed = type:indexed()
			local have = typeIndexed and typeIndexed.type
			if have then
				if not fits(have, constraintIndexed.type, depth + 1, seen) then
					-- The signature is the widened family a mutable map has; a declared map with
					-- literal values is compared with the literals the writes stored.
					local literals = type:isInferred() and not type:isLiteralIndexedPoisoned() and type:literalIndexed() or nil
					if not (types.isType(literals) and fits(literals, constraintIndexed.type, depth + 1, seen)) then
						return false
					end
				end
			else
				-- A table of named fields is a map as well: `{ a = 1 }` fits `table<string,
				-- number>` when each value in it does. That is what the literal's fields say, and
				-- the literal a constructor wrote is what a narrowed signature is compared with.
				local map = ROWS[type.id].map
				local head, count = FIELD_HEADS[map], FIELD_COUNTS[map]
				local wanted = constraintIndexed.type
				for index = 1, count do
					local entry = FIELD_SLAB[head + index - 1]
					if not inferredFieldFits(type, STRINGS[entry.name], HANDLES[entry.type],
						wanted, depth, seen) then return false end
				end
			end
		end
		return true
	end

	if constraint:kind() == KIND.table then
		-- A table is the shape every Lua container has, so a list, an object and a class are all
		-- tables to it: the standard library writes `table` where it does not care what is inside.
		return type:kind() == KIND.table or type:kind() == KIND.array
			or type:kind() == KIND.object or type:kind() == KIND.class
	end

	-- A name written with the handle marker is a value the runtime owns rather than a table a
	-- document builds: `---@class file*` is the userdata `io.open` hands back. A class that names
	-- a parent has already said what it is, as `---@class ffi.cdecl*: string` does.
	if constraint:kind() == KIND.userdata and type:kind() == KIND.class
		and type:name() and type:name():sub(-1) == "*"
		and #(type:parents() or {}) == 0 then
		return true
	end

	if SIMPLE[constraint:kind()] or SIMPLE[type:kind()] then
		return type:kind() == constraint:kind()
	end

	-- A container or a name the checker does not model: decline rather than guess.
	return type:kind() == constraint:kind()
end

--- The comparison, at a depth. Two class values with the same written name and arguments are the
--- same type even when they were built by separate resolves (a definition's pointer and a plugin's
--- pointer, say); the shape walk is the general answer, and this exact-spelling answer must not
--- depend on which one was built first.
--- A pair already being compared is assumed to fit: two recursive types — a class holding itself,
--- an alias whose body names it — would otherwise be asked the same pair again and again, branch
--- by branch. The entry is removed once the answer is known, because the first answer is the only
--- one it stands for: a pair that failed must not be accepted when a later branch asks again.
---@param type lye.Type
---@param constraint lye.Type
---@param depth integer
---@param seen table<lye.Type, table<lye.Type, boolean>>
function fits(type, constraint, depth, seen)
	if type == constraint then return true end
	-- A named alias is the same type wherever it was resolved. Its body is written once, but a
	-- resolver builds a type per spelling for the file that reads it, so `lye.Type` read in
	-- two places is two tables holding the same recursive union; walking that union against
	-- itself reaches the depth cap and the honest answer there is "no". The name is what the two
	-- spellings agree on, and it is what the display shows a reader.
	if type:aliasName() ~= nil and type:aliasName() == constraint:aliasName() then return true end
	---@type table<lye.Type, boolean>?
	local compared = seen[type]
	if compared and compared[constraint] then return true end
	-- Past the cap a type is deeper than the checker walks; nothing has shown that it fits, so the
	-- honest answer is that it does not. Recursion is already stopped by the in-progress entry.
	if depth >= MAX_COMPARE_DEPTH then return false end
	if not compared then
		compared = {}
		seen[type] = compared
	end
	compared[constraint] = true
	local result = compareFits(type, constraint, depth, seen)
	compared[constraint] = nil
	if not result and type:aliasName() == nil and constraint:aliasName() ~= nil
	and type:kind() == KIND.union then
		-- A copy of the alias body that lost its name — a substituted return type, a value read
		-- out of a parsed shape — is still that alias when its members spell the same. Comparing
		-- the two expansions is what makes the copy the named type again; the recursive walk
		-- above cannot, because each resolution builds fresh recursive tables.
		local unnamed = fresh(KIND.union)
		unnamed:setMembers(constraint:members())
		if types.display(type) == types.display(unnamed) then return true end
	end
	return result
end

--- A table nothing is known about: a fresh literal is its own object so its shape can grow, and
--- it fits wherever a bare table fits because there is no shape yet to disagree with.
---@param type lye.Type
---@return boolean
function types.isUnknownShape(type)
	if type:kind() == KIND.table then return true end
	return type:kind() == KIND.object and type:indexed() == nil and type:fieldCount() == 0
end

--- Whether a shape was inferred from a table constructor rather than declared. A declared shape is
--- a promise about every field; a constructor's shape is one object a program builds, the way
--- TypeScript normalizes an object literal, and a field it does not name may be nil there.
---@param type lye.Type?
function types.isInferredShape(type)
	return type ~= nil and type:kind() == KIND.object and type:isInferred() == true
end

--- Whether a union is entirely shapes inferred from table constructors, which is what a list of
--- object literals or a map of alternatives infers. A declared tagged union stays strict: its
--- members were written down on purpose, and a read the member cannot answer is a branch mistake.
---@param type lye.Type
function types.isInferredUnion(type)
	if type:kind() ~= KIND.union then return false end
	local count = memberCountOf(type.id)
	for index = 1, count do
		if not types.isInferredShape(memberAtId(type.id, index)) then return false end
	end
	return count > 0
end

--- Whether the value is definitely truthy, definitely falsy, or either.
---@param type lye.Type
---@return boolean? truthy
function types.truthiness(type)
	if type:kind() == KIND["nil"] then return false end
	if type:kind() == KIND.never then return nil end
	-- `true` and `false` written in a type are those values, so a discriminant carries its own
	-- answer; a plain boolean could be either.
	if type:kind() == KIND.boolean then
		local value = type:value()
		if value == true then return true end
		if value == false then return false end
		return nil
	end
	if type:kind() == KIND.any or type:kind() == KIND.unknown then return nil end
	if type:kind() == KIND.union then
		local first
		for index = 1, memberCountOf(type.id) do
			local known = types.truthiness(memberAtId(type.id, index))
			if known == nil then return nil end
			if first == nil then first = known elseif first ~= known then return nil end
		end
		return first
	end
	-- Only nil and false are falsy, so everything else is definitely truthy.
	return true
end

--- Keep the members that can be truthy, or the ones that can be falsy. This is condition
--- narrowing: `if y then` on `string|nil` leaves `string` in the branch.
---@param type lye.Type
---@param wantTruthy boolean
---@return lye.Type?
function types.narrowTruthiness(type, wantTruthy)
	if type:kind() == KIND.any then return type end
	if type:kind() == KIND.unknown then
		if wantTruthy then
			-- The truthy branch holds a value that is neither nil nor false, which is all a
			-- condition can say about an unknown: the rest of what it may be is still unknown.
			return type:isTruthy() and type or narrowed(type, true, true)
		end
		-- A value the condition already proved truthy cannot be the one the falsy branch saw.
		if type:isTruthy() then return nil end
		if type:isNonNil() then return types.booleanValue(false) end
		return types.union({ types.NIL_TYPE, types.booleanValue(false) })
	end
	-- A plain boolean is either of its two values, so asking which one a branch holds answers with
	-- that value rather than with "a boolean".
	if type:kind() == KIND.boolean and type:value() == nil then
		return types.booleanValue(wantTruthy)
	end
	if type:kind() ~= KIND.union then
		local known = types.truthiness(type)
		if known == nil or known == wantTruthy then return type end
		return nil
	end

	local kept, changed = {}, false
	for index = 1, memberCountOf(type.id) do
		local member = memberAtId(type.id, index)
		-- Each member is narrowed by the same question, so a plain `boolean` in a union becomes the
		-- value the branch holds — `false` on the falsy side — rather than staying a whole boolean
		-- that a later `or` cannot tell apart from its truthy half.
		---@type lye.Type?
		local one = types.narrowTruthiness(member, wantTruthy)
		if one then
			kept[#kept + 1] = one
			if one ~= member then changed = true end
		else
			changed = true
		end
	end
	if #kept == 0 then return nil end
	if not changed then return type end
	return types.union(kept)
end

--- Keep the members that do, or do not, carry a field. This narrows a discriminated union:
--- testing `x.foo` on `{ foo: number } | { bar: string }` selects the member with `foo`.
---@param type lye.Type
--- Keep only the members that are nil, or only those that are not.
---@param type lye.Type
---@param wantNil boolean
---@return lye.Type?
function types.narrowNil(type, wantNil)
	if type:kind() == KIND.any then return type end
	if type:kind() == KIND.unknown then
		if wantNil then
			-- The branch that asks for nil cannot run on a value a condition already proved is
			-- not one: the unknown carries that fact rather than a union that had nil dropped.
			if type:isNonNil() or type:isTruthy() then return nil end
			return types.NIL_TYPE
		end
		-- `x ~= nil` says nothing more when the value was already known to be truthy.
		if type:isNonNil() or type:isTruthy() then return type end
		return narrowed(type, true)
	end
	if type:kind() ~= KIND.union then
		local isNil = type:kind() == KIND["nil"]
		return isNil == wantNil and type or nil
	end
	local kept = {}
	for index = 1, memberCountOf(type.id) do
		local member = memberAtId(type.id, index)
		if (member:kind() == KIND["nil"]) == wantNil then kept[#kept + 1] = member end
	end
	if #kept == 0 then return nil end
	return types.union(kept)
end

--- Whether a value of `type` may be the literal `wanted`, even though the family is wider: a
--- string may be `"a"`, and comparing one with `"a"` does not make it only that string. `fits`
--- answers the other question — whether every value is that literal — so it cannot be asked here.
---@param type lye.Type
---@param wanted lye.Type
local function mayBeLiteral(type, wanted)
	if wanted:kind() == KIND.union then
		for index = 1, memberCountOf(wanted.id) do
			if mayBeLiteral(type, memberAtId(wanted.id, index)) then return true end
		end
		return false
	end
	local base = baseOfLiteral(wanted)
	if not base then return false end
	if type == base then return true end
	if type:kind() ~= base:kind() then return false end
	-- The same family with no value of its own holds every value of it; another literal does not.
	if type:kind() == KIND.number or type:kind() == KIND.boolean then return type:value() == nil end
	return type:kind() == KIND.string
end

--- Keep only the members that fit a type, which is what a predicate or a `type(x) == "number"`
--- test asserts. A name that resolves to nothing keeps the type unchanged rather than emptying it.
---@param type lye.Type
---@param wanted lye.Type?
---@return lye.Type?
function types.narrowToType(type, wanted)
	if not wanted then return type end
	-- The written bare `table` is a loose map of anything; a `type(x) == "table"` test proves the
	-- value is a table and nothing about what it holds, so it narrows to the strict table. The
	-- loose one is never a narrowing result: it would replace a list's element type with `any`.
	if wanted == types.LOOSE_TABLE then wanted = types.TABLE end
	if type == types.LOOSE_TABLE then type = types.TABLE end
	-- `type(x) == "table"` is exactly the information an unknown or `any` lacks, so the test
	-- replaces it with the type it names instead of letting `satisfies` accept the unknown as-is.
	if type:kind() == KIND.any or type:kind() == KIND.unknown then return wanted end
	if type:kind() == KIND.boolean and type:value() == nil and wanted:kind() == KIND.boolean then
		if wanted:value() ~= nil then return wanted end
	end
	if type:kind() ~= KIND.union then
		return (types.satisfies(type, wanted) or mayBeLiteral(type, wanted)) and type or nil
	end
	local kept = {}
	for index = 1, memberCountOf(type.id) do
		local member = memberAtId(type.id, index)
		if member == types.LOOSE_TABLE then member = types.TABLE end
		if member:kind() == KIND.boolean and member:value() == nil and wanted:kind() == KIND.boolean
			and wanted:value() ~= nil then
			kept[#kept + 1] = wanted
		elseif types.satisfies(member, wanted) or mayBeLiteral(member, wanted) then
			kept[#kept + 1] = member
		end
	end
	if #kept == 0 then return nil end
	return types.union(kept)
end

--- The primitive family a type names, when it names one: `number` and the literal `1` are the
--- same family, and a quoted name is the string it spells. A type that is not one of these names
--- no family, so a guard naming it may still describe the same value.
---@param type lye.Type
local function primitiveFamily(type)
	local kind = type:kind()
	if kind == KIND.number or kind == KIND.boolean or kind == KIND.bool then return KIND.boolean end
	if kind == KIND.string then return KIND.string end
	if kind == KIND["nil"] or kind == KIND.void then return KIND["nil"] end
	if kind == KIND.thread or kind == KIND.userdata or kind == KIND.lightuserdata
		or kind == KIND.cdata then return kind end
	if kind == KIND.extern and stringValueOf(type) ~= nil then return KIND.string end
	return nil
end

--- Whether two types name different primitive families, so no value can be both: a number is
--- never a string, a thread never a table.
---@param type lye.Type
---@param wanted lye.Type
local function disjointPrimitives(type, wanted)
	local have, want = primitiveFamily(type), primitiveFamily(wanted)
	return have ~= nil and want ~= nil and have ~= want
end

--- The narrowing a declared `---@return x is T` guard proves about the value it names. Unlike a
--- `type(x) == "T"` test, which asks which of a value's possible kinds it is, a guard is a
--- promise about a value the writer knows: the result is the intersection of what the value
--- already is with what the guard promises, never the guard's type in its place. That is what
--- keeps a narrowed value assignable back to a variable declared as its own type.
---
--- A name the workspace never declared is not a shape: `---@return x is fn` over a class names
--- nothing the value must carry, so it proves nothing structural and the value keeps its type.
--- A primitive family the value cannot be rules it out, and a union keeps the members the guard
--- selects or describes, so `string|number` narrowed by `is string` is `string`.
---@param type lye.Type
---@param wanted lye.Type?
---@return lye.Type?
function types.narrowGuardType(type, wanted)
	if not wanted then return type end
	-- The loose written `table` is never a narrowing result; the strict table is what a guard
	-- naming `table` proves, and a value already written as the loose table narrows as that.
	if wanted == types.LOOSE_TABLE then wanted = types.TABLE end
	if type == types.LOOSE_TABLE then type = types.TABLE end
	if wanted:kind() == KIND.extern and stringValueOf(wanted) == nil then return type end
	if type:kind() == KIND.any or type:kind() == KIND.unknown then return wanted end
	if type:kind() == KIND.boolean and type:value() == nil and wanted:kind() == KIND.boolean
		and wanted:value() ~= nil then
		return wanted
	end
	if types.satisfies(type, wanted) or mayBeLiteral(type, wanted) then return type end
	if type:kind() == KIND.union then
		local kept = {}
		for index = 1, memberCountOf(type.id) do
			local member = memberAtId(type.id, index)
			local part
			if member:kind() == KIND.boolean and member:value() == nil
			and wanted:kind() == KIND.boolean and wanted:value() ~= nil then
				part = wanted
			elseif types.satisfies(member, wanted) or mayBeLiteral(member, wanted) then
				part = member
			elseif disjointPrimitives(member, wanted) then
				part = nil
			else
				part = types.intersection({ member, wanted })
			end
			if part ~= nil and part:kind() ~= KIND.never then kept[#kept + 1] = part end
		end
		if #kept == 0 then return nil end
		return types.union(kept)
	end
	if disjointPrimitives(type, wanted) then return nil end
	return types.intersection({ type, wanted })
end

---@param type lye.Type
---@param typeName string
function types.narrowTo(type, typeName)
	return types.narrowToType(type, types.parse(typeName))
end

--- Whether every value of a type is that one. `satisfies` is loose about a string value on
--- purpose, but ruling something out needs the strict reading: a `string` is not *only* `""`.
---@param type lye.Type
---@param value lye.Type
function types.isExactly(type, value)
	if type:kind() == KIND.unknown then return value:kind() == KIND.unknown end
	local wanted = stringValueOf(value)
	if wanted then return stringValueOf(type) == wanted end
	return types.satisfies(type, value)
end

--- Keep only the members that do not fit a type.
---@param type lye.Type
---@param unwanted lye.Type?
---@return lye.Type?
function types.excludeType(type, unwanted)
	if not unwanted then return type end
	if type:kind() == KIND.any then return type end
	-- Ruling out a union rules out each of its members: `-false|nil` takes both the false and the
	-- nil out of a value, and each removal is the one `narrowNil` and the boolean literal rule
	-- already know how to make. Reading the union as one value dropped a whole `boolean` instead
	-- of leaving `true`, because a boolean may be any of its values.
	if unwanted:kind() == KIND.union then
		local held = type
		for index = 1, memberCountOf(unwanted.id) do
			held = types.excludeType(held, memberAtId(unwanted.id, index))
			if held == nil then return nil end
		end
		return held
	end
	if type:kind() == KIND.unknown then
		-- `nil` and `false` are the falsy values, so ruling them out is a fact the flags carry;
		-- nothing else about an unknown can be ruled out and written down, and the value stays
		-- what it was rather than becoming a union of the families it might be.
		if unwanted:kind() == KIND["nil"] then
			if type:isNonNil() or type:isTruthy() then return type end
			return narrowed(type, true)
		end
		if unwanted:kind() == KIND.boolean and unwanted:value() ~= nil then
			if type:isTruthy() then return type end
			-- Ruling out `false` leaves a truthy value; ruling out `true` leaves one that may
			-- still be false, nil or another family, which is an unknown without a flag for it.
			if unwanted:value() == false then return narrowed(type, true, true) end
		end
		return type
	end
	if type:kind() ~= KIND.union then
		-- A whole boolean ruled against one of its values is the other value, not "not exactly
		-- this boolean": the branch that is not `true` is `false`.
		if type:kind() == KIND.boolean and type:value() == nil and unwanted:kind() == KIND.boolean
			and unwanted:value() ~= nil then
			return types.booleanValue(not unwanted:value())
		end
		-- `and nil or type` cannot yield nil, so ruling the type out has to be explicit.
		if types.isExactly(type, unwanted) then return nil end
		return type
	end
	local kept = {}
	for index = 1, memberCountOf(type.id) do
		local member = memberAtId(type.id, index)
		if member:kind() == KIND.boolean and member:value() == nil and unwanted:kind() == KIND.boolean
			and unwanted:value() ~= nil then
			kept[#kept + 1] = types.booleanValue(not unwanted:value())
		elseif not types.isExactly(member, unwanted) then
			kept[#kept + 1] = member
		end
	end
	if #kept == 0 then return nil end
	return types.union(kept)
end

---@param type lye.Type
---@param typeName string
function types.exclude(type, typeName)
	return types.excludeType(type, types.parse(typeName))
end

--- The type a dotted path names on one member, and the kind it stopped at when it ran out. A
--- truthiness guard may be written on any depth — `a.b.c` — and the fact has to read the same
--- leaf the guard did.
---@param member lye.Type
---@param path string
---@return lye.Type? held
---@return integer kind the kind of the value the path stopped on
local function fieldByPath(member, path)
	local held = member
	local kind = kindOf(held)
	for segment in path:gmatch("[^%.]+") do
		if kind ~= KIND.object and kind ~= KIND.class then return nil, kind end
		held = held:field(segment)
		if held == nil then return nil, kind end
		kind = kindOf(held)
	end
	return held, kind
end

--- Whether a member survives a condition on one of its fields. A field whose truth is written
--- down decides it, which is what makes `{ ok: true, v: T } | { ok: false, e: string }` narrow on
--- `parsed.ok`.
---
--- A function of its arguments rather than a closure over them: a closure written where this is
--- asked is created inside the loops that ask it, and a function that makes one never compiles.
---@param member lye.Type
---@param field string
---@param want boolean
local function survivesField(member, field, want)
	if member:kind() ~= KIND.object and member:kind() ~= KIND.class then return false end
	local held
	if field:find(".", 1, true) then
		held = fieldByPath(member, field)
	else
		held = member:field(field)
	end
	if held == nil then return not want end
	local known = types.truthiness(held)
	if known == nil then return want end
	return known == want
end

---@param type lye.Type
---@param field string
---@param want boolean
---@return lye.Type? narrowed
function types.narrowField(type, field, want)
	if type:kind() ~= KIND.union then
		if type:kind() ~= KIND.object and type:kind() ~= KIND.class then return type end
		return survivesField(type, field, want) and type or nil
	end

	local kept = {}
	for _, member in ipairs(type:members()) do
		if survivesField(member, field, want) then kept[#kept + 1] = member end
	end
	if #kept == 0 then return nil end
	return types.union(kept)
end

--- Whether a member could hold what a condition compared its `field` against. A function of its
--- arguments rather than a closure, for the reason `survivesField` is. The field name is resolved
--- once by the caller: asking `member:field` per member would look the same string up again.
---@param member lye.Type
---@param nameId integer
---@param wanted lye.Type
local function couldBeDiscriminant(member, nameId, wanted)
	local kind = kindOf(member)
	---@type lye.Type?
	local held
	if kind == KIND.object or kind == KIND.class then held = fieldById(member.id, nameId) end
	if not held then
		-- A class is built at runtime, so a field it does not name may still be there; an
		-- object literal says what it holds and nothing else.
		return kind == KIND.class
	end
	-- A disjunction of comparisons narrows to the union of their literals: the member could be
	-- any one of them, so it is kept when any one fits the value its field holds.
	if kindOf(wanted) == KIND.union then
		for index = 1, memberCountOf(wanted.id) do
			if couldBeDiscriminant(member, nameId, memberAtId(wanted.id, index)) then return true end
		end
		return false
	end
	-- A name is a value of its own: a discriminant field written as a string literal is exactly
	-- the literal it spells, and `satisfies` settles that pair by comparing the two names after
	-- every other rule. A tagged union is narrowed once per condition and once per write, so the
	-- common pair is answered here rather than walked through the comparison's whole rule list.
	if kindOf(held) == KIND.extern and kindOf(wanted) == KIND.extern then
		return held:name() == wanted:name()
	end
	return types.satisfies(wanted, held)
end

--- The same question for a dotted path: `a.b.kind == "fn"` compares the leaf `a.b.kind`, so the
--- member survives when what that leaf could hold fits. A member that runs out of fields answers
--- like a class does above — a value built at runtime may hold the rest of the path.
---@param member lye.Type
---@param path string
---@param wanted lye.Type
local function couldBePathDiscriminant(member, path, wanted)
	local held = fieldByPath(member, path)
	if not held then
		local kind = kindOf(member)
		return kind == KIND.class
	end
	if kindOf(wanted) == KIND.union then
		for index = 1, memberCountOf(wanted.id) do
			if couldBePathDiscriminant(member, path, memberAtId(wanted.id, index)) then return true end
		end
		return false
	end
	if kindOf(held) == KIND.extern and kindOf(wanted) == KIND.extern then
		return held:name() == wanted:name()
	end
	return types.satisfies(wanted, held)
end

--- Whether a member's own `field` can be *only* what a condition compared it against. The negative
--- form rules out exactly these: `if kind ~= "fn" then return end` still leaves a member whose
--- field is an open `string`, because it may be some other value, and leaves a member whose field
--- is another literal for the same reason. Only a member whose field is the literal itself is gone.
---@param member lye.Type
---@param nameId integer
---@param wanted lye.Type
local function isOnlyDiscriminant(member, nameId, wanted)
	local kind = kindOf(member)
	---@type lye.Type?
	local held
	if kind == KIND.object or kind == KIND.class then held = fieldById(member.id, nameId) end
	if not held then return false end
	return types.isExactly(held, wanted)
end

--- The same question for a dotted path.
---@param member lye.Type
---@param path string
---@param wanted lye.Type
local function isOnlyPathDiscriminant(member, path, wanted)
	local held = fieldByPath(member, path)
	if not held then return false end
	return types.isExactly(held, wanted)
end

--- Keep only the members whose own `field` could hold what a condition compared it against:
--- `if kind ~= "fn" then return end` is how a tagged union is read. The equality keeps the
--- members that could be the literal; the inequality keeps the ones that are not *only* that
--- literal, so an open `string` field survives. A member without the field reads it as nil, so it
--- only survives the negative form.
---@param type lye.Type
---@param field string
---@param wanted lye.Type the value the condition compared against
---@param want boolean whether the condition was the equality
function types.narrowDiscriminant(type, field, wanted, want)
	local nameId = nameIdOf(field) or 0
	local isPath = field:find(".", 1, true) ~= nil
	---@param member lye.Type
	---@return boolean
	local function keeps(member)
		if want then
			if isPath then return couldBePathDiscriminant(member, field, wanted) end
			return couldBeDiscriminant(member, nameId, wanted)
		end
		if isPath then return not isOnlyPathDiscriminant(member, field, wanted) end
		return not isOnlyDiscriminant(member, nameId, wanted)
	end
	if type:kind() ~= KIND.union then
		return keeps(type) and type or nil
	end
	local kept = {}
	local head, count = VECTORS[ROWS[type.id].vecBase + MEMBERS_AT].head, VECTORS[ROWS[type.id].vecBase + MEMBERS_AT].count
	for index = 1, count do
		local member = HANDLES[SLAB[head + index - 1]]
		if keeps(member) then kept[#kept + 1] = member end
	end
	if #kept == 0 then return nil end
	return types.union(kept)
end

--- Whether every value of a type is one the arithmetic operators take. A string is: Lua converts
--- a numeric string before doing the sum, so `"3" + 1` is the number 4 and never a string. That is
--- what makes `local span = spans[i]; span += delta` on a `(number|string)[]` a number.
---@param type lye.Type
---@return boolean
local function isArithmeticOperand(type)
	local kind = type:kind()
	if kind == KIND.number or kind == KIND.string then return true end
	if kind == KIND.union then
		for index = 1, memberCountOf(type.id) do
			if not isArithmeticOperand(memberAtId(type.id, index)) then return false end
		end
		return true
	end
	return false
end

--- The arithmetic itself, so a folded literal is the number the engine would have produced rather
--- than an approximation of it.
---@param a number
---@param b number
local function add(a, b) return a + b end
---@param a number
---@param b number
local function subtract(a, b) return a - b end
---@param a number
---@param b number
local function multiply(a, b) return a * b end
---@param a number
---@param b number
local function divide(a, b) return a / b end
---@param a number
---@param b number
local function modulo(a, b) return a % b end
---@param a number
---@param b number
local function power(a, b) return a ^ b end

local ARITHMETIC_RESULT = {
	["+"] = add, ["-"] = subtract, ["*"] = multiply, ["/"] = divide, ["%"] = modulo, ["^"] = power,
}

--- A folded literal is one number and no other. Division by zero, overflow and the NaN it makes
--- have no Lua value to be, so the fold leaves the plain `number` instead of a literal nobody can
--- write.
---@param value unknown
local function isFiniteNumber(value)
	return type(value) == "number" and value == value
		and value ~= math.huge and value ~= -math.huge
end

--- The text a string literal type spells, or nil when it is not one.
---@param type lye.Type
local function literalString(type)
	if type:kind() ~= KIND.extern then return nil end
	local name = assert(type:name())
	local first, last = name:sub(1, 1), name:sub(-1)
	if (first == '"' or first == "'") and last == first then return name:sub(2, -2) end
end

--- An operator written in a type, such as the `A .. B` a const parameter's result is. It is
--- worked out when both operands are literals; a broad operand gives the broad result; a variable
--- that is not bound yet keeps the operation for the substitution that will bind it.
---@param op string
---@param left lye.Type
---@param right lye.Type
---@return lye.Type
function types.operation(op, left, right)
	if types.isSymbolic(left) or types.isSymbolic(right) then
		local held = fresh(KIND.operation)
		held:setOp(op)
		held:setLeft(left)
		held:setRight(right)
		return held
	end
	local leftNumber, rightNumber = types.numericValue(left), types.numericValue(right)
	if op == ".." then
		local leftText, rightText = literalString(left), literalString(right)
		if leftNumber ~= nil then leftText = tostring(leftNumber) end
		if rightNumber ~= nil then rightText = tostring(rightNumber) end
		if leftText ~= nil and rightText ~= nil then return types.stringValue(leftText .. rightText) end
		if left:kind() == KIND.string or right:kind() == KIND.string
			or (left:kind() == KIND.number and right:kind() == KIND.number) then
			return types.STRING
		end
		return types.mutable()
	end
	if leftNumber ~= nil and rightNumber ~= nil and ARITHMETIC_RESULT[op] then
		local ok, folded = pcall(ARITHMETIC_RESULT[op], leftNumber, rightNumber)
		if ok and type(folded) == "number" and isFiniteNumber(folded) then
			return types.numberValue(folded)
		end
	end
	if left:kind() == KIND.number and right:kind() == KIND.number then
		return types.NUMBER
	end
	return types.mutable()
end

---@param op string
---@param left lye.Type
---@param right lye.Type
---@return lye.Type
function types.binaryResult(op, left, right)
	-- Lua asks the operands' metamethods about an operation before it does anything itself, so a
	-- table that defines one decides what the operator gives.
	local metamethod = types.metamethodFor(op, left, right)
	if metamethod then
		-- A comparison answers a boolean whatever the metamethod hands back: Lua coerces it.
		if op == "==" or op == "~=" or op == "<" or op == ">" or op == "<=" or op == ">=" then
			return types.BOOLEAN
		end
		return metamethod:returns()
	end

	if left:kind() == KIND.unknown or right:kind() == KIND.unknown then return types.mutable() end

	-- `..` coerces numbers, so it is a string whenever either side is one.
	if op == ".." then
		if left:kind() == KIND.string or right:kind() == KIND.string
			or stringValueOf(left) or stringValueOf(right) then return types.STRING end
		if left:kind() == KIND.number and right:kind() == KIND.number then return types.STRING end
		return types.mutable()
	end

	if op == "==" or op == "~=" or op == "<" or op == ">" or op == "<=" or op == ">=" then
		return types.BOOLEAN
	end
	if op == "and" or op == "&&" or op == "or" or op == "||" then
		-- `a and b` is `a` when `a` is falsy and `b` otherwise; `or` the other way round. When the
		-- left side is definitely one of the two, the answer is one of the operands, not a union.
		local isAnd = op == "and" or op == "&&"
		if left:kind() == KIND.any then return left end
		local known = types.truthiness(left)
		if known ~= nil then
			if isAnd == known then return right end
			return left
		end
		if isAnd then
			---@type lye.Type?
			local absent = types.narrowTruthiness(left, false)
			-- When the right side already covers what the left is when it is absent — a `boolean`
			-- covers the `false` a boolean becomes — the answer is just the right side.
			if not absent or types.satisfies(absent, right) then return right end
			return types.combine(absent, right)
		end
		---@type lye.Type?
		local present = types.excludeType(left, types.NIL_TYPE)
		if present then present = types.excludeType(present, types.booleanValue(false)) end
		if not present then return right end
		return types.combine(present, right)
	end
	if op == "??" then
		-- `a ?? b` is `a` when it is not nil and `b` otherwise, so the left side is read without
		-- its nil: `nil ?? 5` is `5`, not `5?`.
		local present = types.excludeType(left, types.NIL_TYPE)
		if not present then return right end
		return types.combine(present, right)
	end

	local isArithmetic = op == "+" or op == "-" or op == "*" or op == "/" or op == "%"
		or op == "^" or op == "&" or op == "|" or op == "~" or op == "<<" or op == ">>" or op == "~>>"
	if isArithmetic then
		-- Two numbers written down are a number this file already knows. Anything it does not know
		-- leaves the result a plain number, the wider type the literal was always usable as.
		local leftValue, rightValue = types.numericValue(left), types.numericValue(right)
		if leftValue and rightValue then
			local ok, folded = pcall(ARITHMETIC_RESULT[op], leftValue, rightValue)
			if ok and type(folded) == "number" and isFiniteNumber(folded) then
				return types.numberValue(folded)
			end
		end
		if isArithmeticOperand(left) and isArithmeticOperand(right) then return types.NUMBER end
		-- Anything else could be a table with a metamethod, so the result is not claimed. `any` is
		-- in that group: satisfying a constraint is not a guarantee that it is one.
		return types.mutable()
	end
	return types.mutable()
end

---@param op string
---@param operand lye.Type
---@return lye.Type
function types.unaryResult(op, operand)
	if op == "not" or op == "!" then return types.BOOLEAN end
	local value = types.numericValue(operand)
	if value and op == "-" then return types.numberValue(-value) end
	-- `#` is the length of a table whatever its metatable says: LuaJIT honours `__len` only for
	-- userdata, which lye does not model. A class may still declare a `len` operator, and then that
	-- is what the length is — as a `unm` operator is what a negated class is worth.
	local metamethod = types.metamethodFor(op == "-" and "unary-" or op, operand, operand)
	if metamethod then return metamethod:returns() end
	if op == "#" then return types.NUMBER end
	if operand:kind() == KIND.unknown then return types.mutable() end
	if op == "-" or op == "~" then
		return types.satisfies(operand, types.NUMBER) and types.NUMBER or types.mutable()
	end
	return types.mutable()
end

--- The metamethod Lua consults for an operator. The engine asks for these by name, and a table
--- that defines one changes what the operator does with it.
---@type table<string, string>
local METAMETHODS = {
	["+"] = "__add", ["-"] = "__sub", ["*"] = "__mul", ["/"] = "__div", ["%"] = "__mod",
	["^"] = "__pow", [".."] = "__concat", ["=="] = "__eq", ["<"] = "__lt", ["<="] = "__le",
	["unary-"] = "__unm", ["#"] = "__len",
}

--- The same type, with the metatable Lua consults for what it does not define itself. A copy,
--- because a class type is shared and one `setmetatable` must not reach every other reader.
---@param type lye.Type
---@param metatable lye.Type?
---@return lye.Type
function types.withMetatable(type, metatable)
	if not metatable or types.isMutable(type) then return type end
	-- A callable's metatable slot is also where its variadic parameter lives, and Lua cannot give
	-- a function a metatable of its own anyway (`setmetatable` refuses one): keeping the initializer's
	-- metatable on a written callable type overwrote the signature the writer declared, turning
	-- `fun(...): T` into a callable whose varargs were the metatable object.
	if type:kind() == KIND.fn then return type end
	-- A shallow row copy shares every child slice, which is the shallow table copy this replaces;
	-- the metatable is the one field the copy changes.
	local copy = shared:copyRow(type.id)
	copy:setMetatable(metatable)
	return copy
end

--- The metatable a type carries, when it carries one.
---@param type lye.Type?
function types.metatableOf(type)
	return type and type:metatable()
end

--- The LuaLS name of each metamethod, so a class's `---@operator` declaration can answer for a
--- value the way a metatable field does.
---@type table<string, string>
local OPERATOR_NAMES = {
	__add = "add", __sub = "sub", __mul = "mul", __div = "div", __mod = "mod", __pow = "pow",
	__concat = "concat", __len = "len", __eq = "eq", __lt = "lt", __le = "le", __unm = "unm",
	__call = "call", __index = "index", __newindex = "newindex",
}

--- The operator a value declares under a LuaLS name, its parents' included. A class writes these
--- in its annotations rather than in a metatable, so they are read from the type itself.
---@param type lye.Type?
---@param name string
---@return lye.Type?
function types.operatorOf(type, name)
	local depth = 0
	while type and depth < 8 do
		if type:kind() == KIND.union then
			for index = 1, type:memberCount() do
				local found = types.operatorOf(type:memberAt(index), name)
				if found then return found end
			end
			return nil
		end
		if type:kind() == KIND.class then
			local written = type:operators()
			if _G.type(written) == "table" then
				local found = written[name]
				if types.isType(found) then return found end
			end
			for index = 1, type:parentCount() do
				local inherited = types.operatorOf(type:parentAt(index), name)
				if inherited then return inherited end
			end
		end
		local metatable = type:metatable()
		if not metatable then return nil end
		type = metatable
		depth = depth + 1
	end
	return nil
end

--- Whether a field is marked `---@deprecated` on the value its read is written on. The marker is
--- kept beside the fields rather than on the field's type, because a type as plain as `number` is
--- shared by every field that holds one.
---@param subject lye.Type?
---@param name string
---@param depth integer? how many metatables the chain has already followed
---@return boolean
function types.deprecatedField(subject, name, depth)
	local level = depth or 0
	if not subject or level >= 8 then return false end
	if subject:kind() == KIND.union or subject:kind() == KIND.intersection then
		for index = 1, subject:memberCount() do
			if types.deprecatedField(subject:memberAt(index), name) then return true end
		end
		return false
	end
	if subject:kind() == KIND.class then
		local marked = subject:deprecatedFields()
		if type(marked) == "table" and marked[name] then return true end
		for index = 1, subject:parentCount() do
			if types.deprecatedField(subject:parentAt(index), name) then return true end
		end
		local field = subject:field(name)
		if field and field:kind() == KIND.fn and field:isDeprecated() == true then return true end
	elseif subject:kind() == KIND.object then
		local field = subject:field(name)
		if field and field:kind() == KIND.fn and field:isDeprecated() == true then return true end
	end
	local metatable = subject:metatable()
	if not metatable then return false end
	return types.deprecatedField(metatable, name, level + 1)
end

--- The metamethod a value answers an operation with: the field of its metatable, read the way Lua
--- reads it. A metatable that names no `__index` is read as the table itself, which is what a
--- class written `Point.__index = Point` means.
---@param type lye.Type?
---@param name string
---@return lye.Type?
function types.metamethod(type, name)
	local metatable = type and type:metatable()
	local carried = metatable and metatable:field(name)
	if carried then return carried end
	-- A type may also declare the metamethod it answers with as a field of its own, which is how
	-- the definitions describe a C number: it is cdata the engine gives `__add` and the rest to,
	-- and a check for "this operand has to be a number" has to see that rather than report it.
	local field = type and type:field(name)
	if field then return field end
	-- And a class may declare the same operation as an annotation, which is what `@operator` is.
	local operator = OPERATOR_NAMES[name]
	if operator then return types.operatorOf(type, operator) end
	return nil
end

--- The type a field read gives, following the metatable when the type does not carry the field.
--- A table's `__index` sends the read somewhere else; a function there answers it with what it
--- returns. Nil when nothing in the chain declares the field at all, which is different from a
--- field that is there and nil.
---@param type lye.Type?
---@param name string
---@return lye.Type?
function types.fieldOf(type, name)
	local depth = 0
	while type and depth < 8 do
		if type:kind() == KIND.intersection then
			---@type lye.Type[]
			local parts = {}
			for index = 1, type:memberCount() do
				---@type lye.Type?
				local found = types.fieldOf(type:memberAt(index), name)
				if found then parts[#parts + 1] = found end
			end
			if #parts > 0 then return types.intersection(parts) end
			return nil
		end
		if type:kind() == KIND.union then
			-- A union of table constructor shapes is a list of object literals, one of which may
			-- carry a field the others do not: the read is the union of what the members holding
			-- it answer, and nil from the ones that do not. A declared union keeps its old
			-- answer, because a field only some declared members have is a branch the check
			-- reports where the read is.
			if types.isInferredUnion(type) then
				---@type lye.Type[]
				local parts = {}
				local hasHole = false
				for index = 1, type:memberCount() do
					---@type lye.Type?
					local found = types.fieldOf(type:memberAt(index), name)
					if found then
						parts[#parts + 1] = found
					else
						hasHole = true
					end
				end
				if #parts > 0 then
					if hasHole then parts[#parts + 1] = types.NIL_TYPE end
					return types.union(parts)
				end
				return nil
			end
			-- A declared union answers with the union of what its members hold for the field, the
			-- same way the read of a shape union does: a discriminant is the field every member
			-- has, and naming only the first member's value made a comparison against any other
			-- member's value look impossible. A member without the field adds nothing.
			---@type lye.Type[]
			local parts = {}
			for index = 1, type:memberCount() do
				---@type lye.Type?
				local found = types.fieldOf(type:memberAt(index), name)
				if found then parts[#parts + 1] = found end
			end
			return #parts > 0 and types.union(parts) or nil
		end
		if type:kind() == KIND.object or type:kind() == KIND.class then
			-- A pointer to a struct is dereferenced by a field read: `p.x` is the field of the
			-- struct the pointer names, which is what the C code writes.
			if type:name() == "ffi.ptr" and type:argAt(1) then
				local found = types.fieldOf(type:argAt(1), name)
				if found then return found end
			end
			local carried = type:field(name)
			if carried then return carried end
			-- A class declared in another file is not folded into this one's fields: the parent
			-- type is kept beside them, and a field it declares is as real as one of its own.
			if type:kind() == KIND.class then
				for index = 1, type:parentCount() do
					local found = types.fieldOf(type:parentAt(index), name)
					if found then return found end
				end
			end

			local metatable = type:metatable()
			if not metatable then return nil end
			local index
			if metatable:kind() == KIND.object or metatable:kind() == KIND.class then
				index = metatable:field("__index")
			end
			if index then
				if index:kind() == KIND.fn then return index:returns() end
				type = index
			else
				type = metatable
			end
			depth = depth + 1
		else
			return nil
		end
	end
	return nil
end

--- The metamethod Lua consults for an operator, such as `__add` for `+`. A checker that found a
--- metamethod has to know which operand declared it, since an operator written with one parameter
--- names the other operand.
---@param op string
---@return string?
function types.metamethodName(op)
	return METAMETHODS[op]
end

--- The metamethod an operator runs for these operands, when either side declares one. Lua asks the
--- first operand first, then the second.
---@param op string
---@param left lye.Type
---@param right lye.Type
---@return lye.Type?
function types.metamethodFor(op, left, right)
	local name = METAMETHODS[op]
	if not name then return nil end
	local found = types.metamethod(left, name) or types.metamethod(right, name)
	if found and types.isFn(found) then return found end
	return nil
end

--- Indexing a table gives its field, an array its element. Anything else is unknown, and a
--- field lookup on a union is the union of that field across the members that have it.
---@param target lye.Type
---@param field string?
---@return lye.Type
function types.indexResult(target, field)
	if target:kind() == KIND.unknown then return types.mutable() end
	-- Indexing `any` is `any`, TypeScript's rule: the value names every operation, so what a
	-- field read gives is untyped too. A settled `unknown` here made `lazyRequire("x").open` a
	-- value nothing could be called on, which the annotation never said.
	if target:kind() == KIND.any then return types.ANY_TYPE end
	if target:kind() == KIND.intersection then
		if field then
			---@type lye.Type[]
			local parts = {}
			for _, member in ipairs(target:members()) do
				---@type lye.Type?
				local found = types.fieldOf(member, field)
				if found then parts[#parts + 1] = found end
			end
			return #parts > 0 and types.intersection(parts) or types.mutable()
		end
		---@type lye.Type[]
		local parts = {}
		for _, member in ipairs(target:members()) do
			parts[#parts + 1] = types.indexResult(member, field)
		end
		return types.intersection(parts)
	end
	-- A value that may be more than one thing reads the field off every member that has it, and the
	-- answer is the union of what they hold: a discriminated union's `type` is every literal its
	-- members spell, not just the first one's. A member without the field cannot answer, so it adds
	-- nothing rather than making the read unknown — `local raw = onWindows and require("a.windows")
	-- or require("a.posix")` is a union of two modules, and one of them lacking a field the other
	-- has is not a reason to forget the one that does.
	if target:kind() == KIND.union and field then
		-- A union of table constructor shapes is a list of object literals: a field only some
		-- members carry reads as what they hold, plus nil from the members without it. The
		-- missing-field check leaves such a union alone, so the read has to say nil rather than
		-- pretend the field is always there.
		local isInferred = types.isInferredUnion(target)
		---@type lye.Type[]
		local parts = {}
		local hasHole = false
		for _, member in ipairs(target:members()) do
			---@type lye.Type?
			local found = types.fieldOf(member, field)
			local indexed = member:indexed()
			if not found and member:kind() == KIND.object and indexed and indexed.key == "string" then
				found = indexed.type
			end
			if found then
				parts[#parts + 1] = found
			else
				hasHole = true
			end
		end
		if isInferred and hasHole and #parts > 0 then parts[#parts + 1] = types.NIL_TYPE end
		if #parts > 0 then return types.union(parts) end
	end
	-- `values or {}` is the common way to walk an optional list. The empty table adds no
	-- element type, so the union's answer is what its array members hold.
	if target:kind() == KIND.union and not field then
		---@type lye.Type[]
		local parts = {}
		for _, member in ipairs(target:members()) do
			---@type lye.Type
			local found = types.indexResult(member, nil)
			if found:kind() ~= KIND.unknown and found:kind() ~= KIND.any then
				parts[#parts + 1] = found
			end
		end
		if #parts > 0 then return types.union(parts) end
	end
	if target:kind() == KIND.object and field then
		---@type lye.Type?
		local found = types.fieldOf(target, field)
		if found then return found end
		-- A string index signature answers for a name as well as for a key: `table<string, integer>`
		-- says what reading one gives, so a field the table does not list holds that rather than
		-- nil — reading one as nil reported every `flags.anything` as a number that was not there.
		if field == "length" then return types.length(target) end
		local indexed = target:indexed()
		-- A map answers a name read: `t.k` is `t["k"]`, and a lookup table keyed by a name —
		-- `table<string, V>` or one keyed by the literal types that spell names — holds the value
		-- there. The key type says which keys exist, not whether a name is a key at all.
		if indexed then return indexed.type end
		return types.NIL_TYPE
	end
	-- A key that is not a name, as `list[i]` writes one, is what an index signature describes.
	if target:kind() == KIND.object and not field then
		local indexed = target:indexed()
		if indexed then return indexed.type end
	end
	-- A class may declare what indexing it gives: `ffi.array<T>` and `ffi.ptr<T>` both do, which is
	-- what makes `a[1]` the element rather than nothing at all. A numeric key may be written as a
	-- name the parser records, so the key type says which reads the signature answers.
	if target:kind() == KIND.class then
		local indexed = target:indexed()
		if indexed and (not field
			or ((indexed.key == "integer" or indexed.key == "number") and field:match("^%-?%d+$"))) then
			return indexed.type
		end
	end
	if target:kind() == KIND.class and field then
		-- A field a class does not declare is unknown rather than nil: the class is built at
		-- runtime and a method may have added it. A metatable may say where to read it instead.
		local found = types.fieldOf(target, field)
		if found then return found end
		-- A string index signature answers a name the class does not declare: `m["k"]` and
		-- `m.k` read what the signature says, while a field the class writes keeps its own type.
		local indexed = target:indexed()
		if indexed and indexed.key == "string" then return indexed.type end
		return types.mutable()
	end
	if target:kind() == KIND.array then return target:element() end
	-- A string's metatable answers just like any other: a name the `string` table does not declare
	-- is nil. The library itself is resolved by the analyzer, which knows the environment; saying
	-- every field of a string is a string made an unknown method look like a value.
	if target:kind() == KIND.string or stringValueOf(target) then return field and types.NIL_TYPE or types.STRING end
	if target:kind() == KIND.union then
		local parts = {}
		for _, member in ipairs(target:members()) do
			parts[#parts + 1] = types.indexResult(member, field)
		end
		return types.union(parts)
	end
	return types.mutable()
end

--- Whether a piece of text is a signature whose return type goes on: `fun(...): A|B` is one
--- callable that gives `A|B`, so a bar after its parameter list belongs to that return rather
--- than separating another member of the union the signature sits in.
---@param piece string
local function signatureReturnContinues(piece)
	local async = piece:match("^%s*async%s+")
	if async then
		---@cast async string
		piece = piece:sub(#async + 1)
	end
	if not (piece:match("^%s*fu?n%s*[%(<]") or piece:match("^%s*function%s*%(")) then
		return false
	end
	local openAt = piece:find("(", 1, true)
	if not openAt then return false end
	local depth, closeAt = 0, nil
	-- A byte compare, not `piece:sub(index, index)`: the one-char string was an allocation per
	-- byte of every signature written inside a union.
	for index = openAt, #piece do
		local byte = piece:byte(index)
		if byte == 40 then
			depth += 1
		elseif byte == 41 then
			depth -= 1
			if depth == 0 then closeAt = index break end
		end
	end
	if not closeAt then return false end
	local tail = piece:sub(closeAt + 1)
	return tail:match("^%s*[-:]?>") ~= nil or tail:match("^%s*:") ~= nil
end

--- Where a text splits at the separators that are not inside brackets. The pieces are the text
--- between them, so they are strings however the text they came from is spelled.
---@param text string
---@param separator integer the byte to split at
---@return string[]
local function splitTopLevel(text, separator)
	local parts, depth, from = {}, 0, 1
	-- The closing quote's byte, nil outside a string.
	local quote, template = nil, false
	local at = 1
	-- Bytes, not one-char strings: `text:sub(at, at)` made a string per byte of every type text
	-- read, and `splitTopLevel` runs on every comma list and union the definitions spell.
	while at <= #text do
		local byte = text:byte(at)
		if template then
			if byte == 96 then template = false end
		elseif quote ~= nil then
			if byte == 92 then at += 1
			elseif byte == quote then quote = nil end
		elseif byte == 96 then template = true
		elseif byte == 34 or byte == 39 then quote = byte
		elseif byte == 40 or byte == 123 or byte == 60 or byte == 91 then
			depth += 1
		elseif byte == 41 or byte == 125 or byte == 62 or byte == 93 then
			-- `->` carries a `>`, so the depth never goes below the text it was read from.
			if depth > 0 then depth -= 1 end
		elseif byte == separator and depth == 0
		and not (separator == 124 and signatureReturnContinues(text:sub(from, at - 1))) then
			parts[#parts + 1] = text:sub(from, at - 1)
			from = at + 1
		end
		at += 1
	end
	parts[#parts + 1] = text:sub(from)
	return parts
end

--- Split a parameter list on the commas that are not inside a nested shape.
---@param text string
local function splitParams(text)
	return splitTopLevel(text, 44)
end

types.splitAt = splitTopLevel

--- Characters a space may precede inside a type: a marker that continues it, rather than the
--- description a writer put after it. A closing bracket is not one: `string[] the names it takes`
--- is a type and a description, and `)` and `]` here made the whole sentence part of the type.
local CONTINUES = {
	["-"] = true, [":"] = true, ["|"] = true, [","] = true, ["&"] = true,
	["<"] = true, ["["] = true, ["{"] = true,
}

--- Where the type ends in annotation text. A space inside `<...>`, `{...}` or `(...)` is part of
--- the type, and so is one before a marker that continues it; anywhere else a description
--- follows, as in `---@param y integer y`. Without this the prose becomes a type nothing knows,
--- which then disagrees with every argument.
---@param text string
local function typeEndScan(text)
	local depth, template, quote = 0, false, nil
	-- A conditional is a type for its whole length: `A extends B ? X : Y` has spaces at every
	-- keyword, and cutting at the first one left the annotation meaning `A`.
	local conditional = text:find("%f[%w_]extends%f[^%w_]") ~= nil
	local at = 1
	while at <= #text do
		local char = text:sub(at, at)
		if template then
			if char == "`" then template = false end
		elseif quote then
			if char == "\\" then at += 1
			elseif char == quote then quote = nil end
		elseif char == "`" then
			template = true
		elseif char == '"' or char == "'" then
			quote = char
		else
			-- A `--` is never part of a type, wherever it appears: what follows one is prose.
			if char == "-" and text:sub(at + 1, at + 1) == "-" then return at - 1 end
			if char == "<" or char == "{" or char == "(" or char == "[" then
				depth += 1
			elseif char == ">" or char == "}" or char == ")" or char == "]" then
				depth -= 1
			elseif char == " " and depth == 0 then
				-- A marker on either side of the space keeps the type going: `fun(a): string` has one
				-- after the colon, `nil | string` one before the bar. An operator on either side does
				-- the same for a const expression: `A .. B` and `A + B` are one type.
				local after = text:sub(at + 1):match("^(%S)")
				local before = text:sub(at - 1, at - 1)
				local rest = text:sub(at + 1)
				local left = text:sub(1, at - 1)
				-- Only a spaced operator continues the type. `ffi.cdata*` and `...` end in characters
				-- that are operators too, and prose after them is not an operand.
				local expression = rest:match("^%.%.%s") ~= nil or rest:match("^[%+%-%*/%%%^]%s") ~= nil
					or left:match("%s%.%.$") ~= nil or left:match("%s[%+%-%*/%%%^]$") ~= nil
				if not (conditional or CONTINUES[before] or (after and CONTINUES[after]) or expression) then
					return at - 1
				end
			end
		end
		at += 1
	end
end
--- Text read over and over — a signature's parameters at every call site, an annotation at every
--- analysis — costs its scan each time, and the scans answer with plain text and numbers that
--- nothing writes to. The first answer is kept for the same text; the keys are weak, so the text
--- of an annotation that left the document is collected rather than kept for the life of the
--- process. `false` records an answer that was nil, which a table cannot hold.
---@type table<string, false|integer>
local typeEnds = setmetatable({}, { __mode = "k" })

---@param text string
local function typeEnd(text)
	local held = typeEnds[text]
	if held ~= nil then
		if held == false then return nil end
		return held
	end
	local stop = typeEndScan(text)
	typeEnds[text] = stop or false
	return stop
end

--- The values a multi-value type text names, split where the commas are not inside brackets.
--- `integer, V` is two values; `fun(a: number, b: string) -> nil` is one. Only the type itself is
--- read: a description after it may hold a comma of its own — `---@return string? kind "number" or
--- "string"` is one value — and splitting the sentence made a value named `or`.
---@param text string
---@return string[]
function types.splitValues(text)
	-- Each value may be written with a name after its type -- `number width, number height` --
	-- and the name is not part of the type. `typeEnd` continues over a comma because `A, B` is
	-- one type list, so the commas are split first and each part's type read on its own.
	local whole = text:match("^%s*") and text:gsub("^%s+", ""):gsub("%s+$", "") or text
	if whole:match("^fu?n%s*[%(<]") or whole:match("^function%s*%(") then
		if typeEnd(whole) == #whole then return { whole } end
		-- A function type with a return list is one value however many commas the list has:
		-- `fun(): table, integer` is a function that returns two values, not a function and an
		-- integer. The comma after the parameters is a value separator only when the signature
		-- writes no returns — `fun(), number` is two values.
		local open = whole:find("(", 1, true)
		local close
		if open then
			local depth = 0
			for at = open, #whole do
				local char = whole:sub(at, at)
				if char == "(" then
					depth += 1
				elseif char == ")" then
					depth -= 1
					if depth == 0 then close = at break end
				end
			end
		end
		if close and whole:sub(close + 1):match("^%s*:") then return { whole } end
	end
	---@type string[]
	local values = {}
	for _, part in ipairs(splitTopLevel(text, 44)) do
		local trimmed = part:gsub("^%s+", ""):gsub("%s+$", "")
		if trimmed ~= "" then
			local stop = typeEnd(trimmed)
			local value = stop and trimmed:sub(1, stop):gsub("^%s+", ""):gsub("%s+$", "") or trimmed
			if value ~= "" then values[#values + 1] = value end
			local rest = stop and trimmed:sub(stop + 1):gsub("^%s+", "") or ""
			-- A name is one identifier and nothing more. Anything else after a type is prose,
			-- and the values end where the prose starts.
			if rest ~= "" and not rest:match("^[%a_][%w_]*$") and not rest:match("^#") then
				break
			end
		end
	end
	if #values == 0 then return { text } end
	return values
end

--- The names a signature declares for itself, and what each is limited to: `T, U: number`.
---@param text string the text between the angle brackets
---@return table<string, boolean> names
---@return table<string, string> constraints
---@return table<string, boolean> consts
local function readGenericNames(text)
	local names, constraints, consts = {}, {}, {}
	local depth, from = 0, 1
	for index = 1, #text + 1 do
		local char = text:sub(index, index)
		if char == "<" or char == "{" or char == "(" then
			depth += 1
		elseif char == ">" or char == "}" or char == ")" then
			depth -= 1
		elseif (char == "," or char == "") and depth == 0 then
			local part = (text:sub(from, index - 1):gsub("^%s+", ""):gsub("%s+$", ""))
			local colon = part:find(":", 1, true)
			local marked = part:match("^const%s+") ~= nil
			if colon then
				local name = (part:sub(1, colon - 1):gsub("%s+$", ""))
				constraints[(name:gsub("^const%s+", ""))] = (part:sub(colon + 1):gsub("^%s+", ""))
				part = name
			end
			part = part:gsub("^const%s+", "")
			if part ~= "" then
				names[part] = true
				if marked then consts[part] = true end
			end
			from = index + 1
		end
	end
	return names, constraints, consts
end

--- Where a signature's parameter list is. `fn(` or the `fun(` spelling; `f?un` would read as "un"
--- or "fun", which is neither. A signature may declare parameters of its own — `fn<T>(x: T) -> T` —
--- which are bound where the function is called, the way a declaration's `---@generic` names are,
--- and they are read on the way because they sit before the list rather than in it.
---@param text string
---@return integer? closeAt
---@return string? declared the names between the angle brackets, when it declares any
local function fnParamsScan(text)
	local head = text:match("^fu?n%s*%(")
	local declared
	if not head then
		local from = text:find("<", 1, true)
		local openAt = text:match("^fu?n%s*<") and from or nil
		local closeAt, depth
		if openAt then
			depth = 0
			for index = openAt, #text do
				local char = text:sub(index, index)
				if char == "<" then
					depth += 1
				elseif char == ">" then
					depth -= 1
					if depth == 0 then
						closeAt = index
						break
					end
				end
			end
		end
		if not openAt or not closeAt or not text:sub(closeAt + 1):match("^%s*%(") then return nil end
		declared = text:sub(openAt + 1, closeAt - 1)
	end

	-- The parameter list ends at its own closing parenthesis: a parameter's type can be a
	-- signature itself, so parens nest.
	local openAt = text:find("(", 1, true)
	local depth, closeAt = 0, nil
	for index = openAt, #text do
		local char = text:sub(index, index)
		if char == "(" then
			depth += 1
		elseif char == ")" then
			depth -= 1
			if depth == 0 then
				closeAt = index
				break
			end
		end
	end
	if not closeAt then return nil end
	return openAt, closeAt, declared
end

---@type table<string, false|{ openAt: integer, closeAt: integer?, declared: string? }>
local fnShapes = setmetatable({}, { __mode = "k" })

--- The parentheses and declared names of a signature, scanned once per text.
---@param text string
---@return integer? openAt
---@return integer? closeAt
---@return string? declared
local function fnParams(text)
	local held = fnShapes[text]
	if held ~= nil then
		if held == false then return nil end
		return held.openAt, held.closeAt, held.declared
	end
	local openAt, closeAt, declared = fnParamsScan(text)
	fnShapes[text] = openAt and { openAt = openAt, closeAt = closeAt, declared = declared } or false
	return openAt, closeAt, declared
end

--- Whether a written type is a signature with a return of its own. A `?` at the end of one belongs
--- to that return — `fun(x): T?` hands back an optional `T` — while the `?` of `fun(x)?` is the
--- function that may be absent. Read inside a parameter list the two are one character apart, and
--- taking the wrong one made a callback's return optional instead of what it returns.
---@param text string
local function hasReturn(text)
	local openAt, closeAt = fnParams(text)
	local tail = closeAt and text:sub(closeAt + 1) or ""
	return openAt ~= nil and (tail:match("^%s*[-:]?>") ~= nil or tail:match("^%s*:") ~= nil)
end

--- `fn(a: number, b: string) -> boolean`, and the `fun(a): boolean` spelling LuaLS uses.
--- A parameter may be named or not, may be optional, and `...` stands for the rest.
---@param text string
---@param resolve (fun(text: string): lye.Type?)? a class or alias, where the annotations declare one
local function parseFn(text, resolve)
	local openAt, closeAt, declared = fnParams(text)
	if not openAt or not closeAt then return nil end

	-- A written signature with no result — `fun(x)`, `function(a: number)` — returns no values,
	-- which is LuaLS's meaning. It is not `any`: a function type that wrote nothing said it gives
	-- nothing back, and reading the silence as `any` made the annotation itself trip the no-any rule.
	local returns = types.VOID
	local isSpread = false
	local values
	local rest = text:sub(closeAt + 1):gsub("^%s*", "")
	local returned = rest:match("^[-:]?>%s*(.*)$") or rest:match("^:%s*(.*)$")
	if returned and returned ~= "" then
		-- Several values are written `integer, V`; the call gives them in order. A trailing `...`
		-- makes the list a spread, so every value after it is the last type. Keeping all of them
		-- is what lets an overload say `boolean, T` rather than only its first result.
		local written = types.splitValues(returned)
		if written[#written] and written[#written]:sub(-3) == "..." then
			written[#written] = (written[#written]:sub(1, -4):gsub("%s+$", ""))
			if written[#written] == "" then written[#written] = nil end
			isSpread = true
		end
		if #written > 1 then
			values = {}
			for index, textValue in ipairs(written) do
				values[index] = types.parse(textValue, resolve) or types.UNKNOWN_TYPE
			end
		end
		if written[1] then returns = types.parse(written[1], resolve) or types.ANY_TYPE end
		-- `:...` names no type of its own: it is a spread of anything, which is how the permissive
		-- callable is written out. That is not the silence with no `:` after the parentheses.
		if written[1] == nil and isSpread then returns = types.ANY_TYPE end
	end

	local params, isVariadic, variadic, method = {}, false, nil, false
	for index, part in ipairs(splitParams(text:sub(openAt + 1, closeAt - 1))) do
		local one = part:gsub("^%s+", ""):gsub("%s+$", "")
		-- `fun(self, mode: string)` names the receiver without typing it, which LuaLS reads as
		-- "a method". Reading the bare word as a type looked up a class called `self`; the
		-- receiver is still a parameter position, so an unknown stands there and a `:` call
		-- skips it rather than checking the first argument against it.
		local bareSelf = index == 1 and one:match("^self%??$") ~= nil
		if bareSelf or (index == 1 and one:match("^self[%s%?:]")) then method = true end
		if one == "..." or one:match("^%.%.%.[%s:]*") then
			isVariadic = true
			-- `fun(...: string|number)` says what the extra arguments take, which is what a
			-- callback written for it needs to know: `s:gsub("%a", function(c) … end)` is handed
			-- a string, not an unknown.
			local written = one:match("^%.%.%.[%s]*:?%s*(.*)$")
			if written and written ~= "" then variadic = types.parse(written, resolve) end
		elseif one ~= "" then
			-- `name: type` names the parameter; a bare type is the type itself. Either the
			-- name or the type may carry the `?` that makes it optional, and on a signature it is
			-- the return that carries it.
			local _, marker, named = one:match("^([%w_]+)(%??)%s*:%s*(.*)$")
			local typeText = named or one
			local hasMarker = typeText:sub(-1) == "?" and not hasReturn(typeText)
			if hasMarker then typeText = typeText:sub(1, -2) end
			local optional = marker == "?" or hasMarker
			-- A bare `self` was already read as the receiver marker. Resolving that word as a
			-- type is what named a class that does not exist, so the position holds an unknown.
			local paramType = bareSelf and types.UNKNOWN_TYPE or types.parse(typeText, resolve) or types.UNKNOWN_TYPE
			if optional then paramType = types.union({ paramType, types.NIL_TYPE }) end
			params[#params + 1] = paramType
		end
	end
	local signature = types.fn(params, returns, isVariadic, isSpread, variadic)
	if values then signature:setValues(values) end
	if method then signature:setFlag(FLAG.METHOD, true) end
	if declared then
		local generics, constraints, consts = readGenericNames(declared)
		signature:setGenerics(generics)
		signature:setConstraints(constraints)
		signature:setConsts(consts)
	end
	return signature
end

--- Write a string value the way an annotation would, choosing quotes the text does not use.
---@param text string
local function quoted(text)
	if not text:find('"', 1, true) then return '"' .. text .. '"' end
	if not text:find("'", 1, true) then return "'" .. text .. "'" end
	return '"' .. (text:gsub('"', '\\"')) .. '"'
end

--- An expression of literals, worked out the way the engine would: `5 + 2` is 7, `"a" .. "b"` is
--- `"ab"`, and `#"abc"` is 3. Nil when anything else appears — a name still unbound, a suffix the
--- engine would make a cdata of, a description after the type — because a type that cannot be
--- worked out is left as the expression that was written.
---@param text string
local function foldExpressionScan(text)
	local rest = (text:gsub("^%s+", ""):gsub("%s+$", ""))

	---@return string? kind
	---@return number|string? value
	local function operand()
		local number = rest:match("^%-?%d[%d%.]*")
		if number then
			rest = rest:sub(#number + 1)
			return "number", tonumber(number)
		end
		local quote = rest:sub(1, 1)
		if quote == '"' or quote == "'" then
			local closeAt = rest:find(quote, 2, true)
			if not closeAt then return nil end
			local inner = rest:sub(2, closeAt - 1)
			rest = rest:sub(closeAt + 1)
			return "string", inner
		end
	end

	-- `#"abc"` is how many bytes the string is, which is a number like any other.
	local length = rest:match("^#%s*(.*)$")
	if length then
		rest = length
		local kind, value = operand()
		if kind == "string" and type(value) == "string" and rest:match("^%s*$") then
			return "number", #value
		end
		return nil
	end

	local kind, value = operand()
	if not kind then return nil end
	while true do
		local op, remaining = rest:match("^%s*(%.%.)%s*(.*)$")
		if not op then op, remaining = rest:match("^%s*([%+%-%*/%%%^])%s*(.*)$") end
		if not op then break end
		rest = remaining
		local rightKind, rightValue = operand()
		if not rightKind or value == nil or rightValue == nil then return nil end
		if op == ".." then
			-- The engine writes a number out as its own text, so `1 .. 2` is "12".
			local left = kind == "number" and tostring(value) or value
			local right = rightKind == "number" and tostring(rightValue) or rightValue
			kind, value = "string", left .. right
		else
			if kind ~= "number" or rightKind ~= "number" or not ARITHMETIC_RESULT[op] then return nil end
			local ok, folded = pcall(ARITHMETIC_RESULT[op], value, rightValue)
			if not ok or type(folded) ~= "number" then return nil end
			kind, value = "number", folded
		end
	end
	if not rest:match("^%s*$") then return nil end
	return kind, value
end

---@type table<string, false|{ kind: string, value: number|string? }>
local foldedExpressions = setmetatable({}, { __mode = "k" })

--- An expression of literals, worked out once per text: the same type text is read at every call
--- site of the function it belongs to.
---@param text string
---@return string? kind
---@return number|string? value
local function foldExpression(text)
	local held = foldedExpressions[text]
	if held ~= nil then
		if held == false then return nil end
		return held.kind, held.value
	end
	local kind, value = foldExpressionScan(text)
	foldedExpressions[text] = kind and { kind = kind, value = value } or false
	return kind, value
end

---@type fun(value: unknown): table<string, lye.Type>?
local fieldMapOf

--- Replace the type variables a signature declares with what a call bound them to. A name bound
--- to nothing is left as it was, so an unbound `T` reads as the variable it is rather than as a
--- type nobody declared.
---@param type lye.Type
---@param bindings table<string, lye.Type>
--- The walk behind `types.substitute`. A type can contain itself — a class with a field of its
--- own class, an alias whose body names it — so the output is registered before its contents are
--- walked and a type met again answers with the copy already being built.
---@param type lye.Type
---@param bindings table<string, lye.Type>
---@param seen table<lye.Type, lye.Type>
local function substituted(type, bindings, seen)
	if type:kind() == KIND.extern then return bindings[type:name()] or type end
	if type:kind() == KIND.infer then return type end
	if type:kind() == KIND.fn then
		local seenHere = seen[type]
		if seenHere then return seenHere end
		local out = types.fn({}, types.UNKNOWN_TYPE, type:isVariadic(), type:isSpread())
		seen[type] = out
		for index = 1, type:paramCount() do
			out:setParam(index, substituted(type:paramAt(index), bindings, seen))
		end
		out:setReturns(substituted(type:returns(), bindings, seen))
		local variadic = type:variadic()
		out:setVariadic(variadic and substituted(variadic, bindings, seen))
		out:setGenerics(type:generics())
		out:setConstraints(type:constraints())
		out:setConsts(type:consts())
		out:setFlag(FLAG.METHOD, type:isMethod())
		out:setFlag(FLAG.RECEIVER, type:isReceiverParam())
		out:setFlag(FLAG.IMPLICIT_SELF, type:implicitSelf())
		-- A predicate is about the parameter it names rather than about the result, and the
		-- bindings do not change which argument that is: every copy of the callable narrows the
		-- same way.
		out:setPredicates(type:predicates())
		-- A generic call substitutes into every value it gives back, not only the first: reading
		-- `---@return T...` through a binding otherwise lost that it was a spread at all.
		if type:valueCount() > 0 then
			for index = 1, type:valueCount() do
				out:setValueAt(index, substituted(type:valueAt(index), bindings, seen))
			end
			out:setSpread(type:spread())
		end
		return out
	end
	if type:kind() == KIND.length then
		return types.length(substituted(type:element(), bindings, seen))
	end
	if type:kind() == KIND.array then
		local seenHere = seen[type]
		if seenHere then return seenHere end
		local out = types.array(types.UNKNOWN_TYPE)
		seen[type] = out
		out:setElement(substituted(type:element(), bindings, seen))
		return out
	end
	if type:kind() == KIND.union then
		local seenHere = seen[type]
		if seenHere then return seenHere end
		local out = types.mutable()
		seen[type] = out
		local members = {}
		for index = 1, type:memberCount() do
			members[index] = substituted(type:memberAt(index), bindings, seen)
		end
		local replaced = types.union(members)
		-- A named alias is one type wherever it is read. Substitution builds its body again, and
		-- dropping the name makes two spellings of `lye.Type` unrelated types: the alias-name
		-- shortcut in `fits` no longer applies, and their recursive members compare until the
		-- depth cap answers "no".
		if type:aliasName() ~= nil and kindOf(replaced) == KIND.union and replaced:aliasName() == nil then
			local named = fresh(KIND.union)
			named:setMembers(replaced:members())
			named:setAliasName(type:aliasName())
			replaced = named
		end
		-- A union that collapsed to one member — `T?` with `T` bound to `unknown` is `unknown` —
		-- is that member. Promoting it into the mutable placeholder built for a recursive walk
		-- left a *mutable* unknown, which a promise check reads as a value still being worked out
		-- rather than one nothing is known about: `---@return fun(): T?` then disagreed with its
		-- own body even though both sides printed `unknown`.
		if kindOf(replaced) ~= KIND.union then return replaced end
		types.promote(out, replaced)
		return out
	end
	if type:kind() == KIND.object then
		local seenHere = seen[type]
		if seenHere then return seenHere end
		local out = types.object({})
		seen[type] = out
		for index = 1, type:fieldCount() do
			local name, field = type:fieldAt(index)
			out:setField(name, substituted(field, bindings, seen))
		end
		local indexed = type:indexed()
		if indexed then
			out:setIndexed(indexed.key,
				indexed.keyType and substituted(indexed.keyType, bindings, seen) or nil,
				substituted(indexed.type, bindings, seen))
		end
		local objectMetatable = type:metatable()
		if objectMetatable then out:setMetatable(substituted(objectMetatable, bindings, seen)) end
		local literalFields = fieldMapOf(type:literalFields())
		if literalFields then
			local literals = {}
			for name, field in pairs(literalFields) do
				literals[name] = substituted(field, bindings, seen)
			end
			out:setLiteralFields(literals)
		end
		local literalIndexed = type:literalIndexed()
		if types.isType(literalIndexed) then
			out:setLiteralIndexed(substituted(literalIndexed, bindings, seen))
		end
		-- A substituted copy is still the shape a table constructor built, so a union it joins
		-- stays one the missing-field check leaves alone.
		out:setFlag(FLAG.INFERRED, type:isInferred())
		return out
	end
	if type:kind() == KIND.intersection then
		local members = {}
		for index = 1, type:memberCount() do
			members[index] = substituted(type:memberAt(index), bindings, seen)
		end
		return types.intersection(members)
	end
	if type:kind() == KIND.keyof then
		return types.keyof(substituted(type:element(), bindings, seen))
	end
	if type:kind() == KIND.indexed then
		return types.indexedAccess(substituted(type:object(), bindings, seen),
			substituted(type:indexKey(), bindings, seen))
	end
	if type:kind() == KIND.conditional then
		if type:thenText() then return settleConditional(type, bindings, seen) end
		---@type lye.Type
		local thenType = types.UNKNOWN_TYPE
		local writtenThen = type:thenType()
		if writtenThen then thenType = substituted(writtenThen, bindings, seen) end
		---@type lye.Type
		local elseType = types.UNKNOWN_TYPE
		local writtenElse = type:elseType()
		if writtenElse then elseType = substituted(writtenElse, bindings, seen) end
		return types.conditional(substituted(type:check(), bindings, seen),
			substituted(type:extends(), bindings, seen), thenType, elseType)
	end
	if type:kind() == KIND.mapped then
		return types.mapped(type:mappedKey(), substituted(type:source(), bindings, seen),
			substituted(type:mappedValue(), bindings, seen))
	end
	if type:kind() == KIND.operation then
		return types.operation(type:op(), substituted(type:left(), bindings, seen),
			substituted(type:right(), bindings, seen))
	end
	if type:kind() == KIND.template then
		local parts = {}
		for index = 1, type:partCount() do
			local part = type:partAt(index)
			if types.isType(part) then
				parts[index] = substituted(part, bindings, seen)
			else
				parts[index] = part
			end
		end
		return types.template(parts)
	end
	-- A class carries its arguments, so a generic class instantiated by a call has to substitute
	-- into them and into the fields: `Box<T>` returned by `Box.new(2)` is `Box<2>`, and `get` on
	-- it gives the value the box holds rather than the type variable the class was written with.
	if type:kind() == KIND.class then
		local seenHere = seen[type]
		if seenHere then return seenHere end
		local out = types.classType(type:name(), {}, {}, {}, type:visibility())
		seen[type] = out
		for index = 1, type:argCount() do
			out:setArgAt(index, substituted(type:argAt(index), bindings, seen))
		end
		for index = 1, type:fieldCount() do
			local name, field = type:fieldAt(index)
			out:setField(name, substituted(field, bindings, seen))
		end
		for index = 1, type:parentCount() do
			out:setParentAt(index, substituted(type:parentAt(index), bindings, seen))
		end
		local indexed = type:indexed()
		if indexed then
			out:setIndexed(indexed.key,
				indexed.keyType and substituted(indexed.keyType, bindings, seen) or nil,
				substituted(indexed.type, bindings, seen))
		end
		local classMetatable = type:metatable()
		if classMetatable then out:setMetatable(substituted(classMetatable, bindings, seen)) end
		return out
	end
	return type
end

--- A side map as the field-to-type map it stores. The arena keeps those values opaque, so this is
--- the one place a reader validates the shape: a non-table or a non-type entry is dropped.
---@param value unknown
---@return table<string, lye.Type>?
fieldMapOf = function(value)
	if type(value) ~= "table" then return nil end
	-- Reading a bare `table` gives `any` for every entry. Naming the map first keeps the entries
	-- unknown, which is what a reader is asking about.
	---@type table<string, unknown>
	local map = value
	---@type table<string, lye.Type>
	local out = {}
	for name, field in pairs(map) do
		if type(name) == "string" and types.isType(field) then out[name] = field end
	end
	return out
end

---@param type lye.Type
---@param bindings table<string, lye.Type>
---@return lye.Type
function types.substitute(type, bindings)
	-- Nothing bound means nothing to replace, and the walk would rebuild every class, object and
	-- callable the type holds to change none of them.
	if bindings == nil or next(bindings) == nil then return type end
	return substituted(type, bindings, {})
end

--- Replace the names a conditional bound in the text of the branch it chose. Parsing first and
--- substituting afterwards left a recursive alias application written as `Run<Tail, ...>` with
--- the variable still in its argument, and the alias resolver built the unrestricted body.
---@param text string
---@param bindings table<string, lye.Type>
local function substituteText(text, bindings)
	local out = text
	for name, bound in pairs(bindings) do
		local replacement = types.display(bound)
		out = out:gsub("%f[%w_](" .. name .. ")%f[^%w_]", function() return replacement end)
	end
	return out
end

---@param type lye.Type
---@param bindings table<string, lye.Type>?
---@param seen table<lye.Type, lye.Type>?
---@return lye.Type
local function settleConditionalImpl(type, bindings, seen)
	seen = seen or {}
	local check = bindings and substituted(type:check(), bindings, seen) or type:check()
	local extends = bindings and substituted(type:extends(), bindings, seen) or type:extends()
	if types.isSymbolic(check) or types.isSymbolic(extends) then
		if check == type:check() and extends == type:extends() then return type end
		local held = types.lazyConditional(check, extends, type:thenText() or "", type:elseText() or "",
			resolverOf(type))
		held:setBindings(type:bindings())
		if bindings then
			local merged = {}
			for name, value in pairs(type:bindings() or {}) do merged[name] = value end
			for name, value in pairs(bindings) do merged[name] = value end
			held:setBindings(merged)
		end
		return held
	end
	local inferBindings = {}
	local branchText
	if hasInfer(extends) then
		if check:kind() == KIND.union then
			local members = {}
			for index, member in ipairs(check:members()) do
				local held = types.lazyConditional(member, extends, type:thenText() or "", type:elseText() or "",
					resolverOf(type))
				members[index] = settleConditional(held, bindings, seen)
			end
			return types.union(members)
		end
		if matchPattern(extends, check, inferBindings) then
			branchText = type:thenText()
		else
			branchText = type:elseText()
		end
	else
		branchText = types.satisfies(check, extends) and type:thenText() or type:elseText()
	end
	if not branchText then return types.UNKNOWN_TYPE end
	---@cast branchText string
	---@type table<string, lye.Type>
	local combined = {}
	for name, value in pairs(type:bindings() or {}) do combined[name] = value end
	if bindings then for name, value in pairs(bindings) do combined[name] = value end end
	for name, value in pairs(inferBindings) do combined[name] = value end
	if next(combined) then
		---@cast branchText string
		branchText = substituteText(branchText, combined) end
	local resolver = resolverOf(type)
	local parsed = types.parse(branchText, resolver)
	if not parsed then return types.UNKNOWN_TYPE end
	return parsed
end
settleConditional = settleConditionalImpl

--- Evaluate a conditional from outside type substitution, when it still has text branches.
---@param type lye.Type
---@return lye.Type
function types.settleConditional(type)
	if type:kind() == KIND.conditional and type:thenText() then return settleConditional(type, nil, nil) end
	return type
end

--- A string written out in an annotation or in code, quoted the way the annotation language
--- writes one: the value of a literal, so `"a" .. "b"` and `"ab"` are the same string.
---@param text string the text of the string, without quotes
function types.stringValue(text)
	return types.extern(quoted(text))
end

--- An expression folded back into the text an annotation would write, or nil when it cannot be
--- worked out. Substituting a folded argument keeps its value: `B * 2` with `B` given `3 + 4` is
--- 14 rather than `3 + 4 * 2`, which is 11.
---@param text string
function types.foldToText(text)
	local kind, value = foldExpression(text)
	if kind == "number" and type(value) == "number" then return tostring(value) end
	if kind == "string" and type(value) == "string" then return quoted(value) end
	return nil
end

--- What kind of value a type text is, when it is one: a number, a quoted string or a boolean, with
--- an expression of literals folded first, so `5 + 2` is a number and `"a" .. "b"` a string.
---@param text string
function types.literalKind(text)
	local trimmed = (text or ""):gsub("^%s+", ""):gsub("%s+$", "")
	if trimmed == "true" or trimmed == "false" then return "boolean" end
	local kind = foldExpression(trimmed)
	if kind then return kind end
	if trimmed:sub(1, 1) == '"' or trimmed:sub(1, 1) == "'" then return "string" end
	return nil
end

--- Split `T extends U ? X : Y` at the `?` and `:` that belong to it. A `?` already written in
--- a branch — an optional type, or a nested conditional — is counted so the colon that matches
--- this conditional is not one of theirs.
---@param text string
---@return string? check
---@return string? extendsText
---@return string? thenText
---@return string? elseText
local function conditionalParts(text)
	local depth, extendsAt, extendsStop = 0, nil, nil
	local template, quote = false, nil
	for at = 1, #text do
		local char = text:sub(at, at)
		if template then
			if char == "`" then template = false end
		elseif quote then
			if char == "\\" then at += 1
			elseif char == quote then quote = nil end
		elseif char == "`" then template = true
		elseif char == '"' or char == "'" then quote = char
		elseif char == "<" or char == "{" or char == "(" or char == "[" then depth += 1
		elseif char == ">" or char == "}" or char == ")" or char == "]" then depth -= 1
		elseif depth == 0 and text:sub(at, at + 8) == " extends " then
			extendsAt, extendsStop = at, at + 8
			break
		end
	end
	if not extendsAt or not extendsStop then return nil end
	local question, condDepth
	local at = extendsStop + 1
	while at <= #text do
		local char = text:sub(at, at)
		if template then
			if char == "`" then template = false end
		elseif quote then
			if char == "\\" then at += 1
			elseif char == quote then quote = nil end
		elseif char == "`" then template = true
		elseif char == '"' or char == "'" then quote = char
		elseif char == "<" or char == "{" or char == "(" or char == "[" then depth += 1
		elseif char == ">" or char == "}" or char == ")" or char == "]" then depth -= 1
		elseif depth == 0 and char == "?" then
			question = at
			break
		end
		at += 1
	end
	if not question then return nil end
	local colon
	condDepth = 0
	at = question + 1
	while at <= #text do
		local char = text:sub(at, at)
		if template then
			if char == "`" then template = false end
		elseif quote then
			if char == "\\" then at += 1
			elseif char == quote then quote = nil end
		elseif char == "`" then template = true
		elseif char == '"' or char == "'" then quote = char
		elseif char == "<" or char == "{" or char == "(" or char == "[" then depth += 1
		elseif char == ">" or char == "}" or char == ")" or char == "]" then depth -= 1
		elseif depth == 0 and char == "?" then
			-- A `?` that follows a type with no space is its optional marker (`V? : never`), not
			-- the question of a nested conditional. Counting it made the innermost branch fail to
			-- read at all, and the whole conditional fell through to an unresolved name.
			local after = text:sub(at + 1):match("^%s*(.)")
			local before = text:sub(at - 1, at - 1)
			local optional = after == ":" or (before ~= " " and after ~= nil and after:match("[|%]%),}]"))
			if not optional then condDepth += 1 end
		elseif depth == 0 and char == ":" then
			if condDepth == 0 then colon = at break end
			condDepth -= 1
		end
		at += 1
	end
	if not colon or not question or not extendsStop then return nil end
	return (text:sub(1, extendsAt - 1):gsub("^%s+", ""):gsub("%s+$", "")),
		(text:sub(extendsStop + 1, question - 1):gsub("^%s+", ""):gsub("%s+$", "")),
		(text:sub(question + 1, colon - 1):gsub("^%s+", ""):gsub("%s+$", "")),
		(text:sub(colon + 1):gsub("^%s+", ""):gsub("%s+$", ""))
end

--- Split the outermost indexed access: `T[K]["value"]` is `T[K]` indexed by `"value"`.
--- A pattern anchored on the last `]` cannot do it, because the key of the outer access is the
--- text between the last top-level `[` and that `]`; a quoted key may itself contain brackets.
---@param text string
---@return string? base
---@return string? key
local function indexedParts(text)
	local depth, start, at = 0, nil, 1
	while at <= #text do
		local char = text:sub(at, at)
		if char == '"' or char == "'" then
			local quote, from = char, at
			at += 1
			while at <= #text do
				local held = text:sub(at, at)
				if held == "\\" then at += 2
				elseif held == quote then at += 1 break
				else at += 1 end
			end
			-- Nothing after a string literal can be the base of an access this walk is inside.
			if from == 1 and at - 1 == #text then return nil, nil end
		elseif char == "[" then
			if depth == 0 then start = at end
			depth += 1
			at += 1
		elseif char == "]" then
			if depth > 0 then
				depth -= 1
				if depth == 0 then
					if start and at == #text then
						return text:sub(1, start - 1), text:sub(start + 1, at - 1)
					end
					start = nil
				end
			end
			at += 1
		else
			at += 1
		end
	end
	return nil, nil
end

--- The operators a type expression may write, and how tightly they bind. `..` and `^` bind to
--- the right, as they do in Lua; the rest to the left.
local EXPRESSION_PRECEDENCE = {
	[".."] = 1, ["+"] = 2, ["-"] = 2, ["*"] = 3, ["/"] = 3, ["%"] = 3, ["^"] = 4,
}
local RIGHT_ASSOCIATIVE = { [".."] = true, ["^"] = true }

--- The outermost operator of an expression written in a type, if there is one. Bracketed parts
--- and quoted literals are operands, not places to look for the operator.
---@param text string
---@return integer? at
---@return string? op
local function expressionParts(text)
	local depth, bestAt, bestOp, bestPrecedence = 0, nil, nil, nil
	local at = 1
	while at <= #text do
		local char = text:sub(at, at)
		if char == '"' or char == "'" then
			local quote = char
			at += 1
			while at <= #text do
				local held = text:sub(at, at)
				if held == "\\" then at += 2
				elseif held == quote then at += 1 break
				else at += 1 end
			end
		elseif char == "`" then
			at += 1
			while at <= #text and text:sub(at, at) ~= "`" do at += 1 end
			at += 1
		elseif char == "<" or char == "{" or char == "(" or char == "[" then
			depth += 1
			at += 1
		elseif char == ">" or char == "}" or char == ")" or char == "]" then
			depth -= 1
			at += 1
		elseif depth == 0 then
			local op
			if text:sub(at, at + 1) == ".." and text:sub(at + 2, at + 2) ~= "." then
				op = ".."
			elseif char == "+" or char == "-" or char == "*" or char == "/" or char == "%" or char == "^" then
				op = char
			end
			if op then
				-- Lua package and class names may carry a hyphen (`winit-x11.Window`). A hyphen
				-- written without spaces and beside a letter is part of that name, not subtraction;
				-- `5-2` and `A - B` remain arithmetic.
				local partOfName = false
				if op == "-" then
					local previous = text:sub(at - 1, at - 1)
					local following = text:sub(at + 1, at + 1)
					if previous ~= "" and following ~= "" and previous ~= " " and following ~= " "
						and (previous:match("[%a_]") or following:match("[%a_]")) then
						partOfName = true
					end
				end
				local before = text:sub(1, at - 1)
				local left = before:gsub("%s+$", "")
				local right = text:sub(at + #op):gsub("^%s+", "")
				local unary = op == "-" and (left == "" or left:sub(-1):match("[%(,%+%-%*/%%%^%.,<>=]") ~= nil)
				if not partOfName and not unary and left ~= "" and right ~= "" and not (op == "-" and text:sub(at + 1, at + 1) == ">") then
					local precedence = EXPRESSION_PRECEDENCE[op]
					local take = bestAt == nil or precedence < bestPrecedence
					if not take and precedence == bestPrecedence then
						if RIGHT_ASSOCIATIVE[op] then take = at < bestAt else take = at > bestAt end
					end
					if take then bestAt, bestOp, bestPrecedence = at, op, precedence end
				end
				at += #op
			else
				at += 1
			end
		else
			at += 1
		end
	end
	return bestAt, bestOp
end

--- The pieces of a mapped member `{ [K in Source]: Value }`, with the closing bracket found by
--- nesting rather than by the first `]`: a source such as `keyof SetTable<..., 1>` may contain
--- an indexed access of its own.
---@param text string
---@return string? key
---@return string? source
---@return string? value
local function mappedParts(text)
	local key, from = text:match("^{%s*%[%s*([%w_]+)%s+in%s+()")
	if not key then return nil end
	---@cast from integer
	local depth, close = 0, nil
	local at = from
	while at <= #text do
		local char = text:sub(at, at)
		if char == "[" then depth += 1
		elseif char == "]" then
			if depth == 0 then close = at break end
			depth -= 1
		end
		at += 1
	end
	if not close then return nil end
	local source = text:sub(from, close - 1):gsub("^%s+", ""):gsub("%s+$", "")
	local value = text:sub(close + 1):match("^%s*:?%s*(.-)%s*}$")
	if not value then return nil end
	return key, source, value
end

---@param text string?
---@param resolve (fun(text: string): lye.Type?)?
---@return lye.Type?
function types.parse(text, resolve)
	local trimmed = (text or ""):gsub("^%s+", ""):gsub("%s+$", "")
	if trimmed == "" then return nil end

	-- `infer X` is a variable the `extends` side of a conditional binds. It is read before
	-- `typeEnd`, which would otherwise cut the name at the space.
	local inferred = trimmed:match("^infer%s+([%w_%.]+)$")
	if inferred then return types.infer(inferred) end

	-- The common annotation is one name. It cannot be a conditional, an operator or an indexed
	-- access, so resolving it here skips every scan below.
	if not trimmed:match("^%d") and trimmed:match("^[%w_%.%-%*]+$") then
		if trimmed == "true" then return types.booleanValue(true) end
		if trimmed == "false" then return types.booleanValue(false) end
		if trimmed == "integer" then return types.base("number") end
		if trimmed == "never" then return types.NEVER end
		if trimmed == "table" then return types.LOOSE_TABLE end
		if trimmed == "function" then return types.FUNCTION end
		if SIMPLE[trimmed] then return types.base(trimmed) end
		if resolve then
			local declared = resolve(trimmed)
			if declared then return declared end
		end
		return types.extern(trimmed)
	end

	-- A signature is read before the bar and the marker that may follow its return, because both
	-- follow the *return type* and belong to it: `fun(): T?` returns a `T?` rather than being a
	-- function that may be absent. `fun()?` writes no return at all, so that stays the optional function.
	local shaped = trimmed:sub(1, 6) == "async " and trimmed:sub(7) or trimmed
	local stop = typeEnd(shaped)
	if stop then shaped = (shaped:sub(1, stop):gsub("%s+$", "")) end
	if shaped:sub(1, 2) == "fn" or shaped:sub(1, 3) == "fun" or shaped:find("->", 1, true) then
		if hasReturn(shaped) then
			local signature = parseFn(shaped, resolve)
			if signature then return signature end
		end
	end

	-- A conditional is read before the bar: its branches may be unions, so splitting the whole
	-- text at `|` first would cut the conditional in half. A name still unresolved keeps the
	-- conditional until a substitution supplies it.
	---@type string?
	local checkText
	---@type string?
	local extendsText
	---@type string?
	local thenText
	---@type string?
	local elseText
	if trimmed:find("%f[%w_]extends%f[^%w_]") then
		checkText, extendsText, thenText, elseText = conditionalParts(trimmed)
	end
	if checkText and extendsText and thenText and elseText then
		---@type lye.Type?
		local check = types.parse(checkText, resolve)
		---@type lye.Type?
		local wanted = types.parse(extendsText, resolve)
		if check and wanted then
			local held = types.lazyConditional(check, wanted, thenText, elseText, resolve)
			if not types.isSymbolic(check) and not types.isSymbolic(wanted) then
				return types.settleConditional(held)
			end
			return held
		end
	end

	-- A union is split before anything else the text may carry, so `nil|string[]` is nil or a
	-- list of strings rather than a list of `nil|string`, and a description or a marker inside
	-- one member belongs to that member alone. Each is read on its own from here.
	local members = splitTopLevel(trimmed, 124)
	if #members > 1 then
		---@type lye.Type[]
		local parsed = {}
		for _, member in ipairs(members) do
			---@type lye.Type?
			local one = types.parse(member, resolve)
			if one then parsed[#parsed + 1] = one end
		end
		return #parsed > 0 and types.union(parsed) or nil
	end

	-- Intersection binds tighter than union, so `A | B & C` is A or (B and C).
	local parts = splitTopLevel(trimmed, 38)
	if #parts > 1 then
		---@type lye.Type[]
		local parsed = {}
		for _, part in ipairs(parts) do
			---@type lye.Type?
			local one = types.parse(part, resolve)
			if one then parsed[#parsed + 1] = one end
		end
		return #parsed > 0 and types.intersection(parsed) or nil
	end

	-- `async` marks a function that may yield. It says nothing about the type, so the definition
	-- reads the same as the callable it stands for: `async fun(...):...` is a function.
	if trimmed:sub(1, 6) == "async " then return types.parse(trimmed:sub(7), resolve) end

	-- `keyof T` is the union of the names T holds. A name that is still unresolved keeps the
	-- operation, so a generic substitution can answer it later.
	local keysOf = trimmed:match("^keyof%s+(.+)$")
	if keysOf then
		local operand = types.parse(keysOf, resolve)
		return operand and types.keyof(operand) or nil
	end

	-- A template literal type: backticked static text with `${T}` substitutions. Every part that
	-- is known is folded into the string; a name keeps the template until it is bound.
	if trimmed:sub(1, 1) == "`" and trimmed:sub(-1) == "`" then
		local content = trimmed:sub(2, -2)
		local parts, at = {}, 1
		while true do
			local open, close = content:find("%${", at)
			if not open or not close then
				parts[#parts + 1] = content:sub(at)
				break
			end
			parts[#parts + 1] = content:sub(at, open - 1)
			-- The closing brace belongs to the substitution, not to a table literal inside it:
			-- `${ { 0, 0, 0 }[1] }` has a brace pair of its own before the one that ends `${`.
			local depth, stop = 1, close + 1
			while stop <= #content and depth > 0 do
				local char = content:sub(stop, stop)
				if char == "{" then depth += 1
				elseif char == "}" then depth -= 1 end
				stop += 1
			end
			if depth > 0 then parts[#parts + 1] = content:sub(open) break end
			local inner = types.parse(content:sub(close + 1, stop - 2), resolve)
			if inner then parts[#parts + 1] = inner end
			at = stop
		end
		-- The scan always leaves one empty static piece after the last substitution. It is not a
		-- part the matcher can use: keeping it made a final `${infer Rest}` look as though another
		-- piece followed, so the matcher captured one character instead of the rest.
		while #parts > 0 and parts[#parts] == "" do table.remove(parts) end
		return types.template(parts)
	end

	-- A member written in parentheses is the type it encloses: `(async fun(...):...)|integer` is
	-- how the definitions group one, and the parentheses are grammar rather than a type of their own.
	if trimmed:sub(1, 1) == "(" then
		local depth = 0
		for index = 1, #trimmed do
			local char = trimmed:sub(index, index)
			if char == "(" then
				depth += 1
			elseif char == ")" then
				depth -= 1
				if depth == 0 then
					if index == #trimmed then return types.parse(trimmed:sub(2, -2), resolve) end
					break
				end
			end
		end
	end

	-- Arithmetic written in a type: a const parameter substituted with what it was given leaves `5 + 2`
	-- behind, and the type says what that is. A name still unbound leaves the expression alone.
	-- An expression can only start with a number, a quote, `#` or a negative sign; every ordinary
	-- name skipped this walk before it had to scan itself.
	local first = trimmed:sub(1, 1)
	if first:match("[%d\"\'#%-]") then
		local kind, value = foldExpression(trimmed)
		if kind == "number" and type(value) == "number" then return types.numberValue(value) end
		if kind == "string" and type(value) == "string" then return types.extern(quoted(value)) end
	end

	-- Annotations often carry a description after the type. Everything past where the type ends
	-- is prose, and reading it as part of the type would make the annotation mean nothing.
	local stop = typeEnd(trimmed)
	if stop then trimmed = (trimmed:sub(1, stop):gsub("%s+$", "")) end

	-- `#T` is its length: a table's numeric fields, a string literal's bytes, or a number for
	-- an array or a bare string.
	if trimmed:sub(1, 1) == "#" then
		local operand = types.parse(trimmed:sub(2), resolve)
		if operand then return types.length(operand) end
	end

	-- An operation over type variables: `A .. B` is a value the call's bindings decide. It is
	-- read before the suffixes so `A .. B[]` is the concatenation of A and a list, not a list of
	-- concatenations.
	---@type integer?
	local opAt
	---@type string?
	local op
	if trimmed:find("[%+%-%*/%%%^]") or trimmed:find("%.%.") then
		opAt, op = expressionParts(trimmed)
	end
	if opAt and op then
		local left = types.parse(trimmed:sub(1, opAt - 1), resolve)
		local right = types.parse(trimmed:sub(opAt + #op), resolve)
		if left and right then return types.operation(op, left, right) end
	end

	if trimmed:sub(-1) == "?" then
		-- An annotation says what may arrive, so an optional type is the union of the two: a name
		-- nothing is known about stays unknown rather than collapsing to nil.
		local inner = types.parse(trimmed:sub(1, -2), resolve)
		return inner and types.union({ inner, types.NIL_TYPE }) or nil
	end
	if trimmed:sub(-2) == "[]" then
		local inner = types.parse(trimmed:sub(1, -3), resolve)
		return inner and types.array(inner) or nil
	end

	-- `T["field"]`, `T[K]` and `keyof T`: an indexed access is the value at that key. A key that
	-- is still a name keeps the access until the substitution answers both sides.
	---@type string?
	local baseText
	---@type string?
	local keyText
	if trimmed:find("[", 1, true) then baseText, keyText = indexedParts(trimmed) end
	if baseText and keyText and keyText ~= "" then
		local object = types.parse(baseText, resolve)
		local key = types.parse(keyText, resolve)
		if object and key then return types.indexedAccess(object, key) end
	end

	if trimmed:sub(1, 6) == "table<" and trimmed:sub(-1) == ">" then
		-- `table<K, V>` is how the definitions write a map of keys to values. It is a table whose
		-- index signature holds V, so `t[k]` is a V and the value still fits a `table` parameter.
		local parts = splitTopLevel(trimmed:sub(7, -2), 44)
		return types.object({}, {
			key = parts[1] or "any",
			type = types.parse(parts[2], resolve) or types.UNKNOWN_TYPE,
		})
	end

	if trimmed:sub(1, 1) == "{" and trimmed:sub(-1) == "}" then
		-- `{ [K in keyof T]: U }` maps every key of T. The value is read with K standing for the
		-- key a member is built for, so `{ [K in "a"|"b"]: K }` is `{ a: "a", b: "b" }`.
		local keyVar, sourceText, valueText = mappedParts(trimmed)
		if keyVar then
			local source = types.parse(sourceText, resolve) or types.UNKNOWN_TYPE
			local value = types.parse(valueText, function(text)
				if text == keyVar then return types.extern(keyVar) end
				return resolve and resolve(text)
			end) or types.UNKNOWN_TYPE
			return types.mapped(keyVar, source, value)
		end
		---@type table<string, lye.Type>
		local fields = {}
		---@type { key: string, type: lye.Type }?
		local indexed
		local function nextIndex()
			local at = 1
			while fields[tostring(at)] ~= nil do at += 1 end
			return at
		end
		-- Split at the commas that separate fields, not at every comma there is: a field whose type
		-- is `table<string, number>` carries one of its own, and cutting there leaves two fields —
		-- `fields: table<string` and `number>` — which is a shape nothing can use.
		for _, field in ipairs(splitTopLevel(trimmed:sub(2, -2), 44)) do
			local spread = field:match("^%s*%.%.%.(.+)$")
			if spread then
				-- `{ ...Memory, 0 }` copies the fields the spread names and appends the members
				-- written after it. A spread of an array keeps that element type at every key.
				local held = types.parse(spread, resolve)
				if held and held:kind() == KIND.object then
					for name, value in pairs(held:fields()) do fields[name] = value end
					if held:indexed() then indexed = held:indexed() end
				elseif held and held:kind() == KIND.array then
					indexed = { key = "integer", type = held:element() }
				end
			else
				-- `[integer]: T` is an index signature; `[1]: T` and `[#Memory + 1]: T` name one
				-- key, and the key may be a type-level number.
				local keyText, value = field:match("^%s*%[%s*([^%]]*)%s*%]%s*:?%s*(.-)%s*$")
				if keyText then
					---@cast keyText string
					local keyType = types.parse(keyText, resolve)
					if keyText == "integer" or keyText == "number" or keyText == "string" or keyText == "any" then
						indexed = { key = keyText, type = types.parse(value, resolve) or types.UNKNOWN_TYPE }
					elseif keyType and keyType:kind() == KIND.number and keyType:value() ~= nil then
						fields[tostring(keyType:value())] = types.parse(value, resolve) or types.UNKNOWN_TYPE
					elseif keyType and keyType:kind() == KIND.extern then
						local first, last = keyType:name():sub(1, 1), keyType:name():sub(-1)
						if (first == '"' or first == "'") and last == first then
							fields[keyType:name():sub(2, -2)] = types.parse(value, resolve) or types.UNKNOWN_TYPE
						end
					end
				else
					-- `kind?: string` marks the field optional with a `?` on its own name, which is
					-- how LuaLS writes it and what the definitions use; `kind: string?` says the same
					-- thing with the marker on the type. Reading the name's marker as part of the type
					-- left the field required and its type spelled `?: string`.
					local name, marker, held = field:match("^%s*([%w_]+)%s*(%??)%s*:%s*(.-)%s*$")
					if name then
						fields[name] = types.parse(marker == "?" and (held .. "?") or held, resolve)
							or types.UNKNOWN_TYPE
					else
						-- A bare member is a value at the next array position: `{0, 1, 2}` is the
						-- const table a list is written as, and `{ ...Array, 0 }` appends to it.
						local bare = field:gsub("^%s+", ""):gsub("%s+$", "")
						local held = bare ~= "" and types.parse(bare, resolve)
						if held then fields[tostring(nextIndex())] = held end
					end
				end
			end
		end
		return types.object(fields, indexed)
	end

	-- A number written in a type is that number: `---@type 2149 | 231 | 26` lists the values a
	-- variable may hold, and `---@type 1` is one of them rather than the whole of `number`.
	local number = trimmed:match("^%-?%d[%d%.]*$") or trimmed:match("^0[xX]%x+$")
	local value = number and tonumber(trimmed)
	if value then return types.numberValue(value, trimmed) end

	-- `true` and `false` written in a type are those values, so a member of a union can be told
	-- from another by what its discriminant holds.
	if trimmed == "true" then return types.booleanValue(true) end
	if trimmed == "false" then return types.booleanValue(false) end

	-- The standard library's annotations say `integer`; there is one numeric type here.
	if trimmed == "integer" then return types.base("number") end
	if trimmed == "never" then return types.NEVER end
	if SIMPLE[trimmed] then return types.base(trimmed) end
	if trimmed == "table" then return types.LOOSE_TABLE end
	if trimmed == "function" then return types.FUNCTION end

	if trimmed:sub(1, 2) == "fn" or trimmed:sub(1, 3) == "fun" then
		local parsedFn = parseFn(trimmed, resolve)
		if parsedFn then return parsedFn end
	end
	if resolve then
		local declared = resolve(trimmed)
		if declared then return declared end
	end
	return types.extern(trimmed)
end

--- The types being written out right now. A type may contain itself, and a value can only be
--- printed by printing what it holds, so the walk stops where it came in — a class already
--- being written is printed as its name.
local displaying = {}
--- The display cache is enabled only across the checks phase, after typing has settled the
--- type tables. `promote` clears it because a promoted type changes what it renders as.
function types.enableDisplayCache() displayCache = {} end
function types.disableDisplayCache() displayCache = nil end
--- The pair memo `strictMismatch` reads, enabled for the checks phase only: there every type has
--- settled, while during typing a shape can gain a field without a promotion, which would leave
--- an answer here stale.
function types.enableStrictMemo() opaqueCache = {} end
function types.disableStrictMemo() opaqueCache = nil end

---@param type lye.Type
---@return string
--- A type as a person reads a diagnostic: the display, cut when the shape is larger than a
--- message should be. A whole function signature or a context table is not the point of the
--- error; the name or the first part of it is.
local MAX_DESCRIBE = 220
---@param type lye.Type
function types.describe(type)
	local text = types.display(type)
	if #text > MAX_DESCRIBE then return text:sub(1, MAX_DESCRIBE - 1) .. "…" end
	return text
end

---@param type lye.Type
function types.display(type)
	if displayCache then
		local cached = displayCache[type]
		if cached then return cached end
	end
	if displaying[type] then
		return type:kind() == KIND.class and type:name() or KIND_NAME[type:kind()]
	end
	displaying[type] = true
	local shown = types.displayOf(type)
	displaying[type] = nil
	if displayCache then displayCache[type] = shown end
	return shown
end

---@param type lye.Type
function types.displayOf(type)
	-- An alias is its name where a reader is concerned. The body remains the type every check
	-- uses; only the rendering stops at the name, which is what keeps a recursive alias such as
	-- `lye.Type` from expanding into the union of its own members.
	local aliasName = type:aliasName()
	if aliasName then return aliasName end
	if type == types.LOOSE_TABLE then return "table" end
	if type:kind() == KIND.intersection then
		local parts = {}
		for index = 1, memberCountOf(type.id) do
			local member = memberAtId(type.id, index)
			local shown = types.display(member)
			if member:kind() == KIND.union then shown = "(" .. shown .. ")" end
			parts[#parts + 1] = shown
		end
		return table.concat(parts, " & ")
	end
	if type:kind() == KIND.infer then return "infer " .. type:name() end
	if type:kind() == KIND.length then return "#" .. types.display(type:element()) end
	if type:kind() == KIND.operation then
		local left, right = types.display(type:left()), types.display(type:right())
		if type:left():kind() == KIND.union then left = "(" .. left .. ")" end
		if type:right():kind() == KIND.union then right = "(" .. right .. ")" end
		return left .. " " .. type:op() .. " " .. right
	end
	if type:kind() == KIND.keyof then return "keyof " .. types.display(type:element()) end
	if type:kind() == KIND.indexed then
		return types.display(type:object()) .. "[" .. types.display(type:indexKey()) .. "]"
	end
	if type:kind() == KIND.conditional then
		local thenType = type:thenType()
		local elseType = type:elseType()
		local thenShown = thenType and types.display(thenType) or type:thenText() or "?"
		local elseShown = elseType and types.display(elseType) or type:elseText() or "?"
		return types.display(type:check()) .. " extends " .. types.display(type:extends())
			.. " ? " .. thenShown .. " : " .. elseShown
	end
	if type:kind() == KIND.mapped then
		return "{ [" .. type:mappedKey() .. " in " .. types.display(type:source()) .. "]: "
			.. types.display(type:mappedValue()) .. " }"
	end
	if type:kind() == KIND.template then
		---@type string[]
		local parts = {}
		local count = VECTORS[ROWS[type.id].vecBase + PARTS_AT].count
		for index = 1, count do
			local part = vectorEntry(type.id, PARTS_AT, index)
			if types.isType(part) then
				parts[#parts + 1] = "${" .. types.display(part) .. "}"
			elseif _G.type(part) == "string" then
				parts[#parts + 1] = part
			end
		end
		return "`" .. table.concat(parts) .. "`"
	end
	if type:kind() == KIND.class then
		local head, count = VECTORS[ROWS[type.id].vecBase + ARGS_AT].head, VECTORS[ROWS[type.id].vecBase + ARGS_AT].count
		if count == 0 then return type:name() end
		local parts = {}
		for index = 1, count do
			parts[#parts + 1] = types.display(HANDLES[SLAB[head + index - 1]])
		end
		return type:name() .. "<" .. table.concat(parts, ", ") .. ">"
	end
	if type:kind() == KIND.boolean and type:value() ~= nil then return tostring(type:value()) end
	if type:kind() == KIND.number and type:text() then return type:text() end
	if type:kind() == KIND.fn then
		-- A function marked `---@async` may yield; the marker is part of how it reads, so a hover
		-- and a diagnostic say so before the signature.
		local prefix = type:isAsync() and "async " or ""
		if types.isAnyFn(type) then return prefix .. "function" end
		local parts = {}
		local paramHead, paramTotal = VECTORS[ROWS[type.id].vecBase + PARAMS_AT].head, VECTORS[ROWS[type.id].vecBase + PARAMS_AT].count
		local shown = math.min(paramTotal, 6)
		for index = 1, shown do
			parts[#parts + 1] = types.display(HANDLES[SLAB[paramHead + index - 1]])
		end
		if paramTotal > shown then parts[#parts + 1] = "..." end
		if type:isVariadic() then parts[#parts + 1] = "..." end
		-- Every value it gives back, not only the first: a caller writing `local a, b = find(x)`
		-- takes both, and a signature that named one of them was the shape of the bug.
		local valueCount = VECTORS[ROWS[type.id].vecBase + VALUES_AT].count
		if valueCount > 1 and not type:isSpread() then
			local valueHead = VECTORS[ROWS[type.id].vecBase + VALUES_AT].head
			local values = {}
			for index = 1, valueCount do
				values[index] = types.display(HANDLES[SLAB[valueHead + index - 1]])
			end
			return string.format("%sfn(%s) -> %s", prefix, table.concat(parts, ", "), table.concat(values, ", "))
		end
		local spread = type:isSpread() and "..." or ""
		-- A function that returns nothing has no result to write down, so the arrow goes too.
		if type:returns() == types.VOID then
			return prefix .. "fn(" .. table.concat(parts, ", ") .. ")" .. spread
		end
		return string.format("%sfn(%s) -> %s%s", prefix, table.concat(parts, ", "),
			types.display(type:returns()), spread)
	end
	if type:kind() == KIND.array then
		-- A union and a signature need their own brackets, or `(number|string)[]` reads as
		-- `number|string[]` and `(fn() -> number)[]` reads as a function that returns a list.
		local inner = types.display(type:element())
		if type:element():kind() == KIND.union or type:element():kind() == KIND.fn then inner = "(" .. inner .. ")" end
		return inner .. "[]"
	end
	if type:kind() == KIND.object then
		-- The fields a metatable's `__index` answers are fields of the value a reader sees: an
		-- instance built by `setmetatable({}, Class)` carries `Class`'s methods without storing
		-- them itself. They are rendered beside the value's own fields; the type that checks read
		-- is unchanged.
		local metatable = type:metatable()
		---@type lye.Type?
		local extra
		if metatable and (metatable:kind() == KIND.object or metatable:kind() == KIND.class) then
			local index = metatable:field("__index")
			if index == nil then index = metatable end
			if index ~= type and (index:kind() == KIND.object or index:kind() == KIND.class) then
				extra = index
			end
		end
		local names = {}
		local map = ROWS[type.id].map
		local fhead, fcount = FIELD_HEADS[map], FIELD_COUNTS[map]
		for index = 1, fcount do names[#names + 1] = STRINGS[FIELD_SLAB[fhead + index - 1].name] end
		if extra then
			local emap = ROWS[extra.id].map
			local ehead, ecount = FIELD_HEADS[emap], FIELD_COUNTS[emap]
			for index = 1, ecount do
				local name = STRINGS[FIELD_SLAB[ehead + index - 1].name]
				if name:sub(1, 2) ~= "__" and type:field(name) == nil then names[#names + 1] = name end
			end
		end
		table.sort(names)
		-- The key as a type where the writer recorded one: a computed key may be a union, which no
		-- single word names. An annotation's index signature keeps its written word.
		local indexed = type:indexed()
		local keyShown = indexed
			and (indexed.keyType and types.display(indexed.keyType) or indexed.key)
		local parts = {}
		-- A table literal can gather a dozen fields — a context object, a definition — and printing
		-- all of them turns one diagnostic into a screenful nobody reads. The first eight and an
		-- ellipsis say the shape without doing that.
		local shown = math.min(#names, 4)
		for index = 1, shown do
			local name = names[index]
			local field = type:field(name)
			if not field and extra then field = extra:field(name) end
			if field then parts[#parts + 1] = name .. ": " .. types.display(field) end
		end
		if #names > shown then parts[#parts + 1] = "..." end
		if indexed then
			parts[#parts + 1] = "[" .. (keyShown or indexed.key) .. "]: " .. types.display(indexed.type)
		end
		-- A table whose shape is not known *yet* is a table, not an empty one: `local t = {}` reads
		-- as `table` until something gives it a field, which is what a reader expects to see.
		if #parts == 0 and not type:metatable() then return "table" end
		-- A table that is only what it holds at a key reads the way an annotation writes one:
		-- `string[]` for a list, `table<string, true>` for a set built by marking keys.
		if type:fieldCount() == 0 and indexed and not type:metatable() then
			local inner = types.display(indexed.type)
			if indexed.key == "integer" or indexed.key == "number" then
				-- A union and a signature are bracketed here for the same reason the `array`
				-- variant brackets them: `A|B[]` reads as an `B` array beside an `A`.
				if indexed.type:kind() == KIND.union or indexed.type:kind() == KIND.fn then
					inner = "(" .. inner .. ")"
				end
				return inner .. "[]"
			end
			return "table<" .. (keyShown or indexed.key) .. ", " .. inner .. ">"
		end
		table.sort(parts)
		return "{ " .. table.concat(parts, ", ") .. " }"
	end
	if type:kind() == KIND.union then
		-- Sorted so two unions of the same members compare equal as strings, and sorted before
		-- the cut: the first twelve of the *set*, not of the order the members were gathered in,
		-- which a `keyof` over a table's fields collects in whatever order the table iterates.
		---@type string[]
		local parts = {}
		for index = 1, memberCountOf(type.id) do
			parts[index] = types.display(memberAtId(type.id, index))
		end
		table.sort(parts)
		local shown = math.min(#parts, 12)
		if #parts > shown then parts[shown + 1] = "..." end
		for index = #parts, shown + 2, -1 do parts[index] = nil end
		-- `nil` and one other member is the `T?` the annotations already write, and reading it back
		-- as one is what a writer expects to see. Three members stay written out: `string|number?`
		-- reads as though the optional part were the number, and `(string|number)?` is worse.
		if #parts == 2 then
			local other, hasNil = nil, false
			for _, part in ipairs(parts) do
				if part == "nil" then hasNil = true else other = part end
			end
			-- A signature is bracketed first, because `fn() -> number?` reads as a function that
			-- returns a number — a different type from one that may be absent — while
			-- `(fn() -> number)?` is exactly the two things this union holds.
			if hasNil and other then
				if other:sub(1, 2) == "fn" then return "(" .. other .. ")?" end
				return other .. "?"
			end
		end
		return table.concat(parts, "|")
	end
	if type:kind() == KIND.extern then return type:name() end
	return KIND_NAME[type:kind()]
end

--- Whether a value is one the analysis cannot see into: `any` it was handed, or a value nothing
--- is known about. A mutable unknown is a placeholder rather than an answer, and is not one.
---@param type lye.Type?
---@return boolean
function types.isOpaque(type)
	if not type then return false end
	local kind = type:kind()
	if kind == KIND.any then return true end
	if kind == KIND.unknown then return not types.isMutable(type) end
	if kind == KIND.union or kind == KIND.intersection then
		for _, member in ipairs(type:members()) do
			if types.isOpaque(member) then return true end
		end
	end
	return false
end

--- Whether a value is a settled `unknown` rather than `any`. Nothing is known about it, so it
--- cannot meet a promise; `any` names every operation and is assignable to every type, which is
--- TypeScript's rule. A mutable unknown is a placeholder the typing rounds have not answered yet,
--- so it is not an answer either.
---@param type lye.Type?
function types.isSettledUnknown(type)
	if not type then return false end
	local kind = type:kind()
	if kind == KIND.any then return false end
	if kind == KIND.unknown then return not types.isMutable(type) end
	if kind == KIND.union or kind == KIND.intersection then
		for _, member in ipairs(type:members()) do
			if types.isSettledUnknown(member) then return true end
		end
	end
	return false
end

--- Where an expectation is compared against a value nothing is known about. `satisfies` answers
--- yes for such a value — it is the lattice's top — which is right for asking whether a value may
--- be passed along and wrong for asking whether it meets a promise. This walks the shape the
--- promise describes, so `---@return number` over a body returning an unknown and
--- `---@type { n: number }` over a literal holding one are both reported. `any` is not: it is
--- assignable to every type, which is what using an `any` value means.
---@param declared lye.Type
---@param actual lye.Type
---@param seen table<lye.Type, table<lye.Type, boolean>>
---@param depth integer
---@return lye.Type? opaque the value that has no type to check
---@return string? at where it is, for the message
local function opaqueWhere(declared, actual, seen, depth)
	if types.isSettledUnknown(actual) and not types.isOpaque(declared) then return actual, nil end
	if not declared or not actual or depth > 16 then return nil end
	local declaredKind, actualKind = declared:kind(), actual:kind()
	local descends = (declaredKind == KIND.fn and actualKind == KIND.fn)
		or (declaredKind == KIND.array and actualKind == KIND.array)
		or ((declaredKind == KIND.object or declaredKind == KIND.class)
			and (actualKind == KIND.object or actualKind == KIND.class))
	if not descends then return nil end
	-- The pair, not just the value: a class graph is not self-similar, and walking every pair of
	-- fields in two large classes is quadratic per level while a pair already asked adds nothing.
	-- Only a pair the walk descends into is recorded; one it stops at has nothing below it.
	local pair = seen[declared]
	if not pair then
		pair = {}
		seen[declared] = pair
	end
	if pair[actual] then return nil end
	pair[actual] = true
	if declaredKind == KIND.fn then
		local found, at = opaqueWhere(declared:returns(), actual:returns(), seen, depth + 1)
		if found then return found, at or "the result" end
		return nil
	end
	if declaredKind == KIND.array then
		local found, at = opaqueWhere(declared:element(), actual:element(), seen, depth + 1)
		if found then return found, at or "the element" end
		return nil
	end
	if (declared:kind() == KIND.object or declared:kind() == KIND.class)
		and (actual:kind() == KIND.object or actual:kind() == KIND.class) then
		for _, name, wanted in declared:eachField() do
			local fieldType = types.asType(wanted)
			if type(name) == "string" and fieldType ~= nil then
				local have = actual:field(name)
				if have then
					local found, at = opaqueWhere(fieldType, have, seen, depth + 1)
					if found then return found, at or ("`" .. name .. "`") end
				end
			end
		end
	end
	return nil
end

-- The walk's two tables are kept and reused: `mentions` runs for every argument of every call
-- whose parameter is a container, and a `seen` set plus a `stack` per call was one of the
-- analysis's larger allocation sites. The walk calls no user code, so one pair is enough.
-- `seen` holds row ids only; the stack holds handles and is cleared before returning, so it
-- does not keep a row alive past the call.
---@type table<integer, integer>
local mentionSeen = {}
---@type lye.Type[]
local mentionStack = {}
local mentionGeneration = 0

--- Whether a type names any of the given identifiers anywhere inside it. A written signature's
--- `T` is the type variable a call binds, and a shape that still names one is not that shape yet:
--- `T[]` handed an empty table says nothing about the elements until the call binds `T`.
---@param held lye.Type
---@param names table<string, boolean>?
---@return boolean
function types.mentions(held, names)
	if names == nil then return false end
	-- A type can contain itself — a class with a field of its own type, a function returning
	-- itself — so the walk keeps the rows it has entered and visits each once. A generation
	-- stamp makes the remembered set belong to this call without clearing it.
	mentionGeneration += 1
	local generation = mentionGeneration
	local seen, stack = mentionSeen, mentionStack
	stack[1] = held
	local count, peak = 1, 1
	while count > 0 do
		local current = stack[count]
		count -= 1
		if current ~= nil and seen[current.id] ~= generation then
			seen[current.id] = generation
			local kind = current:kind()
			if kind == KIND.extern then
				local name = current:name()
				if name ~= nil and names[name] ~= nil then
					for index = 1, peak do stack[index] = nil end
					return true
				end
			elseif kind == KIND.array then
				count += 1
				stack[count] = current:element()
			elseif kind == KIND.union then
				for index = 1, current:memberCount() do
					count += 1
					stack[count] = current:memberAt(index)
				end
			elseif kind == KIND.object or kind == KIND.class then
				local fieldCount = current:fieldCount()
				for index = 1, fieldCount do
					count += 1
					stack[count] = current:fieldValueAt(index)
				end
				local indexed = current:indexed()
				if indexed then
					count += 1
					stack[count] = indexed.type
				end
			end
			if count > peak then peak = count end
		end
	end
	for index = 1, peak do stack[index] = nil end
	return false
end

--- A message for a mismatch, or nil when the value fits. The lattice's answer: `any` and
--- `unknown` fit every constraint, which is what passing a value along needs.
---@param declared lye.Type
---@param actual lye.Type
---@param name string
function types.mismatch(declared, actual, name)
	if types.satisfies(actual, declared) then return nil end
	return string.format("%s is declared as %s but is assigned %s", name, types.describe(declared), types.describe(actual))
end

--- The comparison a written expectation makes: `satisfies` accepts an `unknown` for every
--- constraint, which is right for a value passed along and wrong for a value stored in, returned
--- from or handed to a place that named what it takes. `any` is assignable everywhere, so it is
--- not reported. Reports the unknown and where in the shape it was, so a function returning one
--- and a table holding one read differently.
---@param declared lye.Type
---@param actual lye.Type
---@param name string
function types.strictMismatch(declared, actual, name)
	local opaque, at
	if types.isSettledUnknown(actual) and not types.isOpaque(declared) then
		-- The value itself is the answer; nothing below it is walked.
		opaque = actual
	elseif declared and actual then
		-- `opaqueWhere` descends into these three shapes only: a pair of anything else can hold
		-- no nested value it would find, and the walk (and the table it guards cycles with) is
		-- not paid for every function result the checks compare.
		local declaredKind, actualKind = declared:kind(), actual:kind()
		if (declaredKind == KIND.fn and actualKind == KIND.fn)
		or (declaredKind == KIND.array and actualKind == KIND.array)
		or ((declaredKind == KIND.object or declaredKind == KIND.class)
			and (actualKind == KIND.object or actualKind == KIND.class)) then
			-- A handle's `==` compares row and arena, but a table hashes the cdata object itself,
			-- so the same row read twice can be two keys. Folding the two ids into one number is
			-- exact in a double and is what the record in `lye-analyzer.shadow` keys rows by.
			local key = declared.arena * 4294967296 + declared.id
			local actualKey = actual.arena * 4294967296 + actual.id
			local pair = opaqueCache and opaqueCache[key]
			local hit = pair and pair[actualKey]
			if hit ~= nil then
				opaque, at = hit[1], hit[2]
			else
				opaque, at = opaqueWhere(declared, actual, {}, 0)
				if opaqueCache ~= nil then
					if pair == nil then
						pair = {}
						opaqueCache[key] = pair
					end
					pair[actualKey] = { opaque or false, at }
				end
			end
		end
	end
	if opaque then
		return string.format("%s is declared as %s but is assigned %s%s", name,
			types.describe(declared), at and (at .. " of ") or "", types.describe(opaque))
	end
	return types.mismatch(declared, actual, name)
end

types.isCData = isCData

--- Whether a value is a type handle. The old representation was a table, so a consumer that
--- asks `type(value) == "table"` to tell a type from a name asks this instead.
---@param value unknown
---@return value is lye.Type
function types.isType(value)
	return arena.isType(value)
end

--- A value as a type handle, or nil when it is not one. A caller that needs the methods holds the
--- result, because narrowing a value once is what the checker can follow.
---@param value unknown
---@return lye.Type?
function types.asType(value)
	return arena.asType(value)
end

--- The field-to-type map a side accessor stores, validated. The arena keeps those values opaque,
--- so a reader that needs the entries as types gets a table it can index and a malformed entry is
--- dropped rather than trusted.
---@param value unknown
---@return table<string, lye.Type>?
function types.typeMapOf(value)
	return fieldMapOf(value)
end

---@param value unknown
---@return table<string, boolean>?
function types.booleanMapOf(value)
	if type(value) ~= "table" then return nil end
	---@type table<string, unknown>
	local map = value
	---@type table<string, boolean>
	local out = {}
	for name, held in pairs(map) do
		if type(name) == "string" then out[name] = held == true end
	end
	return out
end

--- The names a side map holds, as a set. The arena keeps a side value opaque, and one map —
--- `fieldWrites` — stores values this module cannot read (`lye-analyzer`'s own records). A reader
--- that only asks whether a name was written needs the key, not what stands beside it.
---@param value unknown
---@return table<string, boolean>?
function types.nameSetOf(value)
	if type(value) ~= "table" then return nil end
	---@type table<string, unknown>
	local map = value
	---@type table<string, boolean>
	local out = {}
	for name in pairs(map) do
		if type(name) == "string" then out[name] = true end
	end
	return out
end

---@param value unknown
---@return table<string, string>?
function types.stringMapOf(value)
	if type(value) ~= "table" then return nil end
	---@type table<string, unknown>
	local map = value
	---@type table<string, string>
	local out = {}
	for name, held in pairs(map) do
		if type(name) == "string" and type(held) == "string" then out[name] = held end
	end
	return out
end

---@param value unknown
---@return lye.Type[]?
function types.typeListOf(value)
	if type(value) ~= "table" then return nil end
	---@type table<integer, unknown>
	local entries = value
	---@type lye.Type[]
	local out = {}
	for index = 1, #entries do
		local held = entries[index]
		if types.isType(held) then out[#out + 1] = held end
	end
	return out
end

---@param value unknown
---@return lye.Type[][]?
function types.typeListsOf(value)
	if type(value) ~= "table" then return nil end
	---@type table<integer, unknown>
	local entries = value
	---@type lye.Type[][]
	local out = {}
	for index = 1, #entries do
		local list = types.typeListOf(entries[index])
		if list then out[#out + 1] = list end
	end
	return out
end

--- A Lua number unique to a type in this process, for a Lua table key where a cdata key would
--- compare by address rather than by row.
---@param held lye.Type
function types.key(held)
	return held.arena * 4294967296 + held.id
end

--- A shallow copy of a type: a fresh row sharing every child, which is the copy the checks make
--- so a later in-place settlement cannot reach the row another holder reads.
---@param held lye.Type?
function types.copy(held)
	if not arena.isType(held) then return held end
	local copy = shared:copyRow(held.id)
	-- This copy is the isolating one: a check that promotes or writes a field on it must not
	-- rewrite the previous result it was copied from. A field map shared with the row it copied
	-- would carry the write back, so the copy gets a map of its own with the fields it had.
	shared:cloneFields(copy.id, held.id)
	return copy
end

--- The plain-table shape of a type, for `lye-doc.serial`: scalars and flags, child handles in
--- arrays and maps. It is a snapshot, not a type.
---@param held lye.Type
---@return lye.doc.TypeSnapshot
function types.snapshot(held)
	return shared:snapshot(held.id)
end

--- The metatype methods that need the algebra. Storage access lives in `lye-doc.arena`; these are
--- the operations on a type a consumer calls.
---@param held lye.Type
---@param kind integer
---@return boolean
local function isKind(held, kind)
	return kindOf(held) == kind
end

arena.methods.is = isKind
---@param held lye.Type
arena.methods.display = function(held) return types.display(held) end
---@param held lye.Type
arena.methods.describe = function(held) return types.describe(held) end
---@param held lye.Type
---@param other lye.Type
arena.methods.union = function(held, other) return types.union({ held, other }) end
---@param held lye.Type
---@param other lye.Type
arena.methods.intersect = function(held, other) return types.intersection({ held, other }) end
---@param held lye.Type
---@param other lye.Type
arena.methods.combine = function(held, other) return types.combine(held, other) end
---@param held lye.Type
---@param constraint lye.Type
arena.methods.satisfies = function(held, constraint) return types.satisfies(held, constraint) end
---@param held lye.Type
---@param name string
arena.methods.lookupField = function(held, name) return types.fieldOf(held, name) end
---@param held lye.Type
---@param key string
arena.methods.index = function(held, key) return types.indexResult(held, key) end
---@param held lye.Type
arena.methods.keyof = function(held) return types.keyof(held) end
---@param held lye.Type
arena.methods.length = function(held) return types.length(held) end
---@param held lye.Type
---@param want boolean
arena.methods.narrowTruthy = function(held, want) return types.narrowTruthiness(held, want) end
---@param held lye.Type
---@param want boolean
arena.methods.narrowNil = function(held, want) return types.narrowNil(held, want) end
---@param held lye.Type
---@param wanted lye.Type
arena.methods.narrowTo = function(held, wanted) return types.narrowToType(held, wanted) end
---@param held lye.Type
---@param unwanted lye.Type
arena.methods.exclude = function(held, unwanted) return types.excludeType(held, unwanted) end
---@param held lye.Type
---@param bindings table<string, lye.Type>
arena.methods.substitute = function(held, bindings) return types.substitute(held, bindings) end
---@param held lye.Type
---@param actual lye.Type
arena.methods.promote = function(held, actual) return types.promote(held, actual) end
---@param held lye.Type
arena.methods.ownerOf = function(held) return types.ownerOf(held) end

return types
