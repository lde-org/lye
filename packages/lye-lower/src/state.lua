--[[
	Module-level scratch for lowering one body: the node-range columns, the declaration maps and
	the small stacks the scan uses. Every buffer is an FFI column grown before the scan and
	reused; counters are reset by assignment.

	The declaration maps are stamped with a per-body generation, so a body only clears the
	entries it wrote.
]]

local ffi = require("ffi")
local lexer = require("lye-lexer")
local alloc = require("lye-lexer.alloc")

local T = lexer.KIND

local state = {}

---@class lye.lower.Scratch
---@field callCallee ffi.array<ffi.uint8_t>
---@field compoundTarget ffi.array<ffi.uint8_t>
---@field condFalse ffi.array<ffi.int32_t>
---@field condNode ffi.array<ffi.uint8_t>
---@field condRight ffi.array<ffi.int32_t>
---@field condTrue ffi.array<ffi.int32_t>
---@field freeSlot ffi.array<ffi.int32_t>
---@field freeTop integer
---@field ifBase ffi.array<ffi.int32_t>
---@field ifBlockCapacity integer
---@field ifBlockTop integer
---@field ifBlocks ffi.array<ffi.int32_t>
---@field loopBody ffi.array<ffi.int32_t>
---@field loopCapacity integer
---@field loopCond ffi.array<ffi.int32_t>
---@field loopControl ffi.array<ffi.int32_t>
---@field loopEntry ffi.array<ffi.int32_t>
---@field loopHead ffi.array<ffi.int32_t>
---@field loopInternal ffi.array<ffi.int32_t>
---@field multiWant ffi.array<ffi.int32_t>
---@field scopeStart ffi.array<ffi.int32_t>
---@field scopeTop integer
---@field selfDone ffi.array<ffi.uint8_t>
---@field selfFn ffi.array<ffi.int32_t>
---@field selfRecv ffi.array<ffi.int32_t>
---@field skipNode ffi.array<ffi.uint8_t>
---@field slotAliasMax integer
---@field aliasDepth integer
---@field aliasLog ffi.array<ffi.int32_t> interleaved (slot, old alias) pairs of the branch arm being built
---@field aliasLogTop integer records in `aliasLog`
---@field aliasLogCapacity integer
---@field aliasDirty ffi.array<ffi.int32_t> slots written inside the branch arm being built
---@field aliasDirtyTop integer entries in `aliasDirty`
---@field aliasDirtyCapacity integer
---@field aliasFrameMark ffi.array<ffi.int32_t> per depth: log top when the construct's first arm began
---@field aliasFrameDirty ffi.array<ffi.int32_t> per depth: dirty top when the construct's first arm began
---@field aliasFrameArmMark ffi.array<ffi.int32_t> per depth: dirty top when the arm being scanned began
---@field aliasFrameCapacity integer
---@field slotFree ffi.array<ffi.int32_t>
---@field slotFreeTop integer
---@field slotTableMax integer
---@field targetBase ffi.array<ffi.int32_t>
---@field targetKey ffi.array<ffi.int32_t>
---@field targetMode ffi.array<ffi.uint8_t>
---@field targetPrefix ffi.array<ffi.uint8_t>
---@field targetRead ffi.array<ffi.int32_t>
---@field ternElse ffi.array<ffi.int32_t>
---@field first ffi.array<ffi.int32_t>
---@field valueOf ffi.array<ffi.int32_t>
---@field forced ffi.array<ffi.int32_t>
---@field scJoin ffi.array<ffi.int32_t>
---@field scResult ffi.array<ffi.int32_t>
---@field scFlat ffi.array<ffi.int32_t>
---@field ternJoin ffi.array<ffi.int32_t>
---@field ternResult ffi.array<ffi.int32_t>
---@field safeJoin ffi.array<ffi.int32_t>
---@field safeResult ffi.array<ffi.int32_t>
---@field ifOpen ffi.array<ffi.uint8_t>
---@field loopTop integer
---@field loopNode ffi.array<ffi.int32_t>
---@field loopExit ffi.array<ffi.int32_t>
---@field loopContinue ffi.array<ffi.int32_t>
---@field gen integer
---@field declSlot ffi.array<ffi.int32_t>
---@field declStamp ffi.array<ffi.int32_t>
---@field declBinding ffi.array<ffi.int32_t>
---@field bindingStamp ffi.array<ffi.int32_t>
---@field slotAlias ffi.array<ffi.int32_t>
---@field slotTable ffi.array<ffi.uint8_t>
---@field nodeCapacity integer
---@field declCapacity integer
---@field slotCapacity integer
---@type lye.lower.Scratch
local S = {
	first = ffi.new("int32_t[?]", 1),
	valueOf = ffi.new("int32_t[?]", 1), forced = ffi.new("int32_t[?]", 1),
	scJoin = ffi.new("int32_t[?]", 1), scResult = ffi.new("int32_t[?]", 1),
	scFlat = ffi.new("int32_t[?]", 1),
	ternJoin = ffi.new("int32_t[?]", 1), ternResult = ffi.new("int32_t[?]", 1),
	safeJoin = ffi.new("int32_t[?]", 1), safeResult = ffi.new("int32_t[?]", 1),
	ifOpen = ffi.new("uint8_t[?]", 1), loopTop = 0,
	loopNode = ffi.new("int32_t[?]", 64), loopExit = ffi.new("int32_t[?]", 64),
	loopContinue = ffi.new("int32_t[?]", 64), loopCapacity = 64, gen = 0,
	declSlot = ffi.new("int32_t[?]", 1), declStamp = ffi.new("int32_t[?]", 1),
	declBinding = ffi.new("int32_t[?]", 1), bindingStamp = ffi.new("int32_t[?]", 1),
	slotAlias = ffi.new("int32_t[?]", 1), slotTable = ffi.new("uint8_t[?]", 1),
	aliasLog = ffi.new("int32_t[?]", 1), aliasDirty = ffi.new("int32_t[?]", 1),
	aliasFrameMark = ffi.new("int32_t[?]", 1), aliasFrameDirty = ffi.new("int32_t[?]", 1),
	aliasFrameArmMark = ffi.new("int32_t[?]", 1),
	aliasDepth = 0, aliasLogTop = 0, aliasLogCapacity = 0,
	aliasDirtyTop = 0, aliasDirtyCapacity = 0, aliasFrameCapacity = 0,
	freeSlot = ffi.new("int32_t[?]", 1), freeTop = 0,
	slotFree = ffi.new("int32_t[?]", 1), slotFreeTop = 0,
	scopeStart = ffi.new("int32_t[?]", 1), scopeTop = 0,
	multiWant = ffi.new("int32_t[?]", 1),
	condTrue = ffi.new("int32_t[?]", 1), condFalse = ffi.new("int32_t[?]", 1),
	condRight = ffi.new("int32_t[?]", 1), condNode = ffi.new("uint8_t[?]", 1),
	selfFn = ffi.new("int32_t[?]", 1), selfRecv = ffi.new("int32_t[?]", 1),
	selfDone = ffi.new("uint8_t[?]", 1),
	ternElse = ffi.new("int32_t[?]", 1),
	loopEntry = ffi.new("int32_t[?]", 1),
	loopHead = ffi.new("int32_t[?]", 1),
	loopBody = ffi.new("int32_t[?]", 1),
	loopCond = ffi.new("int32_t[?]", 1),
	loopControl = ffi.new("int32_t[?]", 1),
	loopInternal = ffi.new("int32_t[?]", 1),
	ifBase = ffi.new("int32_t[?]", 1),
	ifBlocks = ffi.new("int32_t[?]", 1), ifBlockTop = 0, ifBlockCapacity = 0,
	targetBase = ffi.new("int32_t[?]", 1), targetKey = ffi.new("int32_t[?]", 1),
	targetRead = ffi.new("int32_t[?]", 1), targetMode = ffi.new("uint8_t[?]", 1),
	targetPrefix = ffi.new("uint8_t[?]", 1), callCallee = ffi.new("uint8_t[?]", 1),
	skipNode = ffi.new("uint8_t[?]", 1),
	slotAliasMax = 0, slotTableMax = 0, 	compoundTarget = ffi.new("uint8_t[?]", 1),
	nodeCapacity = 0, declCapacity = 0, slotCapacity = 0,
}
state.S = S

