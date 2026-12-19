--[[
	The constructors of primitives, literals, unions, intersections and arrays.

	Every constructor normalizes its input and interns the result. The builtin primitives are
	fixed rows. A union or an intersection of two members, an array and a literal are hashed and
	looked up inline, with no loop and no table; longer member lists are flattened, sorted and
	deduplicated in module-level scratch arrays.
]]

local bit = require("bit")
local kind = require("lye-types.kind")
local store = require("lye-types.store")

local KIND = kind.KIND
local FLAG = kind.FLAG
local BUILTIN = store.BUILTIN
local Methods = store.Methods

local band, tobit, bxor, rshift, rol = bit.band, bit.tobit, bit.bxor, bit.rshift, bit.rol
local HASH_SEED, MIX_CONSTANT = store.HASH_SEED, store.MIX_CONSTANT
local global = store.global
local mix = store.mix
local hashStart = store.hashStart
local internSmall = store.internSmall
local internSmall5 = store.internSmall5
local intern = store.intern
local kindOf = store.kindOf
local flagsOf = store.flagsOf
local hashOf = store.hashOf
local wordAt = store.wordAt
local canonicalKey = store.canonicalKey

--- A total order over members that does not depend on allocation: two processes that hold the
--- same row set order a union the same way. A union's answers (which branch a relation reports,
--- the bytes a cache entry carries) must not change because the rows were interned in another
--- order. `hashOf` is one array read; the structural and canonical keys are the memoized
--- tie-breakers and are built only when two hashes collide.
---@param st lye.types.Store
---@param left integer
---@param right integer
---@return boolean
local function memberLess(st, left, right)
	if left == right then return false end
	local leftHash, rightHash = hashOf(st, left), hashOf(st, right)
	if leftHash ~= rightHash then return leftHash < rightHash end
	-- A structural key built recursively is not safe to compare for rows whose sub-rows were
	-- interned in another order; the canonical bytes name declarations and sort sets so two
	-- stores holding the same rows agree.
	return canonicalKey(st, left) < canonicalKey(st, right)
end

---@type lye.types.ffi.doubleBits
local DOUBLE = store.DOUBLE

local NIL = BUILTIN[KIND["nil"]]
local BOOLEAN = BUILTIN[KIND.boolean]
local NUMBER = BUILTIN[KIND.number]
local STRING = BUILTIN[KIND.string]
local UNKNOWN = BUILTIN[KIND.unknown]
local NEVER = BUILTIN[KIND.never]

---@param typeKind integer
---@param flags integer
---@return integer
local function flagged(typeKind, flags)
	if flags == 0 then return BUILTIN[typeKind] --[[@as integer]] end
	return internSmall(global, typeKind, flags, hashStart(typeKind, flags), 0, 0, 0, 0)
end

---@param st lye.types.Store
---@param name string
---@return integer
local function base(st, name)
	local typeKind = KIND[name]
	if typeKind and kind.SIMPLE[name] then return BUILTIN[typeKind] --[[@as integer]] end
	local text = store.nameId(st, name)
	return internSmall(st, KIND.extern, 0, mix(hashStart(KIND.extern, 0), store.nameHashOf(st, text)), 1, text, 0, 0)
end

---@param st lye.types.Store
---@param typeKind integer
---@param text string
---@return integer
local function named(st, typeKind, text)
	local name = store.nameId(st, text)
	return internSmall(st, typeKind, 0, mix(hashStart(typeKind, 0), store.nameHashOf(st, name)), 1, name, 0, 0)
end

---@param st lye.types.Store
---@param text string
---@return integer
local function stringLiteral(st, text)
	local name = store.nameId(st, text)
	local start = tobit(bxor(rol(HASH_SEED, 7), KIND.stringLiteral) + MIX_CONSTANT)
	start = tobit(bxor(rol(start, 7), 0) + MIX_CONSTANT)
	local hash = tobit(bxor(rol(start, 7), store.nameHashOf(st, name)) + MIX_CONSTANT)
	return internSmall(st, KIND.stringLiteral, 0, hash, 1, name, 0, 0)
end

---@param st lye.types.Store
---@param value boolean
---@return integer
local function booleanLiteral(st, value)
	local flags = value and FLAG.VALUE_TRUE or 0
	return internSmall(st, KIND.booleanLiteral, flags, hashStart(KIND.booleanLiteral, flags), 0, 0, 0, 0)
