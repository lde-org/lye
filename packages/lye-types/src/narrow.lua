--[[
	Narrowing: what a condition proves about a value.

	A union keeps the members that can be the value the branch holds. A narrowed unknown keeps the
	fact on the unknown itself (nil ruled out, or nil and false), which is what a later read sees
	without the type claiming a shape the source never wrote.
]]

local bit = require("bit")
local kind = require("lye-types.kind")
local store = require("lye-types.store")
local access = require("lye-types.access")

local KIND = kind.KIND
local FLAG = kind.FLAG

local Methods = store.Methods
local kindOf = store.kindOf
local flagsOf = store.flagsOf
local vecAt = store.vecAt
local vecCount = store.vecCount
local fieldFind = store.fieldFind
local fieldCount = store.fieldCount
local fieldNameAt = store.fieldNameAt
local fieldTypeAt = store.fieldTypeAt
local indexOf = store.indexOf

local narrow = {}

---@param st lye.types.Store
---@param source integer
---@param isNonNil boolean
---@param isTruthy boolean?
---@return integer
local function narrowed(st, source, isNonNil, isTruthy)
	local flags = bit.band(flagsOf(st, source), FLAG.MUTABLE)
	if isNonNil then flags = flags + FLAG.NONNIL end
	if isTruthy then flags = flags + FLAG.TRUTHY end
	return store.scalarFlags(st, KIND.unknown, flags)
end

