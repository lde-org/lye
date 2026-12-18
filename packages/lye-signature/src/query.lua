--[[
	The signature layer's memo, dependency recording and early-cutoff validation.

	Every value the layer exposes is a global kernel id held through one workspace holder, so
	compaction rewrites it in place. Entries store indexes into that holder, never raw ids, and
	their structural key decides whether dependents have to re-run.
]]

local ffi = require("ffi")
local bit = require("bit")
local types = require("lye-types")
local names = require("lye-types.names")
local columns = require("lye-skeleton.columns")
local alloc = require("lye-lexer.alloc")

pcall(ffi.cdef, [[
	union lye_sig_query_key { double d; uint32_t u[2]; };
]])
---@type { d: number, u: ffi.array<ffi.uint32_t> }
local KEY_BITS = ffi.new("union lye_sig_query_key")
local HASH_TOMBSTONE = 0xFFFFFFFF

---@class lye.sig.QueryApi
local query = {}
local resolve = require("lye-resolve")

-- The signature layer's internal checks are off unless the test setup module asks for the same
-- explicit option the kernel reads; there is no environment probe.
local TEST_SETUP = package.loaded["lye-lexer.testing.setup"]
local CHECK = type(TEST_SETUP) == "table" and TEST_SETUP.checkIds == true
-- Name ids a local store mints for texts the global table has not seen start here.
local LOCAL_NAME_BASE = 2 ^ 30

query.Q_DECLS = 1
query.Q_SIG = 2
query.Q_RETURNS = 3
query.Q_EXPORT = 4
query.Q_MODULE = 5
query.Q_FIELD = 6
query.Q_TFIELD = 7
query.Q_LOCAL = 8
query.Q_ALIAS = 10
query.I_DECLS = 11
query.I_MODULE = 12
query.I_FN = 13
query.I_RESOLVE = 14
query.I_IMPORT = 15
query.I_TYPENAME = 16
query.I_CLASSSET = 17
-- Findings a file-level written-type read reports outside any declaration query (`typeOfText`, an
-- inline body annotation). They are one deterministic item in the file's published set, never an
-- incidental row on whichever query happened to be active.
query.Q_FILE_DIAGS = 18
-- The chunk check owns its written-type findings under this key. Sub 0 is the file-level item
-- whose lifetime is one text version; the chunk lives as long as the retained chunk check.
query.CHUNK_OWNER = -1
-- Field-set revision input; class id/fields are computed queries.
query.I_CLASSFIELDS = 19
query.Q_CLASSID = 20
query.Q_CLASSFIELDS = 21
query.Q_SELFFIELD = 22
-- Workspace-wide index of globals written by owned files. `globalOf` scans every skeleton, so a
-- body that asked it must revalidate when any file's declarations add or remove a global.
query.I_GLOBALS = 23
-- A class's learned fields: values its declaring file's code writes through function-local
-- bases the soft evaluator types as the class. Keyed like `Q_FIELD` (class index, field name).
query.Q_LEARNED = 24
-- Per-file revision of the candidate field writes (and the bodies around them) `Q_LEARNED` reads.
query.I_LEARNED = 25
-- The cdef check itself, computed once per file and text version. Its answer is whether a cdef
-- block was parsed; the findings are published on the file-level row, never here.
query.Q_CDEF = 26
-- Revision of the workspace cdef-name index (every block's declared names, constants and tags).
-- A cdef check records a read of it, so a name another file adds or removes revalidates the check
-- even when no diagnostic was published there.
query.I_CDEFNAMES = 27
-- Per-file cdef text revision: every edit of a file with a block can move a finding's span even
-- when the block text is unchanged, so the check must run (cheaply, from its cache) each time.
query.I_CDEF = 28

local Q_SIG = query.Q_SIG
local Q_RETURNS, Q_FIELD, Q_TFIELD = query.Q_RETURNS, query.Q_FIELD, query.Q_TFIELD
local I_DECLS = query.I_DECLS

local strata = require("lye-signature.strata")
local signatureState = require("lye-signature.state")

---@type table<integer, (fun(ws: lye.sig.Workspace, file: integer, subKey: number): integer?)?>
local COMPUTE = {}
-- The answer a kind's cycle member settles on, built from the skeleton alone (no query runs while
-- a component settles). A kind without one settles on `errorUnknown`.
---@type table<integer, fun(ws: lye.sig.Workspace, file: integer, subKey: number): integer>
local CUT = {}
-- Kinds whose keys are file indexes (or carry one alongside a name key). `dropFile` walks this
-- registry, so a new per-file kind is invalidated on removal by construction, never by editing a
-- numeric range that a later kind can fall outside of.
---@type table<integer, boolean>
local PER_FILE = {}
-- True while a declaration-only answer is being built: the strata rule is off for its nested
-- reads, which are the declaration queries themselves.
query.declaring = false

-- The persistence module's one-time installer. A file read from a cache carries a payload until
-- an answer for it is first asked; the read that asks is where the entry is validated and
-- installed, so a cache file nothing queries costs nothing.
local cacheInstaller = nil

---@param installer fun(ws: lye.sig.Workspace, record: lye.sig.File)
---@return nil
function query.setCacheInstaller(installer)
	cacheInstaller = installer
end

-- Scratch state for compaction. Kept at module level so `compactHeld` creates no closures.
local compactOld, compactHeld, compactMapping, compactCount = nil, nil, nil, 0

---@param index integer
---@return integer
local function compactKeep(index)
	assert(compactOld and compactMapping and compactHeld, "compaction is not active")
	if index == 0 then return 0 end
	local found = compactMapping[index]
	if found then return found end
	local id = compactOld[index]
	compactCount = compactCount + 1
	compactMapping[index] = compactCount
	compactHeld[compactCount] = id
	return compactCount
end

---@type integer[]
local stackKind, stackFile, stackSub, stackEntry = {}, {}, {}, {}
-- The static component of each live frame, plus the strata build it came from. A rebuild while a
-- query is live (a require materializes a file) invalidates the id, and the read falls back to
-- the dynamic path rather than comparing ids from two builds.
---@type integer[]
local stackComp, stackEpoch = {}, {}
---@type integer[]
local stackLow, stackGen, stackMark = {}, {}, {}
---@type boolean[]
local stackCycle = {}
-- True for a frame whose compute answered some read from a cycle unit's provisional value. The
-- flag is what makes the answer tentative: a row whose compute never read provisional data is a
-- function of committed inputs and memoizes normally, however long a unit round takes.
---@type boolean[]
local stackProv = {}
-- The workspace that owns each live frame. `setInput` must touch only rows of the workspace the
-- frame belongs to: a frame left behind by an aborted computation elsewhere must never index this
-- workspace's row arrays.
---@type (lye.sig.Workspace?)[]
local stackWs = {}
---@type (lye.sig.Workspace?)[]
local pendingWs = {}
local frameSeq = 0
local stackTop = 0

--- The static component of the nearest live rule frame, or 0 when this read is not inside one.
--- Used by a compute that may evaluate an inferred base only outside its own component.
---@return integer
function query.readerComponent()
	for at = stackTop, 1, -1 do
		local component = stackComp[at]
		if component ~= nil and component ~= 0 then return component end
	end
	return 0
end

local validationDepth = 0
local active = nil
-- The key of the entry `active` names. A finding raised while an entry computes belongs to that
-- item, even when the text it parses is another item's annotation.
local activeKind, activeFile, activeSub = 0, 0, 0
-- Soft-evaluation nesting: `depth` is the live evaluator depth (owned by soft.lua), `base` the
-- depth at which the innermost computing query started. Limits apply to `depth - base`.
---@type { depth: integer, base: integer, limited: integer? }
local softNest = { depth = 0, base = 0 }
query.softNest = softNest
local MAX_DEPTH = 96

--- The memo rows one workspace owns: one parallel FFI array per field, plus dependency and
--- extra side pools. A row id is the entry handle everywhere; the nested memo in `ws.memo`
--- maps `(kind, file, subKey)` to its row id. Field arrays are read at `row - 1`.
---@class lye.sig.MemoRows
---@field box table<string, any>?
---@field sentinel ffi.array<ffi.uint8_t>?
---@field epoch integer
---@field mapKind ffi.array<ffi.uint32_t>
---@field mapFile ffi.array<ffi.uint32_t>
---@field mapSub ffi.array<ffi.double>
---@field mapEntry ffi.array<ffi.uint32_t>
---@field hashCapacity integer
---@field hashUsed integer
---@field hashTombstones integer
---@field kindCount table<integer, integer>
---@field count integer rows in use, high-water mark
---@field capacity integer allocated row slots
---@field value ffi.array<ffi.uint32_t> holder index of the answer
---@field keys table<integer, string|number> canonical key of the answer, 0 when none
---@field state ffi.array<ffi.uint8_t> 0 fresh, 1 computing, 2 settled, 3 cycle placeholder
---@field verifiedAt ffi.array<ffi.uint32_t> revision the answer was last verified at
---@field changedAt ffi.array<ffi.uint32_t> revision the answer last changed at
---@field depStart ffi.array<ffi.uint32_t> dependency slice start
---@field depCount ffi.array<ffi.uint32_t> dependency count
---@field depCapacity ffi.array<ffi.uint32_t> dependency slice capacity
---@field lowIndex ffi.array<ffi.uint32_t> cycle low-link frame index
---@field lowGen ffi.array<ffi.uint32_t> generation of that frame
---@field flags ffi.array<ffi.uint8_t> bit 0 pinned, bit 1 validating
---@field fixed ffi.array<ffi.int32_t> fixed count of a return list, 0 when none
---@field tailFile ffi.array<ffi.uint32_t> file of a variadic return tail, 0 when none
---@field tailFn ffi.array<ffi.uint32_t> function of a variadic return tail, 0 when none
---@field extraStart ffi.array<ffi.uint32_t> extra-value slice start
---@field extraCount ffi.array<ffi.uint32_t> extra values after the header
---@field extraCapacity ffi.array<ffi.uint32_t> extra-value slice capacity
---@field extraTotal ffi.array<ffi.int32_t> header value of the extra list (the return count)
---@field extraValue ffi.array<ffi.uint32_t> holder index per extra-value slot
---@field extraUsed integer extra pool slots in use
---@field extraCapacityPool integer extra pool slots allocated
---@field diag table<integer, lye.sig.Diagnostic[]> findings per row, created on first report
---@field free integer[] row ids available for reuse
---@field freeCount integer
---@field depKind ffi.array<ffi.uint8_t> dependency kind per triple
---@field depFile ffi.array<ffi.uint32_t> dependency file index per triple
---@field depSub ffi.array<ffi.double> dependency sub-key per triple
---@field depUsed integer dependency pool slots in use
---@field depCapacityPool integer dependency pool slots allocated
---@field freeDepStart integer[] released dependency slice starts
---@field freeDepCapacity integer[] released dependency slice capacities
---@field freeDepCount integer

--- An entry handle: the row id in its workspace's `MemoRows`.
---@alias lye.sig.Entry integer


---@type table<string, ffi.ctype<ffi.dynamic*>>
local ARRAY_TYPES = {}
local PINNED = 1
local VALIDATING = 2
local INITIAL_DEP_CAPACITY = 2

---@overload fun(count: integer, element: "uint32_t"): ffi.array<ffi.uint32_t>
---@overload fun(count: integer, element: "uint8_t"): ffi.array<ffi.uint8_t>
---@overload fun(count: integer, element: "int32_t"): ffi.array<ffi.int32_t>
---@overload fun(count: integer, element: "double"): ffi.array<ffi.double>
local MEMO_FIELDS = {
	"value", "state", "verifiedAt", "changedAt", "depStart", "depCount", "depCapacity",
	"lowIndex", "lowGen", "flags", "fixed", "tailFile", "tailFn", "extraStart", "extraCount",
	"extraCapacity", "extraTotal", "extraValue", "depKind", "depFile", "depSub",
	"mapKind", "mapFile", "mapSub", "mapEntry",
}
local MAP_FIELDS = { "mapKind", "mapFile", "mapSub", "mapEntry" }

---@param box table<string, any>
---@param name string
---@param ctype string
---@param width integer
---@param count integer
---@return ffi.array<unknown>
local function memoColumnNew(box, name, ctype, width, count)
	if count < 1 then count = 1 end
	local bytes = count * width
	local raw = alloc.malloc(bytes)
	alloc.zero(raw, 0, bytes)
	box[name] = raw
	box[name .. "Bytes"] = bytes
	return ffi.cast(ctype, raw) --[[@as ffi.array<unknown>]]
end

---@param box table<string, any>
---@param name string
---@param ctype string
---@param width integer
---@param oldCount integer
---@param newCount integer
---@return ffi.array<unknown>
local function memoColumnResize(box, name, ctype, width, oldCount, newCount)
	if newCount < 1 then newCount = 1 end
	local oldRaw = box[name] --[[@as ffi.ptr<unknown>]]
	local oldBytes = box[name .. "Bytes"] --[[@as integer]]
	local bytes = newCount * width
	local raw = alloc.realloc(oldRaw, oldBytes, bytes)
	local copyBytes = oldCount * width
	if copyBytes < 0 then copyBytes = 0 end
	if copyBytes > bytes then copyBytes = bytes end
	alloc.zero(raw, copyBytes, bytes - copyBytes)
	box[name] = raw
	box[name .. "Bytes"] = bytes
	return ffi.cast(ctype, raw) --[[@as ffi.array<unknown>]]
end

local memoGeneration = 0