end

--- A number literal keeps its written spelling: `0x10` and `16` are two types that print as written.
---@param st lye.types.Store
---@param value number
---@param written string?
---@return integer
local function numberLiteral(st, value, written)
	local text = store.nameId(st, written or tostring(value))
	DOUBLE.d = value
	local low, high = DOUBLE.u[0] --[[@as integer]], DOUBLE.u[1] --[[@as integer]]
	local hash = mix(mix(mix(hashStart(KIND.numberLiteral, 0), store.nameHashOf(st, text)), low), high)
	return internSmall(st, KIND.numberLiteral, 0, hash, 3, text, low, high)
end

--- A one-child row: an array, a length or a key set.
---@param st lye.types.Store
---@param typeKind integer
---@param child integer
---@return integer
local function single(st, typeKind, child)
	local hash = mix(hashStart(typeKind, 0), hashOf(st, child))
	return internSmall(st, typeKind, 0, hash, 1, child, 0, 0)
end

---@param st lye.types.Store
---@param inner integer
---@return integer
local function array(st, inner)
	return single(st, KIND.array, inner)
end

--- A union or an intersection of two members, `low < high`.
---@param st lye.types.Store
---@param typeKind integer
---@param low integer
---@param high integer
---@return integer
local function pairOf(st, typeKind, low, high)
	local lowHash = hashOf(st, low)
	local lowValue = tobit(bxor(lowHash, rshift(lowHash, 16)) * 0x45D9)
	lowValue = tobit(bxor(lowValue, rshift(lowValue, 13)))
	local highHash = hashOf(st, high)
	local highValue = tobit(bxor(highHash, rshift(highHash, 16)) * 0x45D9)
	highValue = tobit(bxor(highValue, rshift(highValue, 13)))
	local members = tobit(lowValue + highValue)
	local start = tobit(bxor(rol(HASH_SEED, 7), typeKind) + MIX_CONSTANT)
	start = tobit(bxor(rol(start, 7), 0) + MIX_CONSTANT)
	start = tobit(bxor(rol(start, 7), 2) + MIX_CONSTANT)
	local hash = tobit(bxor(rol(start, 7), members) + MIX_CONSTANT)
	return internSmall(st, typeKind, 0, hash, 3, 2, low, high)
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function narrowingRank(st, id)
	local flags = flagsOf(st, id)
	if band(flags, FLAG.TRUTHY) ~= 0 then return 2 end
	if band(flags, FLAG.NONNIL) ~= 0 then return 1 end
	return 0
end

--- The kinds a union rule has to look at; two members of other kinds go straight to interning.
---@type table<integer, boolean>
local ABSORBING = {}
for _, absorbing in ipairs({
	KIND.error, KIND.any, KIND.unknown, KIND.never, KIND.number, KIND.integer, KIND.boolean,
	KIND.string, KIND.numberLiteral, KIND.booleanLiteral, KIND.stringLiteral,
}) do
	ABSORBING[absorbing] = true
end

---@type table<integer, integer>
local BASE_OF = {
	[KIND.numberLiteral] = KIND.number,
	[KIND.booleanLiteral] = KIND.boolean,
	[KIND.stringLiteral] = KIND.string,
}

--- The kinds a fast union path must leave to `unionSlow`.
---@type table<integer, boolean>
local SPECIAL = {}
for _, specialKind in ipairs({ KIND.error, KIND.any, KIND.unknown, KIND.never }) do
	SPECIAL[specialKind] = true
end

---@param xKind integer
---@param yKind integer
---@return boolean
local function absorbs(xKind, yKind)
	if BASE_OF[yKind] == xKind then return true end
	if xKind == KIND.number and (yKind == KIND.integer or yKind == KIND.numberLiteral) then return true end
	if xKind == KIND.integer and yKind == KIND.numberLiteral then return true end
	return false
end

--- Of two `error` members the one a work cap produced wins, so the cap is never forgotten.
---@param st lye.types.Store
---@param left integer
---@param right integer
---@return integer
local function errorOf(st, left, right)
	if kindOf(st, left) == KIND.error and band(flagsOf(st, left), FLAG.CAPPED) ~= 0 then return left end
	if kindOf(st, right) == KIND.error and band(flagsOf(st, right), FLAG.CAPPED) ~= 0 then return right end
	if kindOf(st, left) == KIND.error then return left end
	return right
