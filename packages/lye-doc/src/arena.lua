--[[
	The storage of a type: a struct-of-arrays arena behind a by-value handle.

	A type is a row in an FFI array. Its kind is a closed integer, its flags a bit column, its
	children ids in a shared `uint32_t` slab reached through a small block of per-row vector
	headers, its fields a sorted slice of `(name id, type id)` entries, and every name an id into
	the arena's string table. A handle carries the row id and the arena index; it never carries a
	pointer, so growing an arena cannot invalidate a handle a caller already holds.

	Only the rows a kind actually uses get a vector header: a union keeps members, a function
	params, values and overloads, a class its arguments and parents, a template its parts, and
	every other kind none at all. A row of `number` therefore pays four bytes for the block
	pointer and nothing else, where a dense column per slot paid twelve per slot for every row.
	Row ids are renumbered by `collect`, which is why a handle's id is mutable and why nothing
	outside the arena may key on a raw id.

	Element 0 of every array is unused, so id 0 can mean "none". A handle is interned per row while
	a Lua value holds it: `==` compares row id and arena, so a handle re-made from a child id is
	equal to the one that was dropped. The interning table is weak, which is how `collect` learns
	which rows a caller still holds; a handle must not be used as a Lua table key expecting the
	same object twice, because the object may be re-made after a collection.

	`collect` reclaims the rows nothing holds and renumbers what survives to `1..live`: a session
	that reads many files appends far more rows than it keeps, and the arrays were otherwise sized
	for the session's peak for as long as it ran. Renumbering rewrites every id the arena stores —
	the row columns, both slabs and every handle a Lua value holds — so a handle keeps naming the
	row it named, with a new id. It runs only where no analysis is in flight: Lua code mid-operation
	holds raw ids in locals the collector cannot see, and those would not move with the rows.

	The metatype exposes methods only. Storage access is a method (`t:kind()`, `t:name()`,
	`t:paramCount()`, `t:member(i)`, `t:field(name)`, `t:setField(name, type)`, …); there is no
	string-keyed field access and no array or field-map proxy. The type algebra in `lye-doc.type`
	installs the methods that need the algorithms on the same `methods` table.
]]

local ffi = require("ffi")
local bit = require("bit")
local newTable = require("table.new")

--- Whether a collection renumbers the rows that survive. Off: a raw id held outside this module
--- across a collection is not remapped, and a direct column reader would index a column with it.
local COMPACT = os.getenv("LYE_ARENA_COMPACT") ~= "0"

ffi.cdef[[
	struct lye_type_row {
		uint32_t kind;
		uint32_t flags;
		uint32_t a, b, c, d, e, f, g;
		uint32_t map;
		uint32_t vecBase;
		double value;
	};
	struct lye_type_vector {
		uint32_t head;
		uint32_t count;
		uint32_t cap;
	};
	struct lye_field_entry {
		uint32_t name;
		uint32_t type;
	};
	struct lye_type_ref {
		uint32_t id;
		uint32_t arena;
	};
]]

--- Every kind a type can be. It is closed: an unresolved name is `extern`, a string value is
--- `stringLiteral`, and there is no `integer` — `integer` parses to `number`, as it always has.
local KIND = {
	invalid = 0,
	number = 1, string = 2, boolean = 3, ["nil"] = 4, void = 5, never = 6, table = 7,
	any = 8, unknown = 9, extern = 10, array = 11, length = 12, object = 13,
	union = 14, intersection = 15, keyof = 16, indexed = 17, conditional = 18,
	mapped = 19, infer = 20, operation = 21, template = 22, class = 23, fn = 24,
	thread = 25, userdata = 26, lightuserdata = 27, cdata = 28, bool = 29,
	stringLiteral = 30,
}

--- Row flags. They are bits in one column so a flag test is a `band`, and a type's flags are
--- rewritten in one store when it is promoted.
local FLAG = {
	MUTABLE = 1, NONNIL = 2, TRUTHY = 4, INFERRED = 8, SPREAD = 16,
	VARIADIC = 32, METHOD = 64, RECEIVER = 128, IMPLICIT_SELF = 256,
	DEPRECATED = 512, NODISCARD = 1024, ASYNC = 2048, HAS_INFERRED_PARAMS = 4096,
	PARAMS_FILLED = 8192, FROM_DOCUMENT = 16384, WS_METHODS = 32768, CNUMBER = 65536,
	LIT_INDEXED_POISONED = 131072, HAS_INDEXED = 262144, HAS_VALUE = 524288,
	VALUE_TRUE = 1048576, HAS_TEXT = 2097152,
	--- Set on a row no live handle reaches, so a collection walks only the rows that died since
	--- the last one. It lives in the flag word rather than a byte column of its own: a row costs
	--- nothing extra for it, and `newType` clears the word when it reuses the row.
	FREED = 4194304,
}

--- Slots in the shared uint32 slab. Each kind that keeps a vector has a block of headers, one per
--- slot it can hold; `KIND_SLOTS` is that list and the layout a row's `vecBase` points at.
local SLOT = {
	members = 1, params = 2, values = 3, overloads = 4, args = 5, parents = 6, parts = 7,
}
local SLOT_COUNT = 7

--- The vector slots of each kind, in the order its headers are laid out. A kind absent here keeps
--- no vectors at all, so its rows hold nothing in the slab and read every slot as empty.
local KIND_SLOTS = {
	[KIND.union] = { SLOT.members },
	[KIND.intersection] = { SLOT.members },
	[KIND.template] = { SLOT.parts },
	[KIND.fn] = { SLOT.params, SLOT.values, SLOT.overloads },
	[KIND.class] = { SLOT.args, SLOT.parents },
}

--- The number of headers a kind's block holds, 0 for a kind without vectors.
---@type table<integer, integer>
local KIND_BLOCK = {}
--- Where a slot sits in its kind's block, or nil when the kind keeps no such slot. The key is
--- `kind * (SLOT_COUNT + 1) + slot`, so the query is one hash of one arithmetic result.
---@type table<integer, integer>
local SLOT_POSITION = {}
--- The slot's position when it is the only one its kind keeps, or its index in that kind's block.
--- The slots of different kinds never share a row, so a reader that already tested the kind reads
--- a fixed position: members and args sit first, values and parents second.
for kind, slots in pairs(KIND_SLOTS) do
	KIND_BLOCK[kind] = #slots
	for index, slot in ipairs(slots) do
		SLOT_POSITION[kind * (SLOT_COUNT + 1) + slot] = index - 1
	end
end

--- A string part of a template is stored with this bit set; a type part is a plain id.
local STRING_PART = 0x80000000

--- The bit a part's string id never uses, so a part and a field name cannot be confused.
local MAX_ID = 0x7fffffff

local arena = {
	KIND = KIND, FLAG = FLAG, SLOT = SLOT,
	KIND_SLOTS = KIND_SLOTS, SLOT_POSITION = SLOT_POSITION,
	STRING_PART = STRING_PART, METATYPE = "struct lye_type_ref",
}

--- Called with the arena whose column arrays were just replaced. `lye-doc.type` installs the
--- binder that keeps its direct column reads on the live arrays; any growth calls it before the
--- old arrays can be read again. Nil when nobody walks the columns directly.
---@type (fun(held: lye.type.Arena))?
arena.onGrow = nil

--- Called before a collection reads liveness. `lye-doc.type` uses it to drop the display cache:
--- the cache keys are handles, so a cache that outlived the collection would keep every type it
--- ever showed alive.
---@type (fun(held: lye.type.Arena))?
arena.onCollect = nil

--- Called after a row changed, with the arena index and the row id. The analyzer's dependency
--- recording listens: a type a node was worked out from is stale once its row moves.
---@type (fun(arenaIndex: integer, id: integer))?
arena.onWrite = nil

--- Tell the observer a handle's row changed.
---@param held lye.Type
local function wrote(held)
	local hook = arena.onWrite
	if hook then hook(held.arena, held.id) end
end

--- Tell the observer a row changed, from a method that holds the arena rather than a handle.
---@param index integer
---@param id integer
local function wroteId(index, id)
	local hook = arena.onWrite
	if hook then hook(index, id) end
end

--- A column array was replaced: rebind the direct readers.
---@param held lye.type.Arena
local function columnsGrew(held)
	local hook = arena.onGrow
	if hook then hook(held) end
end

--- Apply `action` to every name a row of this kind stores in a scalar column. A collection uses
--- it twice: once to see which names a live row still reads, once to write the renumbered id back.
--- String parts inside vectors and the names in field maps are walked by the caller, beside the
--- slices they live in.
---@param row lye_type_row the cdef'd row, not an opaque pointer: its columns are known fields
---@param kind integer
---@param action fun(id: integer): integer
local function eachRowString(row, kind, action)
	if kind == KIND.number then
		if bit.band(row.flags, FLAG.HAS_TEXT) ~= 0 then row.a = action(row.a) end
	elseif kind == KIND.extern or kind == KIND.infer or kind == KIND.stringLiteral
		or kind == KIND.mapped or kind == KIND.operation or kind == KIND.class
		or kind == KIND.union or kind == KIND.intersection then
		row.a = action(row.a)
		if kind == KIND.class and bit.band(row.flags, FLAG.HAS_INDEXED) ~= 0 then
			row.c = action(row.c)
		end
	elseif kind == KIND.object then
		if bit.band(row.flags, FLAG.HAS_INDEXED) ~= 0 then row.c = action(row.c) end
	elseif kind == KIND.conditional then
		row.e = action(row.e)
		row.f = action(row.f)
	end
end

--- Apply `action` to every id a row of this kind stores in a scalar column, beside the vector
--- slots `KIND_SLOTS` walks and the field map. A collection uses it twice: once to see which rows
--- a live row reaches, once to write the renumbered id back. Only ids go through it: the string
--- columns are `eachRowString`'s, and the two never overlap because a kind keeps one or the other.
---@param row lye_type_row the cdef'd row, not an opaque pointer: its columns are known fields
---@param kind integer
---@param action fun(id: integer): integer
local function eachRowChild(row, kind, action)
	if kind == KIND.array or kind == KIND.length or kind == KIND.keyof then
		row.a = action(row.a)
	elseif kind == KIND.object or kind == KIND.class then
		row.b = action(row.b)
		row.d = action(row.d)
		row.e = action(row.e)
	elseif kind == KIND.indexed then
		row.a = action(row.a)
		row.b = action(row.b)
	elseif kind == KIND.conditional then
		row.a = action(row.a)
		row.b = action(row.b)
		row.c = action(row.c)
		row.d = action(row.d)
	elseif kind == KIND.mapped or kind == KIND.operation then
		row.b = action(row.b)
		row.c = action(row.c)
	elseif kind == KIND.fn then
		row.a = action(row.a)
		row.b = action(row.b)
	end
end

--- Handles are `struct lye_type_ref` cdata. The registry lets a handle find its arena by the
--- small integer it carries; a handle never holds a pointer that a growing arena could move.
---@type table<integer, lye.type.Arena>
local registry = {}

--- The columns of the arena the last accessor dereferenced. A handle carries only its row id and
--- its arena index, so a read would otherwise resolve `registry[index].rows[id]`: two hash
--- lookups and a field read on every `kind`/`is`/`flag` call, which is the hottest thing an
--- analysis does. The arrays live in module locals and a growth of the cached arena drops them,
--- so a cached pointer is never used after the array it names was replaced. One arena is the
--- process-wide case; a handle from another arena only pays for the switch.
local cachedIndex = 0
---@type ffi.cdata*
local cachedRows
---@type lye.Type[]
local cachedHandles
---@type string[]
local cachedStrings
---@type ffi.cdata*
local cachedVectors
---@type ffi.array<ffi.uint32_t>
local cachedSlab
---@type ffi.cdata*
local cachedFieldSlab
---@type ffi.cdata*
local cachedFieldHeads, cachedFieldCounts
---@type table<string, table<integer, unknown>>
local cachedSide
---@type table<integer, lye.type.Meta>
local cachedMeta
---@type table<string, integer>
local cachedStringIds

--- Point the column cache at an arena and hand it back.
---@param index integer
local function selectArena(index)
	local held = registry[index]
	cachedIndex = index
	cachedRows, cachedHandles, cachedStrings = held.rows, held.handles, held.strings
	cachedVectors, cachedSlab = held.vectors, held.slab
	cachedFieldSlab, cachedFieldHeads, cachedFieldCounts =
		held.fieldSlab, held.fieldMapHeads, held.fieldMapCounts
	cachedSide, cachedMeta = held.side, held.meta
	cachedStringIds = held.stringIds
	return held
end

--- The non-type metadata a row keeps where its columns hold none.
---@class lye.type.Meta
---@field metatable lye.Type?
---@field spread lye.Type?

-- The first three vector headers are never a row's block, so a row without one reads zeros from
-- `vectors[0..2]` through its zero base: a kind that keeps no such slot answers empty without a
-- branch. Blocks start at `VECTOR_RESERVED`.
local VECTOR_RESERVED = 2

---@class lye.type.Arena
---@field index integer
---@field rows ffi.array<lye_type_row> the `struct lye_type_row[]` column
---@field capacity integer
---@field count integer rows in use, 0 unused
---@field handles lye.Type[] one interned handle per row
---@field strings string[] interned strings, 0 unused
---@field stringIds table<string, integer>
---@field vectors ffi.cdata* the `struct lye_type_vector[]` headers, in per-kind blocks
---@field vectorBases number of headers in `vectors` in use, 0 unused
---@field vectorCapacity integer headers `vectors` has room for
---@field freeVectors table<integer, integer[]> block bases by block size, waiting for a row
---@field slab ffi.array<ffi.uint32_t> the `uint32_t[]` shared by the slots
---@field slabCount integer
---@field slabCapacity integer entries the slab array has room for. Tracked here because
---		`ffi.sizeof` on a `[?]` array aborts every trace that reaches it ("bad argument type"),
---		so the growth check is a plain number compare.
---@field fieldSlab ffi.cdata* the `struct lye_field_entry[]` shared by field maps
---@field fieldCount integer
---@field fieldCapacity integer entries the field slab has room for, for the same reason
---@field fieldMapHeads ffi.array<ffi.uint32_t> `uint32_t[]` slice head per field-map id
---@field fieldMapCounts ffi.array<ffi.uint32_t> `uint32_t[]` length per field-map id
---@field fieldMapCaps ffi.array<ffi.uint32_t> `uint32_t[]` entries reserved after the head per
---		field-map id, so an insert that fits shifts in place instead of moving the slice
---@field mapCapacity integer field-map ids the three map arrays have room for
---@field mapCount integer
---@field side table<string, table<integer, unknown>> side maps keyed by row id
---@field sideNames string[] the side maps in the order they were first written, so a copy walks
---		them numerically
---@field sideBits table<string, integer> the bit of each side map in `sideMask`
---@field sideExtra string[] the side maps past the mask's 32 bits, copied unconditionally
---@field sideMask ffi.array<ffi.uint32_t> `uint32_t[]` which side maps a row has a value in
---@field meta table<integer, lye.type.Meta> non-type metadata keyed by row id
---@field freeRows integer[] row ids reclaimed and waiting for `newType`
---@field freeMaps integer[] field-map ids no live row uses, waiting for `newFieldMap`
---@field pinned table<integer, boolean> rows the arena always keeps, by id
---@field compactHooks (fun(remap: ffi.cdata*, count: integer))[] called after a collection
---		renumbers the rows
---@field allocated integer row, slab and field-map allocations since the last collection
---@field collectAt integer allocations at which the growth trigger next collects
local Arena = {}
Arena.__index = Arena

local ROWS = "struct lye_type_row"
local VECTOR = "struct lye_type_vector"
local FIELD = "struct lye_field_entry"

-- What the column cache points at once the arrays it named were replaced. Resetting `cachedIndex`
-- alone makes the next read select the arena again, but until that read the old columns stay
-- reachable from the cache: a session that went quiet after a compaction held a whole second set
-- of them (3 MiB in an edit of this repository). Nothing reads these; they only stand in.
local NO_ROWS = ffi.new(ROWS .. "[1]")
local NO_VECTORS = ffi.new(VECTOR .. "[1]")
local NO_FIELDS = ffi.new(FIELD .. "[1]")
local NO_IDS = ffi.new("uint32_t[1]")