---@param ws lye.sig.Workspace
---@return lye.sig.MemoRows
local function memoRows(ws)
	local rows = ws.memoRows
	if rows == nil then
		local box = {}
		local value = memoColumnNew(box, "value", "uint32_t*", 4, 1)
		local state = memoColumnNew(box, "state", "uint8_t*", 1, 1)
		local verifiedAt = memoColumnNew(box, "verifiedAt", "uint32_t*", 4, 1)
		local changedAt = memoColumnNew(box, "changedAt", "uint32_t*", 4, 1)
		local depStart = memoColumnNew(box, "depStart", "uint32_t*", 4, 1)
		local depCount = memoColumnNew(box, "depCount", "uint32_t*", 4, 1)
		local depCapacity = memoColumnNew(box, "depCapacity", "uint32_t*", 4, 1)
		local lowIndex = memoColumnNew(box, "lowIndex", "uint32_t*", 4, 1)
		local lowGen = memoColumnNew(box, "lowGen", "uint32_t*", 4, 1)
		local flags = memoColumnNew(box, "flags", "uint8_t*", 1, 1)
		local fixed = memoColumnNew(box, "fixed", "int32_t*", 4, 1)
		local tailFile = memoColumnNew(box, "tailFile", "uint32_t*", 4, 1)
		local tailFn = memoColumnNew(box, "tailFn", "uint32_t*", 4, 1)
		local extraStart = memoColumnNew(box, "extraStart", "uint32_t*", 4, 1)
		local extraCount = memoColumnNew(box, "extraCount", "uint32_t*", 4, 1)
		local extraCapacity = memoColumnNew(box, "extraCapacity", "uint32_t*", 4, 1)
		local extraTotal = memoColumnNew(box, "extraTotal", "int32_t*", 4, 1)
		local extraValue = memoColumnNew(box, "extraValue", "uint32_t*", 4, 1)
		local depKind = memoColumnNew(box, "depKind", "uint8_t*", 1, 1)
		local depFile = memoColumnNew(box, "depFile", "uint32_t*", 4, 1)
		local depSub = memoColumnNew(box, "depSub", "double*", 8, 1)
		local mapKind = memoColumnNew(box, "mapKind", "uint32_t*", 4, 1)
		local mapFile = memoColumnNew(box, "mapFile", "uint32_t*", 4, 1)
		local mapSub = memoColumnNew(box, "mapSub", "double*", 8, 1)
		local mapEntry = memoColumnNew(box, "mapEntry", "uint32_t*", 4, 1)
		memoGeneration = memoGeneration + 1
		rows = {
			box = box, sentinel = alloc.owner(box, MEMO_FIELDS), epoch = 0,
			generation = memoGeneration,
			count = 0, capacity = 0, diag = {}, keys = {}, free = {}, freeCount = 0,
			value = value --[[@as ffi.array<ffi.uint32_t>]],
			state = state --[[@as ffi.array<ffi.uint8_t>]],
			verifiedAt = verifiedAt --[[@as ffi.array<ffi.uint32_t>]],
			changedAt = changedAt --[[@as ffi.array<ffi.uint32_t>]],
			depStart = depStart --[[@as ffi.array<ffi.uint32_t>]],
			depCount = depCount --[[@as ffi.array<ffi.uint32_t>]],
			depCapacity = depCapacity --[[@as ffi.array<ffi.uint32_t>]],
			lowIndex = lowIndex --[[@as ffi.array<ffi.uint32_t>]],
			lowGen = lowGen --[[@as ffi.array<ffi.uint32_t>]],
			flags = flags --[[@as ffi.array<ffi.uint8_t>]],
			fixed = fixed --[[@as ffi.array<ffi.int32_t>]],
			tailFile = tailFile --[[@as ffi.array<ffi.uint32_t>]],
			tailFn = tailFn --[[@as ffi.array<ffi.uint32_t>]],
			extraStart = extraStart --[[@as ffi.array<ffi.uint32_t>]],
			extraCount = extraCount --[[@as ffi.array<ffi.uint32_t>]],
			extraCapacity = extraCapacity --[[@as ffi.array<ffi.uint32_t>]],
			extraTotal = extraTotal --[[@as ffi.array<ffi.int32_t>]],
			extraValue = extraValue --[[@as ffi.array<ffi.uint32_t>]],
			extraUsed = 0, extraCapacityPool = 0,
			depKind = depKind --[[@as ffi.array<ffi.uint8_t>]],
			depFile = depFile --[[@as ffi.array<ffi.uint32_t>]],
			depSub = depSub --[[@as ffi.array<ffi.double>]],
			depUsed = 0, depCapacityPool = 0,
			mapKind = mapKind --[[@as ffi.array<ffi.uint32_t>]],
			mapFile = mapFile --[[@as ffi.array<ffi.uint32_t>]],
			mapSub = mapSub --[[@as ffi.array<ffi.double>]],
			mapEntry = mapEntry --[[@as ffi.array<ffi.uint32_t>]],
			hashCapacity = 0, hashUsed = 0, hashTombstones = 0, kindCount = {},
			freeDepStart = {}, freeDepCapacity = {}, freeDepCount = 0,
		}
		ws.memoRows = rows
	end
	return rows
end

--- Free every memo column and clear the workspace's memo tables. A forked child never
--- calls this: its inherited C memory is copy-on-write and exits with the process.
---@param ws lye.sig.Workspace
---@return nil
function query.free(ws)
	local rows = ws.memoRows
	if rows ~= nil then
		local box = rows.box
		if box ~= nil then alloc.releaseBox(box, MEMO_FIELDS) end
		for index = 1, #MEMO_FIELDS do rawset(rows, MEMO_FIELDS[index], nil) end
		rows.box = nil
		rows.sentinel = nil
		rows.epoch = rows.epoch + 1
		ws.memoRows = nil
	end
	ws.memo = nil
end

---@param rows lye.sig.MemoRows
---@param needed integer
local function ensureRows(rows, needed)
	if needed <= rows.capacity then return end
	local capacity = rows.capacity > 0 and rows.capacity + math.floor(rows.capacity / 2) or 32
	while capacity < needed do capacity = capacity + math.floor(capacity / 2) end
	local old = rows.capacity
	local box = assert(rows.box)
	rows.value = memoColumnResize(box, "value", "uint32_t*", 4, old, capacity)
	rows.state = memoColumnResize(box, "state", "uint8_t*", 1, old, capacity)
	rows.verifiedAt = memoColumnResize(box, "verifiedAt", "uint32_t*", 4, old, capacity)
	rows.changedAt = memoColumnResize(box, "changedAt", "uint32_t*", 4, old, capacity)
	rows.depStart = memoColumnResize(box, "depStart", "uint32_t*", 4, old, capacity)
	rows.depCount = memoColumnResize(box, "depCount", "uint32_t*", 4, old, capacity)
	rows.depCapacity = memoColumnResize(box, "depCapacity", "uint32_t*", 4, old, capacity)
	rows.lowIndex = memoColumnResize(box, "lowIndex", "uint32_t*", 4, old, capacity)
	rows.lowGen = memoColumnResize(box, "lowGen", "uint32_t*", 4, old, capacity)
	rows.flags = memoColumnResize(box, "flags", "uint8_t*", 1, old, capacity)
	rows.fixed = memoColumnResize(box, "fixed", "int32_t*", 4, old, capacity)
	rows.tailFile = memoColumnResize(box, "tailFile", "uint32_t*", 4, old, capacity)
	rows.tailFn = memoColumnResize(box, "tailFn", "uint32_t*", 4, old, capacity)
	rows.extraStart = memoColumnResize(box, "extraStart", "uint32_t*", 4, old, capacity)
	rows.extraCount = memoColumnResize(box, "extraCount", "uint32_t*", 4, old, capacity)
	rows.extraCapacity = memoColumnResize(box, "extraCapacity", "uint32_t*", 4, old, capacity)
	rows.extraTotal = memoColumnResize(box, "extraTotal", "int32_t*", 4, old, capacity)
	rows.capacity = capacity
	rows.epoch = rows.epoch + 1
end

---@param rows lye.sig.MemoRows
---@param needed integer
local function ensureDepPool(rows, needed)
	if needed <= rows.depCapacityPool then return end
	local capacity = rows.depCapacityPool > 0 and rows.depCapacityPool + math.floor(rows.depCapacityPool / 2) or 64
	while capacity < needed do capacity = capacity + math.floor(capacity / 2) end
	local old = rows.depCapacityPool
	local box = assert(rows.box)
	rows.depKind = memoColumnResize(box, "depKind", "uint8_t*", 1, old, capacity)
	rows.depFile = memoColumnResize(box, "depFile", "uint32_t*", 4, old, capacity)
	rows.depSub = memoColumnResize(box, "depSub", "double*", 8, old, capacity)
	rows.depCapacityPool = capacity
	rows.epoch = rows.epoch + 1
end

--- Take a released dependency slice with room for `needed`, or extend the pool.
---@param rows lye.sig.MemoRows
---@param needed integer
---@return integer start
---@return integer capacity
local function takeDepSlice(rows, needed)
	for index = rows.freeDepCount, 1, -1 do
		local start = rows.freeDepStart[index]
		local capacity = rows.freeDepCapacity[index]
		if start ~= nil and capacity ~= nil and capacity >= needed then
			local last = rows.freeDepCount
			rows.freeDepStart[index] = rows.freeDepStart[last]
			rows.freeDepCapacity[index] = rows.freeDepCapacity[last]
			rows.freeDepStart[last] = nil
			rows.freeDepCapacity[last] = nil
			rows.freeDepCount = last - 1
			return start, capacity
		end
	end
	local start = rows.depUsed
	rows.depUsed = start + needed
	ensureDepPool(rows, rows.depUsed)
	return start, needed
end

---@param ws lye.sig.Workspace
---@param row lye.sig.Entry
---@param needed integer
local function growDeps(ws, row, needed)
	local rows = memoRows(ws)
	local slot = row - 1
	local count = rows.depCount[slot]
	local capacity = rows.depCapacity[slot]
	local wanted = capacity > 0 and capacity + math.floor(capacity / 2) or INITIAL_DEP_CAPACITY
	if wanted < needed then wanted = needed end
	local oldStart = rows.depStart[slot]
	if capacity > 0 then
		rows.freeDepCount = rows.freeDepCount + 1
		rows.freeDepStart[rows.freeDepCount] = oldStart
		rows.freeDepCapacity[rows.freeDepCount] = capacity
	end
	local start, taken = takeDepSlice(rows, wanted)
	for index = 0, count - 1 do
		rows.depKind[start + index] = rows.depKind[oldStart + index]
		rows.depFile[start + index] = rows.depFile[oldStart + index]
		rows.depSub[start + index] = rows.depSub[oldStart + index]
	end
	rows.depStart[slot] = start
	rows.depCapacity[slot] = taken
end

---@param ws lye.sig.Workspace
---@param row lye.sig.Entry
---@param kind integer
---@param file integer
---@param subKey number
local function addRowDependency(ws, row, kind, file, subKey)
	local rows = memoRows(ws)
	local slot = row - 1
	local count = rows.depCount[slot]
	if count > 0 then
		local last = rows.depStart[slot] + count - 1
		if rows.depKind[last] == kind and rows.depFile[last] == file
			and rows.depSub[last] == subKey then return end
	end
	if count >= rows.depCapacity[slot] then growDeps(ws, row, count + 1) end
	local at = rows.depStart[slot] + count
	rows.depKind[at] = kind
	rows.depFile[at] = file
	rows.depSub[at] = subKey
	rows.depCount[slot] = count + 1
end

---@param ws lye.sig.Workspace
---@return lye.sig.Entry
local function newRow(ws)
	local rows = memoRows(ws)
	local row
	if rows.freeCount > 0 then
		local freeRow = rows.free[rows.freeCount]
		if freeRow == nil then error("lye-signature: free row list is empty") end
		row = freeRow
		rows.free[rows.freeCount] = nil
		rows.freeCount = rows.freeCount - 1
	else
		row = rows.count + 1
		rows.count = row
		ensureRows(rows, row)
	end
	local slot = row - 1
	rows.value[slot] = 0
	rows.state[slot] = 0
	rows.verifiedAt[slot] = 0
	rows.changedAt[slot] = 0
	rows.depStart[slot] = 0
	rows.depCount[slot] = 0
	rows.depCapacity[slot] = 0
	rows.lowIndex[slot] = 0
	rows.lowGen[slot] = 0
	rows.flags[slot] = 0
	rows.fixed[slot] = 0
	rows.tailFile[slot] = 0
	rows.tailFn[slot] = 0
	rows.extraStart[slot] = 0
	rows.extraCount[slot] = 0
	rows.extraCapacity[slot] = 0
	rows.extraTotal[slot] = 0
	rows.keys[row] = 0
	return row
end

--- Return a row and its dependency slice to the reuse lists. Called when a file is dropped.
---@param ws lye.sig.Workspace
---@param row lye.sig.Entry
local function freeRow(ws, row)
	local rows = memoRows(ws)
	memoGeneration = memoGeneration + 1
	rows.generation = memoGeneration
	local slot = row - 1
	rows.diag[row] = nil
	rows.keys[row] = nil
	local capacity = rows.depCapacity[slot]
	if capacity > 0 then
		rows.freeDepCount = rows.freeDepCount + 1
		rows.freeDepStart[rows.freeDepCount] = rows.depStart[slot]
		rows.freeDepCapacity[rows.freeDepCount] = capacity
		rows.depStart[slot] = 0
		rows.depCapacity[slot] = 0
		rows.depCount[slot] = 0
	end
	rows.freeCount = rows.freeCount + 1
	rows.free[rows.freeCount] = row
end

---@param rows lye.sig.MemoRows
---@param needed integer
local function ensureExtraPool(rows, needed)
	if needed <= rows.extraCapacityPool then return end
	local capacity = rows.extraCapacityPool > 0 and rows.extraCapacityPool + math.floor(rows.extraCapacityPool / 2) or 32
	while capacity < needed do capacity = capacity + math.floor(capacity / 2) end
	local old = rows.extraCapacityPool
	rows.extraValue = memoColumnResize(assert(rows.box), "extraValue", "uint32_t*", 4, old, capacity)
	rows.extraCapacityPool = capacity
	rows.epoch = rows.epoch + 1
end

---@param ws lye.sig.Workspace
---@param row lye.sig.Entry
---@param total integer header value of the extra list
---@param values integer[]? held indexes at positions 1..n
local function setRowExtra(ws, row, total, values)
	local rows = memoRows(ws)
	local slot = row - 1
	if values == nil then
		rows.extraTotal[slot] = total
		rows.extraCount[slot] = 0
		return
	end
	local count = #values
	rows.extraTotal[slot] = total
	rows.extraCount[slot] = count
	if count == 0 then return end
	local capacity = rows.extraCapacity[slot]
	if count > capacity then
		capacity = capacity > 0 and capacity + math.floor(capacity / 2) or 4
		while capacity < count do capacity = capacity + math.floor(capacity / 2) end
		local start = rows.extraUsed
		rows.extraUsed = start + capacity
		ensureExtraPool(rows, rows.extraUsed)
		rows.extraStart[slot] = start
		rows.extraCapacity[slot] = capacity
	end
	local start = rows.extraStart[slot]
	for index = 1, count do rows.extraValue[start + index - 1] = values[index] end
end

