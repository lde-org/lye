--[[
	Assignability.

	`isAssignable(source, target)` answers whether every value of the source fits the target. The
	answer is cached by one number, `source * 2^26 + target`: a pair of global ids lives in the
	global store's cache for the session, and a pair that involves a local id lives in the local
	store's cache and dies with it.

	Recursion is stopped by a per-query in-progress set. An in-progress pair is assumed to fit
	while it is being worked out; once the answer is known it is recorded, so a pair that failed
	is never answered true by a later branch. Comparisons never change an operand. The depth cap
	answers false, not true.
]]

local kind = require("lye-types.kind")
local store = require("lye-types.store")

local KIND = kind.KIND
local FLAG = kind.FLAG
local LOCAL_BASE = kind.LOCAL_BASE
local SPAN = 2 ^ 26
local MAX_COMPARE_DEPTH = 64
---@type table<integer, table<number, boolean|integer>>
local seenPool = {}
---@type table<integer, integer[]>
local seenKeyPool = {}
---@type table<integer, integer>
local seenKeyCount = {}
local askDepth = 0

---@return table<number, boolean|integer>
---@return integer[]
---@return integer
local function acquireSeen()
	askDepth = askDepth + 1
	local seen = seenPool[askDepth] --[[@as table<number, boolean|integer>?]]
	if not seen then
		seen, seenKeyPool[askDepth], seenKeyCount[askDepth] = {}, {}, 0
		seenPool[askDepth] = seen
	end
	local keys = seenKeyPool[askDepth]
	---@cast keys integer[]
	return seen, keys, askDepth
end

---@param seen table<number, boolean|integer>
---@param keys integer[]
---@param count integer
local function releaseSeen(seen, keys, count)
	for index = 1, count do seen[keys[index] --[[@as integer]]] = nil end
	askDepth = askDepth - 1
end

local Methods = store.Methods
local kindOf = store.kindOf
local hasFlag = store.hasFlag
local vecAt = store.vecAt
local vecCount = store.vecCount

local compareModule = require("lye-types.compare")

---@param st lye.types.Store
---@param id integer
---@param depth integer
---@return integer
local function unwrapAlias(st, id, depth)
	while depth < 32 and kindOf(st, id) == KIND.alias and not hasFlag(st, id, FLAG.OPAQUE) do
		local body = st:aliasBody(id)
		if not body or body == id then return id end
		id = body
		depth = depth + 1
	end
	return id
end


---@type fun(st: lye.types.Store, source: integer, target: integer, depth: integer, seen: table<number, boolean|integer>): boolean
local fits

---@param st lye.types.Store
---@param have integer
---@param wanted integer
---@param owner integer
---@param depth integer
---@param seen table<number, boolean|integer>
---@param bivariant boolean?
-- `compare` is the rule table; it calls this entry point back for every nested pair.
compareModule.install(function(st, source, target, depth, seen)
	return fits(st, source, target, depth, seen)
end)

local compare = compareModule.compare

fits = function(st, source, target, depth, seen)
	if source == target then return true end
	local sourceKind, targetKind = kindOf(st, source), kindOf(st, target)
	if sourceKind == KIND.alias and targetKind == KIND.alias
		and store.declOf(st, source) == store.declOf(st, target) then
		-- Two applications of one alias are the same type only when they apply the same
		-- arguments; `Box<number>` and `Box<string>` unwrap to what they substitute.
		local argCount = Methods.aliasArgCount(st, source)
		if argCount == Methods.aliasArgCount(st, target) then
			local same = true
			for index = 1, argCount do
				if Methods.aliasArgAt(st, source, index) ~= Methods.aliasArgAt(st, target, index) then
					same = false
					break
				end
			end
			if same then return true end
		end
	end
	local rawSource, rawTarget = source, target
	source = unwrapAlias(st, source, 0)
	target = unwrapAlias(st, target, 0)
	if source == target then return true end
	if source ~= rawSource then sourceKind = kindOf(st, source) end
	if target ~= rawTarget then targetKind = kindOf(st, target) end
	local sourceOpaque = sourceKind == KIND.alias and hasFlag(st, source, FLAG.OPAQUE)
	local targetOpaque = targetKind == KIND.alias and hasFlag(st, target, FLAG.OPAQUE)
	if sourceOpaque or targetOpaque then
		if sourceOpaque and targetOpaque then return source == target end
		-- `any`, `unknown`, `never` and the failure type keep their existing fit rules.
		if targetKind == KIND.any or targetKind == KIND.unknown or targetKind == KIND.error
			or sourceKind == KIND.any or sourceKind == KIND.unknown
			or sourceKind == KIND.error or sourceKind == KIND.never then
			return compare(st, source, target, depth, seen)
		end
		-- A union target may name the opaque itself (`NodeId?`); test the original nominal
		-- source before replacing it with its representation.
		if targetKind == KIND.union then
			for index = 1, vecCount(st, 1, target) do
				if fits(st, source, vecAt(st, 1, target, index), depth + 1, seen) then return true end
			end
			return false
		end
		if targetKind == KIND.intersection then
			for index = 1, vecCount(st, 1, target) do
				if not fits(st, source, vecAt(st, 1, target, index), depth + 1, seen) then return false end
			end
			return true
		end
		if sourceKind == KIND.union then
			for index = 1, vecCount(st, 1, source) do
				if not fits(st, vecAt(st, 1, source, index), target, depth + 1, seen) then return false end
			end
			return true
		end
		if sourceKind == KIND.intersection then
			for index = 1, vecCount(st, 1, source) do
				if fits(st, vecAt(st, 1, source, index), target, depth + 1, seen) then return true end
			end
			return false
		end
		if sourceOpaque then
			local base = st:aliasBody(source)
			if base == nil or base == 0 or base == source then return false end
			return fits(st, base, target, depth, seen)
		end
		-- `local id: NodeId = 1`: the representation does not enter the nominal type.
		return false
	end
	-- A module alias this store never bound has no body to hold its values: it is as open as
	-- an unknown here, and refusing every source against it only reports the missing body.
	if targetKind == KIND.alias then return true end
	if depth >= MAX_COMPARE_DEPTH then return false end
	local key = source * SPAN + target
	local state = seen[key]
	if state ~= nil then return state ~= false end
	seen[key] = 1
	local keys = seenKeyPool[askDepth]
	---@cast keys integer[]
	local count = (seenKeyCount[askDepth] --[[@as integer]]) + 1
	seenKeyCount[askDepth] = count
	keys[count] = key
	local result = compare(st, source, target, depth, seen)
	seen[key] = result and 2 or false
	return result