end

---@param st lye.types.Store
---@param x integer
---@param y integer
---@param xKind integer
---@param yKind integer
---@return integer
local function union2Absorbing(st, x, y, xKind, yKind)
	if xKind == KIND.error or yKind == KIND.error then return errorOf(st, x, y) end
	if xKind == KIND.any then return yKind == KIND.unknown ? y : x end
	if yKind == KIND.any then return xKind == KIND.unknown ? x : y end
	if xKind == KIND.unknown and yKind == KIND.unknown then
		return narrowingRank(st, x) <= narrowingRank(st, y) ? x : y
	end
	if xKind == KIND.unknown then return x end
	if yKind == KIND.unknown then return y end
	if xKind == KIND.never then return y end
	if yKind == KIND.never then return x end
	if BASE_OF[xKind] == yKind then return y end
	if BASE_OF[yKind] == xKind then return x end
	if xKind == KIND.number and (yKind == KIND.integer or yKind == KIND.numberLiteral) then return x end
	if yKind == KIND.number and (xKind == KIND.integer or xKind == KIND.numberLiteral) then return y end
	-- An integral literal is a runtime number, so it widens to `number` beside a written
	-- `integer` rather than being held by it; the union is then the number's.
	if xKind == KIND.integer and yKind == KIND.numberLiteral then return st:numberType() end
	if yKind == KIND.integer and xKind == KIND.numberLiteral then return st:numberType() end
	return memberLess(st, x, y) and pairOf(st, KIND.union, x, y) or pairOf(st, KIND.union, y, x)
end

--- The union of two members that are not unions themselves.
---@param st lye.types.Store
---@param x integer
---@param y integer
---@return integer
local function union2(st, x, y)
	if x == y then return x end
	local xKind, yKind = kindOf(st, x), kindOf(st, y)
	if ABSORBING[xKind] or ABSORBING[yKind] then return union2Absorbing(st, x, y, xKind, yKind) end
	return memberLess(st, x, y) and pairOf(st, KIND.union, x, y) or pairOf(st, KIND.union, y, x)
end

local flat, stack, pair, words = {}, {}, {}, {}

---@param st lye.types.Store
---@param count integer
local function sortFlat(st, count)
	for index = 2, count do
		local value = flat[index]
		local at = index - 1
		while at >= 1 and memberLess(st, value, flat[at]) do
			flat[at + 1] = flat[at]
			at = at - 1
		end
		flat[at + 1] = value
	end
end

---@param count integer
---@return integer
local function dedupeFlat(count)
	local kept = 0
	for index = 1, count do
		local member = flat[index]
		if kept == 0 or flat[kept] ~= member then
			kept = kept + 1
			flat[kept] = member
		end
	end
	return kept
end

--- Push a list's members on the flattening stack, last first, so they pop in order.
---@param st lye.types.Store
---@param typeKind integer
---@param members integer[]
---@param count integer
---@return integer
local function flatten(st, typeKind, members, count)
	local depth = 0
	for index = count, 1, -1 do
		depth = depth + 1
		stack[depth] = members[index]
	end
	local flatCount = 0
	while depth > 0 do
		local member = stack[depth] --[[@as integer]]
		depth = depth - 1
		if kindOf(st, member) == typeKind then
			for index = wordAt(st, member, 0), 1, -1 do
				depth = depth + 1
				stack[depth] = wordAt(st, member, index)
			end
		else
			flatCount = flatCount + 1
			flat[flatCount] = member
		end
	end
	return flatCount
end

--- Intern `flat[1 .. count]`, sorted and deduplicated, as a list row.
---@param st lye.types.Store
---@param typeKind integer
---@param count integer
---@return integer
local function internFlat(st, typeKind, count)
	if count == 2 then return pairOf(st, typeKind, flat[1], flat[2]) end
	words[1] = count
	for index = 1, count do words[index + 1] = flat[index] end
	return intern(st, typeKind, 0, words, count + 1)
end