---@param ws lye.sig.Workspace
---@param id integer
---@return integer
function query.hold(ws, id)
	local held = ws.held
	held[#held + 1] = id
	return #held
end

local BAND, BXOR, BSHIFT, BROL, TOBIT = bit.band, bit.bxor, bit.rshift, bit.rol, bit.tobit

---@param hash integer
---@param value integer
---@return integer
local function hashMix(hash, value)
	local mixed = BXOR(hash, value)
	mixed = BXOR(mixed, BSHIFT(mixed, 16))
	mixed = TOBIT(BROL(mixed, 13))
	mixed = BXOR(mixed, BSHIFT(mixed, 7))
	return TOBIT(BXOR(mixed, BSHIFT(mixed, 11)))
end

---@param kind integer
---@param file integer
---@param subKey number
---@return integer
local function memoHash(kind, file, subKey)
	KEY_BITS.d = subKey
	local hash = 0x811C9DC5
	hash = hashMix(hash, kind)
	hash = hashMix(hash, file)
	hash = hashMix(hash, KEY_BITS.u[0])
	hash = hashMix(hash, KEY_BITS.u[1])
	return hash
end

---@param arrays { kind: ffi.array<ffi.uint32_t>, file: ffi.array<ffi.uint32_t>, sub: ffi.array<ffi.double>, entry: ffi.array<ffi.uint32_t> }
---@param capacity integer
---@param kind integer
---@param file integer
---@param subKey number
---@param entry integer
---@return nil
local function mapInsertRaw(arrays, capacity, kind, file, subKey, entry)
	local mask = capacity - 1
	local slot = BAND(memoHash(kind, file, subKey), mask)
	while arrays.entry[slot] ~= 0 do slot = BAND(slot + 1, mask) end
	arrays.kind[slot] = kind
	arrays.file[slot] = file
	arrays.sub[slot] = subKey
	arrays.entry[slot] = entry
end

---@param rows lye.sig.MemoRows
---@param capacity integer
---@return nil
local function rebuildMemoMap(rows, capacity)
	local oldCapacity = rows.hashCapacity
	local old = { kind = rows.mapKind, file = rows.mapFile, sub = rows.mapSub, entry = rows.mapEntry }
	local temp = {}
	local mapKind = memoColumnNew(temp, "mapKind", "uint32_t*", 4, capacity)
	local mapFile = memoColumnNew(temp, "mapFile", "uint32_t*", 4, capacity)
	local mapSub = memoColumnNew(temp, "mapSub", "double*", 8, capacity)
	local mapEntry = memoColumnNew(temp, "mapEntry", "uint32_t*", 4, capacity)
	local fresh = {
		kind = mapKind --[[@as ffi.array<ffi.uint32_t>]],
		file = mapFile --[[@as ffi.array<ffi.uint32_t>]],
		sub = mapSub --[[@as ffi.array<ffi.double>]],
		entry = mapEntry --[[@as ffi.array<ffi.uint32_t>]],
	}
	for slot = 0, oldCapacity - 1 do
		local entry = old.entry[slot]
		if entry ~= 0 and entry ~= HASH_TOMBSTONE then
			mapInsertRaw(fresh, capacity, old.kind[slot], old.file[slot], old.sub[slot], entry)
		end
	end
	local box = assert(rows.box)
	for index = 1, #MAP_FIELDS do
		local name = MAP_FIELDS[index]
		local raw = box[name] --[[@as ffi.ptr<unknown>]]
		if raw ~= nil then
			alloc.free(raw, box[name .. "Bytes"] --[[@as integer]])
			box[name] = nil
			box[name .. "Bytes"] = nil
		end
		box[name] = temp[name]
		box[name .. "Bytes"] = temp[name .. "Bytes"]
	end
	rows.mapKind, rows.mapFile, rows.mapSub, rows.mapEntry = fresh.kind, fresh.file, fresh.sub, fresh.entry
	rows.hashCapacity = capacity
	rows.hashTombstones = 0
	rows.epoch = rows.epoch + 1
end

---@param rows lye.sig.MemoRows
---@return nil
local function ensureMemoMap(rows)
	local capacity = rows.hashCapacity
	local used = rows.hashUsed + rows.hashTombstones
	if capacity == 0 then
		rebuildMemoMap(rows, 64)
	elseif (used + 1) * 4 >= capacity * 3 then
		if rows.hashUsed * 4 < capacity * 3 then
			rebuildMemoMap(rows, capacity)
		else
			rebuildMemoMap(rows, capacity * 2)
		end
	end
end

---@param rows lye.sig.MemoRows
---@param kind integer
---@param file integer
---@param subKey number
---@return integer? entry
local function mapFind(rows, kind, file, subKey)
	if rows.hashCapacity == 0 then return nil end
	local capacity = rows.hashCapacity
	local mask = capacity - 1
	local entries, kinds, files, subs = rows.mapEntry, rows.mapKind, rows.mapFile, rows.mapSub
	local slot = BAND(memoHash(kind, file, subKey), mask)
	for _ = 1, capacity do
		local entry = entries[slot]
		if entry == 0 then return nil end
		if entry ~= HASH_TOMBSTONE and kinds[slot] == kind and files[slot] == file
			and subs[slot] == subKey then
			return entry
		end
		slot = BAND(slot + 1, mask)
	end
	return nil
end

---@param rows lye.sig.MemoRows
---@param kind integer
---@param file integer
---@param subKey number
---@param entry integer
---@return nil
local function mapPut(rows, kind, file, subKey, entry)
	ensureMemoMap(rows)
	local capacity = rows.hashCapacity
	local mask = capacity - 1
	local entries, kinds, files, subs = rows.mapEntry, rows.mapKind, rows.mapFile, rows.mapSub
	local slot = BAND(memoHash(kind, file, subKey), mask)
	local firstTombstone = -1
	for _ = 1, capacity do
		local current = entries[slot]
		if current == 0 then
			local target = firstTombstone >= 0 and firstTombstone or slot
			if firstTombstone >= 0 then rows.hashTombstones = rows.hashTombstones - 1 end
			kinds[target] = kind
			files[target] = file
			subs[target] = subKey
			entries[target] = entry
			rows.hashUsed = rows.hashUsed + 1
			rows.kindCount[kind] = (rows.kindCount[kind] or 0) + 1
			return
		elseif current == HASH_TOMBSTONE then
			if firstTombstone < 0 then firstTombstone = slot end
		elseif kinds[slot] == kind and files[slot] == file and subs[slot] == subKey then
			entries[slot] = entry
			return
		end
		slot = BAND(slot + 1, mask)
	end
end

---@param rows lye.sig.MemoRows
---@param kind integer
---@param file integer
---@param subKey number
---@return boolean
local function mapRemove(rows, kind, file, subKey)
	if rows.hashCapacity == 0 then return false end
	local capacity = rows.hashCapacity
	local mask = capacity - 1
	local entries, kinds, files, subs = rows.mapEntry, rows.mapKind, rows.mapFile, rows.mapSub
	local slot = BAND(memoHash(kind, file, subKey), mask)
	for _ = 1, capacity do
		local current = entries[slot]
		if current == 0 then return false end
		if current ~= HASH_TOMBSTONE and kinds[slot] == kind and files[slot] == file
			and subs[slot] == subKey then
			entries[slot] = HASH_TOMBSTONE
			rows.hashUsed = rows.hashUsed - 1
			rows.hashTombstones = rows.hashTombstones + 1
			local count = rows.kindCount[kind] or 0
			if count <= 1 then rows.kindCount[kind] = nil else rows.kindCount[kind] = count - 1 end
			return true
		end
		slot = BAND(slot + 1, mask)
	end
	return false
end

---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@return integer? entry
local function memoFind(ws, kind, file, subKey)
	local rows = ws.memoRows
	if rows == nil then return nil end
	return mapFind(rows, kind, file, subKey)
end

---@param ws lye.sig.Workspace
---@param fn fun(kind: integer, file: integer, subKey: number, entry: lye.sig.Entry): nil
---@return nil
function query.walkEntries(ws, fn)
	local rows = ws.memoRows
	if rows == nil then return end
	local capacity = rows.hashCapacity
	local entries, kinds, files, subs = rows.mapEntry, rows.mapKind, rows.mapFile, rows.mapSub
	for slot = 0, capacity - 1 do
		local entry = entries[slot]
		if entry ~= 0 and entry ~= HASH_TOMBSTONE then
			fn(kinds[slot], files[slot], subs[slot], entry)
		end
	end
end

---@param ws lye.sig.Workspace
---@param kind integer
---@return boolean
function query.hasKindEntries(ws, kind)
	local rows = ws.memoRows
	if rows == nil then return false end
	return (rows.kindCount[kind] or 0) > 0
end

---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@param entry lye.sig.Entry
---@return nil
function query.memoPut(ws, kind, file, subKey, entry)
	mapPut(memoRows(ws), kind, file, subKey, entry)
end

---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@return nil
function query.memoRemove(ws, kind, file, subKey)
	local rows = ws.memoRows
	if rows ~= nil then mapRemove(rows, kind, file, subKey) end
end


---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@return lye.sig.Entry
function query.entry(ws, kind, file, subKey)
	local rows = ws.memoRows
	if rows == nil then
		rows = memoRows(ws)
	end
	local entry = mapFind(assert(rows), kind, file, subKey)
	if entry ~= nil then return entry end
	entry = newRow(ws)
	mapPut(assert(rows), kind, file, subKey, entry)
	return entry
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@return integer
function query.entryValue(ws, entry)
	local rows = memoRows(ws)
	return rows.value[entry - 1]
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@return string|number
function query.entryKey(ws, entry)
	local rows = memoRows(ws)
	return rows.keys[entry] or 0
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@return integer
function query.entryState(ws, entry)
	local rows = memoRows(ws)
	return rows.state[entry - 1]
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@return integer
function query.entryChangedAt(ws, entry)
	local rows = memoRows(ws)
	return rows.changedAt[entry - 1]
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@return integer
function query.entryDepCount(ws, entry)
	local rows = memoRows(ws)
	return rows.depCount[entry - 1]
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param index integer 0-based dependency position
---@return integer kind
---@return integer file
---@return number subKey
function query.entryDependency(ws, entry, index)
	local rows = memoRows(ws)
	local slot = entry - 1
	local count = rows.depCount[slot]
	local at = rows.depStart[slot] + index
	return rows.depKind[at], rows.depFile[at], rows.depSub[at]
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@return integer
function query.entryExtraTotal(ws, entry)
	local rows = memoRows(ws)
	return rows.extraTotal[entry - 1]
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param position integer 1-based position after the header
---@return integer? held index
function query.entryExtraHeld(ws, entry, position)
	local rows = memoRows(ws)
	local slot = entry - 1
	if position < 1 or position > rows.extraCount[slot] then return nil end
	local at = rows.extraStart[slot] + position - 1
	return rows.extraValue[at]
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@return integer
function query.entryFixedCount(ws, entry)
	local rows = memoRows(ws)
	return rows.fixed[entry - 1]
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@return integer file
---@return integer fn
function query.entryTail(ws, entry)
	local rows = memoRows(ws)
	local slot = entry - 1
	return rows.tailFile[slot], rows.tailFn[slot]
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@return lye.sig.Diagnostic[]?
function query.entryDiagnostics(ws, entry)
	return memoRows(ws).diag[entry]
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param value integer
---@return nil
function query.setEntryValue(ws, entry, value)
	local rows = memoRows(ws)
	rows.value[entry - 1] = value
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param key string|number
---@return nil
function query.setEntryKey(ws, entry, key)
	memoRows(ws).keys[entry] = key
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param state integer
---@return nil
function query.setEntryState(ws, entry, state)
	local rows = memoRows(ws)
	rows.state[entry - 1] = state
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param revision integer
---@return nil
function query.setEntryChangedAt(ws, entry, revision)
	memoRows(ws).changedAt[entry - 1] = revision
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param revision integer
---@return nil
function query.setEntryVerifiedAt(ws, entry, revision)
	memoRows(ws).verifiedAt[entry - 1] = revision
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param count integer
---@return nil
function query.setEntryDepCount(ws, entry, count)
	local rows = memoRows(ws)
	rows.depCount[entry - 1] = count
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param index integer 0-based dependency position
---@param subKey number
---@return nil
function query.setEntryDependencySub(ws, entry, index, subKey)
	local rows = memoRows(ws)
	local slot = entry - 1
	local count = rows.depCount[slot]
	local at = rows.depStart[slot] + index
	rows.depSub[at] = subKey
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param total integer header value of the extra list
---@param values integer[]? held indexes at positions 1..n
---@return nil
function query.setEntryExtra(ws, entry, total, values)
	setRowExtra(ws, entry, total, values)
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param count integer
---@return nil
function query.setEntryFixedCount(ws, entry, count)
	local rows = memoRows(ws)
	rows.fixed[entry - 1] = count
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param file integer 0 clears the tail
---@param fn integer 0 clears the tail
---@return nil
function query.setEntryTail(ws, entry, file, fn)
	local rows = memoRows(ws)
	local slot = entry - 1
	rows.tailFile[slot] = file or 0
	rows.tailFn[slot] = fn or 0
end


---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@return nil
function query.clearEntryDiagnostics(ws, entry)
	memoRows(ws).diag[entry] = nil
end

---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@param revision integer
---@return lye.sig.Entry
function query.setInput(ws, kind, file, subKey, revision)
	if ws.frozen ~= nil then ws.frozen = nil end
	ws.inputEpoch = (ws.inputEpoch or 0) + 1
	local epochs = ws.inputEpochs
	if epochs == nil then epochs = {}; ws.inputEpochs = epochs end
	epochs[kind] = (epochs[kind] or 0) + 1
	if kind == query.I_CLASSSET then
		local byName = ws.classSetInputs
		if byName == nil then byName = {}; ws.classSetInputs = byName end
		byName[subKey] = (byName[subKey] or 0) + 1
	end
	-- A stamp ahead of the workspace revision is a real revision change: without advancing it,
	-- an entry verified earlier in the same revision takes the memo fast path and never sees
	-- the newer input.
	if revision > ws.revision then
		ws.revision = revision
		-- A query already on the stack computed earlier reads of the smaller input. Do not let
		-- its final install be verified at the newer revision; a later read must recompute it.
		local rows = memoRows(ws)
		if rows.verifiedAt ~= nil then
			for frame = 1, stackTop do
				if stackWs[frame] == ws then
					local computing = stackEntry[frame]
					if computing ~= nil then rows.verifiedAt[computing - 1] = 0 end
				end
			end
		end
	end
	local entry = query.entry(ws, kind, file, subKey)
	local rows = memoRows(ws)
	local slot = entry - 1
	rows.state[slot] = 2
	rows.value[slot] = 0
	rows.keys[entry] = 0
	rows.changedAt[slot] = revision
	rows.verifiedAt[slot] = revision
	return entry
end

--- Bump every recorded entry of one input kind. A set-valued input (the class declaration set)
--- has one entry per name; a rebuild of the eager index must make every class binding that read
--- one recompute, without inventing entries for names nobody asked about.
---@param ws lye.sig.Workspace
---@param kind integer
---@param revision integer
---@return nil
function query.invalidateInputKind(ws, kind, revision)
	local names = {}
	query.walkEntries(ws, function(entryKind, file, subKey)
		if entryKind == kind and file == 0 then names[#names + 1] = subKey end
	end)
	for index = 1, #names do
		query.setInput(ws, kind, 0, names[index], revision)
	end
end

---@param kind integer
---@return boolean
local function isInput(kind)
	return kind >= I_DECLS and (kind <= query.I_CLASSFIELDS or kind == query.I_GLOBALS
		or kind == query.I_LEARNED or kind == query.I_CDEFNAMES or kind == query.I_CDEF)
end

--- Whether a kind is an input revision rather than a memoized value.
---@param kind integer
---@return boolean
function query.isInputKind(kind)
	return isInput(kind)
end

---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@return integer
function query.inputChangedAt(ws, kind, file, subKey)
	local entry = memoFind(ws, kind, file, subKey)
	if entry == nil then return 0 end
	return memoRows(ws).changedAt[entry - 1]
end

--- Record the three class-set inputs without walking query entries when no computation or
--- recording pass is active. This is the hot body-check path: the answer itself is epoch-cached
--- in `fields.classSet`; only active query dependencies and retained-body reads need entries.
---@param ws lye.sig.Workspace
---@param nameId integer
---@return nil
function query.dependClassSet(ws, nameId)
	if active == nil and ws.recorded == nil then return end
	if active ~= nil then
		query.addDependency(ws, active, query.I_RESOLVE, 0, 0)
		query.addDependency(ws, active, query.I_CLASSSET, 0, nameId)
		query.addDependency(ws, active, query.I_TYPENAME, 0, 0)
	end
	if ws.recorded ~= nil and stackTop == 0 then
		query.depend(ws, query.I_RESOLVE, 0, 0)
		query.depend(ws, query.I_CLASSSET, 0, nameId)
		query.depend(ws, query.I_TYPENAME, 0, 0)
	end
end

--- Record one dependency without walking the memo when no query/recording is active.
---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@return nil
function query.depend(ws, kind, file, subKey)
	if active == nil and ws.recorded == nil then return end
	if active ~= nil then query.addDependency(ws, active, kind, file, subKey) end
	if ws.recorded ~= nil and stackTop == 0 then
		local entry = query.entry(ws, kind, file, subKey)
		local seen = ws.recordSeen
		local list = ws.recorded
		if seen ~= nil and list ~= nil and not seen[entry] then
			seen[entry] = true
			list[#list + 1] = { kind = kind, file = file, subKey = subKey,
				key = memoRows(ws).changedAt[entry - 1] }
		end
	end
end

---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@param id integer
---@param key string|number
---@param deps number[]?
---@param depCount integer
---@return lye.sig.Entry
function query.install(ws, kind, file, subKey, id, key, deps, depCount)
	local entry = query.entry(ws, kind, file, subKey)
	local rows = memoRows(ws)
	local slot = entry - 1
	rows.value[slot] = query.hold(ws, id)
	rows.keys[entry] = key
	rows.state[slot] = 2
	rows.verifiedAt[slot] = ws.revision
	rows.changedAt[slot] = ws.revision
	rows.depCount[slot] = depCount
	if deps and depCount > 0 then
		if depCount > rows.depCapacity[slot] then growDeps(ws, entry, depCount) end
		local at = rows.depStart[slot]
		for index = 1, depCount do
			local from = (index - 1) * 3
			rows.depKind[at + index - 1] = deps[from + 1]
			rows.depFile[at + index - 1] = deps[from + 2]
			rows.depSub[at + index - 1] = deps[from + 3]
		end
	end
	return entry
end

---@param kind integer
---@param compute (fun(ws: lye.sig.Workspace, file: integer, subKey: number): integer?)?
---@param perFile boolean? the kind keeps entries keyed by file index
---@return nil
function query.register(kind, compute, perFile)
	COMPUTE[kind] = compute
	if perFile then PER_FILE[kind] = true end
end

--- Register the shape a cycle member of `kind` settles on. A cycle cuts a member's value, never
--- its shape: a function stays a function with its parameter and return counts.
---@param kind integer
---@param cut fun(ws: lye.sig.Workspace, file: integer, subKey: number): integer
---@return nil
function query.registerCut(kind, cut)
	CUT[kind] = cut
end
-- Written-type findings are published from their memo entry, never computed by `get`; the row is
-- still file-keyed and `dropFile` must drop it like any other per-file kind.
query.register(query.Q_FILE_DIAGS, nil, true)

-- A cdef block's error set depends on the file's own text and on every other block's declared
-- names. Both are inputs of the check, not of whichever query happens to trigger it.
query.register(query.Q_CDEF, function(ws, file)
	query.get(ws, query.I_CDEFNAMES, 0, 0)
	query.get(ws, query.I_CDEF, file, 0)
	if ws.ffiDisabled then return 0 end
	signatureState.get("ffi").ensure(ws, file)
	-- The answer is a presence flag, not a held type id: compaction must not remap it.
	return 0
end, true)

-- The item currently owning findings from a written type. A body's inline annotation or cast is
-- a finding of that body's declaration item, never of whichever query happened to be active.
local ownerEntry = nil
local ownerKind, ownerSub, ownerFile = 0, 0, 0

--- Start a body/chunk check that owns the written-type findings it reports. Findings of the
--- previous check of that same item are dropped: a retained item keeps them, a rechecked one
--- recomputes from its current inputs.
---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@return { entry: lye.sig.Entry?, kind: integer, sub: number, file: integer }
function query.beginOwner(ws, kind, file, subKey)
	local previous = { entry = ownerEntry, kind = ownerKind, sub = ownerSub, file = ownerFile }
	local entry = query.entry(ws, kind, file, subKey)
	memoRows(ws).diag[entry] = nil
	ownerEntry = entry
	ownerKind, ownerSub, ownerFile = kind, subKey, file
	return previous
end

--- Finish a body/chunk check and restore the enclosing owner.
---@param previous { entry: lye.sig.Entry?, kind: integer, sub: number, file: integer }
---@return nil
function query.endOwner(previous)
	ownerEntry = previous.entry
	ownerKind, ownerSub, ownerFile = previous.kind, previous.sub, previous.file
end


--- The file the active computation belongs to, or nil when none is running.
---@return integer?
function query.activeFile()
	return active ~= nil and activeFile or nil
end

--- The file the owning check belongs to, or nil when none is running.
---@return integer?
function query.ownerFile()
	return ownerEntry ~= nil and ownerFile or nil
end

--- Stamp a memo answer changed even when its canonical type id did not move.
---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@return nil
function query.markChanged(ws, kind, file, subKey)
	local entry = query.find(ws, kind, file, subKey)
	if entry then
		local rows = memoRows(ws)
		rows.changedAt[entry - 1] = ws.revision + 1
	end
end

--- Forget one memoized answer so the next read computes it against the current text. A stored
--- finding whose span covered removed text cannot be clamped into the new text, and its compute
--- may otherwise never run again: the declaration's structural keys did not move.
---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param changedAt boolean
---@return nil
local function clearEntry(ws, entry, changedAt)
	local rows = memoRows(ws)
	local slot = entry - 1
	rows.state[slot] = 0
	rows.verifiedAt[slot] = 0
	rows.value[slot] = 0
	rows.keys[entry] = 0
	rows.diag[entry] = nil
	rows.depCount[slot] = 0
	rows.lowIndex[slot] = 0
	rows.lowGen[slot] = 0
	rows.flags[slot] = 0
	if changedAt then rows.changedAt[slot] = ws.revision + 1 end
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@return nil
function query.resetEntry(ws, entry)
	clearEntry(ws, entry, true)
end

--- Run a kind's computation without touching the memo or the frame stack. The strata layer uses
--- this for a declaration-only answer: the computation must read declaration queries only, and
--- the caller turns the guard off for its nested reads.
---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@return integer
function query.computeDirect(ws, kind, file, subKey)
	local compute = COMPUTE[kind]
	if compute == nil then return ws.held[ws.errorUnknown] or 0 end
	if ws.unitValues ~= nil then
		-- The declaration-only path must answer a unit member from the round's value too:
		-- computing it here would read the member's own provisional input by another route.
		local provisional = ws.unitValues[query.entry(ws, kind, file, subKey)]
		if provisional ~= nil then
			if stackTop > 0 then stackProv[stackTop] = true end
			return provisional
		end
	end
	local savedKind, savedFile, savedSub = activeKind, activeFile, activeSub
	activeKind, activeFile, activeSub = kind, file, subKey
	local value = compute(ws, file, subKey)
	activeKind, activeFile, activeSub = savedKind, savedFile, savedSub
	return value or 0
end

--- The source start of an item a finding belongs to. A spanless parse publishes here instead of
--- inheriting whichever parse ran last.
---@param file lye.sig.File?
---@param kind integer
---@param subKey number
---@return integer
local function itemStart(file, kind, subKey)
	if file == nil then return 1 end
	if kind == Q_SIG or kind == Q_RETURNS then
		local record = file.skeleton.functions[subKey]
		return record and record.start or 0
	elseif kind == query.Q_ALIAS then
		local alias = file.skeleton.aliases[subKey]
		return alias and alias.start or 0
	elseif kind == query.Q_FILE_DIAGS then
		if subKey == query.CHUNK_OWNER then return 1 end
		local record = file.skeleton.functions[subKey]
		return record and record.start or 1
	elseif kind == query.Q_LOCAL then
		local columns = require("lye-skeleton.columns")
		return columns.fileLocalStart(file.skeleton, subKey) or 0
	elseif kind == query.Q_CLASSFIELDS then
		local class = file.skeleton.classes[subKey]
		return class and class.start or 0
	elseif kind == Q_FIELD then
		local classIndex = math.floor(subKey / 16777216)
		local class = file.skeleton.classes[classIndex]
		return class and class.start or 0
	elseif kind == Q_TFIELD then
		local tableIndex = math.floor(subKey / 16777216)
		local record = file.skeleton.tables[tableIndex]
		return record and record.start or 0
	end
	return 0
end

--- Append a finding to the query entry that produced it. An entry carries its findings so a
--- memo hit can replay them into the workspace answer without clearing or re-running anything.
--- A finding's position belongs to the item it is about: a written annotation carries its item's
--- span, and a spanless parse publishes at the item's declaration, never at another compute's
--- ambient position.
---@param ws lye.sig.Workspace
---@param file integer
---@param code string
---@param start integer
---@param stop integer
---@param message string
---@param kind integer?
---@param subKey number?
---@param notes { kind: string, text: string }[]?
---@return nil
function query.report(ws, file, code, start, stop, message, kind, subKey, notes)
	local entry
	local itemKind, itemSub
	if kind ~= nil and kind ~= 0 then
		itemKind, itemSub = kind, subKey or 0
		entry = query.entry(ws, kind, file, itemSub)
	elseif active then
		entry = active
		itemKind, itemSub = activeKind, activeSub
	else
		entry = ownerEntry or query.entry(ws, query.Q_FILE_DIAGS, file, 0)
		if ownerEntry ~= nil then
			itemKind, itemSub = ownerKind, ownerSub
		else
			itemKind, itemSub = query.Q_FILE_DIAGS, 0
		end
	end
	if (start or 0) == 0 then
		start = itemStart(ws.files[file], itemKind, itemSub)
		if start == 0 then start = 1 end
		stop = start
	end
	-- A finding can be reported after a consumer cached the file's diagnostic set (a lazy
	-- annotation parse during a later body). The version makes that cache recompute.
	ws.diagVersion = (ws.diagVersion or 0) + 1
	local byFile = ws.diagVersionByFile
	if byFile == nil then byFile = {}; ws.diagVersionByFile = byFile end
	byFile[file] = (byFile[file] or 0) + 1
	local rows = memoRows(ws)
	local list = rows.diag[entry]
	if list == nil then list = {}; rows.diag[entry] = list end
	local record = ws.files[file]
	list.textHash = record and record.contentHash or 0
	list[#list + 1] = {
		code = code, file = file, start = start, stop = stop, message = message,
		kind = kind or 0, subKey = subKey or 0, notes = notes,
	}
end


--- Mark the frames from the first matching key to the top as cycle members.
---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
local function markCycle(ws, kind, file, subKey)
	for index = stackTop, 1, -1 do
		if stackKind[index] == kind and stackFile[index] == file and stackSub[index] == subKey then
			-- The reader reached an entry that is still computing: a back edge to `index`. Its
			-- low-link and the membership flags make every frame of the component settle on the
			-- same answer, whichever member the cycle was entered through.
			if index < stackLow[stackTop] then stackLow[stackTop] = index end
			for member = index, stackTop do
				-- Keep the live entry computing: a repeat read must see `state == 1` and take the
				-- cycle path again. Settlement turns the component's entries into their fixed answer.
				stackCycle[member] = true
			end
			return
		end
	end
end

---@class lye.sig.CycleMember
---@field entry lye.sig.Entry
---@field kind integer
---@field file integer
---@field path string
---@field subKey number

--- Fixed recompute order for a component: kind, then the path, then the item.
---@param left lye.sig.CycleMember
---@param right lye.sig.CycleMember
---@return boolean
local function memberOrder(left, right)
	if left.kind ~= right.kind then return left.kind < right.kind end
	if left.path ~= right.path then return left.path < right.path end
	return left.subKey < right.subKey
end

-- Members of the component being computed, in the order they finished, plus a mark per frame so
-- a nested component settles its own members without consuming its parents'.
---@type table<integer, lye.sig.CycleMember>
local pending = {}
local pendingCount = 0
-- Reused so settling a component allocates no table and leaves no garbage behind.
---@type lye.sig.CycleMember[]
local componentScratch = {}
local componentScratchCount = 0

--- A read of a settled cycle member whose component is still being computed joins the reader to
--- that component: the reader depends on the member, and the member reaches a live frame that is
--- an ancestor of the reader. Its value must therefore settle on the component's fixed answer
--- instead of on a value derived from the member's placeholder.
---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
local function joinComponent(ws, entry)
	if stackTop == 0 then return end
	local rows = memoRows(ws)
	local slot = entry - 1
	local lowIndex = rows.lowIndex[slot]
	if lowIndex == 0 or lowIndex > stackTop then return end
	if stackGen[lowIndex] ~= rows.lowGen[slot] then return end
	if lowIndex < stackLow[stackTop] then stackLow[stackTop] = lowIndex end
	stackCycle[stackTop] = true
end

--- Settle a strongly connected component on answers that depend only on the component: every
--- member answers its kind's skeleton shape with `errorUnknown` in each value slot (or
--- `errorUnknown` itself), so no member's answer depends on which one the cycle was entered
--- first. The members are ordered by kind, path and item so the cycle hint lands on the same item
--- in every run.
---@param ws lye.sig.Workspace
---@param from integer
---@param to integer
local function settleComponent(ws, from, to)
	-- No query runs here, so a component cannot settle recursively and no frame is pushed.
	local count = to - from + 1
	assert(count > 0, "lye-signature: a cycle component has a root")
	for index = 1, count do
		local member = pending[from - 1 + index]
		assert(member ~= nil, "lye-signature: cycle component entries must be contiguous")
		componentScratch[index] = member
		pending[from - 1 + index] = nil
	end
	for index = count + 1, componentScratchCount do componentScratch[index] = nil end
	componentScratchCount = count
	pendingCount = from - 1
	table.sort(componentScratch, memberOrder)
	local errorId = ws.held[ws.errorUnknown]
	if errorId == nil then error("lye-signature: unknown error holder is missing") end
	local unknownKey = ws.store:canonicalKey(errorId)
	local rows = memoRows(ws)
	for index = 1, count do
		local member = componentScratch[index]
		if member == nil then error("lye-signature: cycle component entry is nil") end
		local entry = member.entry
		local slot = entry - 1
		local flags = rows.flags[slot]
		if flags >= PINNED then rows.flags[slot] = flags - PINNED end
		rows.state[slot] = 3
		local cut = CUT[member.kind]
		local value = cut and cut(ws, member.file, member.subKey) or 0
		if value ~= 0 then
			rows.value[slot] = query.hold(ws, value)
			rows.keys[entry] = ws.store:canonicalKey(value)
		else
			rows.value[slot] = ws.errorUnknown
			rows.keys[entry] = unknownKey
		end
		rows.verifiedAt[slot] = ws.revision
		rows.changedAt[slot] = ws.revision
		rows.lowIndex[slot] = 0
		rows.lowGen[slot] = 0
	end
