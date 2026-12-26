--[[
	The comparison's rules, at a depth.

	`compare` is the one function every assignability answer goes through. `fits` (in
	`lye-types.relation`) owns the cache key, the depth cap and the in-progress set, and installs
	itself here so a rule that has to descend calls the same recursive entry point.
]]

local bit = require("bit")
local kind = require("lye-types.kind")
local store = require("lye-types.store")
local template = require("lye-types.template")
local Methods = store.Methods
local access = require("lye-types.access")

local KIND = kind.KIND
local FLAG = kind.FLAG
local SIMPLE = kind.SIMPLE

local kindOf = store.kindOf
local flagsOf = store.flagsOf
local hasFlag = store.hasFlag
local vecAt = store.vecAt
local vecCount = store.vecCount
local fieldFind = store.fieldFind
local fieldCount = store.fieldCount
local fieldNameAt = store.fieldNameAt
local fieldTypeAt = store.fieldTypeAt
local indexOf = store.indexOf
local classDef = store.classDef
local declOf = store.declOf
local textOf = store.textOf
local valueOf = store.valueOf
local aOf = store.aOf
local bOf = store.bOf
local cOf = store.cOf
local dOf = store.dOf

local compareModule = {}

--- Set by `lye-types.relation` once the recursive entry point exists.
local fits

---@param entry fun(st: lye.types.Store, source: integer, target: integer, depth: integer, seen: table<number, boolean|integer>): boolean
---@return nil
function compareModule.install(entry)
	fits = entry
end

--- One shared name set per generic name, so the constraint rule does not build a table for
--- every comparison it makes.
local mentionSets = {}

---@param name string
---@return table<string, boolean>
local function mentionSet(name)
	local set = mentionSets[name]
	if not set then
		set = { [name] = true }
		mentionSets[name] = set
	end
	return set
end

local C_NUMBER = {
	["ffi.cnum"] = true, ["ffi.cnum*"] = true,
	["ffi.char"] = true, ["ffi.short"] = true, ["ffi.int"] = true, ["ffi.long"] = true,
	["ffi.longlong"] = true, ["ffi.unsigned"] = true, ["ffi.ulong"] = true, ["ffi.ulonglong"] = true,
	["ffi.int8_t"] = true, ["ffi.int16_t"] = true, ["ffi.int32_t"] = true, ["ffi.int64_t"] = true,
	["ffi.uint8_t"] = true, ["ffi.uint16_t"] = true, ["ffi.uint32_t"] = true, ["ffi.uint64_t"] = true,
	["ffi.size_t"] = true, ["ffi.ssize_t"] = true, ["ffi.ptrdiff_t"] = true, ["ffi.intptr_t"] = true,
	["ffi.uintptr_t"] = true, ["ffi.float"] = true, ["ffi.double"] = true, ["ffi.wchar_t"] = true,
}

local C_DATA = {
	["ffi.cdata*"] = true, ["ffi.ptr"] = true, ["ffi.array"] = true, ["ffi.cb*"] = true,
	["ffi.cnum"] = true, ["ffi.cnum*"] = true,
}

