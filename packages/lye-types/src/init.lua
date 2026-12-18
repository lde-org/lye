--[[
	lye-types: a hash-consed type kernel over integer ids.

	A type is a plain Lua number. The global store holds shared ids `[1, 2^25)`; `newStore()` returns
	a per-file store whose ids are `[2^25, 2^26)` and which is dropped as a whole. A local type may
	hold global ids; a global type never holds a local one. `store:export(id)` re-interns a local
	type into the global range for a persisted signature or a module export.

	The public API is the store method: `types.global:union(..., #(...)))` and `localStore:union(..., #(...)))`.
	The module table carries the constants and the process-wide operations only.
]]

local kind = require("lye-types.kind")
local store = require("lye-types.store")
local construct = require("lye-types.construct")
-- Builtins and singletons are created before any other module interns a row, so they are the
-- first rows and compaction can pin them. Initializing them later let module loads interleave
-- throwaway rows, and compaction then renumbered the singleton ids.
construct.installSingletons()

require("lye-types.build")
require("lye-types.access")
require("lye-types.field")
require("lye-types.call")
require("lye-types.substitute")
require("lye-types.operate")
local relation = require("lye-types.relation")
require("lye-types.generic")
require("lye-types.display")
require("lye-types.parse")
require("lye-types.serial")
require("lye-types.export")

local global = store.global

local types = {
	KIND = kind.KIND,
	FLAG = kind.FLAG,
	SIMPLE = kind.SIMPLE,
	LOCAL_BASE = kind.LOCAL_BASE,
	LOCAL_LIMIT = kind.LOCAL_LIMIT,
	GLOBAL_LIMIT = kind.GLOBAL_LIMIT,
	global = global,
	newStore = store.createLocal,
	compact = store.compact,
}

-- The public API is the store method: `types.global:union(..., #(...)))`, `localStore:union(..., #(...)))`. The
-- module table holds the constants and the few process-wide operations only.

-- The singleton names a consumer compares against.
types.NUMBER = global:numberType()
types.INTEGER = global:integerType()
types.STRING = global:stringType()
types.BOOLEAN = global:booleanType()
types.NIL = global:nilType()
types.ANY = global:anyType()
types.UNKNOWN = global:unknownType()
types.NEVER = global:neverType()
types.ERROR = global:errorType()
types.VOID = global:voidType()
types.TABLE = global:tableType()
types.FUNCTION = global.functionId
---@param ids integer[]|ffi.array<ffi.uint32_t>
---@param count integer?
---@return lye.types.Holder
local function registerHolder(ids, count)
	return store.registerHolder(global, ids, count)
end
---@param holder lye.types.Holder
local function unregisterHolder(holder)
	store.unregisterHolder(global, holder)
end

---@param text string
---@return integer
local function nameId(text)
	return store.nameId(global, text)
end

---@param id integer
---@return string
local function nameText(id)
	return store.nameTextOf(global, id)
end

---@param id integer
---@return number
local function structuralKey(id)
	return store.structuralKey(global, id)
end

types.registerHolder = registerHolder
types.unregisterHolder = unregisterHolder
types.nameId = nameId
types.nameText = nameText
types.structuralKey = structuralKey
types.setIdChecking = store.setIdChecking
types.REASON = relation.REASON


return types
