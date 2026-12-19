--[[
	The constructors of shapes, classes, aliases, signatures and type variables.

	Every constructor writes the payload words its kind's layout declares and interns them, so a
	type's identity is its structure. A class or alias row holds a declaration id: `classType` and
	`alias` declare (file, name) once, and `defineClass`/`defineAlias` replace the declaration's
	binding without touching the interned row.
]]

local bit = require("bit")
local kind = require("lye-types.kind")
local store = require("lye-types.store")

local KIND = kind.KIND
local FLAG = kind.FLAG
local BUILTIN = store.BUILTIN
local Methods = store.Methods

local intern = store.intern
local sortNames = table.sort

local construct = {}

---@param fields table<string, integer>
---@return string[]
local function fieldNames(fields)
	local list = {}
	for name in pairs(fields) do list[#list + 1] = name end
	return list
end

---@param st lye.types.Store
---@param name string
---@return integer
local function base(st, name)
	local typeKind = KIND[name]
	if typeKind and kind.SIMPLE[name] then return BUILTIN[typeKind] --[[@as integer]] end
	local text = store.nameId(st, name)
	return store.internSmall(st, KIND.extern, 0,
		store.mix(store.hashStart(KIND.extern, 0), store.nameHashOf(st, text)), 1, text, 0, 0)
end

---@param st lye.types.Store
---@return lye.TypeId
local function numberType(st) return BUILTIN[KIND.number] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function integerType(st) return BUILTIN[KIND.integer] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function stringType(st) return BUILTIN[KIND.string] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function booleanType(st) return BUILTIN[KIND.boolean] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function nilType(st) return BUILTIN[KIND["nil"]] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function anyType(st) return BUILTIN[KIND.any] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function unknownType(st) return BUILTIN[KIND.unknown] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function neverType(st) return BUILTIN[KIND.never] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function errorType(st) return BUILTIN[KIND.error] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function voidType(st) return BUILTIN[KIND.void] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function tableType(st) return BUILTIN[KIND.table] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function threadType(st) return BUILTIN[KIND.thread] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function userdataType(st) return BUILTIN[KIND.userdata] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function lightuserdataType(st) return BUILTIN[KIND.lightuserdata] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function cdataType(st) return BUILTIN[KIND.cdata] --[[@as lye.TypeId]] end
---@param st lye.types.Store
---@return lye.TypeId
local function boolType(st) return BUILTIN[KIND.bool] --[[@as lye.TypeId]] end

---@param st lye.types.Store
---@return integer
local function implicitAny(st)
	return store.scalarFlags(st, KIND.any, FLAG.IMPLICIT)
end

---@param st lye.types.Store
---@return integer
local function mutableUnknown(st)
	return store.scalarFlags(st, KIND.unknown, FLAG.MUTABLE)
end

---@param st lye.types.Store
---@return integer
local function cappedError(st)
	return store.scalarFlags(st, KIND.error, FLAG.CAPPED)
end

local objectWords = {}

--- A shape from caller-owned name and type arrays. The insertion sort orders by name hash, then
--- name id, so the row is canonical without comparing strings.
---@param st lye.types.Store
---@param count integer
---@param nameIds integer[]
---@param typeIds integer[]
---@param index { key: string, keyType: integer?, type: integer, total: boolean? }?
---@param flags integer?
---@return integer
local function objectOf(st, count, nameIds, typeIds, index, flags)
	flags = flags or 0
	if index and index.total then flags = bit.bor(flags, FLAG.TOTAL) end
	if count > 1 then
		for position = 2, count do
			local nameIdAt = nameIds[position] --[[@as integer]]
			local typeIdAt = typeIds[position] --[[@as integer]]
			local hashAt = store.nameHashOf(st, nameIdAt)
			local scan = position - 1
			while scan >= 1 do
				local scanName = nameIds[scan] --[[@as integer]]
				local scanHash = store.nameHashOf(st, scanName)
				-- The name hash is structural; a collision must still order by the text, not by the
				-- name id, or two stores that interned the same fields in another order would write
				-- the row's fields in another order.
				local before = scanHash < hashAt
				if not before and scanHash == hashAt then
					before = (store.nameTextOf(st, scanName) or "") < (store.nameTextOf(st, nameIdAt) or "")
				end
				if before then break end
				nameIds[scan + 1] = scanName
				typeIds[scan + 1] = typeIds[scan]
				scan = scan - 1
			end
			nameIds[scan + 1] = nameIdAt
			typeIds[scan + 1] = typeIdAt
		end
	end
	local keyName, keyType, valueType = 0, 0, 0
	if index then
		keyName = store.nameId(st, index.key)
		keyType = index.keyType or 0
		valueType = index.type
	end
	objectWords[1] = count
	objectWords[2] = keyName
	objectWords[3] = keyType
	objectWords[4] = valueType
	local at = 5
	if count > 0 then
		for position = 1, count do
			objectWords[at] = nameIds[position] --[[@as integer]]
			objectWords[at + 1] = typeIds[position] --[[@as integer]]
			at = at + 2
		end
	end
	local hash = store.mix(store.hashStart(KIND.object, flags), count)
	hash = store.mix(hash, store.nameHashOf(st, keyName))
	hash = store.mix(hash, store.hashOf(st, keyType))
	hash = store.mix(hash, store.hashOf(st, valueType))
	if count > 0 then
		for position = 1, count do
			hash = store.mix(hash, store.nameHashOf(st, nameIds[position] --[[@as integer]]))
			hash = store.mix(hash, store.hashOf(st, typeIds[position] --[[@as integer]]))
		end
	end
	return store.internWordsShared(st, KIND.object, flags, hash, objectWords, at - 1)
end

---@param values integer[]|integer|nil
---@return integer[]
local function valueList(values)
	if values == nil then return {} end
	if type(values) == "number" then return { values } end
	return values
end

local fnWords = {}
local fnNames = {}
local classWords = {}

--- A shape: its sorted fields and its optional index signature.
---@param st lye.types.Store
---@param fields table<string, integer>?
---@param index { key: string, keyType: integer?, type: integer, total: boolean? }?
---@param flags integer?
---@return integer
local function object(st, fields, index, flags)
	if not fields then fields = {} end
	local count = 0
	local nameIds, typeIds = {}, {}
	for name, typeId in next, fields do
		count = count + 1
		nameIds[count] = store.nameId(st, name)
		typeIds[count] = typeId
	end
	return objectOf(st, count, nameIds, typeIds, index, flags)
end

---@class lye.types.FnOptions
---@field overloads integer[]?
---@field generics table<string, boolean>|integer[]?
---@field genericOrder string[]?
---@field constraints table<string, integer>?
---@field consts table<string, boolean>?
---@field predicates { index: integer, type: integer, negated: boolean, asserts: boolean }[]?
---@field isVariadic boolean?
---@field isSpread boolean?
---@field method boolean?
---@field receiver boolean?
---@field implicitSelf boolean?
---@field noescape boolean?
---@field async boolean?
---@field deprecated boolean?
---@field nodiscard boolean?
---@field extraFlags integer?
---@field variadic integer?

--- A signature. `values` is one type or a list of return values.
---@param st lye.types.Store
---@param params integer[]
---@param values integer[]|integer|nil
---@param opts lye.types.FnOptions?
---@return integer
local function fn(st, params, values, opts)
	local returns = valueList(values)
	local overloads = opts and opts.overloads or nil
	local generics = opts and opts.generics or nil
	local constraints = opts and opts.constraints or nil
	local consts = opts and opts.consts or nil
	local flags = 0
	if opts then
		if opts.isVariadic then flags = flags + FLAG.VARIADIC end
		if opts.isSpread then flags = flags + FLAG.SPREAD end
		if opts.method then flags = flags + FLAG.METHOD end
		if opts.receiver then flags = flags + FLAG.RECEIVER end
		if opts.implicitSelf then flags = flags + FLAG.IMPLICIT_SELF end
		if opts.noescape then flags = flags + FLAG.NOESCAPE end
		if opts.async then flags = flags + FLAG.ASYNC end
		if opts.deprecated then flags = flags + FLAG.DEPRECATED end
		if opts.nodiscard then flags = flags + FLAG.NODISCARD end
		if opts.extraFlags then flags = flags + opts.extraFlags end
	end
	local genericCount = 0
	local genericOrderIds
	if generics then
		local order = opts and opts.genericOrder
		if type(generics[1]) == "number" then
			local orderIds = generics
			genericOrderIds = orderIds
			genericCount = #orderIds
		elseif order then
			genericCount = #order
			for index = 1, genericCount do fnNames[index] = order[index] end
		else
			local list = {}
			local named = generics 
			for name in next, named do list[#list + 1] = name end
			sortNames(list)
			genericCount = #list
			for index = 1, genericCount do fnNames[index] = list[index] end
		end
	end
	local returnCount = values == nil and 0 or (type(values) == "number" and 1 or #returns)
	local predicates = opts and opts.predicates or nil
	local predicateCount = predicates and #predicates or 0
	fnWords[1] = #params
	fnWords[2] = returnCount
	fnWords[3] = overloads and #overloads or 0
	fnWords[4] = opts and opts.variadic or 0
	fnWords[5] = genericCount
	fnWords[6] = predicateCount
	local at = 7
	for position = 1, #params do
		fnWords[at] = params[position]
		at = at + 1
	end
	for position = 1, returnCount do
		fnWords[at] = position == 1 and type(values) == "number" and values or returns[position]
		at = at + 1
	end
	if overloads then
		for position = 1, #overloads do
			fnWords[at] = overloads[position]
			at = at + 1
		end
	end
	if genericOrderIds then
		for position = 1, genericCount do
			local genericId = genericOrderIds[position] --[[@as integer]]
			local nameIndex = store.wordAt(st, genericId, 1)
			fnWords[at] = nameIndex
			fnWords[at + 1] = store.wordAt(st, genericId, 0)
			-- `---@generic const T` arrives as a variable row; its name is what `consts` keys.
			fnWords[at + 2] = consts and consts[store.nameTextOf(st, nameIndex)] and 1 or 0
			at = at + 3
		end
	else
		for position = 1, genericCount do
			local name = fnNames[position] --[[@as string]]
			fnWords[at] = store.nameId(st, name)
			fnWords[at + 1] = constraints and constraints[name] or 0
			fnWords[at + 2] = consts and consts[name] and 1 or 0
			at = at + 3
		end
	end
	if predicates then
		for position = 1, predicateCount do
			local predicate = predicates[position] --[[@as { index: integer, type: integer, negated: boolean, asserts: boolean }]]
			fnWords[at] = predicate.index
			fnWords[at + 1] = predicate.type
			fnWords[at + 2] = predicate.negated and 1 or 0
			fnWords[at + 3] = predicate.asserts and 1 or 0
			at = at + 4
		end
	end
	return intern(st, KIND.fn, flags, fnWords, at - 1)
end

--- The permissive callable a bare `function` names.
---@param st lye.types.Store
---@param id integer
---@return integer
local function returnsOf(st, id)
	if store.vecCount(st, 2, id) > 0 then return store.vecAt(st, 2, id, 1) end
	return BUILTIN[KIND.void] --[[@as integer]]
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function valueCount(st, id)
	return store.vecCount(st, 2, id)
end

---@param st lye.types.Store
---@return integer
local function functionType(st)
	local any = BUILTIN[KIND.any] --[[@as integer]]
	return fn(st, { any }, { any }, { isVariadic = true })
end

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isAnyFn(st, id)
	if store.kindOf(st, id) ~= KIND.fn then return false end
	if not store.hasFlag(st, id, FLAG.VARIADIC) then return false end
	if store.vecCount(st, 1, id) ~= 1 then return false end
	if store.kindOf(st, store.vecAt(st, 1, id, 1)) ~= KIND.any then return false end
	if store.vecCount(st, 2, id) ~= 1 then return false end
	return store.kindOf(st, store.vecAt(st, 2, id, 1)) == KIND.any
end

-- Shared by every empty class binding; neither `fieldNames` nor `bindClass` mutates its input.
local EMPTY = {}

---@param st lye.types.Store
---@param id integer
---@param fields table<string, integer>?
---@param parents integer[]?
---@param index { key: string, keyType: integer?, type: integer }?
---@param params string[]?
---@param meta table<string, lye.types.FieldMeta>?
---@param instance integer? the binding workspace's instance, checked in a debug run
---@return integer
local function defineClass(st, id, fields, parents, index, params, meta, instance)
	local decl = store.declOf(st, id)
	if fields == nil then fields = EMPTY end
	local list = next(fields) ~= nil and fieldNames(fields) or EMPTY
	sortNames(list)
	local types = #list > 0 and {} or EMPTY
	for position = 1, #list do types[position] = fields[list[position]] --[[@as integer]] end
	local parentIds = parents or EMPTY
	local paramIds
	if params then
		paramIds = {}
		for position = 1, #params do paramIds[position] = store.nameId(st, params[position]) end
	end
	store.bindClass(st, decl, list, types, parentIds, index, paramIds, meta, instance)
	return id
end

---@param st lye.types.Store
---@param name string
---@param args integer[]
---@param fields table<string, integer>?
---@param parents integer[]?
---@param file string?
---@param params string[]?
---@param interface boolean?
---@return integer
local function classType(st, name, args, fields, parents, file, params, interface)
	if not args then args = EMPTY end
	local decl = store.declare(st, KIND.class, file and store.nameId(st, file) or 0, store.nameId(st, name))
	local wordCount = 2 + #args
	classWords[1] = decl
	classWords[2] = #args
	for index = 1, #args do classWords[index + 2] = args[index] end
	local id = intern(st, KIND.class, interface and FLAG.INTERFACE or 0, classWords, wordCount)
	if fields ~= nil or parents ~= nil or params ~= nil then
		defineClass(st, id, fields or EMPTY, parents or EMPTY, nil, params)
	end
	return id
end

--- The application of a class to arguments, keyed by the class's own declaration. Every
--- `Box<string>` written in any file (and every workspace instance sharing the store) then
--- interns to one row: relation compares declarations, so an application must not mint a fresh
--- declaration from the namespace its text happened to appear in.
---@param st lye.types.Store
---@param base integer the applied class type
---@param args integer[]
---@param fields table<string, integer>?
---@param parents integer[]?
---@param params string[]?
---@param interface boolean?
---@return integer
local function classTypeOf(st, base, args, fields, parents, params, interface)
	if not args then args = EMPTY end
	local decl = store.declOf(st, base)
	local wordCount = 2 + #args
	classWords[1] = decl
	classWords[2] = #args
	for index = 1, #args do classWords[index + 2] = args[index] end
	local id = intern(st, KIND.class, interface and FLAG.INTERFACE or 0, classWords, wordCount)
	if fields ~= nil or parents ~= nil or params ~= nil then
		defineClass(st, id, fields or EMPTY, parents or EMPTY, nil, params)
	end
	return id
end

-- Scratch for `aliasResolve`, kept at module level so a resolution allocates nothing.
local aliasResolveSeen, aliasResolveGeneration = {}, 0

-- An alias row's payload: the declaration, then the number of generic parameters it applies.
-- A plain reference has none; an application continues with the parameter name ids followed by
-- the argument types. The count prefixes both runs, so a row is `<decl, count, names..., args...>`.
local ALIAS_COUNT = 1
local ALIAS_FIRST_NAME = 2

---@param st lye.types.Store
---@param name string
---@param file string?
---@param opaque boolean?
---@return integer
local function alias(st, name, file, opaque)
	local decl = store.declare(st, KIND.alias, file and store.nameId(st, file) or 0, store.nameId(st, name))
	local words = { decl, 0 }
	return intern(st, KIND.alias, opaque and FLAG.OPAQUE or 0, words, 2)
end

---@param st lye.types.Store
---@param id integer
---@param body integer
---@param instance integer? the binding workspace's instance, checked in a debug run
---@return integer
local function defineAlias(st, id, body, instance)
	store.bindBody(st, store.declOf(st, id), body, instance)
	return id
end

--- The number of arguments an alias row applies, 0 for a plain reference.
---@param st lye.types.Store
---@param id integer
---@return integer
local function aliasArgCount(st, id)
	if store.kindOf(st, id) ~= KIND.alias then return 0 end
	return store.wordAt(st, id, ALIAS_COUNT)
end

--- The type of argument `index` of an alias application.
---@param st lye.types.Store
---@param id integer
---@param index integer
---@return integer
local function aliasArgAt(st, id, index)
	local count = store.wordAt(st, id, ALIAS_COUNT)
	return store.wordAt(st, id, ALIAS_FIRST_NAME + count + index - 1)
end

--- The name id of parameter `index` of an alias application.
---@param st lye.types.Store
---@param id integer
---@param index integer
---@return integer
local function aliasNameAt(st, id, index)
	return store.wordAt(st, id, ALIAS_FIRST_NAME + index - 1)
end

---@param st lye.types.Store
---@param base integer the alias declaration's plain row
---@param names string[] the declaration's parameter names, in order
---@param args integer[] the argument types, one per name
---@return integer
local function aliasApply(st, base, names, args)
	local count = #names
	if count == 0 then return base end
	if #args < count then count = #args end
	local words = { store.declOf(st, base), count }
	for index = 1, count do words[ALIAS_FIRST_NAME + index] = store.nameId(st, names[index] --[[@as string]]) end
	for index = 1, count do words[ALIAS_FIRST_NAME + count + index] = args[index] or st:unknownType() end
	return intern(st, KIND.alias, store.flagsOf(st, base) & FLAG.OPAQUE, words,
		ALIAS_FIRST_NAME + count * 2)
end

--- An application of the same alias with different arguments: substitute an application row's
--- arguments without restating its parameter names.
---@param st lye.types.Store
---@param id integer
---@param args integer[]
---@return integer
local function aliasReapply(st, id, args)
	local count = store.wordAt(st, id, ALIAS_COUNT)
	local words = { store.wordAt(st, id, 0), count }
	for index = 1, count do words[ALIAS_FIRST_NAME + index] = store.wordAt(st, id, ALIAS_FIRST_NAME + index - 1) end
	for index = 1, count do
		words[ALIAS_FIRST_NAME + count + index] = args[index] or st:unknownType()
	end
	return intern(st, KIND.alias, store.flagsOf(st, id) & FLAG.OPAQUE, words,
		ALIAS_FIRST_NAME + count * 2)
end

--- How far alias evaluation may go. A tail chain (`Count<N - 1>` as a body) is followed in a loop,
--- so its limit bounds work, not the Lua stack. A body that needs another application's value in
--- the middle of its own (an operand, a tested type) nests a substitution per level, which is
--- what the nesting limit keeps below the stack's depth.
local MAX_ALIAS_STEPS = 1000
local MAX_ALIAS_NESTING = 150
local aliasNesting = 0
-- Whether an evaluation stopped at a limit since the reader last asked.
local depthLimitHit = false

--- Whether an alias evaluation stopped at its depth limit since the last call, and clear it.
---@return boolean
function construct.takeDepthLimit()
	local hit = depthLimitHit
	depthLimitHit = false
	return hit
end

--- The body of an alias reference or application. A plain reference is the declaration's body.
--- An application substitutes its arguments into that body, by the parameter names the row keeps,
--- and memoizes the answer for that (alias, arguments) pair.
---@param st lye.types.Store
---@param id integer
---@return integer?
local function aliasBody(st, id)
	if store.kindOf(st, id) ~= KIND.alias then return nil end
	local body = store.declBodyOf(st, store.declOf(st, id))
	if body == 0 then return nil end
	local count = store.wordAt(st, id, ALIAS_COUNT)
	if count == 0 then return body end
	local cache = st.aliasCache
	local cached = cache[id]
	if cached ~= nil then return cached end
	-- A body that asks for this same application is the fixpoint's start: the pair it re-enters
	-- is the one being worked out, so that one edge is unknown and the rest of the cycle stands.
	local active = st.aliasActive
	if active[id] then return st:unknownType() end
	if aliasNesting >= MAX_ALIAS_NESTING then
		depthLimitHit = true
		return st:unknownType()
	end
	aliasNesting = aliasNesting + 1
	active[id] = true
	local bindings = {}
	for index = 1, count do
		local name = store.nameTextOf(st, store.wordAt(st, id, ALIAS_FIRST_NAME + index - 1))
		local arg = store.wordAt(st, id, ALIAS_FIRST_NAME + count + index - 1)
		if name and arg ~= 0 then bindings[name] = arg end
	end
	local result = store.Methods.substitute(st, body, bindings)
	aliasNesting = aliasNesting - 1
	active[id] = nil
	cache[id] = result
	return result
end

--- Follow an application to the type it names. A reference whose body is not bound yet stays as
--- the application row: the caller has asked before the declaration answered.
---@param st lye.types.Store
---@param id integer
---@return integer
local function aliasResolve(st, id)
	aliasResolveGeneration = aliasResolveGeneration + 1
	if aliasResolveGeneration > 100000 then
		aliasResolveSeen, aliasResolveGeneration = {}, 1
	end
	local generation = aliasResolveGeneration
	local depth = 0
	while depth < MAX_ALIAS_STEPS do
		if store.kindOf(st, id) ~= KIND.alias then return id end
		if store.wordAt(st, id, ALIAS_COUNT) == 0 then return id end
		if aliasResolveSeen[id] == generation then return st:unknownType() end
		aliasResolveSeen[id] = generation
		local body = aliasBody(st, id)
		if body == nil then return id end
		if body == id then return st:unknownType() end
		id = body
		depth = depth + 1
	end
	depthLimitHit = true
	return st:unknownType()
end

--- The concrete value an application names, following the chain until a non-alias row. A body
--- that is not bound yet stays as the application: the caller keeps it deferred.
---@param st lye.types.Store
---@param id integer
---@return integer
local function resolveValue(st, id)
	local depth = 0
	while depth < MAX_ALIAS_STEPS and store.kindOf(st, id) == KIND.alias
		and store.wordAt(st, id, ALIAS_COUNT) > 0 do
		local body = aliasBody(st, id)
		if body == nil or body == id then break end
		id = body
		depth = depth + 1
	end
	return id
end

--- A type variable. A pack variable (`---@generic A...`) carries the VARIADIC flag: it stands
--- for a list of types where a vararg or a spread return names it.
---@param st lye.types.Store
---@param name string
---@param constraint integer?
---@param pack boolean?
---@return integer
local function genericParam(st, name, constraint, pack)
	local words = { constraint or 0, store.nameId(st, name) }
	return intern(st, KIND.generic, pack and FLAG.VARIADIC or 0, words, 2, st.isLocal)
end

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isPackVariable(st, id)
	return store.kindOf(st, id) == KIND.generic and store.hasFlag(st, id, FLAG.VARIADIC)
end

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isPack(st, id)
	return store.kindOf(st, id) == KIND.fn and store.hasFlag(st, id, FLAG.PACK)
end

--- A bound type pack: the types a pack variable stands for, in order, held as the values of an
--- fn row flagged PACK. `open` repeats the last type without end. A pack that is exactly another
--- pack variable's types is that variable, so a pack forwarded through a generic stays one row.
---@param st lye.types.Store
---@param members integer[]
---@param count integer
---@param open boolean
---@return integer
local function pack(st, members, count, open)
	local first = members[1]
	if open and count == 1 and first ~= nil and isPackVariable(st, first) then return first end
	if #members ~= count then
		local exact = {}
		for index = 1, count do exact[index] = members[index] end
		members = exact
	end
	return fn(st, EMPTY, members, { isSpread = open, extraFlags = FLAG.PACK })
end

---@param st lye.types.Store
---@param name string
---@return integer
local function infer(st, name)
	local words = { store.nameId(st, name) }
	return intern(st, KIND.infer, 0, words, 1)
end

---@param st lye.types.Store
---@param name string
---@return integer
local function extern(st, name)
	local words = { store.nameId(st, name) }
	return intern(st, KIND.extern, 0, words, 1)
end

---@param st lye.types.Store
---@param parts (string|integer)[]
---@return integer
local function template(st, parts)
	local texts, isLiteral = {}, true
	local words = { #parts }
	for index = 1, #parts do
		local part = parts[index]
		if type(part) == "number" then
			part = resolveValue(st, part)
			local partKind = store.kindOf(st, part)
			if partKind == KIND.stringLiteral or partKind == KIND.numberLiteral then
				local text = store.textOf(st, part) or ""
				texts[index] = text
				words[index + 1] = 2 ^ 31 + store.nameId(st, text)
			else
				isLiteral = false
				words[index + 1] = part
			end
		else
			texts[index] = part
			words[index + 1] = 2 ^ 31 + store.nameId(st, part)
		end
	end
	if isLiteral then return st:stringLiteral(table.concat(texts)) end
	return intern(st, KIND.template, 0, words, #parts + 1)
end

-- Methods of the store. The module-level facades in `lye-types` call these with the store as the
-- first argument.
Methods.primitive = base
Methods.numberType = numberType
Methods.integerType = integerType
Methods.stringType = stringType
Methods.booleanType = booleanType
Methods.nilType = nilType
Methods.anyType = anyType
Methods.unknownType = unknownType
Methods.neverType = neverType
Methods.errorType = errorType
Methods.voidType = voidType
Methods.tableType = tableType
Methods.threadType = threadType
Methods.userdataType = userdataType
Methods.lightuserdataType = lightuserdataType
Methods.cdataType = cdataType
Methods.boolType = boolType
Methods.mutableUnknown = mutableUnknown
Methods.implicitAny = implicitAny
Methods.cappedError = cappedError
Methods.object = object
Methods.objectOf = objectOf
--- A copy of a signature with one extra flag, keeping its parameters, returns, generics,
--- constraints, predicates and overloads (each overload is flagged as well). A method's
--- callable-ness must be visible on the alternative the call chooses, not only on the parent.
---@param st lye.types.Store
---@param id integer
---@param extra integer
---@return integer
local function withFlag(st, id, extra)
	if id == nil or id == 0 or store.kindOf(st, id) ~= KIND.fn then return id or 0 end
	if store.hasFlag(st, id, extra) then return id end
	local params, returns, overloads = {}, {}, nil
	local paramCount = store.vecCount(st, 1, id)
	for index = 1, paramCount do params[index] = store.vecAt(st, 1, id, index) end
	local returnCount = store.vecCount(st, 2, id)
	for index = 1, returnCount do returns[index] = store.vecAt(st, 2, id, index) end
	local overloadCount = store.vecCount(st, 3, id)
	if overloadCount > 0 then
		overloads = {}
		for index = 1, overloadCount do
			overloads[index] = withFlag(st, store.vecAt(st, 3, id, index), extra)
		end
	end
	local variadic = store.hasFlag(st, id, FLAG.VARIADIC)
	local genericNames, genericOrder
	local genericNameIds = store.genericNamesOf(st, id)
	if genericNameIds then
		genericNames, genericOrder = {}, {}
		for index = 1, #genericNameIds do
			local name = store.nameTextOf(st, genericNameIds[index])
			genericNames[name] = true
			genericOrder[index] = name
		end
	end
	return fn(st, params, returnCount > 0 and returns or nil, {
		isVariadic = variadic,
		isSpread = store.hasFlag(st, id, FLAG.SPREAD),
		method = store.hasFlag(st, id, FLAG.METHOD),
		receiver = store.hasFlag(st, id, FLAG.RECEIVER),
		implicitSelf = store.hasFlag(st, id, FLAG.IMPLICIT_SELF),
		noescape = store.hasFlag(st, id, FLAG.NOESCAPE),
		async = store.hasFlag(st, id, FLAG.ASYNC),
		deprecated = store.hasFlag(st, id, FLAG.DEPRECATED),
		nodiscard = store.hasFlag(st, id, FLAG.NODISCARD),
		variadic = variadic and store.wordAt(st, id, 3) or nil,
		generics = genericNames,
		genericOrder = genericOrder,
		constraints = store.constraintsOf(st, id),
		consts = store.constsOf(st, id),
		predicates = store.predicatesOf(st, id),
		overloads = overloads,
		extraFlags = extra + (store.hasFlag(st, id, FLAG.NEVER_CANDIDATE) and FLAG.NEVER_CANDIDATE or 0),
	})
end

--- Mark every callable member of `id` as one the callee invokes before returning. A parameter
--- annotation names the whole parameter, which may be an optional callable (`fun()|nil`), so the
--- flag goes on the callable members rather than on the union.
---@param st lye.types.Store
---@param id integer
---@return integer
local function noescape(st, id)
	if id == 0 then return 0 end
	local typeKind = store.kindOf(st, id)
	if typeKind == KIND.fn then return withFlag(st, id, FLAG.NOESCAPE) end
	if typeKind == KIND.union or typeKind == KIND.intersection then
		local count = store.vecCount(st, 1, id)
		local members = {}
		local changed = false
		for index = 1, count do
			local member = store.vecAt(st, 1, id, index)
			local marked = noescape(st, member)
			members[index] = marked
			if marked ~= member then changed = true end
		end
		if not changed then return id end
		return typeKind == KIND.union and st:union(members, count) or st:intersection(members, count)
	end
	return id
end

Methods.fn = fn
Methods.withFlag = withFlag
Methods.noescape = noescape
Methods.functionType = functionType
Methods.returnsOf = returnsOf
Methods.valueCount = valueCount
---@param st lye.types.Store
---@param id integer
---@param index integer
---@return integer
local function valueAt(st, id, index)
	return store.vecAt(st, 2, id, index)
end
Methods.valueAt = valueAt
Methods.isAnyFn = isAnyFn
Methods.classType = classType
Methods.classTypeOf = classTypeOf
Methods.defineClass = defineClass
Methods.alias = alias
Methods.defineAlias = defineAlias
Methods.aliasBody = aliasBody
Methods.aliasApply = aliasApply
Methods.aliasReapply = aliasReapply
Methods.aliasArgCount = aliasArgCount
Methods.aliasArgAt = aliasArgAt
Methods.aliasNameAt = aliasNameAt
Methods.aliasResolve = aliasResolve
Methods.resolveValue = resolveValue
Methods.genericParam = genericParam
Methods.isPackVariable = isPackVariable
Methods.isPack = isPack
Methods.pack = pack
Methods.infer = infer
Methods.extern = extern
Methods.template = template

local function installSingletons()
	local global = store.global
	local ids = {
		looseTableId = BUILTIN[KIND.table] --[[@as integer]],
		tableId = BUILTIN[KIND.table] --[[@as integer]],
		nilId = BUILTIN[KIND["nil"]] --[[@as integer]],
		voidId = BUILTIN[KIND.void] --[[@as integer]],
		anyId = BUILTIN[KIND.any] --[[@as integer]],
		unknownId = BUILTIN[KIND.unknown] --[[@as integer]],
		numberId = BUILTIN[KIND.number] --[[@as integer]],
		stringId = BUILTIN[KIND.string] --[[@as integer]],
		booleanId = BUILTIN[KIND.boolean] --[[@as integer]],
		functionId = functionType(global),
		mutableUnknownId = mutableUnknown(global),
	}
	store.setSingletons(global, ids)
	store.pinSingletons()
end

construct.installSingletons = installSingletons

return construct