--- Let go of the arrays a collection replaced, so the next read selects the arena again.
local function forgetColumns()
	cachedIndex = 0
	cachedRows, cachedHandles, cachedStrings = NO_ROWS, {}, {}
	cachedVectors, cachedSlab = NO_VECTORS, NO_IDS
	cachedFieldSlab, cachedFieldHeads, cachedFieldCounts = NO_FIELDS, NO_IDS, NO_IDS
	cachedSide, cachedMeta = {}, {}
	cachedStringIds = {}
end

--- A fresh arena. The type system and its consumers share one by default: a type outlives the
--- analysis that built it whenever a module interface or a workspace declaration keeps it, so a
--- single process arena is the safe Stage A lifetime. `collect` reclaims a row whose handle the
--- Lua side no longer holds, at a safe point between analyses; the language server is its only
--- caller because mid-analysis code holds raw ids in Lua locals the garbage collector cannot see.
--- A second arena is what a later stage uses to reclaim a finished analysis.
---@return lye.type.Arena
function arena.new()
	local capacity = 256
	local mapCapacity = 64
	local vectorCapacity = 64
	local self = setmetatable({
		capacity = capacity, count = 0,
		rows = ffi.new("struct lye_type_row[?]", capacity + 1),
		handles = newTable(capacity + 1, 0),
		strings = {}, stringIds = {},
		vectors = ffi.new("struct lye_type_vector[?]", vectorCapacity),
		vectorBases = VECTOR_RESERVED, vectorCapacity = vectorCapacity,
		freeVectors = {},
		slab = ffi.new("uint32_t[?]", 1024), slabCount = 0, slabCapacity = 1024,
		fieldSlab = ffi.new("struct lye_field_entry[?]", 512), fieldCount = 0, fieldCapacity = 512,
		fieldMapHeads = ffi.new("uint32_t[?]", mapCapacity + 1),
		fieldMapCounts = ffi.new("uint32_t[?]", mapCapacity + 1),
		fieldMapCaps = ffi.new("uint32_t[?]", mapCapacity + 1),
		mapCapacity = mapCapacity, mapCount = 0,
		side = {}, sideNames = {}, sideBits = {}, sideExtra = {},
		sideMask = ffi.new("uint32_t[?]", capacity + 1),
		meta = {},
		freeRows = {}, freeMaps = {}, pinned = {}, compactHooks = {},
		allocated = 0, collectAt = 0,
	}, Arena)
	-- A handle is the tree's root: the registry keeps the row alive while any Lua value holds the
	-- handle, and a row nothing holds is reclaimed. A read of a live row through a child id (the
	-- algebra reads `handles[id]` directly) makes its handle again on demand, so weak values never
	-- turn `memberAt`/`field` into nil for a row the slab still references.
	setmetatable(self.handles, {
		__mode = "v",
		---@param handles table<integer, lye.Type>
		---@param id integer
		__index = function(handles, id)
			if id < 1 or id > self.count then return nil end
			local ref = ffi.new("struct lye_type_ref")
			ref.id = id
			ref.arena = self.index
			rawset(handles, id, ref)
			return ref
		end,
	})
	self.index = #registry + 1
	registry[self.index] = self
	return self
end

---@type lye.type.Arena?
local global

--- The arena every type built without an explicit one belongs to.
---@return lye.type.Arena
function arena.global()
	local held = global
	if not held then
		held = arena.new()
		global = held
	end
	return held
end

---@param index integer
function arena.get(index)
	return registry[index]
end

---@param handle unknown
---@return handle is lye.Type
function arena.isType(handle)
	if type(handle) ~= "cdata" then return false end
	if not ffi.istype("struct lye_type_ref", handle) then return false end
	-- The cdata the two tests above accepted is a metatype instance; only the FFI layer knows
	-- that, so the narrow is written down here and nowhere else.
	local ref = handle --[[@as lye.Type]]
	local held = registry[ref.arena]
	return held ~= nil and ref.id >= 1 and ref.id <= held.count
end

--- A value as a type handle, or nil when it is not one. The conversion is the same test as
--- `isType`; it exists so a caller can hold the narrowed value and use methods on it.
---@param value unknown
---@return lye.Type?
function arena.asType(value)
	if not arena.isType(value) then return nil end
	-- `isType` already proved the metatype shape; only the FFI layer can say so to the checker.
	return value --[[@as lye.Type]]
end

--- The handle for a row, interned while a Lua value holds it. `==` compares the row id and the
--- arena, so a handle read back from a child id after the old object was collected is equal to
--- it; object identity itself is not promised, and a Lua table keyed by a handle may miss a row
--- that was made again.
---@param id integer
---@return lye.Type
function Arena:handle(id)
	local handles = self.handles
	local held = rawget(handles, id)
	if held then return held end
	local ref = ffi.new("struct lye_type_ref")
	ref.id = id
	ref.arena = self.index
	rawset(handles, id, ref)
	return ref
end

---@param handle lye.Type
function Arena:rowOf(handle)
	return self.rows[handle.id]
end

--- Grow the row column and the side mask. The handle array, the side tables and the vector
--- headers are separate: rows, field maps and vector blocks each grow where their own count says,
--- so a session with a few maps does not allocate room for one per row.
function Arena:grow()
	local capacity = self.capacity * 2
	local rows = ffi.new("struct lye_type_row[?]", capacity + 1)
	local sideMask = ffi.new("uint32_t[?]", capacity + 1)
	ffi.copy(rows, self.rows, (self.count + 1) * ffi.sizeof(ROWS))
	ffi.copy(sideMask, self.sideMask, (self.count + 1) * 4)
	self.rows, self.sideMask, self.capacity = rows, sideMask, capacity
	if cachedIndex == self.index then cachedRows = rows end
	columnsGrew(self)
end

--- Make room for `count` more field-map ids.
---@param needed integer
function Arena:growMaps(needed)
	local capacity = self.mapCapacity
	while capacity <= needed do capacity = capacity * 2 end
	local heads = ffi.new("uint32_t[?]", capacity + 1)
	local counts = ffi.new("uint32_t[?]", capacity + 1)
	local caps = ffi.new("uint32_t[?]", capacity + 1)
	local used = (self.mapCount + 1) * 4
	ffi.copy(heads, self.fieldMapHeads, used)
	ffi.copy(counts, self.fieldMapCounts, used)
	ffi.copy(caps, self.fieldMapCaps, used)
	self.fieldMapHeads, self.fieldMapCounts, self.fieldMapCaps = heads, counts, caps
	self.mapCapacity = capacity
	-- The handle methods read the map columns through the module's cache; without this they keep
	-- reading the arrays just replaced, which the collector is free to reclaim.
	if cachedIndex == self.index then cachedFieldHeads, cachedFieldCounts = heads, counts end
	columnsGrew(self)
end

--- Make room for vector headers up to `needed`.
---@param needed integer
function Arena:growVectors(needed)
	local capacity = self.vectorCapacity
	while capacity <= needed do capacity = capacity * 2 end
	local vectors = ffi.new("struct lye_type_vector[?]", capacity)
	ffi.copy(vectors, self.vectors, (self.vectorBases + 1) * ffi.sizeof(VECTOR))
	self.vectors, self.vectorCapacity = vectors, capacity
	if cachedIndex == self.index then cachedVectors = vectors end
	columnsGrew(self)
end

--- The base of a block of vector headers for a row of `kind`, or 0 when the kind keeps no vector.
--- A block freed by a row that changed kind is reused before the array is extended, so promotions
--- do not append a header block per write.
---@param kind integer
---@return integer base
function Arena:newVectorBlock(kind)
	local size = KIND_BLOCK[kind]
	if not size then return 0 end
	local free = self.freeVectors
	local list = free[size]
	local base
	if list then
		local last = #list
		if last > 0 then
			base = list[last]
			list[last] = nil
		end
	end
	if not base then
		base = self.vectorBases + 1
		local needed = base + size - 1
		-- `vectors` has indices 0..capacity-1, so the last used header must stay below it.
		if needed >= self.vectorCapacity then self:growVectors(needed) end
		self.vectorBases = needed
	end
	local vectors = self.vectors
	for offset = 0, size - 1 do
		local header = vectors[base + offset]
		header.head, header.count, header.cap = 0, 0, 0
	end
	return base
end