--- Drop the members a wider member of the union already holds: a literal under its base, an
--- integer under number. An integral literal beside a written `integer` widens to `number` first,
--- because `integer` is only an annotation and the runtime value is a number.
---@param st lye.types.Store
---@param count integer
---@return integer count
---@return boolean rewrote whether a member was replaced by one whose canonical position differs
local function absorbIntoBases(st, count)
	local hasNumber, hasInteger, hasLiteralNumber, hasBoolean, hasString = false, false, false, false, false
	for index = 1, count do
		local memberKind = kindOf(st, flat[index])
		if memberKind == KIND.number then hasNumber = true
		elseif memberKind == KIND.integer then hasInteger = true
		elseif memberKind == KIND.numberLiteral then hasLiteralNumber = true
		elseif memberKind == KIND.boolean then hasBoolean = true
		elseif memberKind == KIND.string then hasString = true end
	end
	local rewrote = false
	if hasInteger and hasLiteralNumber and not hasNumber then
		hasNumber = true
		for index = 1, count do
			if kindOf(st, flat[index]) == KIND.numberLiteral then
				flat[index] = st:numberType()
				rewrote = true
				break
			end
		end
	end
	if not (hasNumber or hasInteger or hasBoolean or hasString) then return count, false end
	local kept = 0
	for index = 1, count do
		local member = flat[index] --[[@as integer]]
		local memberKind = kindOf(st, member)
		local isHeld = (memberKind == KIND.numberLiteral and hasNumber)
			or (memberKind == KIND.booleanLiteral and hasBoolean)
			or (memberKind == KIND.stringLiteral and hasString)
			or (memberKind == KIND.integer and hasNumber)
		if not isHeld then
			kept = kept + 1
			flat[kept] = member
		end
	end
	return kept, rewrote
end

--- Sort three members with a sorting network.
---@param st lye.types.Store
---@param a integer
---@param b integer
---@param c integer
---@return integer
---@return integer
---@return integer
local function sort3(st, a, b, c)
	if memberLess(st, b, a) then a, b = b, a end
	if memberLess(st, c, b) then b, c = c, b end
	if memberLess(st, b, a) then a, b = b, a end
	return a, b, c
end

---@param st lye.types.Store
---@param a integer
---@param b integer
---@param c integer
---@param d integer
---@return integer
---@return integer
---@return integer
---@return integer
local function sort4(st, a, b, c, d)
	if memberLess(st, b, a) then a, b = b, a end
	if memberLess(st, d, c) then c, d = d, c end
	if memberLess(st, c, a) then a, c = c, a end
	if memberLess(st, d, b) then b, d = d, b end
	if memberLess(st, c, b) then b, c = c, b end
	return a, b, c, d
end

---@param st lye.types.Store
---@param count integer
---@param w1 integer
---@param w2 integer
---@param w3 integer
---@return integer
local function union3(st, count, w1, w2, w3)
	local h1 = hashOf(st, w1)
	local v1 = tobit(bxor(h1, rshift(h1, 16)) * 0x45D9)
	v1 = tobit(bxor(v1, rshift(v1, 13)))
	local h2 = hashOf(st, w2)
	local v2 = tobit(bxor(h2, rshift(h2, 16)) * 0x45D9)
	v2 = tobit(bxor(v2, rshift(v2, 13)))
	local h3 = hashOf(st, w3)
	local v3 = tobit(bxor(h3, rshift(h3, 16)) * 0x45D9)
	v3 = tobit(bxor(v3, rshift(v3, 13)))
	local sum = tobit(v1 + v2 + v3)
	local start = tobit(bxor(rol(HASH_SEED, 7), KIND.union) + MIX_CONSTANT)
	start = tobit(bxor(rol(start, 7), 0) + MIX_CONSTANT)
	start = tobit(bxor(rol(start, 7), count) + MIX_CONSTANT)
	local hash = tobit(bxor(rol(start, 7), sum) + MIX_CONSTANT)
	return internSmall5(st, KIND.union, 0, hash, count + 1, count, w1, w2, w3, 0)
end

