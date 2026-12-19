--[[
	The closed kind enum and the row flags.

	A type is an integer id into a store's columns. The kind is one byte per row, so a dispatch is
	an index and a comparison. Flags are bits in one column so a test is a `band`.
]]

---@opaque lye.TypeId integer

local KIND = {
	invalid = 0,
	["nil"] = 1,
	boolean = 2,
	number = 3,
	integer = 4,
	string = 5,
	any = 6,
	unknown = 7,
	never = 8,
	error = 9,
	void = 10,
	table = 11,
	extern = 12,
	infer = 13,
	array = 14,
	length = 15,
	object = 16,
	union = 17,
	intersection = 18,
	keyof = 19,
	indexed = 20,
	conditional = 21,
	mapped = 22,
	operation = 23,
	template = 24,
	class = 25,
	fn = 26,
	thread = 27,
	userdata = 28,
	lightuserdata = 29,
	cdata = 30,
	bool = 31,
	booleanLiteral = 32,
	numberLiteral = 33,
	stringLiteral = 34,
	generic = 35,
	alias = 36,
}

local FLAG = {
	MUTABLE = 1,
	NONNIL = 2,
	TRUTHY = 4,
	INFERRED = 8,
	SPREAD = 16,
	--- On an fn row: it takes a vararg. On a generic row: the variable is a type pack (`A...`),
	--- bound to a list of types rather than one type.
	VARIADIC = 32,
	METHOD = 64,
	RECEIVER = 128,
	IMPLICIT_SELF = 256,
	--- A callable a parameter declares the callee invokes before it returns. The capture rule
	--- uses the flow at the call instruction for its body, not the closure-point snapshot.
	NOESCAPE = 1024,
	ASYNC = 2048,
	--- An fn row that is a bound type pack, not a callable: its values are the pack's types, and
	--- SPREAD marks an open tail (the last value repeats).
	PACK = 8192,
	--- A class-shaped declaration fitted structurally rather than nominally.
	INTERFACE = 4096,
	VALUE_TRUE = 16384,
	--- An `error` a work cap produced: never cached session-wide, never persisted.
	CAPPED = 65536,
	--- An `any` an unannotated parameter produced; the strict implicit-any check reads this.
	IMPLICIT = 131072,
	DEPRECATED = 262144,
	NODISCARD = 524288,
	--- A `---@opaque` alias: nominal over its body, usable only as its body is read.
	OPAQUE = 1048576,
	--- A callable with a candidate whose written first return is `never`: the checker
	--- partitions its arguments by the never-returning candidate.
	NEVER_CANDIDATE = 2097152,
	--- A total index signature: every key of its opaque key type is present.
	TOTAL = 4194304,
}

--- The kinds that name one primitive and carry no payload. Each has one builtin row, allocated
--- first in the global store, whose id never changes.
local SIMPLE = {
	["nil"] = true,
	boolean = true,
	number = true,
	integer = true,
	string = true,
	any = true,
	unknown = true,
	never = true,
	error = true,
	void = true,
	table = true,
	thread = true,
	userdata = true,
	lightuserdata = true,
	cdata = true,
	bool = true,
}

---@type table<integer, string>
local NAME = {}
for name, value in pairs(KIND) do
	if value ~= KIND.invalid then NAME[value] = name end
end

-- Two id ranges. Id 0 is "none"; global ids are `[1, 2^25)` and a local store's ids start at
-- LOCAL_BASE, so a global id is always below a local one. Ids stay below 2^26, so a pair of ids
-- packs into one exact double as `a * 2^26 + b`.
local LOCAL_BASE = 2 ^ 25
local LOCAL_LIMIT = 2 ^ 26

return {
	KIND = KIND,
	FLAG = FLAG,
	SIMPLE = SIMPLE,
	NAME = NAME,
	LOCAL_BASE = LOCAL_BASE,
	LOCAL_LIMIT = LOCAL_LIMIT,
	GLOBAL_LIMIT = LOCAL_BASE,
}
