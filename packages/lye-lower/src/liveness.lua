--[[
	The persistent slots in a block's entry environment.

	The checker saves a block's entry environment in a pool. A TEMP is written and read inside
	one basic block (`scanTemps` promotes a cross-block TEMP to JOINTEMP), so only non-TEMP slots
	can be read at a block's entry and only those enter a saved slice. The `liveTop` recorded at
	the block's start bounds the slots allocated by then, so the slice is the persistent slots
	numbered at most `liveTop`.

	`blockLiveStart[b]` is both the word offset of the block's slice in the checker pool and the
	index of its first entry in `liveSlots`: every slice is exactly its slot list, in slot order.
]]

local ffi = require("ffi")
local ops = require("lye-lower.ops")
local alloc = require("lye-lexer.alloc")

local UINT32 = ffi.typeof("uint32_t[?]")
local UINT8 = ffi.typeof("uint8_t[?]")

---@class lye.lower.LivenessScratch
---@field colSlot ffi.array<ffi.uint32_t>
---@field below ffi.array<ffi.uint32_t>
---@field pinned ffi.array<ffi.uint8_t>
---@field columnCapacity integer
---@field slotCapacity integer
---@field pinnedCapacity integer
---@type lye.lower.LivenessScratch
local scratch = {
	colSlot = ffi.new(UINT32, 1),
	below = ffi.new(UINT32, 1),
	pinned = ffi.new(UINT8, 1),
	columnCapacity = 0,
	slotCapacity = 0,
	pinnedCapacity = 0,
}

local liveness = {}

---@type table<string, integer>
local owned = {}

---@param name string
---@param ctype string
---@param capacity integer
---@param needed integer
---@return ffi.ptr<unknown>
---@return integer
local function grow(name, ctype, capacity, needed)
	if needed <= capacity then return scratch[name], capacity end
	local size = capacity > 0 and capacity or 16
	while size < needed do size = size * 2 end
	local width = ctype == "uint8_t" and 1 or 4
	local bytes = (size + 1) * width
	local pointer = alloc.malloc(bytes)
	alloc.zero(pointer, 0, bytes)
	local oldBytes = owned[name]
	if oldBytes ~= nil then
		alloc.free(ffi.cast("void*", scratch[name]), oldBytes)
	end
	owned[name] = bytes
	return ffi.cast(ctype .. "*", pointer), size
end

--- Build every saved-environment block's entry slot list.
---@param body lye.lower.Body
---@return nil
function liveness.compute(body)
	local slotCount, blockCount = body.slotCount, body.blockCount
	local S = scratch
	local colSlot, columnCapacity = grow("colSlot", "uint32_t", S.columnCapacity, slotCount + 1)
	---@cast colSlot ffi.array<ffi.uint32_t>
	S.colSlot, S.columnCapacity = colSlot, columnCapacity
	local below, slotCapacity = grow("below", "uint32_t", S.slotCapacity, slotCount + 1)
	---@cast below ffi.array<ffi.uint32_t>
	S.below, S.slotCapacity = below, slotCapacity
	-- A CALL's result row and a method's receiver are read across a block boundary by the
	-- checker's correlation scan, which is not an IR operand: pin every such slot even when the
	-- TEMP scan left it block-local.
	-- `pinned` is a byte column: the fill below clears exactly the bytes this body indexes.
	local pinned, pinnedCapacity = grow("pinned", "uint8_t", S.pinnedCapacity, slotCount + 1)
	---@cast pinned ffi.array<ffi.uint8_t>
	S.pinned, S.pinnedCapacity = pinned, pinnedCapacity
	ffi.fill(pinned, slotCount + 1)
	for instruction = 1, body.instrCount do
		local op = body.op[instruction]
		if op == ops.OP_CALL or op == ops.OP_CALLM then
			local results = body.c[instruction] >> ops.CALL_COUNT_SHIFT
			if results < 1 then results = 1 end
			local dst = body.dst[instruction]
			for index = 0, results - 1 do
				local slot = dst + index
				if slot >= 1 and slot <= slotCount then pinned[slot] = 1 end
			end
		elseif op == ops.OP_SELF then
			local dst, c = body.dst[instruction], body.c[instruction]
			if dst >= 1 and dst <= slotCount then pinned[dst] = 1 end
			if c >= 1 and c <= slotCount then pinned[c] = 1 end
		end
	end
	-- `below[slot]` is the number of saved slots numbered at most `slot`.
	local columns = 0
	for slot = 1, slotCount do
		if body.slots[slot].flags & ops.SLOT_TEMP == 0 or pinned[slot] ~= 0 then
			columns = columns + 1
			colSlot[columns] = slot
		end
		below[slot] = columns
	end
	local start = ffi.new(UINT32, blockCount + 1)
	local length = ffi.new(UINT32, blockCount + 1)
	local total = 0
	for block = 1, blockCount do
		if body.blocks[block].flags & ops.BLOCK_ENV ~= 0 then
			local top = body.blocks[block].liveTop
			if top > slotCount then top = slotCount end
			local count = top > 0 and below[top] or 0
			start[block] = total
			length[block] = count
			total = total + count
		end
	end
	local slots = ffi.new(UINT32, total + 1)
	for block = 1, blockCount do
		local at = start[block]
		for column = 1, length[block] do
			slots[at] = colSlot[column]
			at = at + 1
		end
	end
	body.blockLiveStart = start
	body.blockLiveLen = length
	body.liveSlots = slots
	body.liveSlotCount = total
end

--- Drop the slot map when the last document of a workspace closes.
---@return nil
function liveness.resetState()
	---@type string[]
	local names = {}
	for name in pairs(owned) do names[#names + 1] = name end
	for index = 1, #names do
		local name = names[index]
		local bytes = owned[name]
		if bytes ~= nil then
			local pointer = scratch[name] --[[@as ffi.ptr<unknown>]]
			alloc.free(ffi.cast("void*", pointer), bytes)
			owned[name] = nil
		end
	end
	local S = scratch
	S.colSlot = ffi.new(UINT32, 1)
	S.below = ffi.new(UINT32, 1)
	S.pinned = ffi.new(UINT8, 1)
	S.columnCapacity, S.slotCapacity, S.pinnedCapacity = 0, 0, 0
end

return liveness