---@param st lye.types.Store
---@param count integer
---@param w1 integer
---@param w2 integer
---@param w3 integer
---@param w4 integer
---@return integer
local function union4(st, count, w1, w2, w3, w4)
	local h1 = hashOf(st, w1)
	local v1 = tobit(bxor(h1, rshift(h1, 16)) * 0x45D9)
	v1 = tobit(bxor(v1, rshift(v1, 13)))
	local h2 = hashOf(st, w2)
	local v2 = tobit(bxor(h2, rshift(h2, 16)) * 0x45D9)
	v2 = tobit(bxor(v2, rshift(v2, 13)))
	local h3 = hashOf(st, w3)
	local v3 = tobit(bxor(h3, rshift(h3, 16)) * 0x45D9)
	v3 = tobit(bxor(v3, rshift(v3, 13)))
	local h4 = hashOf(st, w4)
	local v4 = tobit(bxor(h4, rshift(h4, 16)) * 0x45D9)
	v4 = tobit(bxor(v4, rshift(v4, 13)))
	local sum = tobit(v1 + v2 + v3 + v4)
	local start = tobit(bxor(rol(HASH_SEED, 7), KIND.union) + MIX_CONSTANT)
	start = tobit(bxor(rol(start, 7), 0) + MIX_CONSTANT)
	start = tobit(bxor(rol(start, 7), count) + MIX_CONSTANT)
	local hash = tobit(bxor(rol(start, 7), sum) + MIX_CONSTANT)
	return internSmall5(st, KIND.union, 0, hash, count + 1, count, w1, w2, w3, w4)
end

---@param st lye.types.Store
---@param count integer
---@param members integer[]
---@return integer?
local function unionFast(st, count, members)
	if count == 3 then
		local k1, k2, k3 = kindOf(st, members[1] --[[@as integer]]), kindOf(st, members[2] --[[@as integer]]), kindOf(st, members[3] --[[@as integer]])
		if k1 == KIND.union or k2 == KIND.union or k3 == KIND.union
			or SPECIAL[k1] or SPECIAL[k2] or SPECIAL[k3] then return nil end
		if absorbs(k1, k2) or absorbs(k1, k3) or absorbs(k2, k1)
			or absorbs(k2, k3) or absorbs(k3, k1) or absorbs(k3, k2) then return nil end
		local a, b, c = sort3(st, members[1] --[[@as integer]], members[2] --[[@as integer]], members[3] --[[@as integer]])
		if a == b then
			if b == c then return a end
			return union2(st, a, c)
		end
		if b == c then return union2(st, a, b) end
		if a == c then return union2(st, a, b) end
		return union3(st, 3, a, b, c)
	end
	local k1, k2, k3, k4 = kindOf(st, members[1] --[[@as integer]]), kindOf(st, members[2] --[[@as integer]]),
		kindOf(st, members[3] --[[@as integer]]), kindOf(st, members[4] --[[@as integer]])
	if k1 == KIND.union or k2 == KIND.union or k3 == KIND.union or k4 == KIND.union
		or SPECIAL[k1] or SPECIAL[k2] or SPECIAL[k3] or SPECIAL[k4] then return nil end
	if absorbs(k1, k2) or absorbs(k1, k3) or absorbs(k1, k4)
		or absorbs(k2, k1) or absorbs(k2, k3) or absorbs(k2, k4)
		or absorbs(k3, k1) or absorbs(k3, k2) or absorbs(k3, k4)
		or absorbs(k4, k1) or absorbs(k4, k2) or absorbs(k4, k3) then return nil end
	local flat = stack
	local a, b, c, d = sort4(st, members[1] --[[@as integer]], members[2] --[[@as integer]], members[3] --[[@as integer]], members[4] --[[@as integer]])
	if a == b then
		if b == c then
			if c == d then return a end
			return union3(st, 3, a, c, d)
		end
		if c == d then return union3(st, 3, a, c, d) end
		flat[1], flat[2], flat[3] = a, c, d
		return unionFast(st, 3, flat) or unionSlow(st, flat, 3)
	end
	if b == c then
		if c == d then return union3(st, 3, a, b, d) end
		flat[1], flat[2], flat[3] = a, b, d
		return unionFast(st, 3, flat) or unionSlow(st, flat, 3)
	end
	if c == d then
		flat[1], flat[2], flat[3] = a, b, c
		return unionFast(st, 3, flat) or unionSlow(st, flat, 3)
	end
	return union4(st, 4, a, b, c, d)
end