end

---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param kind integer
---@param file integer
---@param subKey number
---@return nil
function query.addDependency(ws, entry, kind, file, subKey)
	addRowDependency(ws, entry, kind, file, subKey)
end

---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@param entry lye.sig.Entry
---@return integer
--- Install one computed answer. Every answer (a normal query and a component member) passes
--- through this function, so a value, its canonical key, the holder index and the verification
--- stamps cannot differ by the path that produced it.
---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@param kind integer
---@param value integer
---@return integer
local function installAnswer(ws, entry, kind, value)
	local rows = memoRows(ws)
	local slot = entry - 1
	if value == 0 then
		if rows.keys[entry] ~= 0 then rows.changedAt[slot] = ws.revision end
		rows.value[slot] = 0
		rows.keys[entry] = 0
		rows.state[slot] = 2
		rows.verifiedAt[slot] = ws.revision
		return 0
	end
	local key = ws.store:canonicalKey(value)
	local heldIndex = query.hold(ws, value)
	if rows.keys[entry] ~= key then rows.changedAt[slot] = ws.revision end
	rows.value[slot] = heldIndex
	rows.keys[entry] = key
	rows.state[slot] = 2
	rows.verifiedAt[slot] = ws.revision
	return value
end

-- A dynamic cycle is evaluated as one unit: its members are seeded from their declarations, then
-- recomputed in canonical order for a fixed number of Jacobi rounds, each round reading only the
-- previous round's answers. Nothing about the result depends on which member was asked first,
-- and the static graph is not consulted: it over-approximates, so a static component is neither
-- necessary (keys that never read each other must keep the dynamic answer) nor sufficient (a
-- static edge no compute takes must not turn a value into a placeholder).
local UNIT_ROUNDS = 4