--- The C pointees a Lua string's bytes stand for: the engine converts a string to a `const
--- char *` and the other const pointers to an 8-bit type. The kernel has no const bit, so a
--- pointer to any 8-bit scalar is read as that parameter, the way the definitions' `string|`
--- union read it before.
local BYTE_POINTEE = {
	["char"] = true, ["signed char"] = true, ["unsigned char"] = true,
	int8_t = true, uint8_t = true, cchar = true,
	["ffi.char"] = true, ["ffi.int8_t"] = true, ["ffi.uint8_t"] = true, ["ffi.cchar"] = true,
	["ffi.byte"] = true,
}

local VOID_POINTEE = {
	void = true, cdata = true, ["ffi.cdata"] = true, ["ffi.cdata*"] = true,
}

---@param text string?
---@return boolean
local function hasConst(text)
	if text == nil or not text:find("const", 1, true) then return false end
	return text:find("%f[%w_]const%f[^%w_]") ~= nil
end

--- A C type name without its `const` qualifiers and whitespace: `const char *` and `char*` name
--- the same runtime pointer.
---@param text string
---@return string
local function unqualified(text)
	local stripped = text:gsub("%f[%w_]const%f[^%w_]%s*", "")
	return (stripped:gsub("%s+", ""))
end

--- Whether two class names are one C type, differing only in a `const` qualifier.
---@param st lye.types.Store
---@param left integer
---@param right integer
---@return boolean
local function sameIgnoringConst(st, left, right)
	local leftName, rightName = textOf(st, left), textOf(st, right)
	if not leftName or not rightName then return false end
	if not (hasConst(leftName) or hasConst(rightName)) then return false end
	return unqualified(leftName) == unqualified(rightName)
end

--- Whether a written pointer spelling takes a Lua string: a pointer to an 8-bit scalar, or a
--- `const` pointer to anything.
---@param written string
---@return boolean
local function stringFitsPointerName(written)
	local base = written:match("^(.-)%*%s*$")
	if not base then return false end
	local bare = unqualified(base)
	if BYTE_POINTEE[bare] then return true end
	if VOID_POINTEE[bare] then return hasConst(written) end
	return false
end

--- Whether a pointer's pointee type takes a Lua string.
---@param st lye.types.Store
---@param pointee integer
---@return boolean
local function stringFitsPointee(st, pointee)
	local name = textOf(st, pointee)
	if not name then return false end
	local bare = unqualified(name)
	if BYTE_POINTEE[bare] then return true end
	return VOID_POINTEE[bare] == true and hasConst(name)
end

---@param st lye.types.Store
---@param id integer
---@param depth integer
---@return boolean
local function isCNumber(st, id, depth)
	if depth > 16 or kindOf(st, id) ~= KIND.class then return false end
	if C_NUMBER[textOf(st, id)] then return true end
	local def = classDef(st, id)
	if not def then return false end
	for index = 1, #def.parentIds do
		if isCNumber(st, def.parentIds[index], depth + 1) then return true end
	end
	return false
end

---@param st lye.types.Store
---@param id integer
---@param depth integer?
---@return boolean
local function isCData(st, id, depth)
	for _ = 1, 16 do
		if kindOf(st, id) ~= KIND.alias then break end
		local body = st:aliasBody(id)
		if not body or body == 0 or body == id then break end
		id = body
	end
	if kindOf(st, id) == KIND.array then return true end
	if kindOf(st, id) ~= KIND.class then return false end
	if C_DATA[textOf(st, id)] then return true end
	if (depth or 0) > 16 then return false end
	local def = classDef(st, id)
	if not def then return false end
	for index = 1, #def.parentIds do
		local parent = def.parentIds[index]
		-- A class definition can hold a hole where a parent was not resolved; 0 is not a type.
		if parent ~= 0 and kindOf(st, parent) == KIND.class then
			if C_DATA[textOf(st, parent)] or isCData(st, parent, (depth or 0) + 1) then return true end
		end
	end
	return false
end

---@param st lye.types.Store
---@param id integer
---@param depth integer
---@param seen table<integer, boolean>?
---@return boolean
local function tableClassAt(st, id, depth, seen)
	if id == 0 or depth > 16 then return false end
	local kind = kindOf(st, id)
	if kind == KIND.alias then
		local body = st:aliasBody(id)
		if body == nil or body == 0 or body == id then return false end
		return tableClassAt(st, body, depth + 1, seen)
	end
	if kind == KIND.table or kind == KIND.object or kind == KIND.array then return true end
	if kind ~= KIND.class then return false end
	if seen and seen[id] then return true end
	if seen then seen[id] = true end
	if isCData(st, id) then return false end
	local name = textOf(st, id)
	if name == "userdata" or name == "lightuserdata" or name == "string" or name == "function" then
		return false
	end
	local def = classDef(st, id)
	if def == nil then return not (name ~= nil and name:sub(-1) == "*") end
	if name ~= nil and name:sub(-1) == "*" and #def.parentIds == 0 then return false end
	if #def.parentIds == 0 then return true end
	if seen == nil then seen = {} end
	seen[id] = true
	for index = 1, #def.parentIds do
		local parent = def.parentIds[index]
		if parent ~= 0 and not tableClassAt(st, parent, depth + 1, seen) then return false end
	end
	return true
end

--- Whether a class value is backed by a Lua table rather than userdata, a string, a function or C
--- data. Class instances are tables at run time; their array part is read by the list relations
--- only when they belong to this family.
---@param st lye.types.Store
---@param id integer
---@return boolean
function compareModule.isTableClass(st, id)
	return tableClassAt(st, id, 0, nil)
end

---@param st lye.types.Store
---@param id integer
---@param depth integer
---@param seen table<integer, boolean>?
---@return integer
local function classArrayAt(st, id, depth, seen)
	if id == 0 or depth > 16 then return 0 end
	local kind = kindOf(st, id)
	if kind == KIND.alias then
		local body = st:aliasBody(id)
		if body == nil or body == 0 or body == id then return 0 end
		return classArrayAt(st, body, depth + 1, seen)
	end
	if kind == KIND.array then return id end
	if kind ~= KIND.class or (seen ~= nil and seen[id]) then return 0 end
	local def = classDef(st, id)
	if def ~= nil and #def.parentIds > 0 then
		if seen == nil then seen = {} end
		seen[id] = true
		for index = 1, #def.parentIds do
			local found = classArrayAt(st, def.parentIds[index], depth + 1, seen)
			if found ~= 0 then return found end
		end
	end
	return 0
end

--- The array type a class explicitly extends (`---@class Bag: number[]`), or 0.
---@param st lye.types.Store
---@param id integer
---@return integer
function compareModule.classArrayAncestor(st, id)
	return classArrayAt(st, id, 0, nil)
end

--- The array element type a numeric index-signature map class promises as a list: its values
--- plus nil, because a sparse map has no guarantee every integer key is present.
---@param st lye.types.Store
---@param id integer
---@return integer
function compareModule.classMapElement(st, id)
	local index = indexOf(st, id)
	if index == nil then return 0 end
	local keyType = access.indexKeyTypeOf(st, id, index)
	if keyType == nil or keyType == 0 then
		if index.key ~= "integer" and index.key ~= "number" then return 0 end
	else
		local keyKind = kindOf(st, keyType)
		if keyKind ~= KIND.integer and keyKind ~= KIND.number then return 0 end
	end
	local element = index.type
	if element == nil or element == 0 then return 0 end
	return st:union2(element, st.nilId or st:nilType())
end

---@param st lye.types.Store
---@param id integer
---@return integer?
local function pointerTarget(st, id)
	if kindOf(st, id) == KIND.class and textOf(st, id) == "ffi.ptr" then
		return vecAt(st, 1, id, 1)
	end
	return nil
end

--- The type an alias stands for, so a pointee written through an alias names the same C type.
---@param st lye.types.Store
---@param id integer
---@param depth integer
---@return integer
local unalias = access.unalias

--- C pointer assignment: the pointees must be the same type, one may be `void *` (unknown), and a
--- derived class may stand for its base (`char *` for `ffi.ptr<ffi.byte>`, a pointer to a struct
--- for a pointer to the struct it extends). C-number conversion does not apply: `int *` and
--- `double *` are different pointer types even though the scalars convert.
---@param st lye.types.Store
---@param source integer
---@param target integer
---@param depth integer
---@return boolean
local function pointeeFits(st, source, target, depth)
	source = unalias(st, source, 0)
	target = unalias(st, target, 0)
	if source == target then return true end
	local sourceKind, targetKind = kindOf(st, source), kindOf(st, target)
	if targetKind == KIND.unknown or targetKind == KIND.void
		or sourceKind == KIND.unknown or sourceKind == KIND.void then
		return true
	end
	if depth > 32 then return false end
	-- C number and container classes share kernels (`ffi.cnum`, `ffi.ptr`) that are not a common
	-- base a cast may rely on: `int *` and `double *` stay different pointer types.
	local sourceName, targetName = textOf(st, source), textOf(st, target)
	-- A bare Lua number has no C width of its own: the cdef notation erases every narrower
	-- numeric typedef to `number`, so a pointer to one of those typedefs fits an array whose
	-- element is that bare number. Named C numeric types remain distinct.
	if (sourceKind == KIND.number or sourceKind == KIND.integer
			or sourceKind == KIND.numberLiteral)
		and targetKind == KIND.class and targetName ~= nil and C_NUMBER[targetName]
		and targetName ~= "ffi.char" and targetName ~= "ffi.int8_t"
		and targetName ~= "ffi.uint8_t" then
		return true
	end
	-- `ffi.byte` is the family every byte-sized scalar extends, so its pointers are the one C
	-- pointer target a C number may reach: `uint8_t *` and `char *` are both byte pointers.
	if targetName ~= "ffi.byte" and ((sourceName ~= nil and (C_NUMBER[sourceName] or C_DATA[sourceName]))
		or (targetName ~= nil and (C_NUMBER[targetName] or C_DATA[targetName]))) then
		return false
	end
	-- A cdef struct name is an extern name, not always a class row: both sides may be either.
	if (sourceKind ~= KIND.class and sourceKind ~= KIND.extern)
		or (targetKind ~= KIND.class and targetKind ~= KIND.extern) then
		return false
	end
	-- A pointer to a derived struct fits a pointer to its base, never the other way: a base
	-- pointer is not a pointer to the derived layout.
	local targetText = textOf(st, target)
	local pending = { source }	local pending = { source }
	local visited = 0
	while #pending > 0 and visited < 64 do
		local nextPending = {}
		for index = 1, #pending do
			local id = pending[index]
			visited = visited + 1
			local name = textOf(st, id)
			if name ~= nil and name == targetText then return true end
			local def = classDef(st, id)
			if def ~= nil then
				for parent = 1, #def.parentIds do
					nextPending[#nextPending + 1] = def.parentIds[parent]
				end
			end
		end
		pending = nextPending
	end
	return false
end

---@param st lye.types.Store
---@param id integer
---@param depth integer?
---@return boolean
local function isCObject(st, id, depth)
	if kindOf(st, id) ~= KIND.class then return false end
	local name = textOf(st, id)
	if name == "ffi.cdata*" or name == "ffi.ptr" or name == "ffi.array"
		or name == "ffi.cb*" or name == "ffi.cnum" or name == "ffi.cnum*" then
		return false
	end
	if (depth or 0) > 16 then return false end
	local def = classDef(st, id)
	if not def then return false end
	for index = 1, #def.parentIds do
		local parent = def.parentIds[index]
		if kindOf(st, parent) == KIND.class then
			if textOf(st, parent) == "ffi.cdata*" or isCObject(st, parent, (depth or 0) + 1) then
				return true
			end
		end
	end
	return false
end

---@param st lye.types.Store
---@param have integer
---@param wanted integer
---@param owner integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@param bivariant boolean?
---@return boolean
local function methodFits(st, have, wanted, owner, depth, seen, bivariant)
	if kindOf(st, have) == KIND.union then
		-- An optional method is a union of the function and nil. Any function member that fits
		-- is the method; the nil arm only says the field may be absent.
		for index = 1, vecCount(st, 1, have) do
			local member = vecAt(st, 1, have, index)
			if kindOf(st, member) == KIND.fn
				and methodFits(st, member, wanted, owner, depth + 1, seen, bivariant) then
				return true
			end
		end
		return false
	end
	if kindOf(st, have) ~= KIND.fn then return false end
	if kindOf(st, wanted) == KIND.union then
		for index = 1, vecCount(st, 1, wanted) do
			local member = vecAt(st, 1, wanted, index)
			if kindOf(st, member) == KIND.fn and methodFits(st, have, member, owner, depth + 1, seen, bivariant) then
				return true
			end
		end
		return false
	end
	if kindOf(st, wanted) ~= KIND.fn then return false end
	local haveCount, wantCount = vecCount(st, 1, have), vecCount(st, 1, wanted)
	local firstParam
	local haveOffset
	if wantCount == haveCount + 1 then
		-- The class stores a method without its receiver; the interface writes one.
		firstParam, haveOffset = 2, 1
		local receiver = vecAt(st, 1, wanted, 1)
		if not fits(st, receiver, owner, depth + 1, seen)
			and not (bivariant and fits(st, owner, receiver, depth + 1, seen)) then
			return false
		end
	elseif wantCount == haveCount and haveCount > 0 then
		-- Both sides write the receiver, as a `---@field draw fun(self: …)` does. The receiver
		-- is read bivariantly, as TypeScript reads a method's receiver.
		firstParam, haveOffset = 2, 0
		if not bivariant then
			local receiver = vecAt(st, 1, wanted, 1)
			local haveReceiver = vecAt(st, 1, have, 1)
			if not fits(st, receiver, haveReceiver, depth + 1, seen) then return false end
		end
	else
		return false
	end
	for index = firstParam, haveCount + haveOffset do
		local wantedParam = vecAt(st, 1, wanted, index)
		local haveParam = vecAt(st, 1, have, index - haveOffset)
		if kindOf(st, wantedParam) == KIND.unknown and kindOf(st, haveParam) ~= KIND.unknown
			and kindOf(st, haveParam) ~= KIND.any then
			return false
		end
		if not fits(st, wantedParam, haveParam, depth + 1, seen) then return false end
	end
	local wantedReturns = vecCount(st, 2, wanted) > 0 and vecAt(st, 2, wanted, 1) or st:voidType()
	if kindOf(st, wantedReturns) == KIND.void then return true end
	local haveReturns = vecCount(st, 2, have) > 0 and vecAt(st, 2, have, 1) or st:voidType()
	return fits(st, haveReturns, wantedReturns, depth + 1, seen)
end

---@param st lye.types.Store
---@param constraint integer
---@param actual integer
---@return string[]
local function missingRequiredFields(st, constraint, actual)
	local missing = {}
	if kindOf(st, constraint) ~= KIND.class or kindOf(st, actual) ~= KIND.object then return missing end
	if actual == st.looseTableId then return missing end
	if isCObject(st, constraint) then return missing end
	local count = fieldCount(st, constraint)
	for index = 1, count do
		local name = fieldNameAt(st, constraint, index)
		local wanted = fieldTypeAt(st, constraint, index)
		if fieldFind(st, actual, name) == nil
			and not fieldLearnedOptional(st, constraint, name)
			and not st:isAssignable(st.nilId or st:nilType(), wanted) then
			missing[#missing + 1] = name
		end
	end
	table.sort(missing)
	return missing
end

--- The fields a shape carries have to fit an index signature a class declares, and a class's
--- own index signature has to fit too: `{ [string]: V }` is a promise about every field.
---@param st lye.types.Store
---@param source integer
---@param index lye.types.IndexSignature
---@param keyType integer?
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function fieldsFitIndex(st, source, index, keyType, depth, seen)
	local keyKind = keyType and kindOf(st, keyType) or nil
	local numeric = keyKind == KIND.integer or keyKind == KIND.number
	local textual = keyKind == KIND.string or keyKind == KIND.any
	local count = fieldCount(st, source)
	if numeric then
		for position = 1, count do
			local name = fieldNameAt(st, source, position)
			if name:match("^%d+$")
				and not fits(st, fieldTypeAt(st, source, position), index.type, depth + 1, seen) then
				return false
			end
		end
	elseif textual then
		for position = 1, count do
			if not fits(st, fieldTypeAt(st, source, position), index.type, depth + 1, seen) then
				return false
			end
		end
	end
	local sourceIndex = indexOf(st, source)
	if sourceIndex then
		local haveKey = access.indexKeyTypeOf(st, source, sourceIndex)
		if haveKey and keyType and not fits(st, haveKey, keyType, depth + 1, seen) then return false end
		if not fits(st, sourceIndex.type, index.type, depth + 1, seen) then return false end
	end
	return true
end

--- A field a class carries, through its parents. Structural class fitting reads the value's
--- fields the way a shape does, but keeps same-spelled classes nominal.
---@param st lye.types.Store
---@param id integer
---@param name string
---@param depth integer
---@return integer?
local function classFieldOf(st, id, name, depth)
	if depth > 16 then return nil end
	local found = fieldFind(st, id, name)
	if found then return found end
	local def = classDef(st, id)
	if not def then return nil end
	for index = 1, #def.parentIds do
		local inherited = classFieldOf(st, def.parentIds[index], name, depth + 1)
		if inherited then return inherited end
	end
	return nil
end

--- Whether a class carries an ancestor written with the given name. A same-spelled ancestor from
--- another declaration stays nominal: a child does not fit another file's parent of that name.
---@param st lye.types.Store
---@param id integer
---@param name string
---@param depth integer
---@return boolean
local function hasNamedAncestor(st, id, name, depth)
	if depth > 16 then return false end
	local def = classDef(st, id)
	if not def then return false end
	for index = 1, #def.parentIds do
		local parent = def.parentIds[index]
		if kindOf(st, parent) == KIND.class then
			if textOf(st, parent) == name or hasNamedAncestor(st, parent, name, depth + 1) then
				return true
			end
		end
	end
	return false
end

--- Whether a class value carries every field a differently named target class requires. The
--- receiver of a method is read bivariantly, as TypeScript reads one.
---@param st lye.types.Store
---@param source integer
---@param target integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
--- A field the class learns from a write is optional for fitting a value: only `---@field`
--- makes it required (decision 7).
---@param st lye.types.Store
---@param id integer
---@param name string
---@return boolean
local function fieldLearnedOptional(st, id, name)
	local meta = st:fieldMetaOf(id, name)
	return meta ~= nil and meta.optional == true
end

--- A bare generic class target has no arguments to substitute; its unbound parameters describe
--- no particular member type, so they read as unknown for a shape that fits it.
---@param st lye.types.Store
---@param target integer
---@return table<string, integer>?
local function bareTargetBindings(st, target)
	if vecCount(st, 1, target) ~= 0 then return nil end
	local params = store.declParamsOf(st, declOf(st, target))
	if not params or #params == 0 then return nil end
	---@type table<string, integer>
	local bindings = {}
	for index = 1, #params do
		local name = store.nameTextOf(st, params[index])
		if name then bindings[name] = st:unknownType() end
	end
	if next(bindings) == nil then return nil end
	return bindings
end

---@param st lye.types.Store
---@param target integer
---@param index integer
---@param bindings table<string, integer>?
---@return integer
local function classTargetFieldType(st, target, index, bindings)
	local def = classDef(st, target)
	if not def then return 0 end
	local wanted = store.defTypeAt(def, index)
	if bindings and Methods.substitute then wanted = Methods.substitute(st, wanted, bindings) end
	return wanted
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function classFieldsFit(st, source, target, depth, seen)
	-- The depth cap refuses, not accepts: a chain deeper than the assignability cap is not
	-- proven to fit, and answering true at a shallower cap would silently approve the
	-- mismatched leaf at its end (1.5a).
	if depth > 64 then return false end
	local def = classDef(st, target)
	if not def then return true end
	local bareBindings = bareTargetBindings(st, target)
	for index = 1, #def.names do
		local wanted = classTargetFieldType(st, target, index, bareBindings)
		local have = classFieldOf(st, source, def.names[index], 0)
		if have then
			if not fits(st, have, wanted, depth + 1, seen)
				and not methodFits(st, have, wanted, source, depth + 1, seen, true) then
				return false
			end
		elseif not isCObject(st, target)
			and not fieldLearnedOptional(st, target, def.names[index])
			and not fits(st, st.nilId or st:nilType(), wanted, depth + 1, seen) then
			return false
		end
	end
	local index = indexOf(st, target)
	if index then
		local keyType = access.indexKeyTypeOf(st, target, index)
		if not fieldsFitIndex(st, source, index, keyType, depth, seen) then return false end
	end
	for index = 1, #def.parentIds do
		if not classFieldsFit(st, source, def.parentIds[index], depth + 1, seen) then return false end
	end
	return true
end

--- A constructor's field written as a union of literals is one of those literals on each path.
--- Try each member in the field and require every resulting shape to fit the target union.
---@param st lye.types.Store
---@param source integer
---@param target integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function distributesOverUnion(st, source, target, depth, seen)
	if not access.isInferredShape(st, source) then return false end
	local count = fieldCount(st, source)
	for index = 1, count do
		local field = fieldTypeAt(st, source, index)
		if kindOf(st, field) == KIND.union then
			local name = fieldNameAt(st, source, index)
			local fields = {}
			for copy = 1, count do fields[fieldNameAt(st, source, copy)] = fieldTypeAt(st, source, copy) end
			for member = 1, vecCount(st, 1, field) do
				fields[name] = vecAt(st, 1, field, member)
				local split = st:object(fields, indexOf(st, source), FLAG.INFERRED)
				if not fits(st, split, target, depth + 1, seen) then return false end
			end
			return true
		end
	end
	return false
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param sourceKind integer
---@param targetKind integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function fitsUnion(st, source, target, sourceKind, targetKind, depth, seen)
	for index = 1, vecCount(st, 1, target) do
		if fits(st, source, vecAt(st, 1, target, index), depth + 1, seen) then return true end
	end
	return distributesOverUnion(st, source, target, depth, seen)
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param sourceKind integer
---@param targetKind integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function fitsTable(st, source, target, sourceKind, targetKind, depth, seen)
	return sourceKind == KIND.table or sourceKind == KIND.object or sourceKind == KIND.class
		or sourceKind == KIND.array
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param sourceKind integer
---@param targetKind integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function fitsExtern(st, source, target, sourceKind, targetKind, depth, seen)
	local written = textOf(st, target)
	if sourceKind == KIND.extern and textOf(st, source) == written then return true end
	if sourceKind == KIND.extern and sameIgnoringConst(st, source, target) then return true end
	if sourceKind == KIND.class and textOf(st, source) == "ffi.ptr" and written then
		local base = written:match("^(.-)%*%s*$")
		local held = vecAt(st, 1, source, 1)
		if base and held then
			local heldName = textOf(st, held)
			if heldName and unqualified(heldName) == unqualified(base) then return true end
			local wantedTail = unqualified(base):match("([%w_]+)$")
			local heldTail = heldName and unqualified(heldName):match("([%w_]+)$")
			if wantedTail and heldTail and wantedTail == heldTail then return true end
		end
	end
	if sourceKind == KIND.class then
		if st:display(source) == written then return true end
		local def = classDef(st, source)
		if def then
			for index = 1, #def.parentIds do
				if fits(st, def.parentIds[index], target, depth + 1, seen) then return true end
			end
		end
	end
	if sourceKind == KIND.alias and textOf(st, source) == written then return true end
	return false
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param sourceKind integer
---@param targetKind integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function fitsClass(st, source, target, sourceKind, targetKind, depth, seen)
	local targetInterface = hasFlag(st, target, FLAG.INTERFACE)
	if sourceKind == KIND.class then
		-- `ffi.cdata*` is the opaque top: a value held that way may be any C data, so it is
		-- accepted wherever a precise cdata type is wanted (LuaLS-style annotations keep
		-- working). The reverse is not true: a precise type is not widened to cdata*.
		if textOf(st, source) == "ffi.cdata*" and isCData(st, target) then return true end
		-- An array is a pointer with a length: only another array fits it, and its element is
		-- compared like a pointee (the length is not part of the pointer's type).
		if textOf(st, target) == "ffi.array" then
			local targetArg = vecAt(st, 1, target, 1)
			local sourceArg = vecAt(st, 1, source, 1)
			if targetArg == 0 or sourceArg == 0 then return true end
			-- A runtime `ffi.cast` answer is untyped cdata (`ffi.dynamic*`); it can stand
			-- for an unbounded `ffi.array<unknown>` written through that cast.
			if textOf(st, source) == "ffi.dynamic*" and vecCount(st, 1, target) < 2
				and kindOf(st, targetArg) == KIND.unknown then
				return true
			end
			if textOf(st, source) == "ffi.ptr" and vecCount(st, 1, target) < 2 then
				return pointeeFits(st, sourceArg, targetArg, depth + 1)
			end
			if textOf(st, source) ~= "ffi.array" then return false end
			return pointeeFits(st, sourceArg, targetArg, depth + 1)
		end
		-- An interface is structural: every value that carries its members satisfies it,
		-- whatever its own declaration is called. A class target still uses the nominal rules
		-- below (with the existing structural fallback for differently named classes).
		if targetInterface then return classFieldsFit(st, source, target, depth, seen) end
		-- A C type's `const` qualifier is not a different class: a pointer read from a const
		-- declaration is the same pointer at runtime.
		if sameIgnoringConst(st, source, target) then return true end
		-- Classes are nominal: a class fits its own declaration, with compatible arguments,
		-- or a parent it declared. A same-spelled class from another file is a different
		-- declaration; no structural fallback may join the two.
		if declOf(st, source) == declOf(st, target) then
			local targetArgs = vecCount(st, 1, target)
			for index = 1, targetArgs do
				local have = index <= vecCount(st, 1, source) and vecAt(st, 1, source, index) or st:unknownType()
				if not fits(st, have, vecAt(st, 1, target, index), depth + 1, seen) then return false end
			end
			return true
		end
		-- A class of the same written name from another declaration is a different type; only
		-- a differently named class is compared by the fields it carries.
		if textOf(st, source) == textOf(st, target) then return false end
		local sourceDef = classDef(st, source)
		if sourceDef then
			for index = 1, #sourceDef.parentIds do
				if fits(st, sourceDef.parentIds[index], target, depth + 1, seen) then return true end
			end
		end
		local targetName = textOf(st, target)
		if targetName and hasNamedAncestor(st, source, targetName, 0) then return false end
		return classFieldsFit(st, source, target, depth, seen)
	end
	if sourceKind == KIND.table then return true end
	if sourceKind == KIND.array then
		local index = indexOf(st, target)
		if not index then return false end
		local keyType = access.indexKeyTypeOf(st, target, index)
		if keyType and not fits(st, st:numberType(), keyType, depth + 1, seen) then return false end
		local count = fieldCount(st, target)
		for position = 1, count do
			local wanted = fieldTypeAt(st, target, position)
			if not isCObject(st, target)
				and not fits(st, st.nilId or st:nilType(), wanted, depth + 1, seen) then
				return false
			end
		end
		return fits(st, aOf(st, source), index.type, depth + 1, seen)
	end
	if sourceKind == KIND.object then
		if access.isUnknownShape(st, source) then
			-- An empty literal is a shape the program built; it does not satisfy an interface
			-- that requires members. A table-typed value with no known fields is not a literal
			-- shape and keeps the unknown-fits rule.
			if not hasFlag(st, source, FLAG.INFERRED) then return true end
			if not hasFlag(st, target, FLAG.INTERFACE) then return true end
		end
		-- An interface's parents are part of its required shape, so a literal fits through the
		-- same parent-aware walk a class source uses.
		if hasFlag(st, target, FLAG.INTERFACE) then
			return classFieldsFit(st, source, target, depth, seen)
		end
		local count = fieldCount(st, target)
		local bareBindings = bareTargetBindings(st, target)
		for index = 1, count do
			local name = fieldNameAt(st, target, index)
			local wanted = classTargetFieldType(st, target, index, bareBindings)
			local have = fieldFind(st, source, name)
			if have then
				if not fits(st, have, wanted, depth + 1, seen)
					and not methodFits(st, have, wanted, target, depth + 1, seen) then
					return false
				end
			elseif not isCObject(st, target)
				and not fieldLearnedOptional(st, target, name)
				and not fits(st, st.nilId or st:nilType(), wanted, depth + 1, seen) then
				return false
			end
		end
		local index = indexOf(st, target)
		if index then
			local keyType = access.indexKeyTypeOf(st, target, index)
			if not fieldsFitIndex(st, source, index, keyType, depth, seen) then return false end
		end
		return true
	end
	if SIMPLE[textOf(st, target)] then
		return fits(st, source, st:primitive(textOf(st, target) --[[@as string]]), depth + 1, seen)
	end
	local targetDef = classDef(st, target)
	if targetDef then
		for index = 1, #targetDef.parentIds do
			local parent = targetDef.parentIds[index]
			local parentKind = kindOf(st, parent)
			local isBuiltin = SIMPLE[kind.NAME[parentKind] or ""]
				or (parentKind == KIND.class and SIMPLE[textOf(st, parent)])
			if isBuiltin and fits(st, source, parent, depth + 1, seen) then return true end
		end
	end
	if (sourceKind == KIND.extern or sourceKind == KIND.alias)
		and (textOf(st, source) == textOf(st, target)
			or textOf(st, source) == st:display(target)) then
		return true
	end
	return false
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param sourceKind integer
---@param targetKind integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function fitsFunction(st, source, target, sourceKind, targetKind, depth, seen)
	if sourceKind ~= KIND.fn then
		-- A value whose class or shape carries `__call` is callable through that metamethod:
		-- a written callable type describes the calls it takes, as it does for a function.
		if sourceKind == KIND.class or sourceKind == KIND.object then
			local callable = st:callSignatureOf(source)
			if callable ~= 0 and callable ~= source then
				return fits(st, callable, target, depth + 1, seen)
			end
		end
		return false
	end
	if Methods.isAnyFn(st, target) then return true end
	-- An overloaded function is every one of its signatures, not only the primary one:
	-- `math.random` with `fun(): number`, `fun(m: integer): integer` and
	-- `fun(m: integer, n: integer): integer` fits a parameter that names any one of them.
	local overloadCount = vecCount(st, 3, source)
	if overloadCount > 0 then
		for index = 1, overloadCount do
			if fits(st, vecAt(st, 3, source, index), target, depth + 1, seen) then return true end
		end
	end
	local haveCount, wantCount = vecCount(st, 1, source), vecCount(st, 1, target)
	local haveSkip, wantSkip = 0, 0
	local sourceImplicit = hasFlag(st, source, FLAG.IMPLICIT_SELF)
	local targetImplicit = hasFlag(st, target, FLAG.IMPLICIT_SELF)
	if targetImplicit and not sourceImplicit and haveCount >= 1
		and (hasFlag(st, source, FLAG.METHOD) or hasFlag(st, source, FLAG.RECEIVER)) then
		haveSkip = 1
	elseif sourceImplicit and not targetImplicit and wantCount >= 1
		and (hasFlag(st, target, FLAG.METHOD) or hasFlag(st, target, FLAG.RECEIVER)) then
		wantSkip = 1
	end
	local haveRest, wantRest = haveCount - haveSkip, wantCount - wantSkip
	local sourceVariadic = hasFlag(st, source, FLAG.VARIADIC)
	local targetVariadic = hasFlag(st, target, FLAG.VARIADIC)
	if not sourceVariadic and not targetVariadic and haveRest > wantRest then
		for index = wantRest + 1, haveRest do
			if not fits(st, st.nilId or st:nilType(), vecAt(st, 1, source, haveSkip + index), depth + 1, seen) then
				return false
			end
		end
	end
	for index = 1, wantRest do
		local wanted = vecAt(st, 1, target, wantSkip + index)
		local have = index <= haveRest and vecAt(st, 1, source, haveSkip + index) or st:unknownType()
		if kindOf(st, have) == KIND.generic or kindOf(st, have) == KIND.extern then
			local bound = kindOf(st, have) == KIND.generic and aOf(st, have) or 0
			if bound ~= 0 and not fits(st, wanted, bound, depth + 1, seen) then return false end
		else
			if kindOf(st, wanted) == KIND.unknown and kindOf(st, have) ~= KIND.unknown
				and kindOf(st, have) ~= KIND.any then
				return false
			end
			if not fits(st, wanted, have, depth + 1, seen) then return false end
		end
	end
	local targetReturns = vecCount(st, 2, target) > 0 and vecAt(st, 2, target, 1) or st:voidType()
	if kindOf(st, targetReturns) == KIND.void then return true end
	local sourceReturns = vecCount(st, 2, source) > 0 and vecAt(st, 2, source, 1) or st:voidType()
	return fits(st, sourceReturns, targetReturns, depth + 1, seen)
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param sourceKind integer
---@param targetKind integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function fitsArray(st, source, target, sourceKind, targetKind, depth, seen)
	if sourceKind == KIND.class and textOf(st, source) == "ffi.array" then
		local arg = vecAt(st, 1, source, 1)
		if arg then return fits(st, arg, aOf(st, target), depth + 1, seen) end
	end
	if sourceKind == KIND.class then
		if not compareModule.isTableClass(st, source) then return false end
		local arrayParent = compareModule.classArrayAncestor(st, source)
		if arrayParent ~= 0 then
			return fits(st, aOf(st, arrayParent), aOf(st, target), depth + 1, seen)
		end
		local mapElement = compareModule.classMapElement(st, source)
		if mapElement ~= 0 then
			return fits(st, mapElement, aOf(st, target), depth + 1, seen)
		end
		return false
	end
	if access.isUnknownShape(st, source) then return true end
	if sourceKind == KIND.object then
		local index = indexOf(st, source)
		if index then
			local keyType = access.indexKeyTypeOf(st, source, index)
			local keyKind = kindOf(st, keyType --[[@as integer]])
			if keyKind == KIND.integer or keyKind == KIND.number then
				return fits(st, index.type, aOf(st, target), depth + 1, seen)
			end
		end
	end
	if sourceKind ~= KIND.array then return false end
	return fits(st, aOf(st, source), aOf(st, target), depth + 1, seen)
end

--- Whether a callable field takes the class that holds it as its first parameter: a method, whose
--- receiver is the value itself however the shape it is fitted to spells `self`.
---@param st lye.types.Store
---@param field integer
---@param owner integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function takesOwner(st, field, owner, depth, seen)
	local callable = st:nonNil(field) or field
	if kindOf(st, callable) ~= KIND.fn or vecCount(st, 1, callable) == 0 then return false end
	local receiver = vecAt(st, 1, callable, 1)
	return kindOf(st, receiver) == KIND.class and fits(st, owner, receiver, depth + 1, seen)
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param sourceKind integer
---@param targetKind integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function fitsObject(st, source, target, sourceKind, targetKind, depth, seen)
	if sourceKind == KIND.table then return true end
	if sourceKind == KIND.array then
		local index = indexOf(st, target)
		if index then
			local wantedKey = access.indexKeyTypeOf(st, target, index)
			if wantedKey and not fits(st, st:numberType(), wantedKey, depth + 1, seen) then return false end
			return fits(st, aOf(st, source), index.type, depth + 1, seen)
		end
		-- A shape with no fields and no index signature constrains nothing: like the written
		-- bare `table`, it accepts a list whose keys are the numbers the list writes.
		return access.isUnknownShape(st, target)
	end
	if sourceKind == KIND.class then
		local count = fieldCount(st, target)
		for index = 1, count do
			local have = fieldFind(st, source, fieldNameAt(st, target, index))
			local wanted = fieldTypeAt(st, target, index)
			if have and not fits(st, have, wanted, depth + 1, seen)
				and not (takesOwner(st, have, source, depth, seen)
					and methodFits(st, have, wanted, source, depth + 1, seen, true)) then
				return false
			end
		end
		return true
	end
	if sourceKind ~= KIND.object then return false end
	local targetIndex = indexOf(st, target)
	local wantedKey = targetIndex and access.indexKeyTypeOf(st, target, targetIndex) or nil
	if wantedKey then
		-- A named field is a literal key, not the whole `string` family: `{ reset = … }`
		-- fits `table<"reset"|"red", T>` even though not every string does.
		local sourceFields = fieldCount(st, source)
		if sourceFields > 0 and not fits(st, st:stringType(), wantedKey, depth + 1, seen) then
			local sourceIndex = indexOf(st, source)
			local positional = false
			if sourceIndex then
				local haveKey = access.indexKeyTypeOf(st, source, sourceIndex)
				local haveKind = haveKey and kindOf(st, haveKey) or nil
				positional = haveKind == KIND.integer or haveKind == KIND.number
			end
			for fieldIndex = 1, sourceFields do
				local name = fieldNameAt(st, source, fieldIndex)
				-- A tuple's positional field is its index and keys an integer signature by the
				-- number; a written `["1"]` on an ordinary shape is still the text key.
				local key = positional and name:match("^%d+$")
					and st:numberLiteral(tonumber(name) --[[@as number]]) or st:stringLiteral(name)
				if not fits(st, key, wantedKey, depth + 1, seen) then return false end
			end
		end
		local sourceIndex = indexOf(st, source)
		local haveKey = sourceIndex and access.indexKeyTypeOf(st, source, sourceIndex) or nil
		if haveKey and not fits(st, haveKey, wantedKey, depth + 1, seen) then return false end
	end
	local count = fieldCount(st, target)
	for index = 1, count do
		local name = fieldNameAt(st, target, index)
		local wanted = fieldTypeAt(st, target, index)
		local have = fieldFind(st, source, name) or st.nilId or st:nilType()
		if not fits(st, have, wanted, depth + 1, seen) then return false end
	end
	if targetIndex then
		local sourceIndex = indexOf(st, source)
		if sourceIndex then
			if not fits(st, sourceIndex.type, targetIndex.type, depth + 1, seen) then return false end
		else
			for index = 1, fieldCount(st, source) do
				if not fits(st, fieldTypeAt(st, source, index), targetIndex.type, depth + 1, seen) then
					return false
				end
			end
		end
	end
	return true
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param sourceKind integer
---@param targetKind integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function fitsUserdata(st, source, target, sourceKind, targetKind, depth, seen)
	if sourceKind == KIND.class then
		local name = textOf(st, source)
		local def = classDef(st, source)
		if name and name:sub(-1) == "*" and (not def or #def.parentIds == 0) then return true end
	end
	return sourceKind == targetKind
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param sourceKind integer
---@param targetKind integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function fitsNumber(st, source, target, sourceKind, targetKind, depth, seen)
	return sourceKind == KIND.number or sourceKind == KIND.integer
		or sourceKind == KIND.numberLiteral
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param sourceKind integer
---@param targetKind integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function fitsBoolean(st, source, target, sourceKind, targetKind, depth, seen)
	return sourceKind == KIND.boolean or sourceKind == KIND.booleanLiteral
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param sourceKind integer
---@param targetKind integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function fitsInteger(st, source, target, sourceKind, targetKind, depth, seen)
	-- `number` is accepted because most arithmetic answers it; a written fraction is no integer.
	if sourceKind == KIND.numberLiteral then return store.valueOf(st, source) % 1 == 0 end
	return sourceKind == KIND.integer or sourceKind == KIND.number
end

---@type table<integer, fun(st: lye.types.Store, source: integer, target: integer, sourceKind: integer, targetKind: integer, depth: integer, seen: table<number, boolean|integer>): boolean>
local TARGET = {
	[KIND.union] = fitsUnion,
	[KIND.table] = fitsTable,
	[KIND.extern] = fitsExtern,
	[KIND.class] = fitsClass,
	[KIND.fn] = fitsFunction,
	[KIND.array] = fitsArray,
	[KIND.object] = fitsObject,
	[KIND.userdata] = fitsUserdata,
	[KIND.number] = fitsNumber,
	[KIND.boolean] = fitsBoolean,
	[KIND.integer] = fitsInteger,
}

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@return boolean
local function compare(st, source, target, depth, seen)
	local sourceKind, targetKind = kindOf(st, source), kindOf(st, target)

	-- The silent analyzer-failure type is assignable both ways: a use is never reported, and the
	-- one diagnostic is at the cause.
	if sourceKind == KIND.error or targetKind == KIND.error then return true end

	-- A literal target names one value and nothing else. `any` is every value, so it fits.
	if targetKind == KIND.booleanLiteral then
		return sourceKind == KIND.any
			or (sourceKind == KIND.booleanLiteral
				and bit.band(flagsOf(st, source), FLAG.VALUE_TRUE) == bit.band(flagsOf(st, target), FLAG.VALUE_TRUE))
	end
	if targetKind == KIND.numberLiteral then
		return sourceKind == KIND.any
			or (sourceKind == KIND.numberLiteral and valueOf(st, source) == valueOf(st, target))
	end

	if targetKind == KIND.any or targetKind == KIND.unknown then return true end
	if sourceKind == KIND.unknown or sourceKind == KIND.any then return true end

	-- A written bare `table` holds anything under any key.
	if source == st.looseTableId then
		if targetKind == KIND.object or targetKind == KIND.class or targetKind == KIND.array
			or targetKind == KIND.table then
			return true
		end
	end

	-- A generic variable with a constraint is read as that constraint wherever a non-generic type
	-- is wanted. A target that still names the variable takes it whole.
	if sourceKind == KIND.generic then
		local constraint = aOf(st, source)
		local name = textOf(st, source)
		if constraint ~= 0 and name and not Methods.mentions(st, target, mentionSet(name)) then
			return fits(st, constraint, target, depth + 1, seen)
		end
	end

	if sourceKind == KIND.void then return fits(st, st.nilId or st:nilType(), target, depth + 1, seen) end

	-- A Lua string is the bytes the engine hands a `const char *` parameter as. The definitions'
	-- `string|ffi.ptr<…>` union said so before; the kernel answers it directly for a pointer to
	-- an 8-bit scalar and for a `const` pointer, and for a name written as a C pointer spelling.
	if sourceKind == KIND.string or sourceKind == KIND.stringLiteral then
		if targetKind == KIND.extern or targetKind == KIND.class then
			local written = textOf(st, target)
			if written and written:find("*", 1, true) and stringFitsPointerName(written) then
				return true
			end
		end
	end

	if isCNumber(st, source, 0)
		and (targetKind == KIND.number or targetKind == KIND.integer or isCNumber(st, target, 0)) then
		return true
	end
	if isCNumber(st, target, 0) and (sourceKind == KIND.number or sourceKind == KIND.integer
		or sourceKind == KIND.numberLiteral or sourceKind == KIND.boolean) then
		return true
	end

	-- A union of C values fits a C target when every member does: `array|ptr` decays to the
	-- element's pointer through each member, before the target-specific pointer paths below
	-- answer for one member kind and reject the union as a whole.
	if sourceKind == KIND.union then
		for index = 1, vecCount(st, 1, source) do
			if not fits(st, vecAt(st, 1, source, index), target, depth + 1, seen) then return false end
		end
		return true
	end

	-- Lua-value conversions to C parameters live here, in one place: a number to a numeric ctype
	-- (above), a boolean to `ffi.bool`, a string to `char *`, nil to a NULL pointer, any cdata to
	-- `void *`, and a table only where a struct/array initializer fits.
	if sourceKind == KIND.array and targetKind == KIND.class and textOf(st, target) == "ffi.cdata*" then
		return true
	end
	if sourceKind == KIND.array and targetKind == KIND.class and textOf(st, target) == "ffi.array" then
		local arg = vecAt(st, 1, target, 1)
		if arg then return pointeeFits(st, aOf(st, source), arg, depth + 1) end
	end
	local targetPointer = pointerTarget(st, target)
	if targetPointer then
		if (sourceKind == KIND.string or sourceKind == KIND.stringLiteral)
			and stringFitsPointee(st, targetPointer) then
			return true
		end
		if sourceKind == KIND["nil"] then return true end
		if sourceKind == KIND.numberLiteral and valueOf(st, source) == 0 then return true end
		if sourceKind == KIND.array then
			return pointeeFits(st, aOf(st, source), targetPointer, depth + 1)
		end
		if sourceKind == KIND.class then
			local name = textOf(st, source)
			if name == "ffi.ptr" or name == "ffi.array" then
				local held = vecAt(st, 1, source, 1)
				return held ~= 0 and pointeeFits(st, held, targetPointer, depth + 1)
			end
			if isCData(st, source) then
				-- An opaque `ffi.cdata*` value is the engine's void pointer; a struct lvalue is its
				-- own address, and a derived struct pointer may stand for its base.
				if name == "ffi.cdata*" then return true end
				return pointeeFits(st, source, targetPointer, depth + 1)
			end
		end
		return false
	end
	if targetKind == KIND.class and textOf(st, target) == "ffi.cdata*" and isCData(st, source) then
		return true
	end
	if targetKind == KIND.class and textOf(st, target) == "ffi.bool"
		and (sourceKind == KIND.boolean or sourceKind == KIND.booleanLiteral) then
		return true
	end
	if sourceKind == KIND.class and textOf(st, source) == "ffi.bool"
		and (targetKind == KIND.boolean or targetKind == KIND.booleanLiteral) then
		return true
	end
	if targetKind == KIND.fn and sourceKind == KIND.class then
		if textOf(st, source) == "ffi.cb*" then return true end
		local def = classDef(st, source)
		if def then
			for index = 1, #def.parentIds do
				local parent = def.parentIds[index]
				if kindOf(st, parent) == KIND.class and textOf(st, parent) == "ffi.cb*" then return true end
			end
		end
	end
	if targetKind == KIND.class and sourceKind == KIND.fn then
		if textOf(st, target) == "ffi.cb*" then return true end
		local targetDef = classDef(st, target)
		if targetDef then
			for index = 1, #targetDef.parentIds do
				local parent = targetDef.parentIds[index]
				if kindOf(st, parent) == KIND.class and textOf(st, parent) == "ffi.cb*" then
					local callable = st:callSignatureOf(target)
					if callable ~= 0 and callable ~= target then
						return fits(st, source, callable, depth + 1, seen)
					end
					return false
				end
			end
		end
	end
	if sourceKind == KIND.lightuserdata and targetKind == KIND.class and textOf(st, target) == "ffi.ptr" then
		return true
	end
	if isCObject(st, target) and sourceKind == KIND.array
		and fits(st, aOf(st, source), target, depth + 1, seen) then
		return true
	end

	if sourceKind == KIND.never then return true end
	if targetKind == KIND.never then return false end
	if targetKind == KIND.void then return sourceKind == KIND.void or sourceKind == KIND["nil"] end
	if sourceKind == KIND.void then return targetKind == KIND["nil"] end

	-- A string value names one string and only that string fits it. A value typed as any string
	-- does not: `"r"|"w"` exists to say which strings a parameter takes.
	if targetKind == KIND.stringLiteral then
		return sourceKind == KIND.stringLiteral and textOf(st, source) == textOf(st, target)
	end
	if targetKind == KIND.string and sourceKind == KIND.stringLiteral then return true end

	if targetKind == KIND.intersection then
		for index = 1, vecCount(st, 1, target) do
			if not fits(st, source, vecAt(st, 1, target, index), depth + 1, seen) then return false end
		end
		return true
	end
	if sourceKind == KIND.intersection then
		for index = 1, vecCount(st, 1, source) do
			if fits(st, vecAt(st, 1, source, index), target, depth + 1, seen) then return true end
		end
		return false
	end

	if targetKind == KIND.keyof or sourceKind == KIND.keyof then
		return sourceKind == KIND.string or sourceKind == KIND.stringLiteral
			or sourceKind == KIND.number or sourceKind == KIND.integer or sourceKind == KIND.numberLiteral
			or sourceKind == KIND.boolean or sourceKind == KIND.booleanLiteral
			or sourceKind == KIND.union or sourceKind == KIND.keyof
	end
	if targetKind == KIND.indexed or sourceKind == KIND.indexed then
		local wanted = targetKind == KIND.indexed and target or nil
		local have = sourceKind == KIND.indexed and source or nil
		if wanted and have then return fits(st, aOf(st, wanted), aOf(st, have), depth + 1, seen) end
		if have then
			local value = st:indexedAccess(aOf(st, have), bOf(st, have))
			if kindOf(st, value) ~= KIND.indexed then return fits(st, value, target, depth + 1, seen) end
		end
		if wanted then
			local value = st:indexedAccess(aOf(st, wanted), bOf(st, wanted))
			if kindOf(st, value) ~= KIND.indexed then return fits(st, source, value, depth + 1, seen) end
		end
		return true
	end
	if targetKind == KIND.conditional or sourceKind == KIND.conditional then
		local decided = targetKind == KIND.conditional and target or source
		local settled = st:settleConditional(decided)
		if settled ~= decided then
			if targetKind == KIND.conditional then return fits(st, source, settled, depth + 1, seen) end
			return fits(st, settled, target, depth + 1, seen)
		end
		local check, extends = aOf(st, decided), bOf(st, decided)
		if check and extends and not Methods.isSymbolic(st, check) and not Methods.isSymbolic(st, extends) then
			local answer = fits(st, check, extends, 0, {}) and cOf(st, decided) or dOf(st, decided)
			if not answer then return true end
			if targetKind == KIND.conditional then return fits(st, source, answer, depth + 1, seen) end
			return fits(st, answer, target, depth + 1, seen)
		end
		return true
	end
	if targetKind == KIND.operation or sourceKind == KIND.operation then
		local decided = targetKind == KIND.operation and target or source
		if Methods.isSymbolic(st, decided) then return true end
		local value = st:operation(textOf(st, decided) --[[@as string]], aOf(st, decided), bOf(st, decided))
		if value ~= decided then
			if targetKind == KIND.operation then return fits(st, source, value, depth + 1, seen) end
			return fits(st, value, target, depth + 1, seen)
		end
		return true
	end
	if targetKind == KIND.length or sourceKind == KIND.length then
		local decided = targetKind == KIND.length and target or source
		if Methods.isSymbolic(st, decided) then return true end
		local value = st:length(aOf(st, decided))
		if value ~= decided then
			if targetKind == KIND.length then return fits(st, source, value, depth + 1, seen) end
			return fits(st, value, target, depth + 1, seen)
		end
		return true
	end
	if targetKind == KIND.mapped or sourceKind == KIND.mapped then
		local decided = targetKind == KIND.mapped and target or source
		if Methods.isSymbolic(st, aOf(st, decided)) then return true end
		local expanded = st:mapped(textOf(st, decided) --[[@as string]], aOf(st, decided), bOf(st, decided))
		if kindOf(st, expanded) == KIND.mapped then return true end
		if targetKind == KIND.mapped then return fits(st, source, expanded, depth + 1, seen) end
		return fits(st, expanded, target, depth + 1, seen)
	end
	if targetKind == KIND.template then
		if Methods.isSymbolic(st, target) or Methods.isSymbolic(st, source) then return true end
		-- As for a literal: a value typed as any string may not be one of these.
		if sourceKind == KIND.stringLiteral then
			return template.match(st, target, textOf(st, source) --[[@as string]])
		end
		return sourceKind == KIND.template and template.fits(st, source, target)
	end
	if sourceKind == KIND.template and targetKind == KIND.string then return true end

	local handler = TARGET[targetKind]
	if handler ~= nil then
		return handler(st, source, target, sourceKind, targetKind, depth, seen)
	end
	if SIMPLE[kind.NAME[targetKind] or ""] or SIMPLE[kind.NAME[sourceKind] or ""] then
		return sourceKind == targetKind
	end
	return sourceKind == targetKind
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param depth integer

compareModule.compare = compare
compareModule.isCData = isCData
compareModule.missingRequiredFields = missingRequiredFields
Methods.isTableClass = compareModule.isTableClass
Methods.classArrayAncestor = compareModule.classArrayAncestor
Methods.classMapElement = compareModule.classMapElement

-- A failed constructor comparison, kept as ids until the diagnostic is formatted. `kind` says
-- which question failed: a class/shape requires fields the literal omits, a field's value does
-- not fit what is declared, or a fresh literal names a field the target does not. `path` names
-- the literal fields enclosing the spot, so a span can point at a nested constructor.
---@class lye.types.Reason
---@field kind integer
---@field type integer the declared type the literal was checked against
---@field names integer[]? missing field name ids, in declaration order
---@field field integer? the offending field's name id
---@field want integer? the declared field type
---@field got integer? the written value type
---@field path integer[]? enclosing field name ids

local REASON = { missing = 1, mismatch = 2, excess = 3 }

---@param st lye.types.Store
---@param id integer
---@return integer
local function explainUnalias(st, id)
	local depth = 0
	while depth < 32 and kindOf(st, id) == KIND.alias and not hasFlag(st, id, FLAG.OPAQUE) do
		local body = st:aliasBody(id)
		if not body or body == id then return id end
		id = body
		depth = depth + 1
	end
	return id
end

--- The field a class carries, through its declared parents.
---@param st lye.types.Store
---@param id integer
---@param name string
---@param depth integer
---@return integer?
local function explainClassField(st, id, name, depth)
	if depth > 16 then return nil end
	local def = classDef(st, id)
	if not def then return nil end
	for index = 1, #def.names do
		if def.names[index] == name then return store.defTypeAt(def, index) end
	end
	for index = 1, #def.parentIds do
		local found = explainClassField(st, def.parentIds[index], name, depth + 1)
		if found then return found end
	end
	return nil
end

--- What `target` holds under `name`: the field's declared type, and whether the target also
--- takes names it does not declare (an index signature, an interface, a C object, a type that
--- is not a shape). An intersection holds what any member holds, as every member's type at once.
---@param st lye.types.Store
---@param target integer
---@param name string
---@param depth integer
---@return integer? wanted
---@return boolean open
local function roomFor(st, target, name, depth)
	if depth > 16 then return nil, true end
	target = explainUnalias(st, target)
	local targetKind = kindOf(st, target)
	if targetKind == KIND.intersection then
		local wanted, count, open = {}, 0, false
		for index = 1, vecCount(st, 1, target) do
			local one, oneOpen = roomFor(st, vecAt(st, 1, target, index), name, depth + 1)
			if one then
				count = count + 1
				wanted[count] = one
			end
			if oneOpen then open = true end
		end
		if count == 0 then return nil, open end
		return st:intersection(wanted, count), open
	end
	if targetKind ~= KIND.class and targetKind ~= KIND.object then return nil, true end
	local isClass = targetKind == KIND.class
	if isClass and hasFlag(st, target, FLAG.INTERFACE) then return nil, true end
	local wanted
	if isClass then
		wanted = explainClassField(st, target, name, 0)
	else
		wanted = fieldFind(st, target, name)
	end
	return wanted, indexOf(st, target) ~= nil or (isClass and isCObject(st, target))
end

--- The path to a nested literal, extended by the field that holds it.
---@param st lye.types.Store
---@param path integer[]?
---@param name string
---@return integer[]
local function explainPath(st, path, name)
	local extended = {}
	if path ~= nil then
		for index = 1, #path do extended[index] = path[index] end
	end
	extended[#extended + 1] = st:nameId(name)
	return extended
end

---@param names string[]
---@param name string
---@return boolean
local function explainHasName(names, name)
	for index = 1, #names do
		if names[index] == name then return true end
	end
	return false
end

---@param st lye.types.Store
---@param names string[]
---@param target integer
---@param path integer[]?
---@return lye.types.Reason
local function explainMissing(st, names, target, path)
	local ids = {}
	for index = 1, #names do ids[index] = st:nameId(names[index]) end
	return { kind = REASON.missing, type = target, names = ids, path = path }
end

---@param st lye.types.Store
---@param name string
---@param want integer
---@param got integer
---@param path integer[]?
---@return lye.types.Reason
local function explainMismatch(st, name, want, got, path)
	return { kind = REASON.mismatch, type = want, field = st:nameId(name), want = want, got = got,
		path = path }
end

---@param st lye.types.Store
---@param name string
---@param target integer
---@param path integer[]?
---@return lye.types.Reason
local function explainExcess(st, name, target, path)
	return { kind = REASON.excess, type = target, field = st:nameId(name), path = path }
end

--- A deterministic order for the reasons a union member can give. The union's member vector is
--- canonical by row hash, but a row hash can depend on allocation order; the explanation a
--- writer sees must not. The blamed field's name, then the wanted type's text, decides.
---@param st lye.types.Store
---@param reason lye.types.Reason
---@return string
local function reasonOrder(st, reason)
	local field = reason.field
	local fieldText = field ~= nil and field ~= 0 and (st:nameTextOf(field) or "") or ""
	local wanted = ""
	if reason.want ~= nil and reason.want ~= 0 then
		local ok, text = pcall(st.display, st, reason.want)
		if ok then wanted = tostring(text) end
	end
	return fieldText .. "\0" .. wanted
end

local MAX_EXPLAIN_DEPTH = 12

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param fresh boolean
---@param depth integer
---@param path integer[]?
---@return lye.types.Reason?
local explainInto

--- The reason one field of a literal does not fit, descending into a nested constructor so the
--- report names the field that is actually wrong.
---@param st lye.types.Store
---@param have integer
---@param wanted integer
---@param owner integer
---@param name string
---@param depth integer
---@param path integer[]?
---@return lye.types.Reason?
local function explainFieldValue(st, have, wanted, owner, name, depth, path)
	if st:isAssignable(have, wanted) then return nil end
	if access.isInferredShape(st, have) then
		local inner = explainInto(st, have, wanted, true, depth + 1, explainPath(st, path, name))
		if inner then return inner end
	end
	return explainMismatch(st, name, wanted, have, path)
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param fresh boolean
---@param depth integer
---@param path integer[]?
---@return lye.types.Reason?
explainInto = function(st, source, target, fresh, depth, path)
	if depth > MAX_EXPLAIN_DEPTH then return nil end
	local sourceKind = kindOf(st, source)
	local explainedTarget = explainUnalias(st, target)
	-- A value of a named class can be explained against a structural interface: its members are
	-- declarations, not inferred fields, but the missing/mismatched list is the same question.
	local classInterface = sourceKind == KIND.class and kindOf(st, explainedTarget) == KIND.class
		and hasFlag(st, explainedTarget, FLAG.INTERFACE)
	if not access.isInferredShape(st, source) and not classInterface then return nil end
	target = explainedTarget
	local targetKind = kindOf(st, target)

	-- A union member that accepts the literal settles the construction: no member can be blamed.
	-- Otherwise the first member with a concrete reason names the field.
	if targetKind == KIND.union then
		for index = 1, vecCount(st, 1, target) do
			if st:isAssignable(source, vecAt(st, 1, target, index)) then return nil end
		end
		-- A constructor whose tag field is a union is one of those literals on each path. Explain
		-- the failure for the split member that does not fit any target member, preferring the
		-- target member with the same tag so `size` is blamed rather than the discriminant.
		if access.isInferredShape(st, source) then
			local count = fieldCount(st, source)
			for index = 1, count do
				local field = fieldTypeAt(st, source, index)
				if kindOf(st, field) == KIND.union then
					local name = fieldNameAt(st, source, index)
					local fields = {}
					for copy = 1, count do fields[fieldNameAt(st, source, copy)] = fieldTypeAt(st, source, copy) end
					for member = 1, vecCount(st, 1, field) do
						local value = vecAt(st, 1, field, member)
						fields[name] = value
						local split = st:object(fields, indexOf(st, source), FLAG.INFERRED)
						local fitted = false
						for targetIndex = 1, vecCount(st, 1, target) do
							if st:isAssignable(split, vecAt(st, 1, target, targetIndex)) then
								fitted = true
								break
							end
						end
						if not fitted then
							local matching, matchingKey, last, lastKey
							for targetIndex = 1, vecCount(st, 1, target) do
								local targetMember = vecAt(st, 1, target, targetIndex)
								local targetField = fieldFind(st, targetMember, name)
								local reason = explainInto(st, split, targetMember, fresh, depth + 1, path)
								if reason then
									local order = reasonOrder(st, reason)
									if last == nil or order < lastKey then last, lastKey = reason, order end
									if targetField ~= nil and st:isAssignable(value, targetField)
										and (matching == nil or order < matchingKey) then
										matching, matchingKey = reason, order
									end
								end
							end
							return matching or last
						end
					end
					return nil
				end
			end
		end
		-- A discriminant written as a literal selects its member: `name = "mouseMove"` is the
		-- MouseMove alternative on this path, so the wrong field inside that alternative is the
		-- reason, not another member's missing fields. Without this the report named whichever
		-- member the deterministic order happened to sort first (here KeyRelease's `key`).
		if access.isInferredShape(st, source) and vecCount(st, 1, target) > 1 then
			local chosen, chosenKey
			local count = fieldCount(st, source)
			for index = 1, count do
				local name = fieldNameAt(st, source, index)
				local value = fieldTypeAt(st, source, index)
				local valueKind = kindOf(st, value)
				if valueKind == KIND.stringLiteral or valueKind == KIND.numberLiteral
					or valueKind == KIND.booleanLiteral then
					-- An alternative can be an alias of another union (`winit.Event` inside a
					-- window-event union), so walk each member through its alias and nested union
					-- before reading the discriminant field.
					local queue, queueCount = {}, 0
					for targetIndex = 1, vecCount(st, 1, target) do
						queueCount = queueCount + 1
						queue[queueCount] = vecAt(st, 1, target, targetIndex)
					end
					local head = 1
					while head <= queueCount do
						local targetMember = explainUnalias(st, assert(queue[head]))
						head = head + 1
						local memberKind = kindOf(st, targetMember)
						if memberKind == KIND.union then
							for targetIndex = 1, vecCount(st, 1, targetMember) do
								queueCount = queueCount + 1
								queue[queueCount] = vecAt(st, 1, targetMember, targetIndex)
							end
						elseif memberKind == KIND.class or memberKind == KIND.object then
							local targetField = fieldFind(st, targetMember, name)
							local targetKind = targetField ~= nil and targetField ~= 0
								and kindOf(st, targetField) or nil
							-- Only a field the member declares as the same singleton is the
							-- discriminant. A plain `number`/`string` field accepts many literals
							-- and names no one member.
							if (targetKind == KIND.stringLiteral or targetKind == KIND.numberLiteral
								or targetKind == KIND.booleanLiteral)
								and st:isAssignable(value, targetField --[[@as integer]]) then
								local reason = explainInto(st, source, targetMember, fresh, depth + 1, path)
								if reason then
									local order = reasonOrder(st, reason)
									if chosen == nil or order < chosenKey then chosen, chosenKey = reason, order end
								end
							end
						end
					end
				end
			end
			if chosen ~= nil then return chosen end
		end
		local best, bestKey
		for index = 1, vecCount(st, 1, target) do
			local reason = explainInto(st, source, vecAt(st, 1, target, index), fresh, depth + 1, path)
			if reason then
				local order = reasonOrder(st, reason)
				if best == nil or order < bestKey then best, bestKey = reason, order end
			end
		end
		return best
	end
	if targetKind == KIND.intersection then
		-- Each member is explained without its own excess rule: a field another member declares
		-- is not extra. Excess is decided against the intersection as a whole.
		for index = 1, vecCount(st, 1, target) do
			local reason = explainInto(st, source, vecAt(st, 1, target, index), false, depth + 1, path)
			if reason then return reason end
		end
		if fresh then
			for position = 1, fieldCount(st, source) do
				local name = fieldNameAt(st, source, position)
				local present, open = roomFor(st, target, name, 0)
				if present == nil and not open then return explainExcess(st, name, target, path) end
			end
		end
		return nil
	end
	if targetKind ~= KIND.class and targetKind ~= KIND.object then return nil end
	if access.isUnknownShape(st, source) and not hasFlag(st, source, FLAG.INFERRED) then
		return nil
	end

	local isClass = targetKind == KIND.class
	local isC = isClass and isCObject(st, target)
	local missing, mismatch = {}, nil

	if isClass then
		-- Declaration order, own fields first and then each parent's, the way the fit walks them.
		---@param id integer
		---@param level integer
		local function scanClass(id, level)
			if level > 16 then return end
			local def = classDef(st, id)
			if not def then return end
			for index = 1, #def.names do
				local name, wanted = def.names[index], store.defTypeAt(def, index)
				local have = sourceKind == KIND.class and classFieldOf(st, source, name, 0)
					or fieldFind(st, source, name)
				if have then
					if mismatch == nil then
						mismatch = explainFieldValue(st, have, wanted, target, name, depth, path)
					end
				elseif not isC
					and not fieldLearnedOptional(st, id, name)
					and not st:isAssignable(st.nilId or st:nilType(), wanted) then
					if not explainHasName(missing, name) then missing[#missing + 1] = name end
				end
			end
			for index = 1, #def.parentIds do scanClass(def.parentIds[index], level + 1) end
		end
		scanClass(target, 0)
	else
		local count = fieldCount(st, target)
		for index = 1, count do
			local name = fieldNameAt(st, target, index)
			local wanted = fieldTypeAt(st, target, index)
			local have = fieldFind(st, source, name)
			if have then
				if mismatch == nil then
					mismatch = explainFieldValue(st, have, wanted, target, name, depth, path)
				end
			elseif not st:isAssignable(st.nilId or st:nilType(), wanted) then
				if not explainHasName(missing, name) then missing[#missing + 1] = name end
			end
		end
	end

	-- An index signature promises the value every field carries; report the first field that
	-- breaks it at that field.
	local index = indexOf(st, target)
	if index ~= nil and mismatch == nil then
		local wanted = index.type
		if wanted ~= nil and wanted ~= 0 then
			local keyType = access.indexKeyTypeOf(st, target, index)
			local keyKind = keyType and kindOf(st, keyType) or nil
			local textual = keyKind == KIND.string or keyKind == KIND.any
			local numeric = keyKind == KIND.integer or keyKind == KIND.number
			local count = fieldCount(st, source)
			for position = 1, count do
				local name = fieldNameAt(st, source, position)
				local checked = textual or (numeric and name:match("^%d+$") ~= nil)
				if checked then
					local have = fieldTypeAt(st, source, position)
					if not st:isAssignable(have, wanted) then
						mismatch = explainMismatch(st, name, wanted, have, path)
						break
					end
				end
			end
		end
	end

	if #missing > 0 then return explainMissing(st, missing, target, path) end
	if mismatch then return mismatch end

	-- A fresh literal may not carry a field the declared type does not have. A target with an
	-- index signature promises what extra fields hold, so it accepts them.
	-- An interface promises a shape, not a closed one: extra members do not break it.
	if fresh then
		for position = 1, fieldCount(st, source) do
			local name = fieldNameAt(st, source, position)
			local present, open = roomFor(st, target, name, 0)
			if present == nil and not open then return explainExcess(st, name, target, path) end
		end
	end
	return nil
end

--- The first structural reason a fresh constructor literal does not fit `target`. `fresh` also
--- makes an excess field a failure, as TypeScript refuses one on a fresh object literal.
---@param st lye.types.Store
---@param source integer
---@param target integer
---@param fresh boolean?
---@return lye.types.Reason?
local function explain(st, source, target, fresh)
	return explainInto(st, source, target, fresh == true, 0, nil)
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@param depth integer
---@return boolean
local function hasExcess(st, source, target, depth)
	if depth > MAX_EXPLAIN_DEPTH or not access.isInferredShape(st, source) then return false end
	target = explainUnalias(st, target)
	local targetKind = kindOf(st, target)
	if targetKind == KIND.union then
		for index = 1, vecCount(st, 1, target) do
			if hasExcess(st, source, vecAt(st, 1, target, index), depth + 1) then return true end
		end
		return false
	end
	-- An intersection is judged whole: a field one member lacks may be another member's.
	if targetKind ~= KIND.class and targetKind ~= KIND.object and targetKind ~= KIND.intersection then
		return false
	end
	local count = fieldCount(st, source)
	for position = 1, count do
		local name = fieldNameAt(st, source, position)
		local wanted, open = roomFor(st, target, name, 0)
		if wanted == nil then
			if not open then return true end
		else
			local have = fieldTypeAt(st, source, position)
			if access.isInferredShape(st, have) and hasExcess(st, have, wanted, depth + 1) then
				return true
			end
		end
	end
	return false
end

--- Whether a fresh literal, at any depth, spells a field its declared target has no room for.
--- A cheap pre-pass so a literal that fits, with nothing extra, does not build a reason table.
---@param st lye.types.Store
---@param source integer
---@param target integer
---@return boolean
local function anyExcess(st, source, target)
	return hasExcess(st, source, target, 0)
end

compareModule.REASON = REASON
compareModule.explain = explain
compareModule.hasExcess = anyExcess

return compareModule