--- The union of `members[1 .. count]`, any of which may be a union.
---@param st lye.types.Store
---@param members integer[]
---@param count integer
---@return integer
local function unionSlow(st, members, count)
	local flatCount = flatten(st, KIND.union, members, count)
	local unknown, kept, errorMember = 0, 0, 0
	for index = 1, flatCount do
		local member = flat[index]
		local memberKind = kindOf(st, member)
		if memberKind == KIND.error then
			if errorMember == 0 then errorMember = member end
			if band(flagsOf(st, member), FLAG.CAPPED) ~= 0 then return member end
		elseif memberKind == KIND.any then
			for rest = index + 1, flatCount do
				local restMember = flat[rest]
				local restKind = kindOf(st, restMember)
				if restKind == KIND.error then
					if band(flagsOf(st, restMember), FLAG.CAPPED) ~= 0 then return restMember end
					if errorMember == 0 then errorMember = restMember end
				elseif restKind == KIND.unknown then
					-- `unknown` is the top whichever side of `any` its id sorts on.
					if unknown == 0 or narrowingRank(st, restMember) < narrowingRank(st, unknown) then
						unknown = restMember
					end
				end
			end
			if errorMember ~= 0 then return errorMember end
			return unknown ~= 0 ? unknown : member
		elseif memberKind == KIND.unknown then
			if unknown == 0 or narrowingRank(st, member) < narrowingRank(st, unknown) then unknown = member end
		elseif memberKind ~= KIND.never then
			kept = kept + 1
			flat[kept] = member
		end
	end
	if errorMember ~= 0 then return errorMember end
	if unknown ~= 0 then return unknown end
	sortFlat(st, kept)
	local absorbed, rewrote = absorbIntoBases(st, kept)
	-- A literal replaced by `number` moved: sort only when absorption rewrote a member, so the
	-- row is the same one a direct `number|...` union interns.
	if rewrote then sortFlat(st, absorbed) end
	kept = dedupeFlat(absorbed)
	if kept == 0 then return NEVER end
	if kept == 1 then return flat[1] end
	return internFlat(st, KIND.union, kept)
end

--- The union of `members[1 .. count]`.
---@param st lye.types.Store
---@param members integer[]
---@param count integer
---@return integer
local function unionOf(st, members, count)
	if count == 0 then return NEVER end
	if count == 1 then return members[1] --[[@as integer]] end
	if count == 2 then
		local first, second = members[1] --[[@as integer]], members[2] --[[@as integer]]
		if kindOf(st, first) ~= KIND.union and kindOf(st, second) ~= KIND.union then
			return union2(st, first, second)
		end
	elseif count == 3 or count == 4 then
		local fast = unionFast(st, count, members)
		if fast then return fast end
	end
	return unionSlow(st, members, count)
end