--- Hand a block of `size` headers back for the next row that needs one.
---@param base integer
---@param size integer
function Arena:freeVectorBlock(base, size)
	if base == 0 or size == 0 then return end
	local free = self.freeVectors
	local list = free[size]
	if not list then list = {}; free[size] = list end
	list[#list + 1] = base
end

---@param kind integer
---@return lye.Type
function Arena:newType(kind)
	local id = table.remove(self.freeRows)
	if not id then
		id = self.count + 1
		if id > self.capacity then self:grow() end
		self.count = id
	end
	self.allocated += 1
	-- The row starts with no field map: most rows (numbers, strings, functions) never get a field,
	-- and a map per row is a map id, a head and a count that nothing reads. A row that is written
	-- through `fieldSet` gets one then, and a copy or a promotion shares whichever id it had.
	local row = self.rows[id]
	row.kind = kind
	row.flags = 0
	row.a, row.b, row.c, row.d, row.e, row.f, row.g = 0, 0, 0, 0, 0, 0, 0
	row.map = 0
	row.vecBase = 0
	row.value = 0
	return self:handle(id)
end

--- A fresh, empty field map. Every type that has fields has one of its own until a copy or a
--- promotion shares the one it already has; a row that assigns a whole new field table gets a new
--- map. The map starts with no reserved entries: the first write reserves room for four.
---@return integer
function Arena:newFieldMap()
	local id = table.remove(self.freeMaps)
	if not id then
		id = self.mapCount + 1
		if id > self.mapCapacity then self:growMaps(id) end
		self.mapCount = id
	end
	self.allocated += 1
	self.fieldMapHeads[id], self.fieldMapCounts[id], self.fieldMapCaps[id] = 0, 0, 0
	return id
end

--- Intern a name. A collection reclaims the names no live row reads: an id is arena-internal
--- (row columns, slab string parts and field names), so renumbering them is a rewrite of those
--- three, not a change of meaning. A name a live row reads survives with the row.
---@param text string
---@return integer
function Arena:intern(text)
	local id = self.stringIds[text]
	if id then return id end
	id = #self.strings + 1
	self.stringIds[text] = id
	self.strings[id] = text
	return id
end

---@param id integer
function Arena:stringOf(id)
	if id == nil or id == 0 then return nil end
	return self.strings[id]
end

--- Where a slot sits in its row's header block, or nil when the row's kind keeps no such slot.
---@param self lye.type.Arena
---@param id integer
---@param slot integer
---@return integer?
local function slotPosition(self, id, slot)
	return SLOT_POSITION[self.rows[id].kind * (SLOT_COUNT + 1) + slot]
end

---@param id integer
---@param slot integer
---@return integer
function Arena:vectorCount(id, slot)
	local position = slotPosition(self, id, slot)
	if not position then return 0 end
	return self.vectors[self.rows[id].vecBase + position].count
end

---@param id integer
---@param slot integer
---@param index integer
---@return integer
function Arena:vectorAt(id, slot, index)
	local position = slotPosition(self, id, slot)
	if not position then return 0 end
	local header = self.vectors[self.rows[id].vecBase + position]
	if index < 1 or index > header.count then return 0 end
	return self.slab[header.head + index - 1]
end

---@param id integer
---@param slot integer
---@param index integer
---@param value integer
function Arena:vectorSet(id, slot, index, value)
	local row = self.rows[id]
	local position = SLOT_POSITION[row.kind * (SLOT_COUNT + 1) + slot]
	if not position or index < 1 then return end
	local base = row.vecBase
	if base == 0 then
		base = self:newVectorBlock(row.kind)
		row.vecBase = base
	end
	local header = self.vectors[base + position]
	local count = header.count
	if index > count then
		local capacity = header.cap
		if index > capacity then
			local newCapacity = capacity * 2
			if newCapacity < index then newCapacity = index end
			if newCapacity < 4 then newCapacity = 4 end
			self:reserveVector(id, position, newCapacity)
		end
		self.vectors[base + position].count = index
	end
	self.slab[self.vectors[base + position].head + index - 1] = value
	wroteId(self.index, id)
end

--- Reserve `capacity` entries for the vector a row keeps at `position`, copying what it held and
--- zeroing the room it did not use. Returns the new head. A vector that grows one entry at a time
--- reserves in blocks, so the cost of building a parameter list entry by entry is linear rather
--- than one slice move per entry.
---@param id integer
---@param position integer
---@param capacity integer
---@return integer
function Arena:reserveVector(id, position, capacity)
	local base = self.rows[id].vecBase
	local header = self.vectors[base + position]
	local oldCount = header.count
	local oldHead = header.head
	local head = self.slabCount + 1
	local needed = self.slabCount + capacity
	local size = self.slabCapacity
	if needed >= size then
		while size <= needed do size = size * 2 end
		local slab = ffi.new("uint32_t[?]", size)
		-- Entries occupy 1..slabCount (0 is unused), so the copy covers slabCount + 1 slots.
		ffi.copy(slab, self.slab, (self.slabCount + 1) * 4)
		self.slab = slab
		self.slabCapacity = size
		if cachedIndex == self.index then cachedSlab = slab end
		columnsGrew(self)
	end
	self.slabCount = needed
	self.allocated += capacity
	if oldCount > 0 then
		-- A slice moves inside the same column. The move walks the entries because a column is
		-- read by index here; it happens once per growth, at the same cost as the copy was.
		for index = 0, oldCount - 1 do
			self.slab[head + index] = self.slab[oldHead + index]
		end
	end
	for index = oldCount + 1, capacity do self.slab[head + index - 1] = 0 end
	header.head = head
	header.cap = capacity
	return head
end

--- Replace a row's vector slot with a list. A template part may be written as a string, which is
--- stored with the string bit set; every other value is a handle.
---@param id integer
---@param slot integer
---@param values (lye.Type|string)[]?
function Arena:setVector(id, slot, values)
	local row = self.rows[id]
	local position = SLOT_POSITION[row.kind * (SLOT_COUNT + 1) + slot]
	-- A row of a kind that keeps no such slot stores nothing: every reader of the slot is a reader
	-- of a kind that keeps it, and this row is not one.
	if not position then return end
	local base = row.vecBase
	if base == 0 then
		if not values or #values == 0 then
			wroteId(self.index, id)
			return
		end
		base = self:newVectorBlock(row.kind)
		row.vecBase = base
	end
	local header = self.vectors[base + position]
	if not values or #values == 0 then
		header.head, header.count, header.cap = 0, 0, 0
		wroteId(self.index, id)
		return
	end
	local count = #values
	local head = self:reserveVector(id, position, count)
	for index = 1, count do
		local value = values[index]
		if type(value) == "string" then
			self.slab[head + index - 1] = self:intern(value) + STRING_PART
		else
			self.slab[head + index - 1] = value.id
		end
	end
	self.vectors[base + position].count = count
	wroteId(self.index, id)
end

--- The vector as a fresh Lua list of handles (strings for a template part). The arena slices stay
--- authoritative; a caller that changes this list changes the list, not the type.
---@param id integer
---@param slot integer
---@return (lye.Type|string)[]
function Arena:vectorList(id, slot)
	local position = slotPosition(self, id, slot)
	if not position then return {} end
	local header = self.vectors[self.rows[id].vecBase + position]
	local count = header.count
	local out = newTable(count, 0)
	local head = header.head
	for index = 1, count do
		local raw = self.slab[head + index - 1]
		if bit.band(raw, STRING_PART) ~= 0 then
			out[index] = self:stringOf(bit.band(raw, MAX_ID))
		else
			out[index] = self:handle(raw)
		end
	end
	return out
end

--- A vector whose slot holds only handles, as a fresh Lua list. Members, parameters, values,
--- overloads, arguments and parents are always handles; only the template-part slot may hold the
--- string a part was written as.
---@param id integer
---@param slot integer
---@return lye.Type[]
function Arena:handleList(id, slot)
	local position = slotPosition(self, id, slot)
	if not position then return {} end
	local header = self.vectors[self.rows[id].vecBase + position]
	local count = header.count
	local out = newTable(count, 0)
	local head = header.head
	for index = 1, count do
		out[index] = self:handle(self.slab[head + index - 1])
	end
	return out
end

--- The field map of a row, as `(name id, type id)` pairs sorted by name id. A map has an id of
--- its own, and rows that copied one another share that id: a field written through one row is
--- visible through every sharer, which is what a shared Lua `fields` table did. A map that grows
--- moves its slice, and the map id is what stays put.
---@param id integer
---@param nameId integer
---@return integer
function Arena:fieldIndex(id, nameId)
	local map = self.rows[id].map
	if map == 0 then return 0 end
	local head = self.fieldMapHeads[map]
	local low, high = 1, self.fieldMapCounts[map]
	while low <= high do
		local middle = bit.rshift(low + high, 1)
		local entry = self.fieldSlab[head + middle - 1]
		if entry.name == nameId then return middle end
		if entry.name < nameId then low = middle + 1 else high = middle - 1 end
	end
	return 0
end

---@param id integer
---@param nameId integer
---@return integer
function Arena:fieldGetIndex(id, nameId)
	local at = self:fieldIndex(id, nameId)
	if at == 0 then return 0 end
	local map = self.rows[id].map
	return self.fieldSlab[self.fieldMapHeads[map] + at - 1].type
end

---@param id integer
---@param nameId integer
---@return lye.Type?
function Arena:fieldGet(id, nameId)
	local at = self:fieldIndex(id, nameId)
	if at == 0 then return nil end
	local map = self.rows[id].map
	return self:handle(self.fieldSlab[self.fieldMapHeads[map] + at - 1].type)
end

--- Make room for `count` field entries at the end of the field slab, returning the head. The
--- entries are reserved as a unit: a map that grows keeps its own slice and its own spare room, so
--- a field written one at a time moves its slice only when the room it reserved is used up.
---@param count integer
---@return integer
function Arena:reserveFields(count)
	local head = self.fieldCount + 1
	local needed = self.fieldCount + count
	local size = self.fieldCapacity
	if needed >= size then
		while size <= needed do size = size * 2 end
		local slab = ffi.new("struct lye_field_entry[?]", size)
		ffi.copy(slab, self.fieldSlab, (self.fieldCount + 1) * ffi.sizeof(FIELD))
		self.fieldSlab = slab
		self.fieldCapacity = size
		if cachedIndex == self.index then cachedFieldSlab = slab end
		columnsGrew(self)
	end
	self.fieldCount = needed
	self.allocated += count
	return head
end

--- Set a field. An insert keeps the map's slice: the entries are reserved in blocks, so the same
--- map grows in place until the block is full, and only then moves to a bigger one. Building a
--- shape field by field used to move the whole slice per insert, which is quadratic in the number
--- of fields and abandoned every intermediate slice.
---@param id integer
---@param nameId integer
---@param typeId integer
function Arena:fieldSet(id, nameId, typeId)
	local map = self.rows[id].map
	if map == 0 then
		map = self:newFieldMap()
		self.rows[id].map = map
	end
	local count = self.fieldMapCounts[map]
	local head = self.fieldMapHeads[map]
	local low, high = 1, count
	while low <= high do
		local middle = bit.rshift(low + high, 1)
		local entry = self.fieldSlab[head + middle - 1]
		if entry.name == nameId then
			entry.type = typeId
			wroteId(self.index, id)
			return
		end
		if entry.name < nameId then low = middle + 1 else high = middle - 1 end
	end
	local position = low
	local cap = self.fieldMapCaps[map]
	if count + 1 > cap then
		local newCap = cap * 2
		if newCap < count + 1 then newCap = count + 1 end
		if newCap < 4 then newCap = 4 end
		local newHead = self:reserveFields(newCap)
		-- The entries before the new position and after it are copied around the hole the insert
		-- leaves, so one move covers the whole insert.
		for index = 1, position - 1 do
			self.fieldSlab[newHead + index - 1] = self.fieldSlab[head + index - 1]
		end
		for index = position, count do
			self.fieldSlab[newHead + index] = self.fieldSlab[head + index - 1]
		end
		self.fieldMapHeads[map] = newHead
		self.fieldMapCaps[map] = newCap
		self.fieldSlab[newHead + position - 1].name = nameId
		self.fieldSlab[newHead + position - 1].type = typeId
	else
		local from = head + count - 1
		for index = count, position, -1 do
			self.fieldSlab[from + 1] = self.fieldSlab[from]
			from = from - 1
		end
		self.fieldSlab[head + position - 1].name = nameId
		self.fieldSlab[head + position - 1].type = typeId
	end
	self.fieldMapCounts[map] = count + 1
	wroteId(self.index, id)
end

---@param id integer
---@param nameId integer
function Arena:fieldDelete(id, nameId)
	local at = self:fieldIndex(id, nameId)
	if at == 0 then return end
	local map = self.rows[id].map
	local count = self.fieldMapCounts[map]
	if count == 1 then
		self.fieldMapHeads[map], self.fieldMapCounts[map], self.fieldMapCaps[map] = 0, 0, 0
		wroteId(self.index, id)
		return
	end
	local head = self.fieldMapHeads[map]
	-- The entries after the one removed move down inside the slice the map reserved.
	for index = at, count - 1 do
		self.fieldSlab[head + index - 1] = self.fieldSlab[head + index]
	end
	self.fieldMapCounts[map] = count - 1
	wroteId(self.index, id)
end

---@param id integer
---@return integer
function Arena:fieldCountOf(id)
	local map = self.rows[id].map
	if map == 0 then return 0 end
	return self.fieldMapCounts[map]
end

--- The name id and type id of the field at a sorted position.
---@param id integer
---@param index integer
---@return integer
---@return integer
function Arena:fieldAt(id, index)
	local map = self.rows[id].map
	local entry = self.fieldSlab[self.fieldMapHeads[map] + index - 1]
	return entry.name, entry.type
end

--- The bit of the mask that says a name is present. A side map that is written nil for the first
--- time still gets its bit, so the copy path never walks a map that holds nothing.
local SIDE_BITS = {}
for index = 1, 32 do
	SIDE_BITS[index] = 2 ^ (index - 1)
end

---@type table<number, integer>
local BIT_INDEX = {}
for index = 1, 32 do
	BIT_INDEX[SIDE_BITS[index]] = index
	BIT_INDEX[bit.tobit(SIDE_BITS[index])] = index
end

--- Copy the side values of one row onto another. The mask says which names the source has, so a
--- row with none — nearly every row — copies nothing, instead of walking every side map there is.
---@param id integer
---@param sourceId integer
function Arena:copySide(id, sourceId)
	local mask = self.sideMask[sourceId]
	local cleared = bit.band(self.sideMask[id], bit.bnot(mask))
	local names = self.sideNames
	while cleared ~= 0 do
		local low = bit.band(cleared, -cleared)
		cleared = bit.band(cleared, cleared - 1)
		self.side[names[BIT_INDEX[low]]][id] = nil
	end
	while mask ~= 0 do
		local low = bit.band(mask, -mask)
		mask = bit.band(mask, mask - 1)
		local name = names[BIT_INDEX[low]]
		self.side[name][id] = self.side[name][sourceId]
	end
	local extras = self.sideExtra
	for index = 1, #extras do
		local name = extras[index]
		local held = self.side[name]
		held[id] = held[sourceId]
	end
	self.sideMask[id] = self.sideMask[sourceId]
end

--- Copy the field map of one row onto another, so the target has the same fields in a map of its
--- own. This is what `types.copy` needs: the isolating copy must not carry a later write back to
--- the row it copied, and building it field by field would sort it again.
---@param id integer
---@param sourceId integer
function Arena:cloneFields(id, sourceId)
	local sourceMap = self.rows[sourceId].map
	if sourceMap == 0 then
		self.rows[id].map = 0
		return
	end
	local count = self.fieldMapCounts[sourceMap]
	local oldHead = self.fieldMapHeads[sourceMap]
	local map = self:newFieldMap()
	if count > 0 then
		local head = self:reserveFields(count)
		for entry = 0, count - 1 do
			self.fieldSlab[head + entry] = self.fieldSlab[oldHead + entry]
		end
		self.fieldMapHeads[map] = head
		self.fieldMapCounts[map] = count
		self.fieldMapCaps[map] = count
	end
	self.rows[id].map = map
end

--- A kind that keeps fields. A copy or a promotion shares the field map only for these: nothing
--- writes a field to a number or a string, and a map for those would be an id nothing reads.
---@param kind integer
local function hasFields(kind)
	return kind == KIND.object or kind == KIND.class or kind == KIND.fn
end

--- A shallow copy of a row: every column and every slice is shared, which is what copying a
--- type table did. The field map id is shared too, so a field written through either row is
--- visible through both, exactly as a shared Lua `fields` table was.
---@param id integer
---@return lye.Type
function Arena:copyRow(id)
	local copy = self:newType(self.rows[id].kind)
	-- A copy shares the field map of the row it copies, exactly as a shared Lua `fields` table
	-- was: a field written through either row is visible through both, including a write after the
	-- copy. A row that has no map yet gets one here, so the sharing survives that later write.
	if self.rows[id].map == 0 and hasFields(self.rows[id].kind) then
		self.rows[id].map = self:newFieldMap()
	end
	local source = self.rows[id]
	local target = self.rows[copy.id]
	target.flags = source.flags
	target.a, target.b, target.c, target.d, target.e, target.f, target.g =
		source.a, source.b, source.c, source.d, source.e, source.f, source.g
	target.value = source.value
	-- The copy keeps the same kind, so its block has the same layout and the slices are shared:
	-- a member list written through one row is the other's, as the current dense columns were.
	local base = self:newVectorBlock(source.kind)
	if base ~= 0 then
		local old = source.vecBase
		for offset = 0, KIND_BLOCK[source.kind] - 1 do
			self.vectors[base + offset] = self.vectors[old + offset]
		end
		target.vecBase = base
	end
	target.map = source.map
	self:copySide(copy.id, id)
	local held = self.meta[id]
	if held then self.meta[copy.id] = held end
	return copy
end

--- Rewrite a row from another row in place, keeping the target's id. This is `types.promote`:
--- every holder of the placeholder sees the answer, and there is only one row afterwards.
---@param id integer
---@param sourceId integer
function Arena:copyInto(id, sourceId)
	local sourceKind = self.rows[sourceId].kind
	-- A promotion rewrites the target's row from the source's, so the two share the field map
	-- afterwards. A source that has no map yet gets one here for the kinds that carry fields, so a
	-- field learned after the promotion is visible through the row that was promoted.
	if self.rows[sourceId].map == 0 and hasFields(sourceKind) then
		self.rows[sourceId].map = self:newFieldMap()
	end
	local source = self.rows[sourceId]
	local target = self.rows[id]
	local oldKind = target.kind
	target.kind = source.kind
	target.flags = source.flags
	target.a, target.b, target.c, target.d, target.e, target.f, target.g =
		source.a, source.b, source.c, source.d, source.e, source.f, source.g
	target.value = source.value
	-- The target takes the source's kind, so it takes a block of that kind's layout: a fn has
	-- three headers where a union has one. A block of the same size is filled in place and the
	-- slices are shared with the source, exactly as the dense columns were.
	local sourceBase = source.vecBase
	local size = KIND_BLOCK[source.kind]
	if not size then
		if target.vecBase ~= 0 then
			self:freeVectorBlock(target.vecBase, KIND_BLOCK[oldKind] or 0)
			target.vecBase = 0
		end
	else
		local base = target.vecBase
		if base == 0 or (KIND_BLOCK[oldKind] or 0) ~= size then
			if base ~= 0 then self:freeVectorBlock(base, KIND_BLOCK[oldKind] or 0) end
			base = self:newVectorBlock(source.kind)
			target.vecBase = base
		end
		if sourceBase == 0 then
			for offset = 0, size - 1 do
				local header = self.vectors[base + offset]
				header.head, header.count, header.cap = 0, 0, 0
			end
		else
			for offset = 0, size - 1 do
				self.vectors[base + offset] = self.vectors[sourceBase + offset]
			end
		end
	end
	target.map = source.map
	self:copySide(id, sourceId)
	local held = self.meta[sourceId]
	if held then self.meta[id] = held else self.meta[id] = nil end
	wroteId(self.index, id)
end

--- The side value a row keeps under a name, or nil when it has none. The value is whatever the
--- installer of that name stores: a field map, a type, or a table of bindings.
---@param id integer
---@param name string
---@return unknown
function Arena:sideOf(id, name)
	local held = self.side[name]
	return held and held[id] or nil
end

---@param id integer
---@param name string
---@param value unknown
function Arena:setSide(id, name, value)
	local held = self.side[name]
	local bitIndex = self.sideBits[name]
	if value == nil then
		-- Clearing a name a row never had is the common case: `substituted` copies a function by
		-- asking for every side value it might have, and only a few rows carry any.
		if not held then return end
		if bitIndex then
			if bit.band(self.sideMask[id], SIDE_BITS[bitIndex]) == 0 then return end
			self.sideMask[id] = bit.band(self.sideMask[id], bit.bnot(SIDE_BITS[bitIndex]))
		end
		held[id] = nil
		wroteId(self.index, id)
		return
	end
	if not held then
		held = {}
		self.side[name] = held
		-- The names are kept in an array so copying a row can walk the maps numerically; iterating
		-- `pairs` there was a hash iteration in the copy path and does not compile as a loop.
		local count = #self.sideNames + 1
		self.sideNames[count] = name
		if count <= 32 then
			bitIndex = count
			self.sideBits[name] = count
		else
			-- More names than the mask has bits: the ones past 32 are copied unconditionally.
			self.sideExtra[#self.sideExtra + 1] = name
		end
	end
	held[id] = value
	if bitIndex then
		self.sideMask[id] = bit.bor(self.sideMask[id], SIDE_BITS[bitIndex])
	end
	wroteId(self.index, id)
end

--- A side map used by a row, made on demand.
---@param id integer
---@param name string
---@return table<integer, unknown>
function Arena:sideMap(id, name)
	local held = self:sideOf(id, name)
	if not held then
		held = {}
		self:setSide(id, name, held)
	end
	return held
end

---@param id integer
---@return lye.type.Meta
function Arena:metaOf(id)
	local held = self.meta[id]
	if not held then held = {}; self.meta[id] = held end
	return held
end

--- What a collection did, and what the arena holds afterwards.
---@class lye.type.ArenaStats
---@field rows integer rows allocated, counting the free ones
---@field live integer rows reachable from a root
---@field free integer rows reclaimed and waiting for reuse
---@field slab integer entries in the compacted uint32 slab
---@field fieldSlab integer entries in the compacted field slab
---@field maps integer field-map ids allocated
---@field names integer interned names the live rows read
---@field capacity integer row capacity
---@field vectors integer vector headers in use

--- The arena as it stands, without collecting.
---@return lye.type.ArenaStats
function Arena:stats()
	return {
		rows = self.count, live = self.count - #self.freeRows, free = #self.freeRows,
		slab = self.slabCount, fieldSlab = self.fieldCount, maps = self.mapCount,
		names = #self.strings,
		capacity = self.capacity, vectors = self.vectorBases,
	}
end

--- Keep a row alive for the life of the arena, whatever handles the Lua side holds. The
--- singletons and anything a later stage copies a finished analysis out of are pinned here.
---@param value lye.Type|integer a handle, or a row id
---@return boolean pinned
function Arena:pin(value)
	local id
	if type(value) == "number" then
		id = value
	else
		local ref = arena.asType(value)
		if not ref or ref.arena ~= self.index then return false end
		id = ref.id
	end
	if id < 1 or id > self.count then return false end
	self.pinned[id] = true
	return true
end

---@param value lye.Type|integer
---@return boolean
function Arena:unpin(value)
	local id
	if type(value) == "number" then
		id = value
	else
		local ref = arena.asType(value)
		if not ref or ref.arena ~= self.index then return false end
		id = ref.id
	end
	if not self.pinned[id] then return false end
	self.pinned[id] = nil
	return true
end

---@param value lye.Type|integer
---@return boolean
function Arena:isPinned(value)
	local id
	if type(value) == "number" then
		id = value
	else
		local ref = arena.asType(value)
		if not ref then return false end
		id = ref.id
	end
	return self.pinned[id] == true
end

--- Reclaim the rows no live handle reaches, at a point where no analysis holds a raw id.
---
--- A full collector cycle runs first, so the weak handle table holds exactly the handles a Lua
--- value still holds: those rows are the roots, beside the pinned ones. The mark walks every id a
--- row stores — the scalar columns of its kind, its vector slots, its field map and its side maps
--- — because only the parent handle is a Lua value; its children are raw ids the collector cannot
--- see. Unmarked rows go on the free list, their side and meta entries are dropped, and both slabs
--- are copied down to their live slices. Row ids do not move, so a handle that survives the
--- collection still names the same data; the vector headers are repacked, which no caller can see
--- because a block's base is arena-internal.
---@return lye.type.ArenaStats
function Arena:collect()
	if COMPACT then return self:compact() end
	local hook = arena.onCollect
	if hook then hook(self) end
	-- A step would read a half-swept weak table. This is the safe point the caller promised, so
	-- the full pause is the price of an honest root set.
	collectgarbage("collect")

	local count, rows = self.count, self.rows
	local vectors, slab = self.vectors, self.slab
	local fieldHeads, fieldCounts, fieldSlab = self.fieldMapHeads, self.fieldMapCounts, self.fieldSlab
	local marks = ffi.new("uint8_t[?]", count + 1)
	local mapMarks = ffi.new("uint8_t[?]", self.mapCount + 1)
	local queue = {}
	local index = self.index
	local stringPart = STRING_PART

	--- `eachRowChild` writes the id it is handed back, so a mark action has to answer it.
	---@param id integer
	---@return integer
	local function push(id)
		if id >= 1 and id <= count and marks[id] == 0 then
			marks[id] = 1
			queue[#queue + 1] = id
		end
		return id
	end

	-- A side value can be a handle, a list of them (`alternatives`), or a map whose values are
	-- handles (`operators`, `literalFields`, `bindings`). Two levels reach every one of those.
	---@param value unknown
	---@param depth integer
	local function markValue(value, depth)
		local valueType = type(value)
		if valueType == "cdata" then
			if ffi.istype("struct lye_type_ref", value) then
				local ref = value --[[@as lye.Type]]
				if ref.arena == index then push(ref.id) end
			end
		elseif valueType == "table" and depth < 2 then
			for _, nested in pairs(value) do markValue(nested, depth + 1) end
		end
	end

	for id = 1, count do
		if self.pinned[id] or rawget(self.handles, id) ~= nil then push(id) end
	end

	local position = 1
	while position <= #queue do
		local id = queue[position]
		position += 1
		local row = rows[id]
		local kind = row.kind
		eachRowChild(row, kind, push)
		local slots = KIND_SLOTS[kind]
		local base = row.vecBase
		if slots and base ~= 0 then
			for offset = 0, #slots - 1 do
				local header = vectors[base + offset]
				local total = header.count
				if total > 0 then
					local head = header.head
					for entry = 0, total - 1 do
						local raw = slab[head + entry]
						if bit.band(raw, stringPart) == 0 then push(raw) end
					end
				end
			end
		end
		local map = row.map
		if map ~= 0 and mapMarks[map] == 0 then
			mapMarks[map] = 1
			local total = fieldCounts[map]
			local head = fieldHeads[map]
			for entry = 1, total do push(fieldSlab[head + entry - 1].type) end
		end
		local mask = self.sideMask[id]
		local names = self.sideNames
		while mask ~= 0 do
			local low = bit.band(mask, -mask)
			mask = bit.band(mask, mask - 1)
			local value = self.side[names[BIT_INDEX[low]]][id]
			if value ~= nil then markValue(value, 0) end
		end
		local extras = self.sideExtra
		for nameIndex = 1, #extras do
			local value = self.side[extras[nameIndex]][id]
			if value ~= nil then markValue(value, 0) end
		end
		local held = self.meta[id]
		if held then
			markValue(held.spread, 0)
			markValue(held.metatable, 0)
		end
	end

	-- Rows an earlier collection freed are already clear and on the free list; only the rows that
	-- died since it need the walk. The flag says which, so a collection over a steady arena touches
	-- the dead set rather than every id the arena ever handed out.
	local freeRows = self.freeRows
	for id = 1, count do
		if marks[id] == 0 and bit.band(rows[id].flags, FLAG.FREED) == 0 then
			local row = rows[id]
			row.flags = FLAG.FREED
			row.a, row.b, row.c, row.d, row.e, row.f, row.g = 0, 0, 0, 0, 0, 0, 0
			row.kind = 0
			row.map = 0
			row.vecBase = 0
			row.value = 0
			rawset(self.handles, id, nil)
			local mask = self.sideMask[id]
			local names = self.sideNames
			while mask ~= 0 do
				local low = bit.band(mask, -mask)
				mask = bit.band(mask, mask - 1)
				self.side[names[BIT_INDEX[low]]][id] = nil
			end
			local extras = self.sideExtra
			for nameIndex = 1, #extras do self.side[extras[nameIndex]][id] = nil end
			self.sideMask[id] = 0
			self.meta[id] = nil
			freeRows[#freeRows + 1] = id
		end
	end

	-- The mark queue is exactly the live set: every later walk reads it rather than the whole row
	-- range, which an arena that reuses ids for one document keeps far larger than the live set.
	local live = queue
	local liveCount = #live
	local slabCount = 0
	for entry = 1, liveCount do
		local id = live[entry]
		local slots = KIND_SLOTS[rows[id].kind]
		local base = rows[id].vecBase
		if slots and base ~= 0 then
			for offset = 0, #slots - 1 do slabCount += vectors[base + offset].count end
		end
	end

	-- Names no live row reads are reclaimed. A string id is arena-internal: row columns, slab
	-- string parts and field names are its only users, and a collection rewrites all three below,
	-- so renumbering is a rewrite rather than a change of meaning. Kept ids stay in their old
	-- relative order, because a field map is sorted by name id and `fieldSet` searches it by that
	-- order; compaction must not reorder what it keeps.
	local used = {}
	for entry = 1, liveCount do
		local id = live[entry]
		local row = rows[id]
		eachRowString(row, row.kind, function(name)
			if name ~= 0 then used[name] = true end
			return name
		end)
		local slots = KIND_SLOTS[row.kind]
		local base = row.vecBase
		if slots and base ~= 0 then
			for offset = 0, #slots - 1 do
				local header = vectors[base + offset]
				local total = header.count
				local head = header.head
				for part = 0, total - 1 do
					local raw = slab[head + part]
					if bit.band(raw, stringPart) ~= 0 then used[bit.band(raw, MAX_ID)] = true end
				end
			end
		end
		local map = row.map
		if map ~= 0 and mapMarks[map] ~= 0 then
			local total = fieldCounts[map]
			local head = fieldHeads[map]
			for part = 1, total do used[fieldSlab[head + part - 1].name] = true end
		end
	end
	-- Both tables are compacted in place rather than replaced. A reader that walks the columns
	-- directly — `lye-doc.type` does — names these two once and keeps them; a collection between
	-- two analyses would otherwise leave that reader resolving names through the ids of a sweep
	-- that no longer exists, and every field it looked up after that would miss.
	local nameRemap = {}
	local strings, stringIds = self.strings, self.stringIds
	local oldNames = #strings
	for old = 1, oldNames do
		if not used[old] then stringIds[strings[old]] = nil end
	end
	local name = 0
	for old = 1, oldNames do
		if used[old] then
			name += 1
			local text = strings[old]
			nameRemap[old] = name
			strings[name] = text
		end
	end
	for old = name + 1, oldNames do strings[old] = nil end
	for id = 1, name do stringIds[strings[id]] = id end

	-- Field maps are renumbered densely as well. A map id is read from one place — its row's
	-- `map` column — so dropping the ids of maps no row uses is a rewrite of that column and of
	-- the slabs below.
	local mapRemap = {}
	local liveMaps = 0
	for map = 1, self.mapCount do
		if mapMarks[map] ~= 0 then
			liveMaps += 1
			mapRemap[map] = liveMaps
		end
	end
	-- One pass over the live set rewrites the row columns, copies each live slice to the front of
	-- a fresh slab and renumbers the row's map. A vector block is repacked too: a block base is
	-- arena-internal, so no caller can see it move.
	local slabSize = 1024
	while slabSize < slabCount + 1 do slabSize = slabSize * 2 end
	local compactSlab = ffi.new("uint32_t[?]", slabSize)
	local blockTotal = VECTOR_RESERVED
	for entry = 1, liveCount do
		local slots = KIND_SLOTS[rows[live[entry]].kind]
		local base = rows[live[entry]].vecBase
		if slots and base ~= 0 then blockTotal += #slots end
	end
	local vectorSize = 64
	while vectorSize < blockTotal + 1 do vectorSize = vectorSize * 2 end
	local compactVectors = ffi.new(VECTOR .. "[?]", vectorSize)
	local write = 1
	local blockWrite = VECTOR_RESERVED
	for entry = 1, liveCount do
		local id = live[entry]
		local row = rows[id]
		eachRowString(row, row.kind, function(old) return nameRemap[old] or 0 end)
		if row.map ~= 0 then row.map = mapRemap[row.map] or 0 end
		local slots = KIND_SLOTS[row.kind]
		local oldBase = row.vecBase
		if slots and oldBase ~= 0 then
			local base = blockWrite
			blockWrite += #slots
			for offset = 0, #slots - 1 do
				local header = vectors[oldBase + offset]
				local out = compactVectors[base + offset]
				local total = header.count
				if total > 0 then
					local head = header.head
					for part = 0, total - 1 do
						local raw = slab[head + part]
						if bit.band(raw, stringPart) ~= 0 then
							raw = bit.bor(stringPart, nameRemap[bit.band(raw, MAX_ID)] or 0)
						end
						compactSlab[write + part] = raw
					end
					out.head, out.count, out.cap = write, total, total
					write += total
				end
			end
			row.vecBase = base
		end
	end
	self.slab, self.slabCount, self.slabCapacity = compactSlab, write - 1, slabSize
	self.vectors, self.vectorBases, self.vectorCapacity = compactVectors, blockWrite, vectorSize

	local fieldTotal = 0
	for map = 1, self.mapCount do
		if mapMarks[map] ~= 0 then fieldTotal += fieldCounts[map] end
	end
	local mapCapacity = 64
	while mapCapacity < math.max(64, liveMaps + bit.rshift(liveMaps, 2)) do mapCapacity = mapCapacity * 2 end
	local compactFieldHeads = ffi.new("uint32_t[?]", mapCapacity + 1)
	local compactFieldCounts = ffi.new("uint32_t[?]", mapCapacity + 1)
	local compactFieldCaps = ffi.new("uint32_t[?]", mapCapacity + 1)
	local fieldSize = 512
	while fieldSize < fieldTotal + 1 do fieldSize = fieldSize * 2 end
	local compactFields = ffi.new(FIELD .. "[?]", fieldSize)
	local writeFields = 1
	for map = 1, self.mapCount do
		local newMap = mapRemap[map]
		if newMap then
			local total = fieldCounts[map]
			compactFieldCounts[newMap] = total
			compactFieldCaps[newMap] = total
			if total > 0 then
				local head = fieldHeads[map]
				for entry = 0, total - 1 do
					local held = fieldSlab[head + entry]
					local out = compactFields[writeFields + entry]
					out.name, out.type = nameRemap[held.name] or 0, held.type
				end
				compactFieldHeads[newMap] = writeFields
				writeFields += total
			end
		end
	end
	self.fieldSlab, self.fieldCount, self.fieldCapacity = compactFields, writeFields - 1, fieldSize
	self.fieldMapHeads, self.fieldMapCounts, self.fieldMapCaps =
		compactFieldHeads, compactFieldCounts, compactFieldCaps
	self.mapCapacity, self.mapCount = mapCapacity, liveMaps
	self.freeMaps = {}

	-- The per-row columns were sized for the largest document the session ever read. Now that
	-- the dead rows are known, they are sized for what survives, with room for the next document
	-- to grow into: rows are reused before the arrays are allocated again, and a collection
	-- between documents is cheaper than a resident set that keeps the peak for the whole session.
	local least = math.max(256, count + math.floor(count / 2))
	if least < self.capacity then
		local capacity = 256
		while capacity < least do capacity = capacity * 2 end
		if capacity < self.capacity then
			local newRows = ffi.new(ROWS .. "[?]", capacity + 1)
			local newSideMask = ffi.new("uint32_t[?]", capacity + 1)
			ffi.copy(newRows, rows, (count + 1) * ffi.sizeof(ROWS))
			ffi.copy(newSideMask, self.sideMask, (count + 1) * 4)
			self.rows, self.sideMask = newRows, newSideMask
			self.capacity = capacity
		end
	end

	-- The Lua tables keyed by row id were sized for the peak too, and nil-ing an entry leaves the
	-- table's capacity behind: a side map that held half a million writes is a few megabytes of
	-- hash part after every one of them is gone. Rebuilding the ones a collection edited hands that
	-- capacity back, which is most of what the arena holds between documents.
	local compactSide = {}
	for sideName, map in pairs(self.side) do
		local fresh = {}
		for id, value in pairs(map) do fresh[id] = value end
		compactSide[sideName] = fresh
	end
	self.side = compactSide
	local compactMeta = {}
	for id, value in pairs(self.meta) do compactMeta[id] = value end
	self.meta = compactMeta
	local compactHandles = newTable(count + 1, 0)
	for id, ref in pairs(self.handles) do compactHandles[id] = ref end
	setmetatable(compactHandles, getmetatable(self.handles))
	self.handles = compactHandles
	local compactPinned = {}
	for id in pairs(self.pinned) do compactPinned[id] = true end
	self.pinned = compactPinned
	self.freeRows, self.freeVectors = freeRows, {}
	-- Rows are reused long before the row count grows again, and a re-analysis appends slab slices
	-- and field maps even when every row comes off the free list. The trigger therefore counts
	-- allocations since the last collection, against a budget taken from what survived.
	local livePressure = liveCount + self.slabCount + self.fieldCount + liveMaps + blockWrite
	self.allocated = 0
	self.collectAt = math.max(64, math.floor(livePressure / 2))
	-- The arrays the column cache names were replaced; the next read selects the arena again.
	if cachedIndex == self.index then forgetColumns() end
	columnsGrew(self)
	return {
		rows = count, live = liveCount, free = #freeRows,
		slab = self.slabCount, fieldSlab = self.fieldCount, maps = self.mapCount,
		names = #self.strings,
		capacity = self.capacity, vectors = self.vectorBases,
	}
end

--- Reclaim the rows no live handle reaches, and renumber the ones that survive to `1..live`, at a
--- point where no analysis holds a raw id. On by default; `LYE_ARENA_COMPACT=0` turns it off. A raw
--- id held anywhere outside this module across a collection is not remapped, and the direct column
--- readers would then index a column with it.
---
--- A full collector cycle runs first, so the weak handle table holds exactly the handles a Lua
--- value still holds: those rows are the roots, beside the pinned ones. The mark walks every id
--- a row stores — the scalar columns of its kind, every vector slot, its field map and its side
--- maps — because only the parent handle is a Lua value; its children are raw ids the collector
--- cannot see. Unmarked rows are cleared and dropped.
---
--- Renumbering is what keeps the arrays the size of the live set rather than of the session's
--- peak: a document appends rows no later document reads, and without a compaction the capacity
--- only ever follows the highest id handed out. Every id the arena stores is rewritten — the row
--- columns, the slabs, the field-map ids and every handle a Lua value holds — so a handle keeps
--- naming the row it named. `onCompact` runs last, for whatever outside table is keyed by a raw
--- id and can rebuild itself from the remap.
---
--- A handle: `ref.id` is a `uint32_t` field, so a handle a caller holds is updated in place and
--- `ref.arena` never changes. The remap is indexed by the old id and holds 0 for a dead row.
---@return lye.type.ArenaStats
function Arena:compact()
	local hook = arena.onCollect
	if hook then hook(self) end
	-- A step would read a half-swept weak table. This is the safe point the caller promised, so
	-- the full pause is the price of an honest root set.
	collectgarbage("collect")

	local count, rows = self.count, self.rows
	local vectors, slab = self.vectors, self.slab
	local fieldHeads, fieldCounts, fieldSlab = self.fieldMapHeads, self.fieldMapCounts, self.fieldSlab
	local marks = ffi.new("uint8_t[?]", count + 1)
	local mapMarks = ffi.new("uint8_t[?]", self.mapCount + 1)
	local queue = {}
	local index = self.index
	local stringPart = STRING_PART

	--- `eachRowChild` writes the id it is handed back, so a mark action has to answer it.
	---@param id integer
	---@return integer
	local function push(id)
		if id >= 1 and id <= count and marks[id] == 0 then
			marks[id] = 1
			queue[#queue + 1] = id
		end
		return id
	end

	-- A side value can be a handle, a list of them (`alternatives`), or a map whose values are
	-- handles (`operators`, `literalFields`, `bindings`). Two levels reach every one of those;
	-- deeper tables are the analyzer's own (`fieldWrites` keeps the scope and the analysis there),
	-- and a type they hold is alive through the Lua value that reaches it anyway.
	---@param value unknown
	---@param depth integer
	local function markValue(value, depth)
		local valueType = type(value)
		if valueType == "cdata" then
			if ffi.istype("struct lye_type_ref", value) then
				-- The cdata test above is the FFI boundary; only the FFI layer knows the handle shape.
				local ref = value --[[@as lye.Type]]
				if ref.arena == index then push(ref.id) end
			end
		elseif valueType == "table" and depth < 2 then
			for _, nested in pairs(value) do markValue(nested, depth + 1) end
		end
	end

	for id = 1, count do
		if self.pinned[id] or rawget(self.handles, id) ~= nil then push(id) end
	end

	local position = 1
	while position <= #queue do
		local id = queue[position]
		position += 1
		local row = rows[id]
		local kind = row.kind
		eachRowChild(row, kind, push)
		local slots = KIND_SLOTS[kind]
		local base = row.vecBase
		if slots and base ~= 0 then
			for offset = 0, #slots - 1 do
				local header = vectors[base + offset]
				local total = header.count
				if total > 0 then
					local head = header.head
					for entry = 0, total - 1 do
						local raw = slab[head + entry]
						if bit.band(raw, stringPart) == 0 then push(raw) end
					end
				end
			end
		end
		local map = row.map
		if map ~= 0 and mapMarks[map] == 0 then
			mapMarks[map] = 1
			local total = fieldCounts[map]
			local head = fieldHeads[map]
			for entry = 1, total do push(fieldSlab[head + entry - 1].type) end
		end
		local mask = self.sideMask[id]
		local names = self.sideNames
		while mask ~= 0 do
			local low = bit.band(mask, -mask)
			mask = bit.band(mask, mask - 1)
			local value = self.side[names[BIT_INDEX[low]]][id]
			if value ~= nil then markValue(value, 0) end
		end
		local extras = self.sideExtra
		for nameIndex = 1, #extras do
			local value = self.side[extras[nameIndex]][id]
			if value ~= nil then markValue(value, 0) end
		end
		local held = self.meta[id]
		if held then
			markValue(held.spread, 0)
			markValue(held.metatable, 0)
		end
	end

	-- Rows an earlier collection freed are already clear; only the rows that died since it need
	-- the walk. The flag says which, so a collection over a steady arena touches the dead set
	-- rather than every id the arena ever handed out.
	for id = 1, count do
		if marks[id] == 0 and bit.band(rows[id].flags, FLAG.FREED) == 0 then
			local row = rows[id]
			row.flags = FLAG.FREED
			row.a, row.b, row.c, row.d, row.e, row.f, row.g = 0, 0, 0, 0, 0, 0, 0
			row.kind = 0
			row.map = 0
			row.vecBase = 0
			row.value = 0
			rawset(self.handles, id, nil)
			local mask = self.sideMask[id]
			local names = self.sideNames
			while mask ~= 0 do
				local low = bit.band(mask, -mask)
				mask = bit.band(mask, mask - 1)
				self.side[names[BIT_INDEX[low]]][id] = nil
			end
			local extras = self.sideExtra
			for nameIndex = 1, #extras do self.side[extras[nameIndex]][id] = nil end
			self.sideMask[id] = 0
			self.meta[id] = nil
		end
	end

	-- The renumbered ids: live rows keep their relative order, so a row's new id is its rank among
	-- the live ones. Dead rows map to 0, which is what an id column already means by "none".
	local rowRemap = ffi.new("uint32_t[?]", count + 1)
	local liveCount = 0
	for id = 1, count do
		if marks[id] ~= 0 then
			liveCount += 1
			rowRemap[id] = liveCount
		end
	end

	-- The arrays the rows, the vector headers and the side mask go into are sized for what
	-- survives, with room for the next document to grow into; a collection between documents is
	-- cheaper than a resident set that keeps the session's peak for the whole session. The room is
	-- never more than the arrays already had: an edit's compaction that sized 23052 live rows by
	-- the rule alone went from 32768 to 65536 rows, holding more after the collection than before
	-- it, and growing when a document needs it is `grow`'s job.
	local capacity = 256
	while capacity < math.max(256, liveCount + bit.rshift(liveCount, 1)) do capacity = capacity * 2 end
	capacity = math.min(capacity, self.capacity)
	local compactRows = ffi.new(ROWS .. "[?]", capacity + 1)
	local compactSideMask = ffi.new("uint32_t[?]", capacity + 1)

	local slabCount = 0
	local blockTotal = VECTOR_RESERVED
	for id = 1, count do
		if marks[id] ~= 0 then
			local slots = KIND_SLOTS[rows[id].kind]
			local base = rows[id].vecBase
			if slots and base ~= 0 then
				blockTotal += #slots
				for offset = 0, #slots - 1 do slabCount += vectors[base + offset].count end
			end
		end
	end
	local slabSize = 1024
	while slabSize < slabCount + 1 do slabSize = slabSize * 2 end
	local compactSlab = ffi.new("uint32_t[?]", slabSize)
	local vectorSize = 64
	while vectorSize < blockTotal + 1 do vectorSize = vectorSize * 2 end
	local compactVectors = ffi.new(VECTOR .. "[?]", vectorSize)

	-- Names no live row reads are reclaimed first: a string id is arena-internal (row columns,
	-- slab string parts and field names), so renumbering is a rewrite of those three rather than a
	-- change of meaning. Kept ids stay in their old relative order, because a field map is sorted
	-- by name id and `fieldSet` searches it by that order.
	local used = {}
	for id = 1, count do
		if marks[id] ~= 0 then
			local row = rows[id]
			eachRowString(row, row.kind, function(name)
				if name ~= 0 then used[name] = true end
				return name
			end)
			local slots = KIND_SLOTS[row.kind]
			local base = row.vecBase
			if slots and base ~= 0 then
				for offset = 0, #slots - 1 do
					local header = vectors[base + offset]
					local total = header.count
					local head = header.head
					for part = 0, total - 1 do
						local raw = slab[head + part]
						if bit.band(raw, stringPart) ~= 0 then used[bit.band(raw, MAX_ID)] = true end
					end
				end
			end
			local map = row.map
			if map ~= 0 and mapMarks[map] ~= 0 then
				local total = fieldCounts[map]
				local head = fieldHeads[map]
				for part = 1, total do used[fieldSlab[head + part - 1].name] = true end
			end
		end
	end
	-- Both tables are compacted in place rather than replaced. A reader that walks the columns
	-- directly — `lye-doc.type` does, and the accessor cache below does — names these two once
	-- and keeps them; a collection between two analyses would otherwise leave that reader
	-- resolving names through the ids of a sweep that no longer exists, and every field it looked
	-- up after that would miss. A copy down writes only an entry it already read (`name <= old`),
	-- so the compaction cannot lose a name to itself.
	local nameRemap = {}
	local strings, stringIds = self.strings, self.stringIds
	local oldNames = #strings
	for old = 1, oldNames do
		if not used[old] then stringIds[strings[old]] = nil end
	end
	local name = 0
	for old = 1, oldNames do
		if used[old] then
			name += 1
			local text = strings[old]
			nameRemap[old] = name
			strings[name] = text
		end
	end
	for old = name + 1, oldNames do strings[old] = nil end
	for id = 1, name do stringIds[strings[id]] = id end

	-- Field maps are renumbered densely as well. A map id is read from one place — its row's
	-- `map` column — so dropping the ids of maps no row uses is a rewrite of that column and of
	-- the slabs below.
	local mapRemap = {}
	local liveMaps = 0
	for map = 1, self.mapCount do
		if mapMarks[map] ~= 0 then
			liveMaps += 1
			mapRemap[map] = liveMaps
		end
	end
	local mapCapacity = 64
	while mapCapacity < math.max(64, liveMaps + bit.rshift(liveMaps, 2)) do mapCapacity = mapCapacity * 2 end
	mapCapacity = math.min(mapCapacity, self.mapCapacity)
	local compactFieldHeads = ffi.new("uint32_t[?]", mapCapacity + 1)
	local compactFieldCounts = ffi.new("uint32_t[?]", mapCapacity + 1)
	local compactFieldCaps = ffi.new("uint32_t[?]", mapCapacity + 1)
	local fieldTotal = 0
	for map = 1, self.mapCount do
		if mapMarks[map] ~= 0 then fieldTotal += fieldCounts[map] end
	end
	local fieldSize = 512
	while fieldSize < fieldTotal + 1 do fieldSize = fieldSize * 2 end
	local compactFields = ffi.new(FIELD .. "[?]", fieldSize)
	local writeFields = 1
	for map = 1, self.mapCount do
		local newMap = mapRemap[map]
		if newMap then
			local total = fieldCounts[map]
			compactFieldCounts[newMap] = total
			compactFieldCaps[newMap] = total
			if total > 0 then
				local head = fieldHeads[map]
				for entry = 0, total - 1 do
					local held = fieldSlab[head + entry]
					local out = compactFields[writeFields + entry]
					out.name, out.type = nameRemap[held.name] or 0, rowRemap[held.type]
				end
				compactFieldHeads[newMap] = writeFields
				writeFields += total
			end
		end
	end

	-- One pass over the live rows writes them down: the scalar columns and the vector headers get
	-- their renumbered ids, each live vector slice moves to the front of the new slab, and the
	-- row's map id is rewritten. The rows are visited in ascending id order and a row's new id is
	-- never past its old one, so a row is read before its slot can be written by a later one.
	---@param old integer
	---@return integer
	local function renumber(old) return rowRemap[old] end
	---@param old integer
	---@return integer
	local function renumberName(old) return nameRemap[old] or 0 end
	local write = 1
	local blockWrite = VECTOR_RESERVED
	local dest = 0
	for id = 1, count do
		if marks[id] ~= 0 then
			dest += 1
			local source = rows[id]
			local kind = source.kind
			local row = compactRows[dest]
			row.kind = kind
			row.flags = source.flags
			row.a, row.b, row.c, row.d, row.e, row.f, row.g =
				source.a, source.b, source.c, source.d, source.e, source.f, source.g
			row.value = source.value
			row.map = source.map ~= 0 and (mapRemap[source.map] or 0) or 0
			eachRowChild(row, kind, renumber)
			eachRowString(row, kind, renumberName)
			local slots = KIND_SLOTS[kind]
			local oldBase = source.vecBase
			if slots and oldBase ~= 0 then
				local base = blockWrite
				blockWrite += #slots
				for offset = 0, #slots - 1 do
					local header = vectors[oldBase + offset]
					local out = compactVectors[base + offset]
					local total = header.count
					if total > 0 then
						local head = header.head
						for part = 0, total - 1 do
							local raw = slab[head + part]
							if bit.band(raw, stringPart) ~= 0 then
								raw = bit.bor(stringPart, renumberName(bit.band(raw, MAX_ID)))
							else
								raw = rowRemap[raw]
							end
							compactSlab[write + part] = raw
						end
						out.head, out.count, out.cap = write, total, total
						write += total
					end
				end
				row.vecBase = base
			else
				row.vecBase = 0
			end
			compactSideMask[dest] = self.sideMask[id]
		end
	end

	-- The Lua tables keyed by row id were sized for the peak too, and nil-ing an entry leaves the
	-- table's capacity behind: a side map that held half a million writes is a few megabytes of
	-- hash part after every one of them is gone. Rebuilding the ones a collection edited hands that
	-- capacity back, and the rows' new ids are keys the rebuilt tables are made with.
	local compactSide = {}
	for sideName, map in pairs(self.side) do
		local fresh = {}
		for id, value in pairs(map) do
			local newId = rowRemap[id]
			if newId ~= 0 then fresh[newId] = value end
		end
		compactSide[sideName] = fresh
	end
	self.side = compactSide
	local compactMeta = {}
	for id, value in pairs(self.meta) do
		local newId = rowRemap[id]
		if newId ~= 0 then compactMeta[newId] = value end
	end
	self.meta = compactMeta
	-- A handle is rewritten in place, so a caller holding one keeps naming the row it named; a
	-- handle of a row that died is gone from the weak table already, and dropping it here is what
	-- would stop it from aliasing a row that took its id.
	local compactHandles = newTable(liveCount + 1, 0)
	for id, ref in pairs(self.handles) do
		local newId = rowRemap[id]
		if newId ~= 0 then
			ref.id = newId
			compactHandles[newId] = ref
		end
	end
	setmetatable(compactHandles, getmetatable(self.handles))
	self.handles = compactHandles
	local compactPinned = {}
	for id in pairs(self.pinned) do
		local newId = rowRemap[id]
		if newId ~= 0 then compactPinned[newId] = true end
	end
	self.pinned = compactPinned

	self.rows, self.sideMask, self.capacity = compactRows, compactSideMask, capacity
	self.vectors, self.vectorBases, self.vectorCapacity = compactVectors, blockWrite, vectorSize
	self.slab, self.slabCount, self.slabCapacity = compactSlab, write - 1, slabSize
	self.fieldSlab, self.fieldCount, self.fieldCapacity = compactFields, writeFields - 1, fieldSize
	self.fieldMapHeads, self.fieldMapCounts, self.fieldMapCaps =
		compactFieldHeads, compactFieldCounts, compactFieldCaps
	self.mapCapacity, self.mapCount = mapCapacity, liveMaps
	self.count = liveCount
	self.freeRows, self.freeMaps, self.freeVectors = {}, {}, {}
	-- Rows are appended from the live set again, and a re-analysis appends slab slices and field
	-- maps even when the row count does not move. The trigger therefore counts allocations since
	-- the last collection, against a budget taken from what survived: an absolute high-water
	-- threshold would grow with itself and let the arena drift up with every edit even while the
	-- live set stayed the same.
	local livePressure = liveCount + self.slabCount + self.fieldCount + liveMaps + blockWrite
	self.allocated = 0
	self.collectAt = math.max(64, math.floor(livePressure / 2))
	-- The arrays the column cache names were replaced; the next read selects the arena again.
	if cachedIndex == self.index then forgetColumns() end
	columnsGrew(self)
	-- Whatever outside this module is keyed by a raw id rebuilds itself from the remap now. The
	-- table is the only record of the old ids; a callback must not keep it.
	local hooks = self.compactHooks
	for entry = 1, #hooks do hooks[entry](rowRemap, liveCount) end
	return {
		rows = liveCount, live = liveCount, free = 0,
		slab = self.slabCount, fieldSlab = self.fieldCount, maps = self.mapCount,
		names = #self.strings,
		capacity = self.capacity, vectors = self.vectorBases,
	}
end

--- Register a callback that runs after a collection renumbered the rows. The arena stores ids in
--- its own columns and in every handle it interned, so nothing outside it can be keyed by a raw
--- id across a collection unless it rebuilds from the remap: `remap[oldId]` is the new id, or 0
--- for a row that died. The table is only valid for the length of the call.
---@param callback fun(remap: ffi.cdata*, count: integer)
function Arena:onCompact(callback)
	local hooks = self.compactHooks
	hooks[#hooks + 1] = callback
end

--- Collect only after the arena has allocated half again what its live set occupies since the
--- last collection (and at least 64 entries, so a small arena is not walked at every idle pass).
--- `factor` multiplies that budget: a batch check whose process exits at the end can afford to
--- walk less often, and every walk marks the whole live heap, so the walks are most of what it
--- pays the collector. A session that must stay bounded passes nothing.
--- Nil when nothing was done.
---@param factor number? how many times the growth budget to wait for
---@return lye.type.ArenaStats? stats
function Arena:maybeCollect(factor)
	if not self:collectDue(factor) then return nil end
	return self:collect()
end

--- Whether the arena has allocated half again its live set since the last collection: the point
--- `maybeCollect` walks it, which a caller can ask about before preparing the walk.
---@param factor number? how many times the growth budget to wait for
function Arena:collectDue(factor)
	return self.allocated >= self.collectAt * (factor or 1)
end

-- The method table. Every operation on a type is a method; there is no field-name emulation.
-- `lye-doc.type` installs the algorithm methods (display, union, satisfies, …) on this table.

--- A type is a handle over a row of the arena. The methods below are its API: `t:kind()` is the
--- closed kind, `t:is(KIND.union)` tests it, `t:field(name)` reads a field, `t:paramAt(i)` a
--- parameter, and so on. They are the class's methods because this table is the `__index` the
--- metatype registers, so every reader of a handle sees the same names.
---@class lye.Type
---@field id integer the arena row
---@field arena integer the arena that owns it
---@field is fun(self: lye.Type, kind: integer): boolean
---@field union fun(self: lye.Type, other: lye.Type): lye.Type
---@field intersect fun(self: lye.Type, other: lye.Type): lye.Type
---@field combine fun(self: lye.Type, other: lye.Type): lye.Type
---@field satisfies fun(self: lye.Type, constraint: lye.Type): boolean
---@field lookupField fun(self: lye.Type, name: string): lye.Type?
---@field index fun(self: lye.Type, key: lye.Type): lye.Type
---@field keyof fun(self: lye.Type): lye.Type
---@field length fun(self: lye.Type): lye.Type
---@field narrowTruthy fun(self: lye.Type, want: boolean): lye.Type?
---@field narrowNil fun(self: lye.Type, want: boolean): lye.Type?
---@field narrowTo fun(self: lye.Type, wanted: lye.Type?): lye.Type?
---@field exclude fun(self: lye.Type, unwanted: lye.Type?): lye.Type?
---@field substitute fun(self: lye.Type, bindings: table<string, lye.Type>): lye.Type
---@field promote fun(self: lye.Type, actual: lye.Type): boolean
---@field ownerOf fun(self: lye.Type): string?
---@field display fun(self: lye.Type): string
---@field describe fun(self: lye.Type): string
local Type = {}

--- `self.arena` is a `uint32_t`, so the usual path is one number compare against the cached
--- index; the field read is what a Lua table lookup would otherwise cost twice.
---@param kind integer
---@return boolean
function Type:is(kind)
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	return cachedRows[self.id].kind == kind
end

---@return integer
function Type:kind()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	return cachedRows[self.id].kind
end

---@param self lye.Type
---@param flag integer
local function flagOf(self, flag)
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	return bit.band(cachedRows[self.id].flags, flag) ~= 0
end

---@param self lye.Type
---@param flag integer
---@param value boolean
local function setFlagOf(self, flag, value)
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if value then row.flags = bit.bor(row.flags, flag)
	else row.flags = bit.band(row.flags, bit.bnot(flag)) end
	wrote(self)
end

--- The name a name-bearing row holds: an `extern`, an `infer`, or a `class`. Another kind keeps a
--- child id or a flag in the same column, so a reader gets nil there without the signature
--- claiming it; a caller asks a name only of a kind that has one.
---@return string
function Type:name()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	return cachedStrings[cachedRows[self.id].a]
end

---@param value string?
function Type:setName(value)
	local held = selectArena(self.arena)
	held.rows[self.id].a = value and held:intern(value) or 0
	wrote(self)
end

--- The alias a union or intersection was read from, if any. Another kind keeps a child id, an
--- operator or a name in the same column, so the alias is only the string a union-shaped row
--- stores there; reading it on any other kind would answer with an unrelated interned string.
---@return string?
function Type:aliasName()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.union and row.kind ~= KIND.intersection then return nil end
	return cachedStrings[row.a]
end

---@return string?
function Type:text()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if bit.band(row.flags, FLAG.HAS_TEXT) == 0 then return nil end
	return cachedStrings[row.a]
end

---@return number|boolean?
function Type:value()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind == KIND.boolean then
		if bit.band(row.flags, FLAG.HAS_VALUE) == 0 then return nil end
		return bit.band(row.flags, FLAG.VALUE_TRUE) ~= 0
	end
	if bit.band(row.flags, FLAG.HAS_VALUE) == 0 then return nil end
	return row.value
end

---@param value number|boolean?
function Type:setValue(value)
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind == KIND.boolean then
		if value == nil then
			row.flags = bit.band(row.flags, bit.bnot(FLAG.HAS_VALUE))
		else
			row.flags = bit.bor(row.flags, FLAG.HAS_VALUE)
			if value then row.flags = bit.bor(row.flags, FLAG.VALUE_TRUE)
			else row.flags = bit.band(row.flags, bit.bnot(FLAG.VALUE_TRUE)) end
		end
		wrote(self)
		return
	end
	if value == nil then
		row.flags = bit.band(row.flags, bit.bnot(FLAG.HAS_VALUE))
	else
		row.flags = bit.bor(row.flags, FLAG.HAS_VALUE)
		row.value = value
	end
	wrote(self)
end

--- The vector header a slot reads for the row of the last selected arena, or nil when the row's
--- kind keeps no such slot. Every generic vector reader goes through it, so a slot asked of a kind
--- that does not keep it answers empty rather than reading another slot's header.
---@param self lye.Type
---@param slot integer
---@return ffi.cdata*?
local function headerOf(self, slot)
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	local position = SLOT_POSITION[row.kind * (SLOT_COUNT + 1) + slot]
	if not position then return nil end
	return cachedVectors[row.vecBase + position]
end

---@param self lye.Type
---@param slot integer
---@return integer
local function vectorCountOf(self, slot)
	local header = headerOf(self, slot)
	if not header then return 0 end
	return header.count
end

---@param self lye.Type
---@param slot integer
---@param index integer
local function vectorAtOf(self, slot, index)
	local header = headerOf(self, slot)
	-- An index outside the vector reads row 0, which every column leaves unused: a caller that
	-- walks `1..count` always gets the element, and one that asks past the end still gets nil.
	if not header or index < 1 or index > header.count then return cachedHandles[0] end
	return cachedHandles[cachedSlab[header.head + index - 1]]
end

--- A template part is either a handle or the static text it was written as; the string bit says
--- which. Only the template slot may hold a string, so the readers of every other slot take the
--- handle-only path above.
---@param self lye.Type
---@param slot integer
---@param index integer
local function partAtOf(self, slot, index)
	local header = headerOf(self, slot)
	if not header or index < 1 or index > header.count then return cachedStrings[0] end
	local raw = cachedSlab[header.head + index - 1]
	if bit.band(raw, STRING_PART) ~= 0 then return cachedStrings[bit.band(raw, MAX_ID)] end
	return cachedHandles[raw]
end

---@param self lye.Type
---@param slot integer
---@param index integer
---@param value lye.Type|string
local function vectorSetOf(self, slot, index, value)
	local held = registry[self.arena]
	if type(value) == "string" then
		held:vectorSet(self.id, slot, index, held:intern(value) + STRING_PART)
	else
		held:vectorSet(self.id, slot, index, value.id)
	end
end

---@param self lye.Type
---@param slot integer
---@param values table<integer, lye.Type|string>?
local function setVectorOf(self, slot, values)
	registry[self.arena]:setVector(self.id, slot, values)
end

---@param self lye.Type
---@param slot integer
---@return lye.Type[]
local function vectorListOf(self, slot)
	local header = headerOf(self, slot)
	if not header then return {} end
	local count = header.count
	local out = newTable(count, 0)
	local head = header.head
	for index = 1, count do
		out[index] = cachedHandles[cachedSlab[head + index - 1]]
	end
	return out
end

---@param self lye.Type
---@param slot integer
---@return (lye.Type|string)[]
local function partListOf(self, slot)
	local header = headerOf(self, slot)
	if not header then return {} end
	local count = header.count
	local out = newTable(count, 0)
	local head = header.head
	for index = 1, count do
		local raw = cachedSlab[head + index - 1]
		if bit.band(raw, STRING_PART) ~= 0 then
			out[index] = cachedStrings[bit.band(raw, MAX_ID)]
		else
			out[index] = cachedHandles[raw]
		end
	end
	return out
end

--- The arena a handle belongs to and the row it names. A handle's Lua identity is not promised:
--- the handle table interns weakly and makes the handle again on demand when the Lua side holds
--- none, so a table that has to remember one row across calls keys it by these numbers rather
--- than by the handle object it happened to hold.
---@return integer arena
---@return integer id
function Type:identity()
	return self.arena, self.id
end

--- How many fields the row keeps, for a reader that walks them without building the map.
---@return integer
function Type:fieldCount()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	return cachedFieldCounts[cachedRows[self.id].map]
end

--- The value of the field at one position, for a reader that walks the fields in order. The map
--- a `fields()` call builds is a table per row per reader; a walk over a shape only needs the
--- values, and `mentions` is asked it for every argument of every call.
---@param index integer
---@return lye.Type?
function Type:fieldValueAt(index)
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local head = cachedFieldHeads[cachedRows[self.id].map]
	return cachedHandles[cachedFieldSlab[head + index - 1].type]
end

---@return table<string, lye.Type>
function Type:fields()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local map = cachedRows[self.id].map
	local count = cachedFieldCounts[map]
	local head = cachedFieldHeads[map]
	local out = newTable(0, count)
	for index = 1, count do
		local entry = cachedFieldSlab[head + index - 1]
		out[cachedStrings[entry.name]] = cachedHandles[entry.type]
	end
	return out
end

---@param name string
---@return lye.Type?
function Type:field(name)
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local nameId = cachedStringIds[name]
	if not nameId then return nil end
	local map = cachedRows[self.id].map
	local head = cachedFieldHeads[map]
	local low, high = 1, cachedFieldCounts[map]
	while low <= high do
		local middle = bit.rshift(low + high, 1)
		local entry = cachedFieldSlab[head + middle - 1]
		local entryName = entry.name
		if entryName == nameId then return cachedHandles[entry.type] end
		if entryName < nameId then low = middle + 1 else high = middle - 1 end
	end
	return nil
end

---@param name string
---@param value lye.Type?
function Type:setField(name, value)
	local held = selectArena(self.arena)
	local nameId = held.stringIds[name] or held:intern(name)
	if value == nil then
		held:fieldDelete(self.id, nameId)
	else
		held:fieldSet(self.id, nameId, value.id)
	end
end

---@return integer
function Type:fieldCount()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	return cachedFieldCounts[cachedRows[self.id].map]
end

---@param index integer
---@return string, lye.Type
function Type:fieldAt(index)
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local map = cachedRows[self.id].map
	local entry = cachedFieldSlab[cachedFieldHeads[map] + index - 1]
	return cachedStrings[entry.name], cachedHandles[entry.type]
end

---@return { key: string, keyType: lye.Type?, type: lye.Type }?
function Type:indexed()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if bit.band(row.flags, FLAG.HAS_INDEXED) == 0 then return nil end
	return {
		key = cachedStrings[row.c],
		keyType = row.d ~= 0 and cachedHandles[row.d] or nil,
		-- Row 0 of the column is unused, so a row that has no value still reads nil; a value
		-- signature that is present always has one.
		type = cachedHandles[row.e],
	}
end

---@param key string?
---@param keyType lye.Type?
---@param value lye.Type?
function Type:setIndexed(key, keyType, value)
	local held = registry[self.arena]
	local row = held.rows[self.id]
	if key == nil then
		row.flags = bit.band(row.flags, bit.bnot(FLAG.HAS_INDEXED))
		row.c, row.d, row.e = 0, 0, 0
		wrote(self)
		return
	end
	row.flags = bit.bor(row.flags, FLAG.HAS_INDEXED)
	row.c = held:intern(key)
	row.d = keyType and keyType.id or 0
	row.e = value and value.id or 0
	wrote(self)
end

---@return lye.Type?
function Type:metatable()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	local kind = row.kind
	if kind == KIND.object or kind == KIND.class or kind == KIND.fn then
		local id = row.b
		return id ~= 0 and cachedHandles[id] or nil
	end
	local held = cachedMeta[self.id]
	if not held then held = {}; cachedMeta[self.id] = held end
	return held.metatable
end

---@param value lye.Type?
function Type:setMetatable(value)
	local held = registry[self.arena]
	local row = held.rows[self.id]
	if row.kind == KIND.object or row.kind == KIND.class or row.kind == KIND.fn then
		row.b = value and value.id or 0
	else
		held:metaOf(self.id).metatable = value
	end
	wrote(self)
end

---@param self lye.Type
---@param name string
local function sideOf(self, name)
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local held = cachedSide[name]
	return held and held[self.id] or nil
end

---@param self lye.Type
---@param name string
---@param value unknown
local function setSideOf(self, name, value)
	registry[self.arena]:setSide(self.id, name, value)
end

---@return lye.doc.TypeSnapshot
function Type:snapshot()
	return registry[self.arena]:snapshot(self.id)
end

--- Stateless iterators over the shared-slab vectors and the field map. A list-returning method
--- allocates a Lua table per call, and an analysis asks for the members, parameters and fields of
--- the same types thousands of times. `for i, m in t:eachMember()` costs one call per element and
--- no allocation: the loop state is the handle and the index, and the next function is made once.
--- A vector's value is a handle, except in the template-part slot, where a part may be the text
--- it was written as. The iterator's second value is the element, and the nil return ends the
--- loop rather than being one.
---@type table<integer, fun(self: lye.Type, index: integer): integer?, (lye.Type|string)?>
local vectorNext = {}
for slot = 1, SLOT_COUNT do
	---@param self lye.Type
	---@param index integer
	---@return integer?, (lye.Type|string)?
	vectorNext[slot] = function(self, index)
		index = index + 1
		if self.arena ~= cachedIndex then selectArena(self.arena) end
		local row = cachedRows[self.id]
		local position = SLOT_POSITION[row.kind * (SLOT_COUNT + 1) + slot]
		if not position then return nil end
		local header = cachedVectors[row.vecBase + position]
		if index > header.count then return nil end
		local raw = cachedSlab[header.head + index - 1]
		if bit.band(raw, STRING_PART) ~= 0 then
			return index, cachedStrings[bit.band(raw, MAX_ID)]
		end
		return index, cachedHandles[raw]
	end
end

---@param self lye.Type
---@param index integer
---@return integer?, string?, lye.Type?
local function fieldNext(self, index)
	index = index + 1
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local map = cachedRows[self.id].map
	if index > cachedFieldCounts[map] then return nil end
	local entry = cachedFieldSlab[cachedFieldHeads[map] + index - 1]
	return index, cachedStrings[entry.name], cachedHandles[entry.type]
end

---@param flag integer
---@return boolean
function Type:flag(flag) return flagOf(self, flag) end

---@param flag integer
---@param value boolean
function Type:setFlag(flag, value) setFlagOf(self, flag, value) end

---@return boolean
function Type:isMutable() return flagOf(self, FLAG.MUTABLE) end

---@param value boolean
function Type:setMutable(value) setFlagOf(self, FLAG.MUTABLE, value) end

---@return boolean
function Type:isNonNil() return flagOf(self, FLAG.NONNIL) end

---@return boolean
function Type:isTruthy() return flagOf(self, FLAG.TRUTHY) end

---@return boolean
function Type:isInferred() return flagOf(self, FLAG.INFERRED) end

---@return boolean
function Type:isSpread() return flagOf(self, FLAG.SPREAD) end

---@return boolean
function Type:isVariadic() return flagOf(self, FLAG.VARIADIC) end

---@return boolean
function Type:isMethod() return flagOf(self, FLAG.METHOD) end

---@return boolean
function Type:isReceiverParam() return flagOf(self, FLAG.RECEIVER) end

---@return boolean
function Type:implicitSelf() return flagOf(self, FLAG.IMPLICIT_SELF) end

---@return boolean
function Type:isDeprecated() return flagOf(self, FLAG.DEPRECATED) end

---@return boolean
function Type:isNodiscard() return flagOf(self, FLAG.NODISCARD) end

---@return boolean
function Type:isAsync() return flagOf(self, FLAG.ASYNC) end

---@return boolean
function Type:hasInferredParams() return flagOf(self, FLAG.HAS_INFERRED_PARAMS) end

---@return boolean
function Type:isParamsFilled() return flagOf(self, FLAG.PARAMS_FILLED) end

---@return boolean
function Type:isFromDocument() return flagOf(self, FLAG.FROM_DOCUMENT) end

---@return boolean
function Type:hasWorkspaceMethods() return flagOf(self, FLAG.WS_METHODS) end

---@return boolean
function Type:isCNumber() return flagOf(self, FLAG.CNUMBER) end

---@return boolean
function Type:isLiteralIndexedPoisoned() return flagOf(self, FLAG.LIT_INDEXED_POISONED) end

--- The row as one Lua number, so two types of two arenas can be keys of one table.
---@return number
function Type:key() return self.arena * 4294967296 + self.id end

---@param value string?
function Type:setAliasName(value)
	local held = selectArena(self.arena)
	held.rows[self.id].a = value and held:intern(value) or 0
	wrote(self)
end

---@param value string?
function Type:setText(value)
	local held = registry[self.arena]
	local row = held.rows[self.id]
	if value == nil then
		row.flags = bit.band(row.flags, bit.bnot(FLAG.HAS_TEXT))
	else
		row.flags = bit.bor(row.flags, FLAG.HAS_TEXT)
		row.a = held:intern(value)
	end
	wrote(self)
end

--- The operator of an operation row. Only an operation has one; a caller asks after checking the
--- kind, so the annotation promises the value the kind holds. Row 0 of every column is unused, so
--- a reader of another kind still gets nil without claiming it in the signature.
---@return string
function Type:op()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.operation then return cachedStrings[0] end
	return cachedStrings[row.a]
end

---@param value string?
function Type:setOp(value)
	local held = selectArena(self.arena)
	held.rows[self.id].a = value and held:intern(value) or 0
	wrote(self)
end

---@return string
function Type:mappedKey()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.mapped then return cachedStrings[0] end
	return cachedStrings[row.a]
end

---@param value string?
function Type:setMappedKey(value)
	local held = selectArena(self.arena)
	held.rows[self.id].a = value and held:intern(value) or 0
	wrote(self)
end

---@return string?
function Type:thenText()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.conditional then return nil end
	return cachedStrings[row.e]
end

---@param value string?
function Type:setThenText(value)
	local held = selectArena(self.arena)
	held.rows[self.id].e = value and held:intern(value) or 0
	wrote(self)
end

---@return string?
function Type:elseText()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.conditional then return nil end
	return cachedStrings[row.f]
end

---@param value string?
function Type:setElseText(value)
	local held = selectArena(self.arena)
	held.rows[self.id].f = value and held:intern(value) or 0
	wrote(self)
end

---@return lye.Type
function Type:element()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	local kind = row.kind
	if kind ~= KIND.array and kind ~= KIND.length and kind ~= KIND.keyof then return cachedHandles[0] end
	return cachedHandles[row.a]
end

---@param value lye.Type?
function Type:setElement(value)
	selectArena(self.arena).rows[self.id].a = value and value.id or 0
	wrote(self)
end

---@return lye.Type
function Type:object()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.indexed then return cachedHandles[0] end
	return cachedHandles[row.a]
end

---@param value lye.Type?
function Type:setObject(value)
	selectArena(self.arena).rows[self.id].a = value and value.id or 0
	wrote(self)
end

---@return lye.Type
function Type:indexKey()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.indexed then return cachedHandles[0] end
	return cachedHandles[row.b]
end

---@param value lye.Type?
function Type:setIndexKey(value)
	selectArena(self.arena).rows[self.id].b = value and value.id or 0
	wrote(self)
end

---@return lye.Type
function Type:check()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.conditional then return cachedHandles[0] end
	return cachedHandles[row.a]
end

---@param value lye.Type?
function Type:setCheck(value)
	selectArena(self.arena).rows[self.id].a = value and value.id or 0
	wrote(self)
end

---@return lye.Type
function Type:extends()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.conditional then return cachedHandles[0] end
	return cachedHandles[row.b]
end

---@param value lye.Type?
function Type:setExtends(value)
	selectArena(self.arena).rows[self.id].b = value and value.id or 0
	wrote(self)
end

---@return lye.Type?
function Type:thenType()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.conditional then return nil end
	local id = row.c
	return id ~= 0 and cachedHandles[id] or nil
end

---@param value lye.Type?
function Type:setThenType(value)
	selectArena(self.arena).rows[self.id].c = value and value.id or 0
	wrote(self)
end

---@return lye.Type?
function Type:elseType()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.conditional then return nil end
	local id = row.d
	return id ~= 0 and cachedHandles[id] or nil
end

---@param value lye.Type?
function Type:setElseType(value)
	selectArena(self.arena).rows[self.id].d = value and value.id or 0
	wrote(self)
end

---@return lye.Type
function Type:source()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.mapped then return cachedHandles[0] end
	return cachedHandles[row.b]
end

---@param value lye.Type?
function Type:setSource(value)
	selectArena(self.arena).rows[self.id].b = value and value.id or 0
	wrote(self)
end

---@return lye.Type
function Type:mappedValue()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.mapped then return cachedHandles[0] end
	return cachedHandles[row.c]
end

---@param value lye.Type?
function Type:setMappedValue(value)
	selectArena(self.arena).rows[self.id].c = value and value.id or 0
	wrote(self)
end

---@return lye.Type
function Type:left()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.operation then return cachedHandles[0] end
	return cachedHandles[row.b]
end

---@param value lye.Type?
function Type:setLeft(value)
	selectArena(self.arena).rows[self.id].b = value and value.id or 0
	wrote(self)
end

---@return lye.Type
function Type:right()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.operation then return cachedHandles[0] end
	return cachedHandles[row.c]
end

---@param value lye.Type?
function Type:setRight(value)
	selectArena(self.arena).rows[self.id].c = value and value.id or 0
	wrote(self)
end

---@return lye.Type
function Type:returns()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.fn then return cachedHandles[0] end
	return cachedHandles[row.a]
end

---@param value lye.Type?
function Type:setReturns(value)
	selectArena(self.arena).rows[self.id].a = value and value.id or 0
	wrote(self)
end

---@return lye.Type?
function Type:variadic()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local row = cachedRows[self.id]
	if row.kind ~= KIND.fn then return nil end
	local id = row.b
	return id ~= 0 and cachedHandles[id] or nil
end

---@param value lye.Type?
function Type:setVariadic(value)
	selectArena(self.arena).rows[self.id].b = value and value.id or 0
	wrote(self)
end

---@return lye.Type[]
function Type:params() return vectorListOf(self, SLOT.params) end

---@return integer
function Type:paramCount() return vectorCountOf(self, SLOT.params) end

---@param index integer
---@return lye.Type
function Type:paramAt(index) return vectorAtOf(self, SLOT.params, index) end

function Type:eachParam() return vectorNext[SLOT.params], self, 0 end

---@param values lye.Type[]?
function Type:setParams(values) setVectorOf(self, SLOT.params, values) end

---@param index integer
---@param value lye.Type
function Type:setParam(index, value) vectorSetOf(self, SLOT.params, index, value) end

--- The callable whose result list this one reads while it has none of its own. A method read
--- through `.` is a copy with a receiver in front of its parameters, and the body's results
--- settle on the callable the field holds rather than on that copy; one made before they did
--- answered `unknown` for every result after the first.
---@return lye.Type?
function Type:valuesFrom()
	if self.arena ~= cachedIndex then selectArena(self.arena) end
	local held = cachedSide.valuesFrom
	return held and held[self.id] or nil
end

---@param value lye.Type?
function Type:setValuesFrom(value)
	selectArena(self.arena)
	setSideOf(self, "valuesFrom", value)
end

---@return lye.Type[]
function Type:values()
	local list = vectorListOf(self, SLOT.values)
	if #list ~= 0 then return list end
	local source = self:valuesFrom()
	return source ~= nil and source:values() or list
end

---@return integer
function Type:valueCount()
	local count = vectorCountOf(self, SLOT.values)
	if count ~= 0 then return count end
	local source = self:valuesFrom()
	return source ~= nil and source:valueCount() or 0
end

---@param index integer
---@return lye.Type
function Type:valueAt(index)
	if index >= 1 and index <= vectorCountOf(self, SLOT.values) then
		return vectorAtOf(self, SLOT.values, index)
	end
	local source = self:valuesFrom()
	if source ~= nil then return source:valueAt(index) end
	return vectorAtOf(self, SLOT.values, index)
end

function Type:eachValue()
	local source = vectorCountOf(self, SLOT.values) == 0 and self:valuesFrom() or nil
	if source ~= nil then return source:eachValue() end
	return vectorNext[SLOT.values], self, 0
end

---@param values lye.Type[]?
function Type:setValues(values)
	selectArena(self.arena)
	setVectorOf(self, SLOT.values, values)
	if values ~= nil then self:setValuesFrom(nil) end
end

---@param index integer
---@param value lye.Type
function Type:setValueAt(index, value) vectorSetOf(self, SLOT.values, index, value) end

---@return lye.Type[]
function Type:overloads() return vectorListOf(self, SLOT.overloads) end

---@return integer
function Type:overloadCount() return vectorCountOf(self, SLOT.overloads) end

---@param index integer
---@return lye.Type
function Type:overloadAt(index) return vectorAtOf(self, SLOT.overloads, index) end

function Type:eachOverload() return vectorNext[SLOT.overloads], self, 0 end

---@param values lye.Type[]?
function Type:setOverloads(values) setVectorOf(self, SLOT.overloads, values) end

---@param index integer
---@param value lye.Type
function Type:setOverloadAt(index, value) vectorSetOf(self, SLOT.overloads, index, value) end

---@return lye.Type[]
function Type:args() return vectorListOf(self, SLOT.args) end

---@return integer
function Type:argCount() return vectorCountOf(self, SLOT.args) end

---@param index integer
---@return lye.Type
function Type:argAt(index) return vectorAtOf(self, SLOT.args, index) end

function Type:eachArg() return vectorNext[SLOT.args], self, 0 end

---@param values lye.Type[]?
function Type:setArgs(values) setVectorOf(self, SLOT.args, values) end

---@param index integer
---@param value lye.Type
function Type:setArgAt(index, value) vectorSetOf(self, SLOT.args, index, value) end

---@return lye.Type[]
function Type:parents() return vectorListOf(self, SLOT.parents) end

---@return integer
function Type:parentCount() return vectorCountOf(self, SLOT.parents) end

---@param index integer
---@return lye.Type
function Type:parentAt(index) return vectorAtOf(self, SLOT.parents, index) end

function Type:eachParent() return vectorNext[SLOT.parents], self, 0 end

---@param values lye.Type[]?
function Type:setParents(values) setVectorOf(self, SLOT.parents, values) end

---@param index integer
---@param value lye.Type
function Type:setParentAt(index, value) vectorSetOf(self, SLOT.parents, index, value) end

--- A template part is either text or a type; the storage keeps a string part with a bit set.
---@return (lye.Type|string)[]
function Type:parts() return partListOf(self, SLOT.parts) end

---@return integer
function Type:partCount() return vectorCountOf(self, SLOT.parts) end

---@param index integer
---@return lye.Type|string
function Type:partAt(index) return partAtOf(self, SLOT.parts, index) end

function Type:eachPart() return vectorNext[SLOT.parts], self, 0 end

---@param values (lye.Type|string)[]?
function Type:setParts(values) setVectorOf(self, SLOT.parts, values) end

---@param index integer
---@param value lye.Type|string
function Type:setPartAt(index, value) vectorSetOf(self, SLOT.parts, index, value) end

---@return lye.Type[]
function Type:members() return vectorListOf(self, SLOT.members) end

---@return integer
function Type:memberCount() return vectorCountOf(self, SLOT.members) end

---@param index integer
---@return lye.Type
function Type:memberAt(index) return vectorAtOf(self, SLOT.members, index) end

function Type:eachMember() return vectorNext[SLOT.members], self, 0 end

---@param values lye.Type[]?
function Type:setMembers(values) setVectorOf(self, SLOT.members, values) end

---@param index integer
---@param value lye.Type
function Type:setMember(index, value) vectorSetOf(self, SLOT.members, index, value) end

---@param name string
function Type:removeField(name)
	local held = registry[self.arena]
	local nameId = held.stringIds[name]
	if nameId then held:fieldDelete(self.id, nameId) end
end

--- Assigning a whole field table is a new table, not a write into the shared one: the row
--- stops sharing the map it had, which is what `t.fields = other` did.
---@param value table<string, lye.Type>?
function Type:setFields(value)
	local held = registry[self.arena]
	if not value or next(value) == nil then
		held.rows[self.id].map = 0
		wrote(self)
		return
	end
	held.rows[self.id].map = held:newFieldMap()
	for name, field in pairs(value) do
		held:fieldSet(self.id, held:intern(name), field.id)
	end
	wrote(self)
end

function Type:eachField() return fieldNext, self, 0 end

--- The per-row values the arena stores beside the columns, by name. A method reads or writes one
--- through the same key; a caller narrows the `unknown` with `type()`/`isType` before using it.
---@return unknown
function Type:generics() return sideOf(self, "generics") end

---@return table<string, string>?
function Type:constraints() return sideOf(self, "constraints") end

--- The type a generic variable is limited to: `---@generic T: Entry` gives the `T` a bound of
--- `Entry`, and a value of that `T` is read as an `Entry` wherever one is taken.
---@return lye.Type?
function Type:bound() return sideOf(self, "bound") end

---@param value lye.Type?
function Type:setBound(value) setSideOf(self, "bound", value) end

---@return unknown
function Type:consts() return sideOf(self, "consts") end

---@return { param: string, index: integer, type: string, negated: boolean }[]?
function Type:predicates() return sideOf(self, "predicates") end

---@class lye.doc.ValueList
---@field [integer] lye.Type
---@field spread integer?

---@return lye.doc.ValueList[]?
function Type:alternatives() return sideOf(self, "alternatives") end

---@return unknown
function Type:raw() return sideOf(self, "raw") end

--- A value hung beside a type and reached through the type alone, by a name the reader and the
--- writer agree on. This is how an answer a module's dependents need travels with its interface:
--- the type crosses files, and whatever it carries crosses with it.
---@param name string
---@return unknown
function Type:side(name) return sideOf(self, name) end

---@param name string
---@param value unknown
function Type:setSide(name, value) setSideOf(self, name, value) end

---@return unknown
function Type:visibility() return sideOf(self, "visibility") end

---@return unknown
function Type:operators() return sideOf(self, "operators") end

---@return unknown
function Type:deprecatedFields() return sideOf(self, "deprecatedFields") end

---@return table<string, lye.Type>?
function Type:literalFields() return sideOf(self, "literalFields") end

---@return table<string, boolean>?
function Type:widenedFields() return sideOf(self, "widenedFields") end

---@return table<string, boolean>?
function Type:addedFields() return sideOf(self, "addedFields") end

---@return unknown
function Type:fieldWrites() return sideOf(self, "fieldWrites") end

---@return unknown
function Type:bindings() return sideOf(self, "bindings") end

---@return unknown
function Type:literalIndexed() return sideOf(self, "literalIndexed") end

--- The type each position of a list a constructor wrote holds, when the writer spelled them out:
--- `{ "a", pageA, 1 }` is not a list of `"a"|fn|number` at every position. The list is an array
--- to every later write, so the positions are a reading kept beside it, not its element type.
---@return lye.Type[]?
function Type:positions() return sideOf(self, "positions") end

---@return lye.Type?
function Type:spread() return registry[self.arena]:metaOf(self.id).spread end

---@param value lye.Type?
function Type:setSpread(value)
	registry[self.arena]:metaOf(self.id).spread = value
	wrote(self)
end

---@param value unknown
function Type:setGenerics(value) setSideOf(self, "generics", value) end

---@param value unknown
function Type:setConstraints(value) setSideOf(self, "constraints", value) end

---@param value unknown
function Type:setConsts(value) setSideOf(self, "consts", value) end

---@param value unknown
function Type:setPredicates(value) setSideOf(self, "predicates", value) end

---@param value lye.doc.ValueList[]?
function Type:setAlternatives(value) setSideOf(self, "alternatives", value) end

---@param value unknown
function Type:setRaw(value) setSideOf(self, "raw", value) end

---@param value table<string, string>?
function Type:setVisibility(value) setSideOf(self, "visibility", value) end

---@param value table<string, lye.Type>?
function Type:setOperators(value) setSideOf(self, "operators", value) end

---@param value table<string, boolean>?
function Type:setDeprecatedFields(value) setSideOf(self, "deprecatedFields", value) end

---@param value table<string, lye.Type>?
function Type:setLiteralFields(value) setSideOf(self, "literalFields", value) end

---@param value table<string, boolean>?
function Type:setWidenedFields(value) setSideOf(self, "widenedFields", value) end

---@param value table<string, boolean>?
function Type:setAddedFields(value) setSideOf(self, "addedFields", value) end

---@param value table<string, unknown>?
function Type:setFieldWrites(value) setSideOf(self, "fieldWrites", value) end

---@param value unknown
function Type:setBindings(value) setSideOf(self, "bindings", value) end

---@param value lye.Type?
function Type:setLiteralIndexed(value) setSideOf(self, "literalIndexed", value) end

---@param value lye.Type[]?
function Type:setPositions(value) setSideOf(self, "positions", value) end

---@return lye.Type
function Type:copy() return registry[self.arena]:copyRow(self.id) end

--- The methods `lye-doc.type` installs. They share the table the metatype indexes, so installing
--- one after this module loads is enough.
arena.methods = Type

-- The live set is a table of methods. A read of a name that is not a method is an error, which
-- is what reading a field that does not exist should be.
ffi.metatype("struct lye_type_ref", {
	__index = Type,
	__eq = function(left, right)
		-- LuaJIT asks a cdata `__eq` about a comparison with nil as well, in either order. The
		-- type test is what keeps that from recursing: `type(nil)` is "nil", never "cdata".
		if type(left) ~= "cdata" or type(right) ~= "cdata" then return false end
		if not ffi.istype("struct lye_type_ref", left) or not ffi.istype("struct lye_type_ref", right) then
			return false
		end
		return left.id == right.id and left.arena == right.arena
	end,
})

--- The plain-table shape of a row, for `lye-doc.serial`. Only the fields of the row's kind are
--- written: scalar columns as they are, child handles as handles, and a side value under the name
--- it was installed with. A reader walks the keys that are present, so every field is optional
--- except the kind and the flag word.
---@class lye.doc.TypeSnapshot
---@field kind integer
---@field flags integer
---@field value number|boolean|lye.Type?
---@field hasValue boolean?
---@field text string?
---@field name string?
---@field aliasName string?
---@field types (lye.Type|string)[]?
---@field type lye.Type?
---@field fields table<string, lye.Type>?
---@field indexed { key: string, keyType: lye.Type?, type: lye.Type }?
---@field metatable lye.Type?
---@field literalFields unknown
---@field literalIndexed unknown
---@field positions lye.Type[]?
---@field widenedFields unknown
---@field addedFields unknown
---@field object lye.Type?
---@field key string|lye.Type?
---@field check lye.Type?
---@field extends lye.Type?
---@field thenType lye.Type?
---@field elseType lye.Type?
---@field thenText string?
---@field elseText string?
---@field bindings unknown
---@field source lye.Type?
---@field op string?
---@field left lye.Type?
---@field right lye.Type?
---@field parts (lye.Type|string)[]?
---@field args lye.Type[]?
---@field parents lye.Type[]?
---@field visibility unknown
---@field operators unknown
---@field deprecatedFields unknown
---@field raw unknown
---@field params lye.Type[]?
---@field returns lye.Type?
---@field variadic lye.Type?
---@field values lye.Type[]?
---@field overloads lye.Type[]?
---@field spread unknown
---@field alternatives unknown
---@field predicates unknown
---@field generics unknown
---@field constraints unknown
---@field consts unknown
---@field bound lye.Type?
---@field cdefSymbols lye.Type?

--- The plain-table shape of a row, for `lye-doc.serial`. Scalar columns and the flag word are
--- written as they are; child handles appear in fresh Lua arrays and maps.
---@param id integer
---@return lye.doc.TypeSnapshot
function Arena:snapshot(id)
	local row = self.rows[id]
	local kind = row.kind
	local snap = { kind = kind, flags = row.flags }
	if kind == KIND.number or kind == KIND.boolean then
		snap.value = row.value
		snap.hasValue = bit.band(row.flags, FLAG.HAS_VALUE) ~= 0
		if kind == KIND.number and bit.band(row.flags, FLAG.HAS_TEXT) ~= 0 then
			snap.text = self:stringOf(row.a)
		end
	elseif kind == KIND.extern or kind == KIND.infer then
		snap.name = self:stringOf(row.a)
		-- A generic variable limited by `---@generic T: Entry` carries the bound a value of it is
		-- read as; a signature that crossed a process without it would read the variable as
		-- unconstrained.
		snap.bound = arena.asType(self:sideOf(id, "bound"))
	elseif kind == KIND.stringLiteral then
		snap.text = self:stringOf(row.a)
	elseif kind == KIND.union or kind == KIND.intersection then
		snap.types = self:handleList(id, SLOT.members)
		if row.a ~= 0 then snap.aliasName = self:stringOf(row.a) end
	elseif kind == KIND.array or kind == KIND.length or kind == KIND.keyof then
		if row.a ~= 0 then snap.type = self:handle(row.a) end
	elseif kind == KIND.object then
		snap.fields = self:fieldMap(id)
		local indexed = bit.band(row.flags, FLAG.HAS_INDEXED) ~= 0
		if indexed then
			snap.indexed = {
				key = self:stringOf(row.c),
				keyType = row.d ~= 0 and self:handle(row.d) or nil,
				type = row.e ~= 0 and self:handle(row.e) or nil,
			}
		end
		if row.b ~= 0 then snap.metatable = self:handle(row.b) end
		snap.literalFields = self:sideOf(id, "literalFields")
		snap.literalIndexed = self:sideOf(id, "literalIndexed")
		snap.widenedFields = self:sideOf(id, "widenedFields")
		snap.addedFields = self:sideOf(id, "addedFields")
	elseif kind == KIND.indexed then
		snap.object = row.a ~= 0 and self:handle(row.a) or nil
		snap.key = row.b ~= 0 and self:handle(row.b) or nil
	elseif kind == KIND.conditional then
		snap.check = row.a ~= 0 and self:handle(row.a) or nil
		snap.extends = row.b ~= 0 and self:handle(row.b) or nil
		snap.thenType = row.c ~= 0 and self:handle(row.c) or nil
		snap.elseType = row.d ~= 0 and self:handle(row.d) or nil
		snap.thenText = self:stringOf(row.e)
		snap.elseText = self:stringOf(row.f)
		snap.bindings = self:sideOf(id, "bindings")
	elseif kind == KIND.mapped then
		snap.key = self:stringOf(row.a)
		snap.source = row.b ~= 0 and self:handle(row.b) or nil
		snap.value = row.c ~= 0 and self:handle(row.c) or nil
	elseif kind == KIND.operation then
		snap.op = self:stringOf(row.a)
		snap.left = row.b ~= 0 and self:handle(row.b) or nil
		snap.right = row.c ~= 0 and self:handle(row.c) or nil
	elseif kind == KIND.template then
		snap.parts = self:vectorList(id, SLOT.parts)
	elseif kind == KIND.class then
		snap.name = self:stringOf(row.a)
		snap.fields = self:fieldMap(id)
		snap.args = self:handleList(id, SLOT.args)
		snap.parents = self:handleList(id, SLOT.parents)
		if bit.band(row.flags, FLAG.HAS_INDEXED) ~= 0 then
			snap.indexed = {
				key = self:stringOf(row.c),
				keyType = row.d ~= 0 and self:handle(row.d) or nil,
				type = row.e ~= 0 and self:handle(row.e) or nil,
			}
		end
		if row.b ~= 0 then snap.metatable = self:handle(row.b) end
		snap.visibility = self:sideOf(id, "visibility")
		snap.operators = self:sideOf(id, "operators")
		snap.deprecatedFields = self:sideOf(id, "deprecatedFields")
		snap.raw = self:sideOf(id, "raw")
	elseif kind == KIND.fn then
		snap.params = self:handleList(id, SLOT.params)
		snap.returns = row.a ~= 0 and self:handle(row.a) or nil
		snap.variadic = row.b ~= 0 and self:handle(row.b) or nil
		snap.values = self:handleList(id, SLOT.values)
		snap.overloads = self:handleList(id, SLOT.overloads)
		snap.spread = self:metaOf(id).spread
		if row.b ~= 0 then snap.metatable = self:handle(row.b) end
		snap.alternatives = self:sideOf(id, "alternatives")
		snap.predicates = self:sideOf(id, "predicates")
		snap.generics = self:sideOf(id, "generics")
		snap.constraints = self:sideOf(id, "constraints")
		snap.consts = self:sideOf(id, "consts")
	end
	-- A module's interface may carry what a file that requires it needs — the C functions its
	-- `ffi.cdef` blocks reach — and a check hands that interface to another worker as bytes. The
	-- symbols travel with the row, or a run's findings depend on which thread analysed the module.
	snap.cdefSymbols = arena.asType(self:sideOf(id, "cdefSymbols"))
	-- The positions a list constructor wrote travel with the list: a written index of a tuple reads
	-- one of them, and an interface handed to another worker must answer the same way. The side
	-- value is the plain array this arena wrote; anything else is not a reading of positions.
	local written = self:sideOf(id, "positions")
	if type(written) == "table" then
		local positions = {}
		for index = 1, #written do
			local held = arena.asType(written[index])
			if held == nil then break end
			positions[index] = held
		end
		if #positions > 0 then snap.positions = positions end
	end
	return snap
end

---@param id integer
---@return table<string, lye.Type>
function Arena:fieldMap(id)
	local map = self.rows[id].map
	local count = self.fieldMapCounts[map]
	local head = self.fieldMapHeads[map]
	local out = newTable(0, count)
	for index = 1, count do
		local entry = self.fieldSlab[head + index - 1]
		out[self:stringOf(entry.name)] = self:handle(entry.type)
	end
	return out
end

--- Fill a row from a snapshot made by `snapshot`; the serial reader calls this after every entry
--- exists, so a child handle in the snapshot is already allocated.
---@param id integer
---@param snap lye.doc.TypeSnapshot
function Arena:fill(id, snap)
	local row = self.rows[id]
	local kind = row.kind
	row.flags = snap.flags or 0
	if kind == KIND.number or kind == KIND.boolean then
		-- The column is a `double`: only the numeric literal value can be stored in it.
		if type(snap.value) == "number" then row.value = snap.value end
		if snap.text ~= nil then row.a = self:intern(snap.text) end
	elseif kind == KIND.extern or kind == KIND.infer then
		if snap.name then row.a = self:intern(snap.name) end
		self:setSide(id, "bound", snap.bound)
	elseif kind == KIND.stringLiteral then
		if snap.text then row.a = self:intern(snap.text) end
	elseif kind == KIND.union or kind == KIND.intersection then
		if snap.types then self:setVector(id, SLOT.members, snap.types) end
		if snap.aliasName then row.a = self:intern(snap.aliasName) end
	elseif kind == KIND.array or kind == KIND.length or kind == KIND.keyof then
		if snap.type then row.a = snap.type.id end
	elseif kind == KIND.object then
		if snap.fields then
			for name, value in pairs(snap.fields) do
				self:fieldSet(id, self:intern(name), value.id)
			end
		end
		if snap.indexed then
			local indexed = snap.indexed
			row.flags = bit.bor(row.flags, FLAG.HAS_INDEXED)
			row.c = self:intern(indexed.key)
			row.d = indexed.keyType and indexed.keyType.id or 0
			row.e = indexed.type and indexed.type.id or 0
		end
		if snap.metatable then row.b = snap.metatable.id end
		self:setSide(id, "literalFields", snap.literalFields)
		self:setSide(id, "literalIndexed", snap.literalIndexed)
		self:setSide(id, "widenedFields", snap.widenedFields)
		self:setSide(id, "addedFields", snap.addedFields)
	elseif kind == KIND.indexed then
		if snap.object then row.a = snap.object.id end
		local key = snap.key
		if key and type(key) ~= "string" then row.b = key.id end
	elseif kind == KIND.conditional then
		if snap.check then row.a = snap.check.id end
		if snap.extends then row.b = snap.extends.id end
		if snap.thenType then row.c = snap.thenType.id end
		if snap.elseType then row.d = snap.elseType.id end
		if snap.thenText then row.e = self:intern(snap.thenText) end
		if snap.elseText then row.f = self:intern(snap.elseText) end
		self:setSide(id, "bindings", snap.bindings)
	elseif kind == KIND.mapped then
		local key = snap.key
		if type(key) == "string" then row.a = self:intern(key) end
		if snap.source then row.b = snap.source.id end
		if snap.value then row.c = snap.value.id end
	elseif kind == KIND.operation then
		if snap.op then row.a = self:intern(snap.op) end
		if snap.left then row.b = snap.left.id end
		if snap.right then row.c = snap.right.id end
	elseif kind == KIND.template then
		if snap.parts then
			local list = {}
			for index, part in ipairs(snap.parts) do list[index] = part end
			self:setVector(id, SLOT.parts, list)
		end
	elseif kind == KIND.class then
		if snap.name then row.a = self:intern(snap.name) end
		if snap.fields then
			for name, value in pairs(snap.fields) do
				self:fieldSet(id, self:intern(name), value.id)
			end
		end
		if snap.args then self:setVector(id, SLOT.args, snap.args) end
		if snap.parents then self:setVector(id, SLOT.parents, snap.parents) end
		if snap.indexed then
			local indexed = snap.indexed
			row.flags = bit.bor(row.flags, FLAG.HAS_INDEXED)
			row.c = self:intern(indexed.key)
			row.d = indexed.keyType and indexed.keyType.id or 0
			row.e = indexed.type and indexed.type.id or 0
		end
		if snap.metatable then row.b = snap.metatable.id end
		self:setSide(id, "visibility", snap.visibility)
		self:setSide(id, "operators", snap.operators)
		self:setSide(id, "deprecatedFields", snap.deprecatedFields)
		self:setSide(id, "raw", snap.raw)
	elseif kind == KIND.fn then
		if snap.params then self:setVector(id, SLOT.params, snap.params) end
		if snap.returns then row.a = snap.returns.id end
		if snap.variadic then row.b = snap.variadic.id end
		if snap.values then self:setVector(id, SLOT.values, snap.values) end
		if snap.overloads then self:setVector(id, SLOT.overloads, snap.overloads) end
		if snap.spread then self:metaOf(id).spread = snap.spread end
		if snap.metatable then row.b = snap.metatable.id end
		self:setSide(id, "alternatives", snap.alternatives)
		self:setSide(id, "predicates", snap.predicates)
		self:setSide(id, "generics", snap.generics)
		self:setSide(id, "constraints", snap.constraints)
		self:setSide(id, "consts", snap.consts)
	end
	self:setSide(id, "cdefSymbols", snap.cdefSymbols)
	self:setSide(id, "positions", snap.positions)
end

return arena