end

---@param st lye.types.Store
---@param source integer
---@param target integer
---@return boolean
local function isAssignable(st, source, target)
	if source == target then return true end
	local key = source * SPAN + target
	local isCapped = false
	if kindOf(st, source) == KIND.error and hasFlag(st, source, FLAG.CAPPED) then isCapped = true end
	if kindOf(st, target) == KIND.error and hasFlag(st, target, FLAG.CAPPED) then isCapped = true end
	local cache
	if source < LOCAL_BASE and target < LOCAL_BASE then
		cache = (st.global or st).relationCache
	elseif st.isLocal then
		cache = st.relationCache
	end
	if cache and not isCapped then
		local found = cache[key]
		if found ~= nil then return found end
	end
	local seen, keys, at = acquireSeen()
	local result = fits(st, source, target, 0, seen)
	releaseSeen(seen, keys, seenKeyCount[at] --[[@as integer]])
	seenKeyCount[at] = 0
	if cache and not isCapped then cache[key] = result end
	return result
end

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isOpaque(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.any then return true end
	if typeKind == KIND.unknown then return not hasFlag(st, id, FLAG.MUTABLE) end
	if typeKind == KIND.union or typeKind == KIND.intersection then
		for index = 1, vecCount(st, 1, id) do
			if isOpaque(st, vecAt(st, 1, id, index)) then return true end
		end
	end
	return false
end

---@param st lye.types.Store
---@param id integer
---@return boolean
local function isSettledUnknown(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.any then return false end
	if typeKind == KIND.unknown then return not hasFlag(st, id, FLAG.MUTABLE) end
	if typeKind == KIND.union or typeKind == KIND.intersection then
		for index = 1, vecCount(st, 1, id) do
			if isSettledUnknown(st, vecAt(st, 1, id, index)) then return true end
		end
	end
	return false
end

---@param st lye.types.Store
---@param declared integer
---@param actual integer
---@param name string
---@return string?
local function mismatch(st, declared, actual, name)
	if isAssignable(st, actual, declared) then return nil end
	return string.format("%s is declared as %s but is assigned %s", name,
		st:describe(declared), st:describe(actual))
end

---@param st lye.types.Store
---@param declared integer
---@param actual integer
---@param name string
---@return string?
local function strictMismatch(st, declared, actual, name)
	if isSettledUnknown(st, actual) and not isOpaque(st, declared) then
		return string.format("%s is declared as %s but is assigned %s", name,
			st:describe(declared), st:describe(actual))
	end
	return mismatch(st, declared, actual, name)
end

Methods.isAssignable = isAssignable
Methods.isOpaque = isOpaque
Methods.isSettledUnknown = isSettledUnknown
Methods.mismatch = mismatch
Methods.strictMismatch = strictMismatch
Methods.missingRequiredFields = compareModule.missingRequiredFields
Methods.isCData = compareModule.isCData
Methods.explainAssignability = compareModule.explain
Methods.hasExcess = compareModule.hasExcess

return {
	isAssignable = isAssignable,
	fits = fits,
	isOpaque = isOpaque,
	isSettledUnknown = isSettledUnknown,
	mismatch = mismatch,
	strictMismatch = strictMismatch,
	missingRequiredFields = compareModule.missingRequiredFields,
	isCData = compareModule.isCData,
	explainAssignability = compareModule.explain,
	hasExcess = compareModule.hasExcess,
	REASON = compareModule.REASON,
}