---@param st lye.types.Store
---@param id integer
---@return boolean?
local function truthiness(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND["nil"] then return false end
	if typeKind == KIND.never or typeKind == KIND.error then return nil end
	if typeKind == KIND.booleanLiteral then return bit.band(flagsOf(st, id), FLAG.VALUE_TRUE) ~= 0 end
	if typeKind == KIND.boolean then return nil end
	if typeKind == KIND.any or typeKind == KIND.unknown then return nil end
	if typeKind == KIND.union then
		local first
		for index = 1, vecCount(st, 1, id) do
			local known = truthiness(st, vecAt(st, 1, id, index))
			if known == nil then return nil end
			if first == nil then first = known elseif first ~= known then return nil end
		end
		return first
	end
	return true
end

---@param st lye.types.Store
---@param id integer
---@param wantTruthy boolean
---@return integer?
local function narrowTruthiness(st, id, wantTruthy)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.any or typeKind == KIND.error then return id end
	if typeKind == KIND.unknown then
		local flags = flagsOf(st, id)
		if wantTruthy then
			if bit.band(flags, FLAG.TRUTHY) ~= 0 then return id end
			return narrowed(st, id, true, true)
		end
		if bit.band(flags, FLAG.TRUTHY) ~= 0 then return nil end
		if bit.band(flags, FLAG.NONNIL) ~= 0 then return st:booleanLiteral(false) end
		return st:union({ st:nilType(), st:booleanLiteral(false) }, #({ st:nilType(), st:booleanLiteral(false) }))
	end
	if typeKind == KIND.boolean then return st:booleanLiteral(wantTruthy) end
	if typeKind ~= KIND.union then
		local known = truthiness(st, id)
		if known == nil or known == wantTruthy then return id end
		return nil
	end
	local kept = {}
	local changed = false
	for index = 1, vecCount(st, 1, id) do
		local member = vecAt(st, 1, id, index)
		local one = narrowTruthiness(st, member, wantTruthy)
		if one then
			kept[#kept + 1] = one
			if one ~= member then changed = true end
		else
			changed = true
		end
	end
	if #kept == 0 then return nil end
	if not changed then return id end
	return st:union(kept, #(kept))
end

---@param st lye.types.Store
---@param id integer
---@param wantNil boolean
---@return integer?
local function narrowNil(st, id, wantNil)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.any or typeKind == KIND.error then return id end
	if typeKind == KIND.unknown then
		local flags = flagsOf(st, id)
		if wantNil then
			if bit.band(flags, FLAG.NONNIL) ~= 0 or bit.band(flags, FLAG.TRUTHY) ~= 0 then return nil end
			return st:nilType()
		end
		if bit.band(flags, FLAG.NONNIL) ~= 0 or bit.band(flags, FLAG.TRUTHY) ~= 0 then return id end
		return narrowed(st, id, true)
	end
	if typeKind ~= KIND.union then
		local isNil = typeKind == KIND["nil"]
		return isNil == wantNil and id or nil
	end
	local kept = {}
	for index = 1, vecCount(st, 1, id) do
		local member = vecAt(st, 1, id, index)
		if (kindOf(st, member) == KIND["nil"]) == wantNil then kept[#kept + 1] = member end
	end
	if #kept == 0 then return nil end
	return st:union(kept, #(kept))
end

---@param st lye.types.Store
---@param id integer
---@param wanted integer
---@return boolean
local function mayBeLiteral(st, id, wanted)
	if kindOf(st, wanted) == KIND.union then
		for index = 1, vecCount(st, 1, wanted) do
			if mayBeLiteral(st, id, vecAt(st, 1, wanted, index)) then return true end
		end
		return false
	end
	local base = access.baseOfLiteral(st, wanted)
	if not base then return false end
	if id == base then return true end
	local baseKind = kindOf(st, base)
	local typeKind = kindOf(st, id)
	if baseKind == KIND.number then
		if typeKind == KIND.integer then return true end
		if typeKind == KIND.numberLiteral then return id == wanted end
		return false
	end
	if baseKind == KIND.boolean then
		if typeKind == KIND.boolean then return true end
		return typeKind == KIND.booleanLiteral and id == wanted
	end
	if baseKind == KIND.string then
		if typeKind == KIND.string then return true end
		return typeKind == KIND.stringLiteral and id == wanted
	end
	return false
end

---@param st lye.types.Store
---@param id integer
---@param wanted integer?
---@return integer?
local function narrowToType(st, id, wanted)
	if not wanted then return id end
	local loose = st.looseTableId
	if wanted == loose then wanted = st.tableId or st:tableType() end
	if id == loose then id = st.tableId or st:tableType() end
	local typeKind = kindOf(st, id)
	if typeKind == KIND.any or typeKind == KIND.unknown then return wanted end
	if typeKind == KIND.error then return id end
	if typeKind == KIND.boolean and kindOf(st, wanted) == KIND.booleanLiteral then return wanted end
	if typeKind ~= KIND.union then
		return (st:isAssignable(id, wanted) or mayBeLiteral(st, id, wanted)) and id or nil
	end
	local kept = {}
	for index = 1, vecCount(st, 1, id) do
		local member = vecAt(st, 1, id, index)
		if member == loose then member = st.tableId or st:tableType() end
		if kindOf(st, member) == KIND.boolean and kindOf(st, wanted) == KIND.booleanLiteral then
			kept[#kept + 1] = wanted
		elseif st:isAssignable(member, wanted) or mayBeLiteral(st, member, wanted) then
			kept[#kept + 1] = member
		end
	end
	if #kept == 0 then return nil end
	return st:union(kept, #(kept))
end

---@param st lye.types.Store
---@param id integer
---@return integer?
local function primitiveFamily(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.number or typeKind == KIND.integer or typeKind == KIND.numberLiteral then
		return KIND.number
	end
	if typeKind == KIND.boolean or typeKind == KIND.booleanLiteral or typeKind == KIND.bool then
		return KIND.boolean
	end
	if typeKind == KIND.string or typeKind == KIND.stringLiteral then return KIND.string end
	if typeKind == KIND["nil"] or typeKind == KIND.void then return KIND["nil"] end
	if typeKind == KIND.thread or typeKind == KIND.userdata or typeKind == KIND.lightuserdata
		or typeKind == KIND.cdata then return typeKind end
	return nil
end

---@param st lye.types.Store
---@param id integer
---@param wanted integer
---@return boolean
local function disjointPrimitives(st, id, wanted)
	local have, want = primitiveFamily(st, id), primitiveFamily(st, wanted)
	return have ~= nil and want ~= nil and have ~= want
end

---@param st lye.types.Store
---@param id integer
---@param wanted integer?
---@return integer?
local function narrowGuardType(st, id, wanted)
	if not wanted then return id end
	local loose = st.looseTableId
	if wanted == loose then wanted = st.tableId or st:tableType() end
	if id == loose then id = st.tableId or st:tableType() end
	if kindOf(st, wanted) == KIND.extern then return id end
	local typeKind = kindOf(st, id)
	if typeKind == KIND.any or typeKind == KIND.unknown then return wanted end
	if typeKind == KIND.error then return id end
	if typeKind == KIND.boolean and kindOf(st, wanted) == KIND.booleanLiteral then return wanted end
	if st:isAssignable(id, wanted) or mayBeLiteral(st, id, wanted) then return id end
	if typeKind == KIND.union then
		local kept = {}
		for index = 1, vecCount(st, 1, id) do
			local member = vecAt(st, 1, id, index)
			local part
			if kindOf(st, member) == KIND.boolean and kindOf(st, wanted) == KIND.booleanLiteral then
				part = wanted
			elseif st:isAssignable(member, wanted) or mayBeLiteral(st, member, wanted) then
				part = member
			elseif disjointPrimitives(st, member, wanted) then
				part = nil
			else
				part = st:intersection({ member, wanted }, #({ member, wanted }))
			end
			if part ~= nil and kindOf(st, part) ~= KIND.never then kept[#kept + 1] = part end
		end
		if #kept == 0 then return nil end
		return st:union(kept, #(kept))
	end
	if disjointPrimitives(st, id, wanted) then return nil end
	return st:intersection({ id, wanted }, #({ id, wanted }))
end

---@param st lye.types.Store
---@param id integer
---@param value integer
---@return boolean
local function isExactly(st, id, value)
	if kindOf(st, id) == KIND.unknown then return kindOf(st, value) == KIND.unknown end
	local wanted = access.stringValueOf(st, value)
	if wanted then return access.stringValueOf(st, id) == wanted end
	return st:isAssignable(id, value)
end

---@param st lye.types.Store
---@param id integer
---@param unwanted integer?
---@return integer?
local function excludeType(st, id, unwanted)
	if not unwanted then return id end
	if kindOf(st, id) == KIND.error then return id end
	if kindOf(st, unwanted) == KIND.union then
		local held = id
		for index = 1, vecCount(st, 1, unwanted) do
			held = excludeType(st, held, vecAt(st, 1, unwanted, index))
			if held == nil then return nil end
		end
		return held
	end
	local typeKind = kindOf(st, id)
	if typeKind == KIND.unknown or typeKind == KIND.any then
		local flags = flagsOf(st, id)
		if kindOf(st, unwanted) == KIND["nil"] then
			if bit.band(flags, FLAG.NONNIL) ~= 0 or bit.band(flags, FLAG.TRUTHY) ~= 0 then return id end
			return narrowed(st, id, true)
		end
		if kindOf(st, unwanted) == KIND.booleanLiteral then
			if bit.band(flags, FLAG.TRUTHY) ~= 0 then return id end
			if bit.band(flagsOf(st, unwanted), FLAG.VALUE_TRUE) == 0 then return narrowed(st, id, true, true) end
		end
		return id
	end
	if typeKind ~= KIND.union then
		if typeKind == KIND.boolean and kindOf(st, unwanted) == KIND.booleanLiteral then
			return st:booleanLiteral(bit.band(flagsOf(st, unwanted), FLAG.VALUE_TRUE) == 0)
		end
		if isExactly(st, id, unwanted) then return nil end
		return id
	end
	local kept = {}
	for index = 1, vecCount(st, 1, id) do
		local member = vecAt(st, 1, id, index)
		if kindOf(st, member) == KIND.boolean and kindOf(st, unwanted) == KIND.booleanLiteral then
			kept[#kept + 1] = st:booleanLiteral(bit.band(flagsOf(st, unwanted), FLAG.VALUE_TRUE) == 0)
		elseif not isExactly(st, member, unwanted) then
			kept[#kept + 1] = member
		end
	end
	if #kept == 0 then return nil end
	return st:union(kept, #(kept))
end

---@param st lye.types.Store
---@param left integer
---@param right integer
---@return integer
local function combine(st, left, right)
	if store.hasFlag(st, left, FLAG.MUTABLE) then return left end
	if store.hasFlag(st, right, FLAG.MUTABLE) then return right end
	local leftKind, rightKind = kindOf(st, left), kindOf(st, right)
	if leftKind == KIND.unknown then return right end
	if rightKind == KIND.unknown then return left end
	if left == right then return left end
	if access.isUnknownShape(st, left) and st:isAssignable(left, right) then return right end
	if access.isUnknownShape(st, right) and st:isAssignable(right, left) then return left end
	return st:union({ left, right }, #({ left, right }))
end

---@param st lye.types.Store
---@param id integer
---@param wantedKind integer
---@return boolean
local function mayBe(st, id, wantedKind)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.union then
		for index = 1, vecCount(st, 1, id) do
			local member = vecAt(st, 1, id, index)
			local memberKind = kindOf(st, member)
			if memberKind == wantedKind then return true end
			if wantedKind == KIND.string and access.stringValueOf(st, member) then return true end
		end
		return false
	end
	if wantedKind == KIND.string and access.stringValueOf(st, id) then return true end
	return typeKind == wantedKind
end

---@param st lye.types.Store
---@param id integer
---@param name string
---@param want boolean
---@return boolean
local function survivesField(st, id, name, want)
	local typeKind = kindOf(st, id)
	if typeKind ~= KIND.object and typeKind ~= KIND.class then return false end
	local held
	if name:find(".", 1, true) then
		local current = id
		for segment in name:gmatch("[^%.]+") do
			if not current then break end ---@cast current integer
			local currentKind = kindOf(st, current)
			if currentKind ~= KIND.object and currentKind ~= KIND.class then
				current = nil
				break
			end
			---@type integer
			local at = assert(current)
			current = fieldFind(st, at, segment)
		end
		held = current
	else
		held = fieldFind(st, id, name)
	end
	if held == nil then return not want end
	local known = truthiness(st, held)
	if known == nil then return want end
	return known == want
end

---@param st lye.types.Store
---@param id integer
---@param name string
---@param want boolean
---@return integer?
local function narrowField(st, id, name, want)
	if kindOf(st, id) ~= KIND.union then
		local typeKind = kindOf(st, id)
		if typeKind ~= KIND.object and typeKind ~= KIND.class then return id end
		return survivesField(st, id, name, want) and id or nil
	end
	local kept = {}
	for index = 1, vecCount(st, 1, id) do
		local member = vecAt(st, 1, id, index)
		if survivesField(st, member, name, want) then kept[#kept + 1] = member end
	end
	if #kept == 0 then return nil end
	return st:union(kept, #(kept))
end

---@param st lye.types.Store
---@param id integer
---@param text string
---@return integer?
local function narrowTo(st, id, text)
	return narrowToType(st, id, st:parse(text))
end

---@param st lye.types.Store
---@param id integer
---@param text string
---@return integer
local function exclude(st, id, text)
	return excludeType(st, id, st:parse(text)) --[[@as integer]]
end

---@param st lye.types.Store

narrow.narrowed = narrowed
narrow.truthiness = truthiness
narrow.narrowTruthiness = narrowTruthiness
narrow.narrowTruthy = narrowTruthy
narrow.narrowFalsy = narrowFalsy
narrow.nonNil = nonNil
narrow.onlyNil = onlyNil
narrow.filterByTypeName = filterByTypeName
narrow.removeByTypeName = removeByTypeName
narrow.removeSingleton = removeSingleton
narrow.discriminate = discriminate
narrow.intersect = intersect
narrow.widenLiterals = widenLiterals
narrow.widenKinds = widenKinds
narrow.widenObjectFields = widenObjectFields
narrow.withField = withField
narrow.narrowAssigned = narrowAssigned
narrow.castTo = castTo
narrow.narrowNil = narrowNil
narrow.narrowToType = narrowToType
narrow.narrowGuardType = narrowGuardType
narrow.isExactly = isExactly
narrow.excludeType = excludeType
narrow.combine = combine
narrow.mayBe = mayBe
narrow.narrowField = narrowField
narrow.narrowTo = narrowTo
narrow.exclude = exclude

Methods.truthiness = truthiness
---@param st lye.types.Store
---@param id integer
---@return integer?
local function narrowTruthy(st, id)
	return narrowTruthiness(st, id, true)
end

---@param st lye.types.Store
---@param id integer
---@return integer?
local function narrowFalsy(st, id)
	return narrowTruthiness(st, id, false)
end

---@param st lye.types.Store
---@param id integer
---@return integer?
local function nonNil(st, id)
	return narrowNil(st, id, false)
end

---@param st lye.types.Store
---@param id integer
---@return integer?
local function onlyNil(st, id)
	return narrowNil(st, id, true)
end

---@param st lye.types.Store
---@param name string
---@return integer?
local function typeOfName(st, name)
	if name == "nil" then return st:nilType() end
	if name == "function" then return st.functionId end
	if name == "table" then return st:tableType() end
	if kind.SIMPLE[name] then return st:primitive(name) end
	return nil
end

---@param st lye.types.Store
---@param id integer
---@param nameId integer
---@return integer?
local function filterByTypeName(st, id, nameId)
	local wanted = typeOfName(st, store.nameTextOf(st, nameId))
	if not wanted then return id end
	return narrowToType(st, id, wanted)
end

---@param st lye.types.Store
---@param id integer
---@param nameId integer
---@return integer?
local function removeByTypeName(st, id, nameId)
	local unwanted = typeOfName(st, store.nameTextOf(st, nameId))
	if not unwanted then return id end
	return excludeType(st, id, unwanted)
end

---@param st lye.types.Store
---@param id integer
---@param literal integer
---@return integer?
local function removeSingleton(st, id, literal)
	return excludeType(st, id, literal)
end

---@param st lye.types.Store
---@param id integer
---@param fieldNameId integer
---@param literal integer
---@param keep boolean
---@return integer?
local function discriminate(st, id, fieldNameId, literal, keep)
	local name = store.nameTextOf(st, fieldNameId)
	local typeKind = kindOf(st, id)
	if typeKind ~= KIND.union then
		local held = fieldFind(st, id, name)
		local matches = held ~= nil and st:isAssignable(held, literal)
		return matches == keep and id or nil
	end
	local kept = {}
	for index = 1, vecCount(st, 1, id) do
		local member = vecAt(st, 1, id, index)
		local held = fieldFind(st, member, name)
		local matches = held ~= nil and st:isAssignable(held, literal)
		if matches == keep then kept[#kept + 1] = member end
	end
	if #kept == 0 then return nil end
	return st:union(kept, #(kept))
end

---@param st lye.types.Store
---@param id integer
---@param other integer
---@return integer
local function intersect(st, id, other)
	local idKind, otherKind = kindOf(st, id), kindOf(st, other)
	if idKind == KIND.union then
		local kept = {}
		for index = 1, vecCount(st, 1, id) do
			local member = vecAt(st, 1, id, index)
			if st:isAssignable(member, other) then kept[#kept + 1] = member end
		end
		return #kept > 0 and st:union(kept, #(kept)) or st:intersection({ id, other }, #({ id, other }))
	end
	if otherKind == KIND.union then return intersect(st, other, id) end
	return st:intersection({ id, other }, #({ id, other }))
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function widenLiteral(st, id)
	return access.baseOfLiteral(st, id) or id
end

--- A literal's base, and `integer` as `number`: the kinds a mutable local may come to hold.
---@param st lye.types.Store
---@param id integer
---@return integer
local function widenOne(st, id)
	if kindOf(st, id) == KIND.integer then return st:numberType() end
	return widenLiteral(st, id)
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function widenLiterals(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.fn and store.hasFlag(st, id, FLAG.PACK) then
		-- A bound pack widens each of its types, as each would widen bound alone.
		local count = vecCount(st, 2, id)
		local members, changed = {}, false
		for index = 1, count do
			local member = vecAt(st, 2, id, index)
			members[index] = widenLiterals(st, member)
			if members[index] ~= member then changed = true end
		end
		if not changed then return id end
		return st:pack(members, count, store.hasFlag(st, id, FLAG.SPREAD))
	end
	-- Only literals widen: a written `integer` is a type the value was declared with.
	if typeKind ~= KIND.union then return widenLiteral(st, id) end
	local changed = false
	local members = {}
	for index = 1, vecCount(st, 1, id) do
		local member = vecAt(st, 1, id, index)
		local widened = widenLiteral(st, member)
		members[index] = widened
		if widened ~= member then changed = true end
	end
	if not changed then return id end
	return st:union(members, #(members))
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function widenKinds(st, id)
	local typeKind = kindOf(st, id)
	if typeKind ~= KIND.union then return widenOne(st, id) end
	local members = {}
	for index = 1, vecCount(st, 1, id) do
		members[index] = widenOne(st, vecAt(st, 1, id, index))
	end
	return st:union(members, #(members))
end

---@param st lye.types.Store
---@param objectId integer
---@param nameId integer
---@param fieldType integer
---@return integer
local function withField(st, objectId, nameId, fieldType)
	local name = store.nameTextOf(st, nameId)
	local fields = {}
	if kindOf(st, objectId) == KIND.object then
		for index = 1, fieldCount(st, objectId) do
			fields[fieldNameAt(st, objectId, index)] = fieldTypeAt(st, objectId, index)
		end
		local flags = bit.band(flagsOf(st, objectId), FLAG.INFERRED)
		fields[name] = fieldType
		return st:object(fields, indexOf(st, objectId), flags)
	end
	fields[name] = fieldType
	return st:object(fields, nil, FLAG.INFERRED)
end

---@param st lye.types.Store
---@param declared integer
---@param assigned integer
---@return integer
local function narrowAssigned(st, declared, assigned)
	local assignedKind = kindOf(st, assigned)
	if assignedKind == KIND.unknown or assignedKind == KIND.any then return declared end
	if kindOf(st, declared) == KIND.unknown then return assigned end
	if st:isAssignable(assigned, declared) then return assigned end
	return declared
end

--- Widen the single literals a constructor wrote into a shape's fields. A union of literals is
--- kept: it names the tag values the value may be, which is what a declared shape is read
--- against. A field already widened, or a declared shape, is unchanged.
---@param st lye.types.Store
---@param id integer
---@return integer
local function widenObjectFields(st, id)
	if kindOf(st, id) ~= KIND.object or bit.band(flagsOf(st, id), FLAG.INFERRED) == 0 then return id end
	local count = fieldCount(st, id)
	local fields, changed = {}, false
	for index = 1, count do
		local name = fieldNameAt(st, id, index)
		local held = fieldTypeAt(st, id, index)
		-- A field naming several literals is the value's tag set; only a single literal widens.
		local widened = kindOf(st, held) == KIND.union and held or widenLiterals(st, held)
		fields[name] = widened
		if widened ~= held then changed = true end
	end
	if not changed then return id end
	return st:object(fields, indexOf(st, id), FLAG.INFERRED)
end

--- What a `---@cast` makes a name: `+T` adds T to the type, `-T` removes it, and a plain T
--- replaces what the name was. A negative cast that removes everything leaves the old type, since
--- an empty type is not a useful answer to a check that follows it.
---@param st lye.types.Store
---@param from integer
---@param spec integer|{ op: string?, marker: string?, type: integer }|string
---@param replacement integer?
---@return integer
local function castTo(st, from, spec, replacement)
	local wanted, op
	if type(spec) == "number" then
		wanted = spec
	elseif type(spec) == "table" then
		wanted = spec.type
		op = spec.op or spec.marker
	elseif type(spec) == "string" then
		op = spec
		wanted = replacement
	end
	if not wanted or wanted == 0 then return from end
	if op == "+" then return st:union({ from, wanted }, #({ from, wanted })) end
	if op == "-" then return excludeType(st, from, wanted) or from end
	return wanted
end

Methods.narrowTruthiness = narrowTruthiness
Methods.narrowTruthy = narrowTruthy
Methods.narrowFalsy = narrowFalsy
Methods.nonNil = nonNil
Methods.onlyNil = onlyNil
Methods.filterByTypeName = filterByTypeName
Methods.removeByTypeName = removeByTypeName
Methods.removeSingleton = removeSingleton
Methods.discriminate = discriminate
Methods.intersect = intersect
Methods.widenLiterals = widenLiterals
Methods.widenKinds = widenKinds
Methods.widenObjectFields = widenObjectFields
Methods.withField = withField
Methods.narrowAssigned = narrowAssigned
Methods.castTo = castTo
Methods.narrowNil = narrowNil
Methods.narrowToType = narrowToType
Methods.narrowGuardType = narrowGuardType
Methods.isExactly = isExactly
Methods.excludeType = excludeType
Methods.combine = combine
Methods.mayBe = mayBe
Methods.narrowField = narrowField
Methods.narrowTo = narrowTo
Methods.exclude = exclude

return narrow