--- The union of `count` members. The count is explicit: callers reuse scratch lists, and a
--- length read would silently include entries an earlier computation left past its own end.
---@param st lye.types.Store
---@param members integer[]
---@return integer
local function union(st, members)
	return unionOf(st, members, #members)
end

--- The union of two types, either of which may be a union.
---@param st lye.types.Store
---@param x integer
---@param y integer
---@return integer
local function unionPair(st, x, y)
	if kindOf(st, x) ~= KIND.union and kindOf(st, y) ~= KIND.union then return union2(st, x, y) end
	-- `flatten` consumes its member list through `stack`, so the pair needs its own buffer.
	pair[1], pair[2] = x, y
	return unionSlow(st, pair, 2)
end

--- Declared shapes meet field by field: `{ a: A } & { b: B }` is `{ a: A, b: B }`, so a read or a
--- literal meets one closed shape instead of each part missing the other's fields. A shared name
--- holds both types at once. Two index signatures do not combine into one, so those stay apart.
---@param st lye.types.Store
---@param kept integer the canonical members at the front of `flat`
---@return integer? merged nil when fewer than two shapes can merge
local function mergeShapes(st, kept)
	local shapes, others = {}, {}
	for index = 1, kept do
		local member = flat[index] --[[@as integer]]
		if kindOf(st, member) == KIND.object and band(flagsOf(st, member), FLAG.INFERRED) == 0 then
			shapes[#shapes + 1] = member
		else
			others[#others + 1] = member
		end
	end
	if #shapes < 2 then return nil end
	local fields, signature = {}, nil
	for position = 1, #shapes do
		local shape = shapes[position]
		local one = store.indexOf(st, shape)
		if one then
			if signature then return nil end
			signature = one
		end
		for field = 1, store.fieldCount(st, shape) do
			local name = store.fieldNameAt(st, shape, field)
			local value = store.fieldTypeAt(st, shape, field)
			local held = fields[name]
			fields[name] = held and st:intersection({ held, value }) or value
		end
	end
	local merged = st:object(fields, signature)
	if #others == 0 then return merged end
	others[#others + 1] = merged
	return st:intersection(others)
end

--- `error` absorbs an intersection as it does a union; `never` and `any` decide it; `unknown` is
--- the identity.
---@param st lye.types.Store
---@param members integer[]
---@param count integer
---@return integer
local function intersectionOf(st, members, count)
	if count == 0 then return UNKNOWN end
	if count == 1 then return members[1] --[[@as integer]] end
	local flatCount = flatten(st, KIND.intersection, members, count)
	local kept, decided, errorMember = 0, 0, 0
	for index = 1, flatCount do
		local member = flat[index] --[[@as integer]]
		local memberKind = kindOf(st, member)
		if memberKind == KIND.error then
			if errorMember == 0 then errorMember = member end
			if band(flagsOf(st, member), FLAG.CAPPED) ~= 0 then return member end
		elseif memberKind == KIND.never or memberKind == KIND.any then
			if decided == 0 or memberKind == KIND.never then decided = member end
		elseif memberKind ~= KIND.unknown then
			kept = kept + 1
			flat[kept] = member
		end
	end
	if errorMember ~= 0 then return errorMember end
	if decided ~= 0 then return decided end
	if kept == 0 then return UNKNOWN end
	sortFlat(st, kept)
	kept = dedupeFlat(kept)
	if kept == 1 then return flat[1] --[[@as integer]] end
	local merged = mergeShapes(st, kept)
	if merged then return merged end
	return internFlat(st, KIND.intersection, kept)
end

---@param st lye.types.Store
---@param members integer[]
---@return integer
local function intersection(st, members)
	return intersectionOf(st, members, #members)
end

--- The number of members an intersection carries, in the same style as `vecCount` for a union.
---@param st lye.types.Store
---@param id integer
---@return integer
local function memberCount(st, id)
	return wordAt(st, id, 0)
end

--- The `index`th member of an intersection, in the same style as `vecAt` for a union. Member
--- types are stored in the row's payload words, so this is a direct read.
---@param st lye.types.Store
---@param id integer
---@param index integer
---@return integer
local function memberAt(st, id, index)
	return wordAt(st, id, index)
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function elementOf(st, id)
	return wordAt(st, id, 0)
end

---@param st lye.types.Store
---@param id integer
---@return integer?
local function baseOfLiteral(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.numberLiteral then return NUMBER end
	if typeKind == KIND.booleanLiteral then return BOOLEAN end
	if typeKind == KIND.stringLiteral then return STRING end
	return nil
end

---@param st lye.types.Store
---@param id integer
---@return string?
local function stringValueOf(st, id)
	if kindOf(st, id) ~= KIND.stringLiteral then return nil end
	return store.textOf(st, id)
end

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isTrueLiteral(st, id)
	return band(flagsOf(st, id), FLAG.VALUE_TRUE) ~= 0
end

Methods.array = array
Methods.union = union
Methods.union2 = unionPair
Methods.intersection = intersection
Methods.memberCount = memberCount
Methods.memberAt = memberAt
Methods.numberLiteral = numberLiteral
Methods.stringLiteral = stringLiteral
Methods.booleanLiteral = booleanLiteral
Methods.valueOf = store.valueOf
Methods.textOf = store.textOf

return {
	NIL = NIL,
	BOOLEAN = BOOLEAN,
	NUMBER = NUMBER,
	INTEGER = BUILTIN[KIND.integer],
	STRING = STRING,
	ANY = BUILTIN[KIND.any],
	UNKNOWN = UNKNOWN,
	NEVER = NEVER,
	ERROR = BUILTIN[KIND.error],
	VOID = BUILTIN[KIND.void],
	TABLE = BUILTIN[KIND.table],
	MUTABLE_UNKNOWN = flagged(KIND.unknown, FLAG.MUTABLE),
	CAPPED_ERROR = flagged(KIND.error, FLAG.CAPPED),
	flagged = flagged,
	base = base,
	named = named,
	booleanLiteral = booleanLiteral,
	stringLiteral = stringLiteral,
	numberLiteral = numberLiteral,
	valueOf = store.valueOf,
	textOf = store.textOf,
	single = single,
	array = array,
	union = union,
	unionOf = unionOf,
	unionPair = unionPair,
	intersection = intersection,
	intersectionOf = intersectionOf,
	memberCount = memberCount,
	memberAt = memberAt,
	elementOf = elementOf,
	baseOfLiteral = baseOfLiteral,
	stringValueOf = stringValueOf,
	isTrueLiteral = isTrueLiteral,
}