-- The grown scratch arrays live outside the GC heap: their high-water bytes are C-heap
-- allocations, not cdata counted in every LuaJIT collection cycle.
---@type table<string, integer>
local owned = {}

---@param ctype string
---@param count integer
---@return ffi.ptr<unknown>, integer
local function rawArray(ctype, count)
	if count < 1 then count = 1 end
	local width = ctype == "uint8_t" and 1 or 4
	local bytes = count * width
	local pointer = alloc.malloc(bytes)
	alloc.zero(pointer, 0, bytes)
	return pointer, bytes
end

---@param name string
---@return nil
local function releaseOwned(name)
	local bytes = owned[name]
	if bytes ~= nil then
		alloc.free(ffi.cast("void*", S[name]), bytes)
		owned[name] = nil
	end
end

---@param name string
---@param ctype string
---@param count integer
---@return ffi.ptr<unknown>
local function setArray(name, ctype, count)
	local raw, bytes = rawArray(ctype, count)
	releaseOwned(name)
	S[name] = ffi.cast(ctype .. "*", raw)
	owned[name] = bytes
	return S[name]
end

-- The explicit check option the kernel uses: a test or guard-page run turns on the
-- `length == count` style asserts; a bench never pays for them.
local TEST_SETUP = package.loaded["lye-lexer.testing.setup"] --[[@as { checkIds: boolean? }?]]
local CHECK_STATE = TEST_SETUP ~= nil and TEST_SETUP.checkIds == true