-- Tests lower the limit to exercise the round-limit fallback. Unset in every real run; the
-- CHECK assertion below is only a corpus guard when no test set it.
local unitRoundLimit
-- The corpus tool turns this on: a unit that still moves at the default limit is a regression
-- there. The test suites use the fallback to exercise it and must not fail on inexact fixtures.
local strictConvergence = false

--- Lower the round limit for the next evaluations. Tests only: a run must converge at the
--- default limit, and the CHECK assertion records that.
---@param limit integer?
---@return nil
function query.setUnitRoundLimit(limit)
	unitRoundLimit = limit
end

-- A shape deeper than this is collapsed to `table`: a growing recursive table shape has no
-- finite row, and the widened join must be a deterministic function of the member set.
local SHAPE_DEPTH = 2

--- Widen nested table shapes beyond `SHAPE_DEPTH`, recursively.
---@param store lye.types.Store
---@param id integer
---@param depth integer
---@param seen table<integer, boolean>
---@return integer
local function widenShape(store, id, depth, seen)
	local typeKind = store:kindOf(id)
	if typeKind == types.KIND.object then
		if depth >= SHAPE_DEPTH or seen[id] then return store:tableType() end
		seen[id] = true
		local fields = {}
		for index = 1, store:fieldCount(id) do
			fields[store:fieldNameAt(id, index)] = widenShape(store, store:fieldTypeAt(id, index), depth + 1, seen)
		end
		seen[id] = nil
		local flags = store:hasFlag(id, types.FLAG.INFERRED) and types.FLAG.INFERRED or 0
		return store:object(fields, store:indexOf(id), flags)
	elseif typeKind == types.KIND.array then
		return store:array(widenShape(store, store:aOf(id), depth + 1, seen))
	elseif typeKind == types.KIND.union then
		local members, functions = {}, 0
		for index = 1, store:vecCount(1, id) do
			local member = store:vecAt(1, id, index)
			if store:kindOf(member) == types.KIND.fn then functions = functions + 1 end
			members[index] = widenShape(store, member, depth + 1, seen)
		end
		-- A ring of closures makes the union of their signatures grow without a bound. The
		-- callable part is what a reader asks about; collapse it rather than diverge.
		if functions == #members then return store:anyType() end
		return store:union(members, #members)
	end
	return id
end

--- The widened join of the last two rounds. `never` and `error` contribute nothing: the
--- fallback must not commit a cut, and a unit that is still moving has no finished answer.
---@param store lye.types.Store
---@param left integer
---@param right integer
---@return integer
local function widenedJoin(store, left, right)
	local members, count = {}, 0
	for _, value in ipairs({ left, right }) do
		if value ~= nil and value ~= 0 then
			local kind = store:kindOf(value)
			if kind ~= types.KIND.never and kind ~= types.KIND.error then
				members[count + 1] = value
				count = count + 1
			end
		end
	end
	local joined = count == 0 and store:neverType() or store:union(members, count)
	return widenShape(store, store:widenLiterals(joined), 0, {})
end

--- A function with no `return` statement hands back no value. Seeding it `unknown` would make
--- the signature reader believe it returns one unknown value, so the seed keeps the body's count.
---@param ws lye.sig.Workspace
---@param member lye.sig.CycleMember
---@return boolean
local function emptyReturns(ws, member)
	if member.kind ~= Q_RETURNS then return false end
	local record = ws.files[member.file]
	record = record and record.skeleton and record.skeleton.functions[member.subKey]
	return record ~= nil and columns.returnCount(record) == 0
end

--- Forget a row whose compute answered from a unit round's provisional value. The next reader
--- recomputes it from committed values; keeping it would let a round's seed outlive the unit.
---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@return nil
local function resetTentative(ws, entry)
	clearEntry(ws, entry, false)
end

--- Push a frame for a member the unit computes itself. Every nested read then sees the member as
--- the reader (its own static component, its own provisional flag), exactly as a normal compute
--- would. The unit installs the answer, so the frame is popped without Tarjan bookkeeping.
---@param ws lye.sig.Workspace
---@param member lye.sig.CycleMember
---@return nil
local function unitFrame(ws, member)
	stackTop = stackTop + 1
	frameSeq = frameSeq + 1
	stackKind[stackTop] = member.kind
	stackFile[stackTop] = member.file
	stackSub[stackTop] = member.subKey
	stackEntry[stackTop] = member.entry
	stackLow[stackTop] = stackTop
	stackCycle[stackTop] = false
	stackGen[stackTop] = frameSeq
	stackMark[stackTop] = pendingCount
	stackComp[stackTop] = 0
	stackEpoch[stackTop] = 0
	stackProv[stackTop] = false
	stackWs[stackTop] = ws
	local built = strata.current(ws)
	if built then
		if strata.isRuleKind(member.kind) then
			stackComp[stackTop] = strata.componentOf(built, member.kind, member.file, member.subKey)
		end
		stackEpoch[stackTop] = built.epoch
	end
end

--- Pop a unit member frame. Its provisional mark belongs to the unit's answer, so it is dropped
--- rather than propagated, and the frame never joins the Tarjan low-link chain.
---@return nil
local function unitUnframe()
	stackProv[stackTop] = false
	stackWs[stackTop] = nil
	stackTop = stackTop - 1
end

--- Evaluate one dynamic cycle as a unit and commit every member's answer.
---
--- Members with a complete declaration are pinned to it: their declaration is the answer in every
--- round and at commit, so they are never recomputed against a provisional value. Every other
--- member starts at `never` (bottom) and iterates. Returns are joined with the previous round,
--- so the ascent is inflationary; a signature or table field derives its value from the joined
--- returns each round. A unit still moving after the round limit commits the widened join of the
--- last two rounds, never a cut: the fallback is a deterministic function of the member set.
---@param ws lye.sig.Workspace
---@param members lye.sig.CycleMember[] sorted by `memberOrder`
---@param want lye.sig.Entry
---@return integer
local function evalUnit(ws, members, want)
	local rows = memoRows(ws)
	local store = ws.store
	local never = store:neverType()
	---@type table<lye.sig.Entry, integer>
	local prev, pinned = {}, {}
	for index = 1, #members do
		local member = members[index]
		local slot = member.entry - 1
		-- The row is the unit's now: a non-root member reached the root carrying the placeholder
		-- pin flag and a dead low-link.
		rows.flags[slot] = 0
		rows.lowIndex[slot] = 0
		rows.lowGen[slot] = 0
		local value
		if emptyReturns(ws, member) then
			value = 0
		else
			-- The declaration read is this member's own compute: charge its edges to this row,
			-- with this member as the reader, or a later edit to the declaration cannot
			-- invalidate the pinned answer.
			rows.depCount[slot] = 0
			local savedActive = active
			local savedKind, savedFile, savedSub = activeKind, activeFile, activeSub
			active = member.entry
			activeKind, activeFile, activeSub = member.kind, member.file, member.subKey
			unitFrame(ws, member)
			value = strata.declared(ws, member.kind, member.file, member.subKey)
			unitUnframe()
			active = savedActive
			activeKind, activeFile, activeSub = savedKind, savedFile, savedSub
			if value ~= 0 and value ~= ws.held[ws.errorUnknown] then
				pinned[member.entry] = value
			else
				-- The component is solved as a least fixed point: every member starts at bottom,
				-- so `return f(...)` contributes exactly f's current approximation and the answer
				-- is the same whichever member the cycle was entered through.
				value = never
			end
		end
		prev[member.entry] = value
	end
	local savedValues, savedTentative = ws.unitValues, ws.unitTentative
	ws.unitValues = prev
	-- A component is a chain of readers: each round moves a value one edge, so `n` members need up
	-- to `n` rounds to reach the fixed point. UNIT_ROUNDS is the floor for a small component, not
	-- the bound.
	local limit = unitRoundLimit or math.max(UNIT_ROUNDS, #members * 2 + 2)
	for round = 1, limit do
		---@type table<lye.sig.Entry, integer>
		local cur = {}
		---@type table<lye.sig.Entry, boolean>
		local tentative = {}
		ws.unitTentative = tentative
		ws.unitValues = prev
		-- Mirror the round's inputs into the rows before computing anything, so a direct row
		-- reader (`entryValue`) sees the same provisional answer `get` returns, never a value an
		-- earlier member produced in this round. The canonical key stays untouched: `installAnswer`
		-- compares it at commit to decide whether dependents must revalidate.
		for index = 1, #members do
			local member = members[index]
			local entry = member.entry
			local slot = entry - 1
			local value = prev[entry]
			if value == nil then error("lye-signature: cycle member has no previous value") end
			rows.state[slot] = 1
			if pinned[entry] == nil then rows.depCount[slot] = 0 end
			rows.diag[entry] = nil
			local heldIndex = rows.value[slot]
			if heldIndex == 0 or ws.held[heldIndex] ~= value then
				rows.value[slot] = value ~= 0 and query.hold(ws, value) or 0
			end
		end
		for index = 1, #members do
			local member = members[index]
			local entry = member.entry
			local value = prev[entry]
			if value == nil then error("lye-signature: cycle member has no previous value") end
			local compute = COMPUTE[member.kind]
			if compute ~= nil and pinned[entry] == nil then
				local savedActive = active
				local savedKind, savedFile, savedSub = activeKind, activeFile, activeSub
				active = entry
				activeKind, activeFile, activeSub = member.kind, member.file, member.subKey
				unitFrame(ws, member)
				-- A member's round is a computation of its own: the soft-evaluation work and
				-- nesting budgets it opens must not accumulate from earlier members or rounds.
				local savedWork = ws.softWork
				ws.softWork = nil
				local savedBase = softNest.base or 0
				softNest.base = softNest.depth
				local result = compute(ws, member.file, member.subKey)
				softNest.base = savedBase
				ws.softWork = savedWork
				unitUnframe()
				active = savedActive
				activeKind, activeFile, activeSub = savedKind, savedFile, savedSub
				if result ~= nil and result ~= 0 then
					local previous = value
					value = result
					-- A return can rotate around its ring (`unknown` -> `nil` -> `unknown`):
					-- joining the previous round makes the ascent inflationary, and the signature
					-- and table-field members derive their answer from the joined returns.
					local joinable = member.kind == Q_RETURNS
						or (member.kind == query.Q_LOCAL and store:kindOf(previous) == types.KIND.fn
							and store:kindOf(value) == types.KIND.fn)
					if joinable and store:kindOf(previous) ~= types.KIND.never then
						value = store:union({ previous, value }, 2)
					end
					-- Widen only a member that is still moving: a stable literal is the literal
					-- the last round produced, not a supertype of it. Table shapes grow without a
					-- bound the same way, so the widening caps their depth too.
					if round >= 3 and store:canonicalKey(value) ~= store:canonicalKey(previous) then
						value = widenShape(store, store:widenLiterals(value), 0, {})
					end
				end
			end
			cur[entry] = value
		end
		local changed = false
		for index = 1, #members do
			local entry = members[index].entry
			local previous = prev[entry]
			local current = cur[entry]
			if previous == nil or current == nil then error("lye-signature: cycle member has no round value") end
			if store:canonicalKey(previous) ~= store:canonicalKey(current) then changed = true; break end
		end
		-- A row computed from this round's provisional answers is not an answer: drop it before
		-- the next round, and at commit so it rebuilds from the committed members.
		for entry in pairs(tentative) do resetTentative(ws, entry) end
		ws.unitTentative = nil
		if not changed then
			prev = cur
			break
		end
		if round == limit then
			-- A unit that still moves has no fixed point in the widened lattice it was given.
			-- Commit the widened join of the last two rounds: it is the same for every entry key
			-- because the member set and the equations are, and it is never a cut. A test run
			-- (CHECK) treats reaching here at the default limit as a corpus regression.
			if strictConvergence and unitRoundLimit == nil then
				local firstMember = members[1]
				local firstRecord = firstMember ~= nil and ws.files[firstMember.file] or nil
				error(string.format("signature unit did not converge: %d members, %s",
					#members, tostring(firstRecord and firstRecord.path)))
			end
			for index = 1, #members do
				local entry = members[index].entry
				local previous = prev[entry]
				local current = cur[entry]
				if previous == nil or current == nil then error("lye-signature: cycle member has no round value") end
				cur[entry] = widenedJoin(store, previous, current)
			end
		end
		prev = cur
	end
	ws.unitValues, ws.unitTentative = savedValues, savedTentative
	for index = 1, #members do
		local member = members[index]
		local slot = member.entry - 1
		rows.lowIndex[slot] = 0
		rows.lowGen[slot] = 0
		local value = prev[member.entry]
		if value == nil then error("lye-signature: cycle member has no value") end
		installAnswer(ws, member.entry, member.kind, value)
	end
	local held = rows.value[want - 1]
	return held ~= 0 and ws.held[held] or 0
end

--- True while a cycle unit's rounds are running. An answer computed now may depend on a
--- provisional value, so a side memo (return rows, extra class fields) must not keep it.
---@param ws lye.sig.Workspace
---@return boolean
function query.provisional(ws)
	return ws.unitValues ~= nil
end

--- Add a static component's members to a dynamic cycle's member set. Kept outside the query
--- machinery so recording a query does not see a closure in the hot path.
---@param ws lye.sig.Workspace
---@param built lye.sig.StrataBuild
---@param have table<number, boolean>
---@param components table<integer, boolean>
---@param members lye.sig.CycleMember[]
---@param comp integer?
---@return nil
local function addComponentMembers(ws, built, have, components, members, comp)
	if comp == nil or comp == 0 or components[comp] then return end
	components[comp] = true
	for _, member in ipairs(strata.members(ws, comp)) do
		if not have[member.entry] then
			have[member.entry] = true
			members[#members + 1] = {
				entry = member.entry, kind = member.kind, file = member.file,
				subKey = member.sub, path = member.path,
			}
		end
	end
end

---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@param entry lye.sig.Entry
---@return integer
local function getInternal(ws, kind, file, subKey, entry)
	-- A packed placeholder carries an empty skeleton. Computing one of its keys would answer
	-- from no declarations and, worse, let that empty shape join a cycle. Decode the real
	-- skeleton first: a packed file is a cache miss until then, never an empty file.
	local pendingRecord = ws.files[file]
	if pendingRecord ~= nil and pendingRecord.pendingPacked ~= nil then
		signatureState.get("persist").materialize(ws, file)
	end
	if cacheInstaller ~= nil then
		local record = ws.files[file]
		if record ~= nil and record.cachePayload ~= nil then cacheInstaller(ws, record) end
	end
	local rows = memoRows(ws)
	local slot = entry - 1
	if active then query.addDependency(ws, active, kind, file, subKey) end
	if ws.unitValues ~= nil then
		-- A member of the unit being evaluated: whatever this pass computes is the unit's answer,
		-- not this reader's. A frame that answers this way carries provisional data, and its
		-- consumers must not memoize it.
		local provisional = ws.unitValues[entry]
		if provisional ~= nil then
			if stackTop > 0 then stackProv[stackTop] = true end
			return provisional
		end
		if ws.unitTentative ~= nil and ws.unitTentative[entry] and stackTop > 0 then
			stackProv[stackTop] = true
		end
	end
	if active and not query.declaring and strata.isRuleKind(kind) then
		-- A read inside the reader's own static component must not observe the target's inferred
		-- value: that value is a function of the component, which includes the reader. Answer the
		-- target's declaration only when it is complete, otherwise `unknown`. The answer is then
		-- independent of the entry point and of memo state; components whose class is still off
		-- keep the dynamic cycle memo unchanged.
		local built = strata.current(ws)
		local top = stackTop
		if built and stackEpoch[top] == built.epoch then
			local reader = stackComp[top] or 0
			-- A function's signature and returns are not cut here: their component is solved
			-- dynamically as a unit from bottom (`evalUnit`), which is order-independent too.
			if reader ~= 0 and strata.enabled(built, reader) and kind ~= Q_RETURNS and kind ~= Q_SIG
				and strata.componentOf(built, kind, file, subKey) == reader then
				return strata.declared(ws, kind, file, subKey)
			end
		end
	end
	local flags = rows.flags[slot]
	if flags % 2 == 1 then
		-- A member of the component currently being settled: its answer is the component's, not
		-- whatever this pass computed. A reader joins the component so its own answer is settled
		-- the same way, whichever member the cycle was entered through.
		joinComponent(ws, entry)
		return ws.held[ws.errorUnknown] or 0
	end
	local state = rows.state[slot]
	if state == 1 then
		markCycle(ws, kind, file, subKey)
		-- Every member of the strongly connected component settles on the same value. Returning
		-- `error` here let each member record whichever sibling happened to be computed first;
		-- `unknown` is the fixed answer and does not depend on the cycle's entry point.
		return ws.store:unknownType()
	end
	if (state == 2 or state == 3) and rows.verifiedAt[slot] == ws.revision then
		if state == 3 then joinComponent(ws, entry) end
		local held = rows.value[slot]
		return held ~= 0 and ws.held[held] or 0
	end
	if state == 2 and flags < VALIDATING then
		validationDepth = validationDepth + 1
		if validationDepth > MAX_DEPTH then
			validationDepth = validationDepth - 1
			return ws.held[ws.errorCapped] or 0
		end
		rows.flags[slot] = flags + VALIDATING
		local stale = false
		local depCount = rows.depCount[slot]
		for index = 0, depCount - 1 do
			local at = rows.depStart[slot] + index
			local depKind = rows.depKind[at]
			local depFile = rows.depFile[at]
			local depSub = rows.depSub[at]
			local dep = query.entry(ws, depKind, depFile, depSub)
			local depSlot = dep - 1
			if isInput(depKind) then
				if rows.changedAt[depSlot] > rows.verifiedAt[slot] then stale = true; break end
			else
				local value = getInternal(ws, depKind, depFile, depSub, dep)
				local changed = rows.changedAt[depSlot]
				if value == ws.held[ws.errorCapped] then changed = ws.revision end
				if changed > rows.verifiedAt[slot] then stale = true; break end
			end
		end
		local now = rows.flags[slot]
		if now >= VALIDATING then rows.flags[slot] = now - VALIDATING end
		validationDepth = validationDepth - 1
		if not stale then
			rows.verifiedAt[slot] = ws.revision
			local held = rows.value[slot]
			return held ~= 0 and ws.held[held] or 0
		end
	end

	if rows.state[slot] == 2 and rows.flags[slot] >= VALIDATING then
		-- A validation re-entered through its own dependency chain must not answer the value it
		-- is in the middle of validating: that value belongs to the old iteration and stamping it
		-- verified would hide the change from the outer pass. Unverified, it computes instead.
		rows.flags[slot] = rows.flags[slot] - VALIDATING
	end
	if stackTop >= MAX_DEPTH then
		return ws.held[ws.errorCapped] or 0
	end

	-- A recompute is a fresh answer: findings from the previous iteration, including one that
	-- settled as part of a cycle, must not survive into it.
	rows.diag[entry] = nil

	local savedActive = active
	local savedKind, savedFile, savedSub = activeKind, activeFile, activeSub
	stackTop = stackTop + 1
	frameSeq = frameSeq + 1
	stackKind[stackTop] = kind
	stackFile[stackTop] = file
	stackSub[stackTop] = subKey
	stackEntry[stackTop] = entry
	stackLow[stackTop] = stackTop
	stackCycle[stackTop] = false
	stackGen[stackTop] = frameSeq
	stackMark[stackTop] = pendingCount
	stackComp[stackTop] = 0
	stackEpoch[stackTop] = 0
	stackProv[stackTop] = false
	stackWs[stackTop] = ws
	local built = strata.current(ws)
	if built then
		if strata.isRuleKind(kind) then
			stackComp[stackTop] = strata.componentOf(built, kind, file, subKey)
		end
		stackEpoch[stackTop] = built.epoch
	end
	rows.state[slot] = 1
	rows.depCount[slot] = 0
	rows.lowIndex[slot] = 0
	rows.lowGen[slot] = 0
	rows.flags[slot] = 0
	active = entry
	activeKind, activeFile, activeSub = kind, file, subKey
	local compute = COMPUTE[kind]
	-- The soft-evaluation work budget and nesting limit belong to this computation alone.
	-- Sharing the caller's counters made a memoized answer (`errorCapped`, or `any` past the
	-- nesting limit) depend on how much the query that happened to compute it first had already
	-- spent, i.e. on query order.
	local savedWork = ws.softWork
	ws.softWork = nil
	-- The nesting budget belongs to this computation, like the work budget above. Inheriting the
	-- caller's budget made an answer memoized at depth 8 already open (`any` past the nesting
	-- limit) depend on which query happened to compute it first. A query answers as if it were
	-- the outermost evaluation; its dependencies' answers are memoized, not its caller's stack.
	local savedBase = softNest.base
	softNest.base = softNest.depth
	-- A key whose static component is enabled answers its declaration only, whichever query
	-- reaches it first. Computing it fully outside a cycle and declaration-only inside one made
	-- the answer depend on the entry point.
	local value = compute and compute(ws, file, subKey) or ws.held[ws.errorUnknown] or 0
	softNest.base = savedBase
	ws.softWork = savedWork
	-- Tarjan, on the frame stack itself: a frame that reaches an ancestor is on a cycle with it,
	-- so its low-link rises to the caller and the caller joins the component too. A component is
	-- settled when its root finishes; the answer of every member is then a function of the
	-- component alone.
	local frame = stackTop
	local low = stackLow[frame]
	local member = stackCycle[frame] or low < frame
	local root = low == frame and stackCycle[frame]
	if frame > 1 then
		if low < stackLow[frame - 1] then stackLow[frame - 1] = low end
		if low < frame then stackCycle[frame - 1] = true end
	end
	stackTop = stackTop - 1
	-- A frame that answered from a unit's provisional value is not an answer: record it for the
	-- round's discard, and mark its caller too, whose compute consumed this frame's result.
	if stackProv[frame] then
		if ws.unitTentative ~= nil and (ws.unitValues == nil or ws.unitValues[entry] == nil) then
			ws.unitTentative[entry] = true
		end
		if frame > 1 then stackProv[frame - 1] = true end
	end
	stackProv[frame] = false
	stackWs[frame] = nil
	active = savedActive
	activeKind, activeFile, activeSub = savedKind, savedFile, savedSub

	if root then
		pendingCount = pendingCount + 1
		pendingWs[pendingCount] = ws
		pending[pendingCount] = {
			entry = entry, kind = kind, file = file,
			path = ws.files[file] and ws.files[file].path or ("class:" .. tostring(subKey)), subKey = subKey,
		}
		local mark = stackMark[frame]
		if mark == nil then error("lye-signature: cycle component mark is missing") end
		assert(mark <= pendingCount, "lye-signature: a cycle component's mark outlived its members")
		-- A member is unavailable only when its skeleton cannot be had. Soft inference reads the
		-- skeleton and the facts captured at registration, so a file whose text was dropped (a
		-- dependency, or a packed file loaded from the cache) evaluates exactly like an owned one.
		local unavailable = false
		local packedMember = false
		for index = mark + 1, pendingCount do
			local held = pending[index]
			if held == nil then
				unavailable = true
				break
			end
			local record = ws.files[held.file]
			if record ~= nil and record.pendingPacked ~= nil then
				signatureState.get("persist").materialize(ws, held.file)
				record = ws.files[held.file]
			end
			if record == nil or record.removed then
				unavailable = true
				break
			end
			if record.pendingPacked ~= nil or record.packedPlaceholder then
				-- A placeholder is decoded on the first read of any of its keys (getInternal above),
				-- so a member must not be one. Reaching this means the decode left an empty
				-- skeleton in the cycle; the cut would poison every reader, so a check run fails.
				packedMember = true
				unavailable = true
				break
			end
		end
		if CHECK and packedMember then
			error(string.format("signature unit: a packed placeholder entered a cycle: %s",
				tostring(ws.files[file] and ws.files[file].path)))
		end
		if unavailable then
			settleComponent(ws, mark + 1, pendingCount)
			local cut = rows.value[slot]
			return cut ~= 0 and ws.held[cut] or 0
		end
		-- The keys on the pending stack are a first guess at the component. They are widened to
		-- the static component below: which keys the dynamic path reached depends on the
		-- provisional values and on the memo, so they cannot define the answer.
		---@type lye.sig.CycleMember[]
		local members = {}
		---@type table<integer, boolean>
		local seenMember = {}
		for index = mark + 1, pendingCount do
			local heldMember = pending[index]
			if heldMember ~= nil then
				pending[index] = nil
				if not seenMember[heldMember.entry] then
					seenMember[heldMember.entry] = true
					members[#members + 1] = heldMember
				end
			end
		end
		pendingCount = mark
		-- A dynamic cycle is only the keys that read each other through the calls this
		-- evaluation happened to take. Which calls are taken depends on provisional values and
		-- on which keys were already memoized, so the equations and their answer would depend
		-- on the entry key. Solve the static component instead: its member set comes from the
		-- skeletons, so every entry starts from the same bottom and reaches the same answer.
		-- Seed from the root's own component too: the root can be a non-member reader of one.
		local built = strata.current(ws)
		if built ~= nil then
			---@type table<number, boolean>
			local have = {}
			---@type table<integer, boolean>
			local components = {}
			for index = 1, #members do have[members[index].entry] = true end
			if strata.isRuleKind(kind) then
				addComponentMembers(ws, built, have, components, members,
					strata.componentOf(built, kind, file, subKey))
			end
			for index = 1, #members do
				local member = members[index]
				if strata.isRuleKind(member.kind) then
					addComponentMembers(ws, built, have, components, members,
						strata.componentOf(built, member.kind, member.file, member.subKey))
				end
			end
		end
		-- A static member the dynamic path never read can still be a packed placeholder.
		for index = 1, #members do
			local member = members[index]
			local record = ws.files[member.file]
			if record ~= nil and record.pendingPacked ~= nil then
				signatureState.get("persist").materialize(ws, member.file)
			end
		end
		table.sort(members, memberOrder)
		if CHECK then
			-- Every rule-kind member must be a node of the static graph: a dynamic read of a key
			-- the graph does not model means the skeleton-derived graph is incomplete.
			local current = strata.current(ws)
			for index = 1, #members do
				local member = members[index]
				local record = ws.files[member.file]
				assert(record ~= nil and not record.removed and record.pendingPacked == nil
					and not record.packedPlaceholder,
					string.format("signature unit: a member file is unavailable at %s",
						tostring(record and record.path or member.file)))
				if strata.isRuleKind(member.kind) then
					assert(current and strata.componentOf(current, member.kind, member.file, member.subKey) ~= 0,
						string.format("signature unit: dynamic cycle member kind %d sub %s is not a static node at %s",
							member.kind, tostring(member.subKey),
							record.path or tostring(member.file)))
				end
			end
		end
		return evalUnit(ws, members, entry)
	end
	if member then
		-- A non-root member answers the component's fixed value until the root settles, which
		-- recomputes it. Its low-link is kept so a later reader can join the same component.
		rows.state[slot] = 3
		rows.value[slot] = 0
		rows.keys[entry] = 0
		rows.verifiedAt[slot] = 0
		rows.changedAt[slot] = ws.revision
		rows.flags[slot] = PINNED
		rows.lowIndex[slot] = low
		rows.lowGen[slot] = stackGen[low]
		pendingCount = pendingCount + 1
		pending[pendingCount] = {
			entry = entry, kind = kind, file = file,
			path = ws.files[file] and ws.files[file].path or ("class:" .. tostring(subKey)), subKey = subKey,
		}
		return ws.held[ws.errorUnknown] or 0
	end
	if value == 0 then
		if rows.keys[entry] ~= 0 then rows.changedAt[slot] = ws.revision end
		rows.value[slot] = 0
		rows.keys[entry] = 0
		rows.state[slot] = 2
		rows.verifiedAt[slot] = ws.revision
		return 0
	end
	local key = ws.store:canonicalKey(value)
	local heldIndex = query.hold(ws, value)
	if rows.keys[entry] ~= key then rows.changedAt[slot] = ws.revision end
	rows.value[slot] = heldIndex
	rows.keys[entry] = key
	rows.state[slot] = 2
	rows.verifiedAt[slot] = ws.revision
	return value
end

--- Drop the frame bookkeeping an aborted query tree left behind, so a later query starts clean.
---@param ws lye.sig.Workspace
---@return nil
local function resetFrames(ws)
	active, activeKind, activeFile, activeSub = nil, 0, 0, 0
	local rows = memoRows(ws)
	for index = 1, pendingCount do
		local member = pending[index]
		if member then
			local slot = member.entry - 1
			if rows.flags[slot] >= PINNED then rows.flags[slot] = rows.flags[slot] - PINNED end
		end
		pending[index] = nil
	end
	pendingCount = 0
	stackTop = 0
	-- The aborted computation's evaluation unwinds by raising; its depth never unwinds. Start the
	-- next evaluation from a clean nesting budget, or every later answer pays for this one.
	softNest.depth = 0
	softNest.base = 0
	-- An aborted unit must not leave its round's values readable: every later query would answer
	-- from them.
	ws.unitValues = nil
	ws.unitTentative = nil
end

--- Run `fn(...)` with the query frame stack protected. A `pcall` inside a query computation
--- swallows the error but not the frames the aborted computation pushed; the next workspace then
--- stamps or reads foreign entries. This restores the frame stack, pending marks, the soft-nesting
--- budget and the active item on error, returning the ok flag and the computation's first
--- result.
---@generic R
---@param fn fun(...): R
---@param ... unknown
---@return boolean ok
---@return R result
function query.protect(fn, ...)
	local savedTop, savedPending = stackTop, pendingCount
	local savedDepth, savedBase = softNest.depth, softNest.base
	local savedActive, savedKind, savedFile, savedSub = active, activeKind, activeFile, activeSub
	local ok, result = pcall(fn, ...)
	if ok then return true, result end
	local err = result
	-- Clear the rows the aborted frames left computing, in the workspace that owns each frame.
	-- A frame from another workspace must be cleared through that workspace's rows.
	for frame = stackTop, savedTop + 1, -1 do
		local ws = stackWs[frame]
		local entry = stackEntry[frame]
		if ws ~= nil and entry ~= nil then
			local rows = memoRows(ws)
			local slot = entry - 1
			if rows.state[slot] == 1 then rows.state[slot] = 0 end
			if rows.flags[slot] >= PINNED then rows.flags[slot] = rows.flags[slot] - PINNED end
		end
		stackProv[frame] = false
		stackWs[frame] = nil
	end
	for index = savedPending + 1, pendingCount do
		local member = pending[index]
		local ws = pendingWs[index]
		if member ~= nil and ws ~= nil then
			local rows = memoRows(ws)
			local slot = member.entry - 1
			if rows.flags[slot] >= PINNED then rows.flags[slot] = rows.flags[slot] - PINNED end
		end
		pending[index] = nil
		pendingWs[index] = nil
	end
	stackTop = savedTop
	pendingCount = savedPending
	softNest.depth, softNest.base = savedDepth, savedBase
	active, activeKind, activeFile, activeSub = savedActive, savedKind, savedFile, savedSub
	return false, err
end

--- The live frame count, for tests and boundaries.
---@return integer
function query.frameDepth()
	return stackTop
end

local boundaryWarned = false

--- A workspace boundary must see no live query frames. A leak here means an aborted computation
--- left frames behind; resetting is recoverable, reading them from the next workspace is not.
---@param tag string
---@return nil
function query.checkCleanBoundary(tag)
	if stackTop == 0 then
		active, activeKind, activeFile, activeSub = nil, 0, 0, 0
		return
	end
	if not boundaryWarned then
		boundaryWarned = true
		io.stderr:write(string.format(
			"lye: query frame stack leaked %d frame(s) at %s; resetting\n", stackTop, tostring(tag)))
	end
	local ws = stackWs[stackTop]
	if ws ~= nil then
		resetFrames(ws)
	else
		for index = 1, pendingCount do pending[index] = nil; pendingWs[index] = nil end
		pendingCount = 0
		stackTop = 0
		softNest.depth, softNest.base = 0, 0
	end
	active, activeKind, activeFile, activeSub = nil, 0, 0, 0
end

--- Whether a nested query or a retained-body recording pass needs every dependency recorded.
---@param ws lye.sig.Workspace
---@return boolean
function query.hasContext(ws)
	return active ~= nil or ws.recorded ~= nil
end

---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@return integer? entry
---@return integer? generation
local function findVerified(ws, kind, file, subKey)
	local rows = ws.memoRows
	if rows == nil then return nil end
	local capacity = rows.hashCapacity
	if capacity == 0 then return nil end
	local mask = capacity - 1
	local entries, kinds, files, subs = rows.mapEntry, rows.mapKind, rows.mapFile, rows.mapSub
	local slot = BAND(memoHash(kind, file, subKey), mask)
	for _ = 1, capacity do
		local entry = entries[slot]
		if entry == 0 then return nil end
		if entry ~= HASH_TOMBSTONE and kinds[slot] == kind and files[slot] == file
			and subs[slot] == subKey then
			local index = entry - 1
			if rows.state[index] == 2 and rows.verifiedAt[index] == ws.revision then
				return entry, rows.generation
			end
			return nil
		end
		slot = BAND(slot + 1, mask)
	end
	return nil
end

--- Whether a cached entry row is still the verified row of its query at this revision.
---@param ws lye.sig.Workspace
---@param entry integer
---@param generation integer
---@return boolean
function query.entryVerified(ws, entry, generation)
	local rows = ws.memoRows
	if rows == nil or rows.generation ~= generation then return false end
	local slot = entry - 1
	if slot < 0 or entry > rows.count then return false end
	return rows.state[slot] == 2 and rows.verifiedAt[slot] == ws.revision
end

--- The memo entry a query key has when already verified at this workspace revision.
---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@return integer? entry
---@return integer? generation
function query.verifiedEntry(ws, kind, file, subKey)
	return findVerified(ws, kind, file, subKey)
end

---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@return integer
function query.get(ws, kind, file, subKey)
	if CHECK and kind == query.Q_MODULE and subKey ~= 0 then
		-- A module key is a name id. A query key outlives the request store that asked for it, so
		-- it must name a global text: a local id is meaningless to every other workspace, and a
		-- text missing from the global table reads back as nil.
		assert(subKey < LOCAL_NAME_BASE,
			"signature query key: module name id " .. subKey .. " is local, not global")
		assert(names.nameText(subKey) ~= nil,
			"signature query key: module name id " .. subKey .. " is not interned globally")
	end
	local entry = query.entry(ws, kind, file, subKey)
	local top = stackTop
	if isInput(kind) then
		if active then query.addDependency(ws, active, kind, file, subKey) end
		-- A body check reads an input directly only through a path no kernel memoized; its changed
		-- revision is what a later retention pass compares, or a retained body never revalidates
		-- when the declaration, type-name or resolution index it read moves.
		local seen = ws.recordSeen
		local list = ws.recorded
		if top == 0 and seen ~= nil and list ~= nil and not seen[entry] then
			seen[entry] = true
			list[#list + 1] = { kind = kind, file = file, subKey = subKey,
				key = memoRows(ws).changedAt[entry - 1] }
		end
		return 0
	end
	-- An already-verified memo answer does not need the pcall/getInternal prologue. Active
	-- readers still record the one dependency; a top-level retained-body read falls through so
	-- its recorded entry is captured beside any deferred-import recomputation.
	if ws.unitValues == nil and (top > 0 or (ws.recorded == nil and ws.deferredImports == nil)) then
		local record = ws.files[file]
		if record == nil or (record.pendingPacked == nil and record.cachePayload == nil) then
			local rows = memoRows(ws)
			local slot = entry - 1
			if rows.state[slot] == 2 and rows.flags[slot] % 2 == 0
				and rows.verifiedAt[slot] == ws.revision
				and not (active ~= nil and strata.isRuleKind(kind)) then
				if active ~= nil then query.addDependency(ws, active, kind, file, subKey) end
				local held = rows.value[slot]
				return held ~= 0 and ws.held[held] or 0
			end
		end
	end
	local value
	if top == 0 then
		-- A compute that raises must leave no frame, pending member or settle flag behind: the
		-- stack is only unwound here, at the entry point of a query tree.
		local ok, result = pcall(getInternal, ws, kind, file, subKey, entry)
		if not ok then
			resetFrames(ws)
			error(result, 0)
		end
		value = result
	else
		value = getInternal(ws, kind, file, subKey, entry)
	end
	if top == 0 and ws.deferredImports then
		-- A file loaded inside this query tree changed the import-write index. Deferring the
		-- stamp until every frame was settled keeps the in-flight computation's answer stable;
		-- recompute the answer once against the now-complete index instead of reporting a value
		-- computed before the provider writers were visible.
		ws.deferredImports = nil
		query.setInput(ws, query.I_IMPORT, 0, 0, ws.revision + 1)
		local depth = ws.deferredRecomputeDepth or 0
		if depth < 4 then
			ws.deferredRecomputeDepth = depth + 1
			value = query.get(ws, kind, file, subKey)
			ws.deferredRecomputeDepth = depth
		end
	end
	local seen = ws.recordSeen
	local list = ws.recorded
	if top == 0 and seen ~= nil and list ~= nil and not seen[entry] then
		seen[entry] = true
		-- A class binding answers the class's definition, and an edit that removes a field keeps
		-- its nominal type id: the key stands still while the answer changes. Record the revision
		-- it last changed at beside the key, so a retained check rechecks on either.
		local rows = memoRows(ws)
		list[#list + 1] = { kind = kind, file = file, subKey = subKey, key = rows.keys[entry],
			version = kind == query.Q_CLASSFIELDS and rows.changedAt[entry - 1] or nil }
	end
	return value
end

--- Start recording the query results a body check reads. Every top-level read is recorded, in
--- any file: a retained body answers what a cold check of the same text answers only if every
--- cross-file module, export, class and local read it made is invalidated when its key moves.
---@param ws lye.sig.Workspace
---@return nil
function query.beginRecord(ws)
	ws.recorded = {}
	ws.recordSeen = {}
end

--- Stop recording and return the entries read, already unique per memo entry.
---@param ws lye.sig.Workspace
---@return {kind: integer, file: integer, subKey: number, key: string|number}[]
function query.endRecord(ws)
	local list = ws.recorded or {}
	ws.recorded = nil
	ws.recordSeen = nil
	return list
end

--- Drop a file's memo entries and inputs; a later query recomputes or reports unresolved.
---@param ws lye.sig.Workspace
---@param file integer
---@return nil
function query.dropFile(ws, file)
	ws.fieldMemo = nil
	local rows = ws.memoRows
	if rows ~= nil then
		local stale = {}
		local capacity = rows.hashCapacity
		local entries, kinds, files, subs = rows.mapEntry, rows.mapKind, rows.mapFile, rows.mapSub
		for slot = 0, capacity - 1 do
			local entry = entries[slot]
			if entry ~= 0 and entry ~= HASH_TOMBSTONE then
				local kind = kinds[slot]
				if PER_FILE[kind] and files[slot] == file then
					stale[#stale + 1] = { kind = kind, file = file, subKey = subs[slot], entry = entry }
				end
			end
		end
		for index = 1, #stale do
			local held = stale[index]
			freeRow(ws, held.entry)
			mapRemove(rows, held.kind, held.file, held.subKey)
		end
	end
	ws.diagnostics[file] = nil
	if ws.lintTextCache ~= nil then ws.lintTextCache[file] = nil end
end

---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@return lye.sig.Entry?
function query.find(ws, kind, file, subKey)
	return memoFind(ws, kind, file, subKey)
end

---@param left lye.sig.Diagnostic
---@param right lye.sig.Diagnostic
---@return boolean
local function diagnosticOrder(left, right)
	if left.start ~= right.start then return left.start < right.start end
	local leftCode = left.code or ""
	local rightCode = right.code or ""
	if leftCode ~= rightCode then return leftCode < rightCode end
	local leftMessage = left.message or ""
	local rightMessage = right.message or ""
	if leftMessage ~= rightMessage then return leftMessage < rightMessage end
	return (left.stop or 0) < (right.stop or 0)
end

--- The declaration a name spells in one skeleton.
---@param skeleton lye.skeleton.Skeleton
---@param name string
---@return integer start
---@return integer stop
local function duplicateSpan(skeleton, name)
	for index = 1, #skeleton.classes do
		local class = skeleton.classes[index]
		if class.name == name then return class.start or 0, class.start or 0 end
	end
	for index = 1, #(skeleton.aliases or {}) do
		local alias = skeleton.aliases[index]
		if alias.name == name then return alias.start or 0, alias.stop or alias.start or 0 end
	end
	return 0, 0
end

--- Duplicate declarations of the names this file declares, read from the eager name index.
--- The first path is the winner; every later path for the same name is a duplicate of it. This
--- is a pure function of the index and this file's skeleton: reporting it here, rather than from
--- whichever class lookup happened to run first, is what makes a warm analysis publish the same
--- duplicate rows as a cold one. No other file is read or materialized.
---@param ws lye.sig.Workspace
---@param file integer
---@param out lye.sig.Diagnostic[]
---@return nil
local function duplicateDiagnostics(ws, file, out)
	signatureState.get("init").ensureTypeNames(ws)
	local record = ws.files[file]
	local index = ws.typeNameIndex
	if not record or record.removed or index == nil or record.skeleton == nil then return end
	local own = record.path
	-- Copies under a package's `target/` tree are build artifacts of one source module, not
	-- separate declarations. Dependency declarations are also not owned workspace duplicates,
	-- and symlink aliases of one real file are one declaration. Ignoring them makes duplicate
	-- reporting agree with v2 (which reports none on lde) without turning a path spelling into
	-- declaration identity.
	local ownClass = resolve.classify(ws.config, own)
	if ownClass.kind == "copy" or record.tier ~= "owned" then return end
	own = resolve.canonical(own, ws.config)
	local skeleton = record.skeleton
	---@type table<string, boolean>
	local checked = {}
	---@param name string
	local function checkName(name)
		if name == nil or checked[name] then return end
		checked[name] = true
		local paths = index[name]
		if paths == nil or #paths < 2 then return end
		local sources, count, seen = {}, 0, {}
		for pathIndex = 1, #paths do
			local path = resolve.canonical(paths[pathIndex], ws.config)
			local source = resolve.sourceOfCopy(ws.config, path)
			if source ~= nil then path = source end
			local classified = resolve.classify(ws.config, path)
			local fileIndex = ws.fileByPath[path]
			local held = fileIndex and ws.files[fileIndex] or nil
			local owned = held ~= nil and held.tier == "owned"
				or (held == nil and classified.kind == "source" and classified.tier == "owned")
			if owned and not seen[path] then
				seen[path] = true
				count = count + 1
				sources[count] = path
			end
		end
		if count > 1 then
			local position
			for pathIndex = 1, count do
				if sources[pathIndex] == own then position = pathIndex; break end
			end
			if position ~= nil and position > 1 then
				local start, stop = duplicateSpan(skeleton, name)
				if start ~= 0 then
					local first = sources[1] or own
					out[#out + 1] = {
						code = "duplicate-type", start = start, stop = stop,
						message = "duplicate type `" .. name .. "`",
						notes = { { kind = "note",
							text = "first declared in `" .. first .. "`" } },
					}
				end
			end
		end
	end
	for classIndex = 1, #skeleton.classes do checkName(skeleton.classes[classIndex].name) end
	for aliasIndex = 1, #(skeleton.aliases or {}) do checkName(skeleton.aliases[aliasIndex].name) end
end

---@param ws lye.sig.Workspace
---@param file integer
---@param kind integer
---@param subKey number
---@return lye.sig.Entry?
local function freshEntry(ws, file, kind, subKey)
	local entry = query.find(ws, kind, file, subKey)
	local list = entry and query.entryDiagnostics(ws, entry)
	local record = ws.files[file]
	if list ~= nil and record ~= nil and list.textHash ~= record.contentHash then
		if entry ~= nil then query.resetEntry(ws, entry) end
		if kind ~= query.Q_FILE_DIAGS then query.get(ws, kind, file, subKey) end
		entry = query.find(ws, kind, file, subKey)
	end
	return entry
end

--- Drop one code's findings from the file-level row, keeping every other code's. A cdef finding
--- depends on other files' declarations, not only on this text, so a re-parse must be able to
--- retire it while the text is unchanged.
---@param ws lye.sig.Workspace
---@param file integer
---@param code string
---@return nil
function query.clearFileCode(ws, file, code)
	local entry = query.entry(ws, query.Q_FILE_DIAGS, file, 0)
	local list = memoRows(ws).diag[entry]
	if list == nil then return end
	local kept = {}
	for _, diagnostic in ipairs(list) do
		if not (diagnostic.code == code and (diagnostic.file == nil or diagnostic.file == file)) then
			kept[#kept + 1] = diagnostic
		end
	end
	for index = #list, 1, -1 do list[index] = nil end
	for index = 1, #kept do list[index] = kept[index] end
end

--- The file-level diagnostic row, reset when the file's text changed: a finding from the old text
--- must not survive into the new one. The cdef parse needs this before appending a finding that
--- the same pass will otherwise drop as stale.
---@param ws lye.sig.Workspace
---@param file integer
---@return integer? entry
function query.freshFileDiagnostics(ws, file)
	return freshEntry(ws, file, query.Q_FILE_DIAGS, 0)
end

--- Every signature item a file declares, and the query that answers it. This is the file's
--- published diagnostic set: annotations and declarations in its skeleton, never entries that
--- happened to be materialised by another file's query.
---@param ws lye.sig.Workspace
---@param file integer
---@param out lye.sig.Diagnostic[]
---@param inactiveAt (fun(offset: integer): boolean)? requires in an arm this target cannot run
---@return nil
local function collectItemDiagnostics(ws, file, out, inactiveAt)
	local record = ws.files[file]
	local skeleton = record and record.skeleton
	if skeleton == nil then return end
	-- The declaration types are parsed here, not as a side effect of a query: a warm run that
	-- restores a class row without reading its parent text still reports the same finding.
	signatureState.get("written").audit(ws, file)
	-- The cdef findings are produced by the parse, not by a query: ask for the check here so the
	-- published set never depends on whether some type query happened to run. The check records
	-- the cdef-name index as an input, so a name another file declares revalidates it.
	query.get(ws, query.Q_CDEF, file, 0)
	local scale = 16777216
	-- An entry's findings belong to the file the report named. A lazily parsed dependency can
	-- record onto another file's entry; publishing it here would put the dependency's offsets
	-- under this reader.
	---@param diagnostic lye.sig.Diagnostic
	---@return boolean
	local function belongs(diagnostic)
		return diagnostic.file == nil or diagnostic.file == file
	end
	---@param kind integer
	---@param subKey number
	---@return nil
	local function absorb(kind, subKey)
		if kind ~= query.Q_FILE_DIAGS then query.get(ws, kind, file, subKey) end
		local entry = freshEntry(ws, file, kind, subKey)
		local list = entry and query.entryDiagnostics(ws, entry)
		if list then
			for index = 1, #list do
				local diagnostic = list[index]
				if diagnostic.code ~= "duplicate-type" and belongs(diagnostic) then
					out[#out + 1] = diagnostic
				end
			end
		end
	end
	-- File-level declarations. Written-type findings are kept per checking item (the chunk at
	-- subkey 0, each function at its index), so a retained body keeps its own rows and a
	-- rechecked one replaces only its own.
	absorb(query.Q_DECLS, 0)
	absorb(query.Q_EXPORT, 0)
	for requireIndex = 1, #skeleton.requires do
		local require = skeleton.requires[requireIndex]
		local nameId = ws.store:nameId(require.name)
		-- A require in a platform arm this target cannot run is not part of the program: resolving
		-- it would report a missing module the built program never asks for.
		if nameId ~= 0 and (inactiveAt == nil or not inactiveAt(require.start)) then
			absorb(query.Q_MODULE, nameId)
		end
	end
	-- Classes: the binding carries the declaration's findings, each declared/synthesized field
	-- its own annotation findings.
	for classIndex = 1, #skeleton.classes do
		local class = skeleton.classes[classIndex]
		-- Declared classes are name-keyed; a synthesized local class uses (file, declaration).
		-- Reading the local key for a declared class would rebuild the shared row from this one
		-- file's fields and overwrite the declaration set's union.
		local fieldsApi = signatureState.get("fields")
		fieldsApi.classFieldsFor(ws, file, classIndex)
		local nameId = ws.store:nameId(class.name)
		local classEntry = query.find(ws, query.Q_CLASSFIELDS, 0, nameId)
			or query.find(ws, query.Q_CLASSFIELDS, file, classIndex)
		local classList = classEntry and query.entryDiagnostics(ws, classEntry)
		if classList then
			for index = 1, #classList do
				local diagnostic = classList[index]
				if diagnostic.code ~= "duplicate-type" and belongs(diagnostic) then
					out[#out + 1] = diagnostic
				end
			end
		end
		for fieldIndex = 1, #class.fields do
			local nameId = ws.store:nameId(class.fields[fieldIndex].name)
			if nameId ~= 0 then absorb(Q_FIELD, classIndex * scale + nameId) end
		end
		for fieldIndex = 1, #class.selfWrites do
			local nameId = ws.store:nameId(class.selfWrites[fieldIndex].field)
			if nameId ~= 0 then absorb(Q_FIELD, classIndex * scale + nameId) end
		end
	end
	for aliasIndex = 1, #(skeleton.aliases or {}) do absorb(query.Q_ALIAS, aliasIndex) end
	for fn = 1, #skeleton.functions do
		absorb(query.Q_SIG, fn)
		-- A function's inferred-return item is its own diagnostic-bearing row: an annotation a
		-- caller's inference parsed is a finding of this function, whether or not the body of
		-- that caller ran in this pass.
		absorb(query.Q_RETURNS, fn)
	end
	for localIndex = 1, columns.fileLocalCount(skeleton) do absorb(query.Q_LOCAL, localIndex) end
	for tableIndex = 1, #skeleton.tables do
		local tableRecord = skeleton.tables[tableIndex]
		for fieldIndex = 1, #tableRecord.fields do
			local nameId = ws.store:nameId(tableRecord.fields[fieldIndex])
			if nameId ~= 0 then absorb(Q_TFIELD, tableIndex * scale + nameId) end
		end
		for fieldIndex = 1, #(tableRecord.writes or {}) do
			local nameId = ws.store:nameId(tableRecord.writes[fieldIndex])
			if nameId ~= 0 then absorb(Q_TFIELD, tableIndex * scale + nameId) end
		end
	end
	-- A written type can be parsed lazily while an item above is built: a class parent, an alias
	-- body. An unknown name is reported at file level, and a run that had already parsed the type
	-- (a warm signature cache) read the row before this pass while a cold one reports it inside
	-- it. Reading the file-level rows last publishes the finding in both runs.
	for subKey = query.CHUNK_OWNER, #skeleton.functions do
		local entry = query.find(ws, query.Q_FILE_DIAGS, file, subKey)
		local list = entry and query.entryDiagnostics(ws, entry)
		if list then
			for index = 1, #list do
				local diagnostic = list[index]
				if diagnostic.code ~= "duplicate-type" and belongs(diagnostic) then
					out[#out + 1] = diagnostic
				end
			end
		end
	end
end

--- Every finding a file's own declaration items report, sorted deterministically. Findings are
--- read only from those items' entries; duplicate declarations are recomputed from the name
--- index. A query materialised incidentally by another file is not part of this file's set.
---@param ws lye.sig.Workspace
---@param file integer
---@param inactiveAt (fun(offset: integer): boolean)?
---@return lye.sig.Diagnostic[]
function query.diagnosticsOf(ws, file, inactiveAt)
	local out = {}
	-- A class's interface parents are a requirement on the declaration itself, so every class with
	-- a parent is bound once before its file's findings are read; the binding reports missing or
	-- mismatched members even when no body happened to use the class. The query memo makes this a
	-- read after the first time.
	local record = ws.files[file]
	local skeleton = record and record.skeleton
	if skeleton ~= nil then
		local fieldsApi = signatureState.get("fields")
		local annotate = signatureState.get("annotate")
		for index = 1, #skeleton.classes do
			local class = skeleton.classes[index]
			if class.parents ~= nil and #class.parents > 0 then
				-- A class's interface requirements are a declaration finding. The helper reads the
				-- current interface rows instead of trusting a restored class row, so a warm run and
				-- an edit of the interface in another file publish the same answer as a cold build.
				for _, finding in ipairs(annotate.classInterfaceFindings(ws, file, index)) do
					out[#out + 1] = finding
				end
				for _, finding in ipairs(annotate.classOverrideFindings(ws, file, index)) do
					out[#out + 1] = finding
				end
			end
		end
	end
	collectItemDiagnostics(ws, file, out, inactiveAt)
	-- The fallback holds annotation lints, which belong to the file's written declarations. Other
	-- rows there were reported while checking a body with no query active; the checker publishes
	-- those, so reading them here made the signature answer depend on which bodies happened to
	-- run in this process.
	local fallback = ws.diagnostics[file]
	if fallback then
		-- One finding per item: the lint list is a cache that an overlapping edit can restore
		-- beside a recomputed row, so publication counts each (position, code, message) once.
		---@type table<integer, table<integer, table<string, table<string, boolean>>>>
		local byStart = {}
		for index = 1, #fallback do
			local diagnostic = fallback[index]
			local code = diagnostic.code
			if code == "no-any" or code == "plain-table" or code == "opaque-cdata" then
				local start = diagnostic.start or 0
				local stop = diagnostic.stop or 0
				---@type table<integer, table<string, table<string, boolean>>>?
				local byStop = byStart[start]
				if byStop == nil then byStop = {}; byStart[start] = byStop end
				---@type table<string, table<string, boolean>>?
				local byCode = byStop[stop]
				if byCode == nil then byCode = {}; byStop[stop] = byCode end
				---@type table<string, boolean>?
				local byMessage = byCode[code]
				if byMessage == nil then byMessage = {}; byCode[code] = byMessage end
				local message = diagnostic.message or ""
				if byMessage[message] == nil then
					byMessage[message] = true
					out[#out + 1] = diagnostic
				end
			end
		end
	end
	duplicateDiagnostics(ws, file, out)
	-- One finding per written type: the same unknown name reached through a class and through a
	-- signature is the same finding. A reader that parsed the text lazily and the audit that
	-- parses it for the file's own item must not both publish.
	local seen, unique = {}, {}
	for index = 1, #out do
		local diagnostic = out[index]
		local key = (diagnostic.file or 0) .. "\0" .. (diagnostic.start or 0) .. "\0"
			.. (diagnostic.stop or 0) .. "\0" .. diagnostic.code .. "\0" .. (diagnostic.message or "")
		if not seen[key] then
			seen[key] = true
			unique[#unique + 1] = diagnostic
		end
	end
	for index = #out, 1, -1 do out[index] = nil end
	for index = 1, #unique do out[index] = unique[index] end
	table.sort(out, diagnosticOrder)
	return out
end

--- Where one stored endpoint goes after an edit that removed `[offset, editStop]` and inserted
--- `delta` more bytes at `offset`: text before the edit does not move, an endpoint inside the
--- removed range clamps to where the replacement begins, and an endpoint after it moves by the
--- delta.
---@param at integer
---@param offset integer
---@param editStop integer
---@param delta integer
---@return integer
local function mapPosition(at, offset, editStop, delta)
	if at < offset then return at end
	if at <= editStop then return offset end
	return at + delta
end

--- Move the findings of memoized queries across one edit. A body edit shifts source bytes without
--- invalidating entries whose structural keys did not change; their stored positions have to
--- follow the text. A finding whose span covered removed text is stale — like a retained body's
--- finding that overlaps the change — and its entry is reset so the next read recomputes it.
---@param ws lye.sig.Workspace
---@param file integer
---@param offset integer
---@param editStop integer
---@param delta integer
---@return nil
--- The text from the start of `offset`'s line through `offset`, without copying the prefix.
---@param text string
---@param offset integer
---@return string
function query.lineBeforeOffset(text, offset)
	-- The old expression captured the text after the last newline in `text:sub(1, offset)`, so an
	-- offset on a newline is the empty line after it, not that newline's line. An offset past the
	-- end names the same line as the last byte.
	if offset > #text then offset = #text end
	if offset < 1 then return "" end
	if text:byte(offset) == 10 then return "" end
	local lineStart = offset
	while lineStart > 1 do
		local byte = text:byte(lineStart - 1)
		if byte == nil or byte == 10 then break end
		lineStart = lineStart - 1
	end
	return text:sub(lineStart, offset)
end

---@param ws lye.sig.Workspace
---@param file integer
---@param offset integer
---@param editStop integer
---@param delta integer
---@return nil
function query.shiftDiagnostics(ws, file, offset, editStop, delta)
	if delta == 0 and editStop < offset then return end
	-- The file-level written-type item carries positions too; it is a diagnostic kind, not an
	-- input, so shifting it with the declaration kinds keeps an unchanged body answer aligned.
	-- Every non-input kind can hold findings for this file, including the name- and
	-- declaration-keyed class kinds above Q_FILE_DIAGS: their per-file rows carry annotation
	-- findings whose spans move with the text exactly like the declaration rows. The name-keyed
	-- file-0 tables are not this file's to move and are skipped by the `[file]` lookup.
	query.walkEntries(ws, function(kind, entryFile, subKey, entry)
		if entryFile ~= file then return end
		local list = query.entryDiagnostics(ws, entry)
		if list then
			local stale = false
			for index = 1, #list do
				local diagnostic = list[index]
				local start = diagnostic.start or 0
				local stop = diagnostic.stop or 0
				if editStop >= offset and start <= editStop and stop >= offset then
					stale = true
					break
				end
			end
			if stale then
				query.resetEntry(ws, entry)
			else
				for index = 1, #list do
					local diagnostic = list[index]
					diagnostic.start = mapPosition(diagnostic.start or 0, offset, editStop, delta)
					diagnostic.stop = mapPosition(diagnostic.stop or 0, offset, editStop, delta)
				end
			end
		end
	end)
	-- Annotation lints live in the same fallback table but the engine moves them itself (and
	-- restores them after `setFile`); shifting them here moved every lint twice.
	local record = ws.files[file]
	local textHash = record and record.contentHash or 0
	local text = record and record.text
	local beforeLine = text ~= nil and query.lineBeforeOffset(text, offset) or ""
	if beforeLine:match("^%s*%-%-%-@") or beforeLine:find("--[[@as", 1, true) then
		local stale = {}
		query.walkEntries(ws, function(kind, entryFile, subKey, entry)
			if kind == query.Q_FILE_DIAGS and entryFile == file then stale[#stale + 1] = entry end
		end)
		for index = 1, #stale do query.clearEntryDiagnostics(ws, stale[index]) end
	end
	query.walkEntries(ws, function(kind, entryFile, subKey, entry)
		if entryFile ~= file then return end
		local list = query.entryDiagnostics(ws, entry)
		if list ~= nil then list.textHash = textHash end
	end)
end

--- Rebuild the holder from the live entries, then remap each entry's indexes. Call before
--- `types.compact`; the kernel rewrites `ws.held` in place.
---@param ws lye.sig.Workspace
---@return nil
function query.compactHeld(ws)
	compactOld = ws.held
	compactHeld = {}
	compactMapping = {}
	compactCount = 0
	-- Every kind that computes a value holds its answer through `ws.held`, including the ones
	-- numbered above the input range (the name-keyed class/field kinds). The registry is the
	-- exhaustive set by construction; a numeric bound left those answers indexing the previous
	-- holder after compaction, i.e. answering another type's row.
	local rows = memoRows(ws)
	query.walkEntries(ws, function(kind, file, subKey, entry)
		local slot = entry - 1
		if rows.value[slot] ~= 0 then rows.value[slot] = compactKeep(rows.value[slot]) end
		local extraCount = rows.extraCount[slot]
		if extraCount > 0 then
			local at = rows.extraStart[slot]
			for index = 0, extraCount - 1 do
				local held = rows.extraValue[at + index]
				if held ~= 0 then rows.extraValue[at + index] = compactKeep(held) end
			end
		end
	end)
	if ws.errorCycle and ws.errorCycle ~= 0 then ws.errorCycle = compactKeep(ws.errorCycle) end
	if ws.errorCapped and ws.errorCapped ~= 0 then ws.errorCapped = compactKeep(ws.errorCapped) end
	if ws.errorUnknown and ws.errorUnknown ~= 0 then ws.errorUnknown = compactKeep(ws.errorUnknown) end
	if ws.implicitAny and ws.implicitAny ~= 0 then ws.implicitAny = compactKeep(ws.implicitAny) end
	-- The old holder's ids array is replaced below; unregister it or every compaction leaves a
	-- registered root pinning the previous ~15k ids (and a fresh holder for the new array).
	local oldHolder = ws.heldHolder
	if not oldHolder then
		for index = 1, #ws.holders do
			if ws.holders[index].ids == compactOld then oldHolder = ws.holders[index]; break end
		end
	end
	if oldHolder then
		types.unregisterHolder(oldHolder)
		for index = 1, #ws.holders do
			if ws.holders[index] == oldHolder then
				table.remove(ws.holders, index)
				break
			end
		end
	end
	ws.held = compactHeld
	local newHolder = types.registerHolder(ws.held)
	ws.heldHolder = newHolder
	ws.holders[#ws.holders + 1] = newHolder
	-- The kernel rewrites the holder ids in place after this returns. Start from an empty map and
	-- let `fields.sourceOf` rebuild entries on demand from the holder.
	ws.classSource = {}
	ws.classSources = {}
	compactOld = nil
	compactHeld = nil
	compactMapping = nil
end


return query