--- One body's module scratch. Every per-build field is reset here, at `lower.body`'s single
--- entry, before planning touches any of it: a column the previous body wrote is a node id for
--- the previous tree, and the reused flags would make this body's scan read foreign rows.
---@param tree lye.Tree
---@param lo integer
---@param hi integer
---@return nil
function state.resetState(tree, lo, hi)
	S.freeTop = 0
	S.slotFreeTop = 0
	S.scopeTop = 0
	S.loopTop = 0
	S.ifBlockTop = 0
	S.slotAliasMax = 0
	S.slotTableMax = 0
	S.aliasDepth, S.aliasLogTop, S.aliasDirtyTop = 0, 0, 0
	S.gen = S.gen + 1
	if S.gen > 0x7FFFFF00 then
		for index = 0, S.declCapacity - 1 do
			S.declStamp[index] = 0
			S.bindingStamp[index] = 0
		end
		S.gen = 1
	end
	local span = hi - lo + 1
	if span > 0 then
		ffi.fill(S.forced + lo, span * 4)
		ffi.fill(S.valueOf + lo, span * 4)
		ffi.fill(S.targetBase + lo, span * 4)
		ffi.fill(S.targetKey + lo, span * 4)
		ffi.fill(S.targetRead + lo, span * 4)
		ffi.fill(S.scJoin + lo, span * 4)
		ffi.fill(S.scResult + lo, span * 4)
		ffi.fill(S.scFlat + lo, span * 4)
		ffi.fill(S.ternJoin + lo, span * 4)
		ffi.fill(S.ternResult + lo, span * 4)
		ffi.fill(S.ternElse + lo, span * 4)
		ffi.fill(S.safeJoin + lo, span * 4)
		ffi.fill(S.safeResult + lo, span * 4)
		ffi.fill(S.condTrue + lo, span * 4)
		ffi.fill(S.condFalse + lo, span * 4)
		ffi.fill(S.condRight + lo, span * 4)
		ffi.fill(S.condNode + lo, span)
		ffi.fill(S.selfFn + lo, span * 4)
		ffi.fill(S.selfRecv + lo, span * 4)
		ffi.fill(S.selfDone + lo, span)
		ffi.fill(S.ifBase + lo, span * 4)
		ffi.fill(S.ifOpen + lo, span)
		ffi.fill(S.loopEntry + lo, span * 4)
		ffi.fill(S.loopHead + lo, span * 4)
		ffi.fill(S.loopBody + lo, span * 4)
		ffi.fill(S.loopCond + lo, span * 4)
		ffi.fill(S.loopControl + lo, span * 4)
		ffi.fill(S.loopInternal + lo, span * 4)
		ffi.fill(S.multiWant + lo, span * 4, 0xFF)
		ffi.fill(S.targetMode + lo, span)
		ffi.fill(S.targetPrefix + lo, span)
		ffi.fill(S.compoundTarget + lo, span)
		ffi.fill(S.callCallee + lo, span)
		ffi.fill(S.skipNode + lo, span)
	end
	if CHECK_STATE then
		assert(S.loopTop == 0 and S.scopeTop == 0 and S.slotFreeTop == 0 and S.freeTop == 0,
			"lye-lower: body scratch kept counters from the previous body")
		assert(hi < S.nodeCapacity, "lye-lower: body scratch was not reserved for its node range")
	end
end

-- Drop every reserved array when no document is open. Counters and capacities restart at zero,
-- so the next file sizes the scratch for itself instead of inheriting a closed file's peak.
---@return nil
function state.release()
	---@type string[]
	local allocated = {}
	for name in pairs(owned) do allocated[#allocated + 1] = name end
	for index = 1, #allocated do releaseOwned(allocated[index]) end
	local fields = { "first", "valueOf", "forced", "scJoin", "scResult", "scFlat", "ternJoin", "ternResult",
		"safeJoin", "safeResult", "ifOpen", "multiWant", "condTrue", "condFalse", "condRight",
		"condNode", "selfFn", "selfRecv", "selfDone", "ternElse", "loopEntry", "loopHead",
		"loopBody", "loopCond", "loopControl", "loopInternal", "ifBase", "targetBase", "targetKey",
		"targetRead", "targetMode", "targetPrefix", "callCallee", "compoundTarget", "skipNode",
		"loopNode", "loopExit", "loopContinue", "declSlot", "declStamp", "declBinding",
		"bindingStamp", "slotAlias", "slotTable", "freeSlot", "slotFree", "scopeStart",
		"aliasLog", "aliasDirty", "aliasFrameMark", "aliasFrameDirty", "aliasFrameArmMark" }
	for index = 1, #fields do S[fields[index]] = ffi.new("int32_t[?]", 1) end
	S.slotTable = ffi.new("uint8_t[?]", 1)
	S.ifBlocks = ffi.new("int32_t[?]", 1)
	S.loopCapacity = 0
	S.nodeCapacity, S.declCapacity, S.slotCapacity = 0, 0, 0
	S.ifBlockCapacity, S.ifBlockTop = 0, 0
	S.freeTop, S.slotFreeTop, S.scopeTop, S.loopTop = 0, 0, 0, 0
	S.slotAliasMax, S.slotTableMax = 0, 0
	S.aliasDepth, S.aliasLogTop, S.aliasDirtyTop = 0, 0, 0
	S.aliasLogCapacity, S.aliasDirtyCapacity, S.aliasFrameCapacity = 0, 0, 0
end

---@param count integer
---@param declCount integer
---@return nil
function state.reserve(count, declCount)
	local wanted = count + 1
	if S.nodeCapacity < wanted then
		local size = S.nodeCapacity > 0 and S.nodeCapacity or 16
		while size < wanted do size = size * 2 end
		setArray("first", "int32_t", size)
		setArray("valueOf", "int32_t", size)
		setArray("forced", "int32_t", size)
		setArray("scJoin", "int32_t", size)
		setArray("scResult", "int32_t", size)
		setArray("scFlat", "int32_t", size)
		setArray("ternJoin", "int32_t", size)
		setArray("ternResult", "int32_t", size)
		setArray("safeJoin", "int32_t", size)
		setArray("safeResult", "int32_t", size)
		setArray("ifOpen", "uint8_t", size)
		setArray("multiWant", "int32_t", size)
		setArray("condTrue", "int32_t", size)
		setArray("condFalse", "int32_t", size)
		setArray("condRight", "int32_t", size)
		setArray("condNode", "uint8_t", size)
		setArray("selfFn", "int32_t", size)
		setArray("selfRecv", "int32_t", size)
		setArray("selfDone", "uint8_t", size)
		setArray("ternElse", "int32_t", size)
		setArray("loopEntry", "int32_t", size)
		setArray("loopHead", "int32_t", size)
		setArray("loopBody", "int32_t", size)
		setArray("loopCond", "int32_t", size)
		setArray("loopControl", "int32_t", size)
		setArray("loopInternal", "int32_t", size)
		setArray("ifBase", "int32_t", size)
		setArray("targetBase", "int32_t", size)
		setArray("targetKey", "int32_t", size)
		setArray("targetRead", "int32_t", size)
		setArray("targetMode", "uint8_t", size)
		setArray("targetPrefix", "uint8_t", size)
		setArray("callCallee", "uint8_t", size)
		setArray("compoundTarget", "uint8_t", size)
		setArray("skipNode", "uint8_t", size)
		S.nodeCapacity = size
	end
	if S.declCapacity < declCount + 1 then
		local size = S.declCapacity > 0 and S.declCapacity or 16
		while size < declCount + 1 do size = size * 2 end
		setArray("declSlot", "int32_t", size)
		setArray("declStamp", "int32_t", size)
		setArray("declBinding", "int32_t", size)
		setArray("bindingStamp", "int32_t", size)
		S.declCapacity = size
	end
	local slots = S.slotCapacity
	local wantedSlots = count + 64
	if slots < wantedSlots then
		local size = slots > 0 and slots or 64
		while size < wantedSlots do size = size * 2 end
		setArray("slotAlias", "int32_t", size)
		setArray("slotTable", "uint8_t", size)
		setArray("freeSlot", "int32_t", size)
		setArray("slotFree", "int32_t", size)
		setArray("scopeStart", "int32_t", size)
		S.slotCapacity = size
		setArray("ifBlocks", "int32_t", size * 4)
		S.ifBlockCapacity = size * 4
		S.ifBlockTop = 0
	end
	-- Both maxima matter: a body can mark a slot as a local table without ever aliasing that
	-- slot, so clearing to `slotAliasMax` alone lets the mark reach the next body, whose slots
	-- start over. A stale mark made a call's field invalidation disappear when slot numbers
	-- coincided, so the same tree lowered to a different instruction stream depending on which
	-- body was lowered first.
	local aliasMax = S.slotAliasMax
	local tableMax = S.slotTableMax
	local clearTo = aliasMax > tableMax and aliasMax or tableMax
	for index = 0, clearTo do
		S.slotAlias[index] = 0
		S.slotTable[index] = 0
	end
end

---@param wanted integer
---@return nil
function state.ensureLoopScratch(wanted)
	if wanted <= S.loopCapacity then return end
	-- resetState releases the arrays and sets the capacity to zero; a zero start would make the
	-- doubling loop below spin forever. Every grow here starts from the module's initial size.
	local size = S.loopCapacity > 0 and S.loopCapacity or 64
	while size < wanted do size = size * 2 end
	local rawNodes, nodeBytes = rawArray("int32_t", size)
	local rawExits, exitBytes = rawArray("int32_t", size)
	local rawContinues, continueBytes = rawArray("int32_t", size)
	local nodes = ffi.cast("int32_t*", rawNodes)
	local exits = ffi.cast("int32_t*", rawExits)
	local continues = ffi.cast("int32_t*", rawContinues)
	ffi.copy(nodes, S.loopNode, S.loopCapacity * 4)
	ffi.copy(exits, S.loopExit, S.loopCapacity * 4)
	ffi.copy(continues, S.loopContinue, S.loopCapacity * 4)
	releaseOwned("loopNode"); releaseOwned("loopExit"); releaseOwned("loopContinue")
	S.loopNode, owned.loopNode = nodes, nodeBytes
	S.loopExit, owned.loopExit = exits, exitBytes
	S.loopContinue, owned.loopContinue = continues, continueBytes
	S.loopCapacity = size
end

---@param slot integer
---@return nil
function state.ensureSlotScratch(slot)
	if slot < S.slotCapacity then return end
	local size = S.slotCapacity > 0 and S.slotCapacity or 64
	while size <= slot do size = size * 2 end
	local rawAliases, aliasBytes = rawArray("int32_t", size)
	local rawTables, tableBytes = rawArray("uint8_t", size)
	local aliases = ffi.cast("int32_t*", rawAliases)
	local tables = ffi.cast("uint8_t*", rawTables)
	ffi.copy(aliases, S.slotAlias, S.slotCapacity * 4)
	ffi.copy(tables, S.slotTable, S.slotCapacity)
	releaseOwned("slotAlias"); releaseOwned("slotTable")
	S.slotAlias, owned.slotAlias = aliases, aliasBytes
	S.slotTable, owned.slotTable = tables, tableBytes
	S.slotCapacity = size
end

---@param slot integer
---@return integer
function state.aliasOf(slot)
	state.ensureSlotScratch(slot)
	return S.slotAlias[slot]
end

--- Grow the branch-alias stacks. `wanted` counts change records, `depth` frames. The log holds
--- two words per record; the dirty list and the frame marks hold one.
---@param wanted integer
---@param depth integer
---@return nil
local function ensureAliasStacks(wanted, depth)
	if wanted > S.aliasLogCapacity then
		local size = S.aliasLogCapacity > 0 and S.aliasLogCapacity or 64
		while size < wanted do size = size * 2 end
		local rawLog, logBytes = rawArray("int32_t", size * 2)
		local log = ffi.cast("int32_t*", rawLog)
		if S.aliasLogTop > 0 then ffi.copy(log, S.aliasLog, S.aliasLogTop * 8) end
		releaseOwned("aliasLog")
		S.aliasLog = log 
		owned.aliasLog = logBytes
		S.aliasLogCapacity = size
	end
	if wanted > S.aliasDirtyCapacity then
		local size = S.aliasDirtyCapacity > 0 and S.aliasDirtyCapacity or 64
		while size < wanted do size = size * 2 end
		-- One past `size`: the entries are 1-based, so a full list uses index `size`.
		local rawDirty, dirtyBytes = rawArray("int32_t", size + 1)
		local dirty = ffi.cast("int32_t*", rawDirty)
		if S.aliasDirtyTop > 0 then ffi.copy(dirty + 1, S.aliasDirty + 1, S.aliasDirtyTop * 4) end
		releaseOwned("aliasDirty")
		S.aliasDirty = dirty 
		owned.aliasDirty = dirtyBytes
		S.aliasDirtyCapacity = size
	end
	if depth > S.aliasFrameCapacity then
		local size = S.aliasFrameCapacity > 0 and S.aliasFrameCapacity or 16
		while size < depth do size = size * 2 end
		local rawMarks, markBytes = rawArray("int32_t", size + 1)
		local rawDirtyMarks, dirtyMarkBytes = rawArray("int32_t", size + 1)
		local rawArmMarks, armMarkBytes = rawArray("int32_t", size + 1)
		local marks = ffi.cast("int32_t*", rawMarks)
		local dirtyMarks = ffi.cast("int32_t*", rawDirtyMarks)
		local armMarks = ffi.cast("int32_t*", rawArmMarks)
		ffi.copy(marks + 1, S.aliasFrameMark + 1, S.aliasFrameCapacity * 4)
		ffi.copy(dirtyMarks + 1, S.aliasFrameDirty + 1, S.aliasFrameCapacity * 4)
		ffi.copy(armMarks + 1, S.aliasFrameArmMark + 1, S.aliasFrameCapacity * 4)
		releaseOwned("aliasFrameMark"); releaseOwned("aliasFrameDirty"); releaseOwned("aliasFrameArmMark")
		S.aliasFrameMark, owned.aliasFrameMark = marks, markBytes
		S.aliasFrameDirty, owned.aliasFrameDirty = dirtyMarks, dirtyMarkBytes
		S.aliasFrameArmMark, owned.aliasFrameArmMark = armMarks, armMarkBytes
		S.aliasFrameCapacity = size
	end
end

--- Undo the log back to the current frame's mark: the enclosing aliases the construct started
--- from. Kept slots written by the arm just scanned stay in the dirty list.
---@return nil
local function aliasUndo()
	local depth = S.aliasDepth
	local top = S.aliasLogTop
	local mark = S.aliasFrameMark[depth]
	local log, alias = S.aliasLog, S.slotAlias
	while top > mark do
		top = top - 1
		alias[log[top * 2]] = log[top * 2 + 1]
	end
	S.aliasLogTop = mark
end

--- A branch construct starts here (`if`, `elseif`/`else` chain or a loop). Every slot the
--- construct writes is recorded so the sibling arms can start from the enclosing state.
---@return nil
function state.aliasFrameBegin()
	local depth = S.aliasDepth + 1
	ensureAliasStacks(S.aliasLogTop + 1, depth)
	S.aliasDepth = depth
	S.aliasFrameMark[depth] = S.aliasLogTop
	S.aliasFrameDirty[depth] = S.aliasDirtyTop
	S.aliasFrameArmMark[depth] = S.aliasDirtyTop
end

--- A sibling arm starts: put back the enclosing aliases the previous arm overwrote. Writes the
--- previous arm made stay in the frame's dirty list, so the merge still invalidates them — unless
--- the arm cannot fall through to the merge (`return`, `break`, a call that never comes back), in
--- which case no value it wrote is one the merge can see.
---@param fallsThrough boolean
---@return nil
function state.aliasFrameArm(fallsThrough)
	local depth = S.aliasDepth
	if depth <= 0 then return end
	if not fallsThrough then S.aliasDirtyTop = S.aliasFrameArmMark[depth] end
	aliasUndo()
	S.aliasFrameArmMark[depth] = S.aliasDirtyTop
end

--- The construct merges. Aliases unrelated to it are back; a slot written in any arm holds one
--- value on that path and the enclosing value on the paths that skipped the arm, so no alias
--- is valid on every incoming edge and all of them are dropped at the enclosing depth.
---@param fallsThrough boolean whether the last arm can reach the merge
---@return nil
function state.aliasFrameEnd(fallsThrough)
	local depth = S.aliasDepth
	if depth <= 0 then return end
	if not fallsThrough then S.aliasDirtyTop = S.aliasFrameArmMark[depth] end
	local firstDirty = S.aliasFrameDirty[depth] + 1
	local lastDirty = S.aliasDirtyTop
	aliasUndo()
	S.aliasDepth = depth - 1
	for index = firstDirty, lastDirty do
		local slot = S.aliasDirty[index]
		if slot ~= 0 then state.setAliasOf(slot, 0) end
	end
	-- `setAliasOf` recorded the invalidations at the enclosing depth after `lastDirty`; move
	-- them down over the closed frame's range so the enclosing frame keeps one contiguous list.
	local appended = S.aliasDirtyTop - lastDirty
	local dirty = S.aliasDirty
	if appended > 0 then
		for index = 0, appended - 1 do
			dirty[firstDirty + index] = dirty[lastDirty + 1 + index]
		end
		S.aliasDirtyTop = firstDirty - 1 + appended
	else
		S.aliasDirtyTop = firstDirty - 1
	end
end

---@param slot integer
---@param alias integer
---@return nil
function state.setAliasOf(slot, alias)
	state.ensureSlotScratch(slot)
	local depth = S.aliasDepth
	if depth > 0 then
		local dirtyTop = S.aliasDirtyTop
		local logTop = S.aliasLogTop
		-- The dirty list outlives an arm's log: a restored sibling arm logs again while the
		-- slots written by the previous arm stay recorded. Size both for the larger count.
		ensureAliasStacks((logTop > dirtyTop and logTop or dirtyTop) + 1, depth)
		local log = S.aliasLog
		local top = S.aliasLogTop
		log[top * 2] = slot
		log[top * 2 + 1] = S.slotAlias[slot]
		S.aliasLogTop = top + 1
		S.aliasDirty[dirtyTop + 1] = slot
		S.aliasDirtyTop = dirtyTop + 1
	end
	S.slotAlias[slot] = alias
	if slot > S.slotAliasMax then S.slotAliasMax = slot end
end

---@param slot integer
---@return boolean
function state.isLocalTable(slot)
	state.ensureSlotScratch(slot)
	return S.slotTable[slot] ~= 0
end

---@param slot integer
---@param value boolean
---@return nil
function state.setLocalTable(slot, value)
	state.ensureSlotScratch(slot)
	S.slotTable[slot] = value and 1 or 0
	if slot > S.slotTableMax then S.slotTableMax = slot end
end

---@param decl integer
---@return integer
function state.slotOf(decl)
	if S.declStamp[decl] ~= S.gen then return 0 end
	return S.declSlot[decl]
end

---@param decl integer
---@param slot integer
---@return nil
function state.setSlotOf(decl, slot)
	S.declStamp[decl] = S.gen
	S.declSlot[decl] = slot
end

---@param decl integer
---@return integer
function state.bindingOf(decl)
	if S.bindingStamp[decl] ~= S.gen then return 0 end
	return S.declBinding[decl]
end

---@param decl integer
---@param binding integer
---@return nil
function state.setBindingOf(decl, binding)
	S.bindingStamp[decl] = S.gen
	S.declBinding[decl] = binding
end

---@param source string
---@param start integer
---@param stop integer
---@return boolean
local function blankBetween(source, start, stop)
	local newlines = 0
	for at = start, stop - 1 do
		if source:byte(at) == 10 then
			newlines = newlines + 1
			if newlines > 1 then return true end
		end
	end
	return false
end



---@param tree lye.Tree
---@param token integer
---@param offset integer
---@param name string
---@param isParam boolean
---@return integer tokenIndex
---@return integer start
---@return integer stop
function state.annotationAt(tree, token, offset, name, isParam)
	local tokens = tree.tokens.arena
	local texts = tree.tokens.texts
	local source = tree.source
	local index = token
	if index < 1 or tokens[index].kind ~= T.comment then return 0, 0, 0 end
	local first = index
	while index >= 1 and tokens[index].kind == T.comment do
		if first ~= index and blankBetween(source, tokens[index].stop, tokens[first].start) then break end
		local previous = index - 1
		if previous >= 1 and tokens[previous].kind ~= T.comment then
			-- A comment starting on the same line as the code before it is a trailing annotation
			-- for that declaration (`local t = {} ---@type T`); it cannot also be the block the
			-- next declaration reads, or its `@type` attaches to the wrong binding.
			local sameLine = true
			for at = tokens[previous].stop, tokens[index].start - 1 do
				if source:byte(at) == 10 then sameLine = false; break end
			end
			if sameLine then
				first = index + 1
				break
			end
		end
		first = index
		index = index - 1
	end
	-- The declaration follows the block's last comment, not its first: a multi-line block
	-- (`---@class`, its fields, then `---@type`) would otherwise see the comments' newlines as
	-- a blank line and lose the annotation entirely.
	if blankBetween(source, tokens[token].stop, offset) then return 0, 0, 0 end
	local wanted = isParam and "@param" or "@type"
	for at = first, token do
		local text = texts[at]
		if text and text:find(wanted, 1, true) then
			if not isParam or text:find(name, 1, true) then
				return at, tokens[at].start, tokens[at].stop
			end
		end
	end
	return 0, 0, 0
end

---@param tree lye.Tree
---@param decl integer
---@return integer
function state.declStart(tree, decl)
	return tree.declarations[decl].start
end

--- The per-body string table for display: tree string id -> text. Only ids the body uses.
--- The lowering IR's `body.text` is the process-global name table; this display mirror is kept
--- empty so hot lowering paths never write a per-body hash table that traces would pin.
state.text = {}

---@param tree lye.Tree
---@param id integer
---@return nil
function state.note(tree, id)
end

return state
