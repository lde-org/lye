--[[
	The IR pools and the store operations that fill them. One module-level set of FFI columns
	is reserved once from the body's node count and reused for every body; `commit` copies the
	used prefix into a right-sized per-body buffer.

	Nothing in this module allocates. Counters live in `L` as numbers, and the hot writers use
	local aliases of the columns, refreshed only by `reserve`.
]]

local ffi = require("ffi")
local alloc = require("lye-lexer.alloc")
local ops = require("lye-lower.ops")
local ir = require("lye-lower.ir")


local emit = {}

---@class lye.lower.EmitState
---@field instrCount integer
---@field operandCount integer
---@field operandListCount integer
---@field overflowCount integer
---@field constantCount integer
---@field blockCount integer
---@field edgeCount integer
---@field factCount integer
---@field slotCount integer
---@field bindingCount integer
---@field upvalueCount integer
---@field aliasCount integer
---@field childCount integer
---@field loopCount integer
---@field succCount integer
---@field tempTop integer
---@field localHigh integer
---@field block integer
---@field freeTop integer
---@field scopeTop integer
---@field bindScopeTop integer
---@field nodeFirst integer
---@type lye.lower.EmitState
local L = {
	instrCount = 0, operandCount = 0, operandListCount = 0, overflowCount = 0,
	constantCount = 0, blockCount = 0, edgeCount = 0, factCount = 0, slotCount = 0,
	bindingCount = 0, upvalueCount = 0, aliasCount = 0, childCount = 0, loopCount = 0,
	succCount = 0, tempTop = 0, localHigh = 0, block = 0, freeTop = 0, freeBase = 0,
	scopeTop = 0, bindScopeTop = 0, nodeFirst = 0,
}
emit.L = L
emit.fieldRefCount = 0
emit.fieldSlotCapacity = 0
---@type ffi.array<ffi.int32_t>
emit.fieldSlots = ffi.new("int32_t[?]", 1)

---@class lye.lower.Columns
---@field a ffi.array<ffi.uint32_t>
---@field aliasFalseLen ffi.array<ffi.uint32_t>
---@field aliasFalseStart ffi.array<ffi.uint32_t>
---@field aliasInstr ffi.array<ffi.uint32_t>
---@field aliasNode ffi.array<ffi.uint32_t>
---@field aliasSlot ffi.array<ffi.uint32_t>
---@field aliasTrueLen ffi.array<ffi.uint32_t>
---@field aliasTrueStart ffi.array<ffi.uint32_t>
---@field b ffi.array<ffi.uint32_t>
---@field bindScopeStart ffi.array<ffi.uint32_t>
---@field bindingAnnot ffi.array<ffi.uint32_t>
---@field bindingAnnotStart ffi.array<ffi.uint32_t>
---@field bindingAnnotStop ffi.array<ffi.uint32_t>
---@field bindingDecl ffi.array<ffi.uint32_t>
---@field bindingFirst ffi.array<ffi.uint32_t>
---@field bindingFlags ffi.array<ffi.uint32_t>
---@field bindingLast ffi.array<ffi.uint32_t>
---@field bindingName ffi.array<ffi.uint32_t>
---@field bindingNode ffi.array<ffi.uint32_t>
---@field bindingSlot ffi.array<ffi.uint32_t>
---@field blockBack ffi.array<ffi.uint32_t>
---@field blockBackLen ffi.array<ffi.uint32_t>
---@field blockBackStart ffi.array<ffi.uint32_t>
---@field blockFirst ffi.array<ffi.uint32_t>
---@field blockFlags ffi.array<ffi.uint32_t>
---@field blockLast ffi.array<ffi.uint32_t>
---@field blockLiveTop ffi.array<ffi.uint32_t>
---@field blockLoopEnd ffi.array<ffi.uint32_t>
---@field blockPred ffi.array<ffi.uint32_t>
---@field blockPredLen ffi.array<ffi.uint32_t>
---@field blockPredStart ffi.array<ffi.uint32_t>
---@field blockSucc ffi.array<ffi.uint32_t>
---@field blockSuccLen ffi.array<ffi.uint32_t>
---@field blockSuccStart ffi.array<ffi.uint32_t>
---@field blockTerminator ffi.array<ffi.uint32_t>
---@field c ffi.array<ffi.uint32_t>
---@field callOf ffi.array<ffi.uint32_t>
---@field argMap ffi.array<ffi.uint32_t>
---@field argFacts ffi.array<ffi.uint32_t>
---@field instrFlags ffi.array<ffi.uint32_t>
---@field childInstr ffi.array<ffi.uint32_t>
---@field childNode ffi.array<ffi.uint32_t>
---@field childStart ffi.array<ffi.uint32_t>
---@field childStop ffi.array<ffi.uint32_t>
---@field closureStart ffi.array<ffi.uint32_t>
---@field constKind ffi.array<ffi.uint8_t>
---@field constNumber ffi.array<ffi.double>
---@field constString ffi.array<ffi.uint32_t>
---@field constText ffi.array<ffi.uint32_t>
---@field decl ffi.array<ffi.uint32_t>
---@field dst ffi.array<ffi.uint32_t>
---@field edgeFactLen ffi.array<ffi.uint32_t>
---@field edgeFactStart ffi.array<ffi.uint32_t>
---@field edgeFrom ffi.array<ffi.uint32_t>
---@field edgeInstr ffi.array<ffi.uint32_t>
---@field edgeKind ffi.array<ffi.uint32_t>
---@field edgeTo ffi.array<ffi.uint32_t>
---@field envBlocks ffi.array<ffi.uint32_t>
---@field factAux ffi.array<ffi.uint32_t>
---@field factField ffi.array<ffi.uint32_t>
---@field factKind ffi.array<ffi.uint32_t>
---@field factSlot ffi.array<ffi.uint32_t>
---@field factValue ffi.array<ffi.uint32_t>
---@field freeSlot ffi.array<ffi.uint32_t>
---@field instrOfNode ffi.array<ffi.uint32_t>
---@field latches ffi.array<ffi.uint32_t>
---@field loopExit ffi.array<ffi.uint32_t>
---@field loopHeader ffi.array<ffi.uint32_t>
---@field loopKind ffi.array<ffi.uint32_t>
---@field loopLatchLen ffi.array<ffi.uint32_t>
---@field loopLatchStart ffi.array<ffi.uint32_t>
---@field loopNode ffi.array<ffi.uint32_t>
---@field node ffi.array<ffi.uint32_t>
---@field op ffi.array<ffi.uint8_t>
---@field operands ffi.array<ffi.uint32_t>
---@field overflowLen ffi.array<ffi.uint32_t>
---@field overflowStart ffi.array<ffi.uint32_t>
---@field planDecl ffi.array<ffi.uint32_t>
---@field rpo ffi.array<ffi.uint32_t>
---@field scopeStart ffi.array<ffi.uint32_t>
---@field slotAnnot ffi.array<ffi.uint32_t>
---@field slotDecl ffi.array<ffi.uint32_t>
---@field slotFieldBase ffi.array<ffi.uint32_t>
---@field slotFieldName ffi.array<ffi.uint32_t>
---@field slotFlags ffi.array<ffi.uint32_t>
---@field slotFree ffi.array<ffi.uint32_t>
---@field slotName ffi.array<ffi.uint32_t>
---@field slotNode ffi.array<ffi.uint32_t>
---@field slotStart ffi.array<ffi.uint32_t>
---@field slotStop ffi.array<ffi.uint32_t>
---@field tempStart ffi.array<ffi.uint32_t>
---@field upDecl ffi.array<ffi.uint32_t>
---@field upDeclStart ffi.array<ffi.uint32_t>
---@field upDepth ffi.array<ffi.uint32_t>
---@field upFlags ffi.array<ffi.uint32_t>
---@field upvalueDecl ffi.array<ffi.uint32_t>
---@type lye.lower.Columns
local columns = {}

local capacity = 0
local reservedNodes = 0
---@type table<string, integer>
local sizes = {}
emit.sizes = sizes
---@type table<string, integer>
local byteSizes = {}

---@overload fun(name: string, elementType: "uint32_t", wanted: integer): ffi.array<ffi.uint32_t>
---@overload fun(name: string, elementType: "uint8_t", wanted: integer): ffi.array<ffi.uint8_t>
---@overload fun(name: string, elementType: "double", wanted: integer): ffi.array<ffi.double>
---@param name string
---@param elementType string
---@param wanted integer
---@return ffi.array<unknown>
local function grow(name, elementType, wanted)
	local sizeTable = sizes
	local columnTable = columns --[[@as table<string, ffi.array<unknown>>]]
	local length = sizeTable[name] or 0
	local current = columnTable[name]
	if wanted <= length then return assert(current) end
	-- Grow geometrically so a rising per-file maximum does not reallocate every column on
	-- each larger body. The arena is reused in place; the slack is bounded by the growth ratio.
	local size = length > 0 and length or 64
	while size < wanted do size = size + (size >> 2) + 1 end
	local width = ffi.sizeof(elementType)
	local oldBytes = length > 0 and (byteSizes[name] or ((length + 1) * width)) or 0
	local bytes = (size + 1) * width
	local oldPointer = length > 0 and ffi.cast("void*", current) or nil
	local raw = alloc.realloc(oldPointer, oldBytes, bytes)
	alloc.zero(raw, oldBytes, bytes - oldBytes)
	local fresh = ffi.cast(elementType .. "*", raw) --[[@as ffi.array<unknown>]]
	byteSizes[name] = bytes
	columnTable[name] = fresh
	sizeTable[name] = size
	return fresh
end

--- Reserve every pool for a body of `nodeCount` nodes, and reset every counter.
-- Drop the per-body columns when no document is open. They are sized for the largest body the
-- workspace checked; keeping them for the process lifetime is what made the first 4k-line file
-- cost tens of MiB after it closed.
---@return nil
function emit.release()
	for name, column in pairs(columns) do
		if column ~= nil then
			alloc.free(ffi.cast("void*", column), byteSizes[name] or 0)
			columns[name] = nil
			byteSizes[name] = nil
		end
	end
	capacity = 0
	reservedNodes = 0
	for name in pairs(sizes) do sizes[name] = nil end
end

--- Grow the persistent columns to a high-water node capacity before a slice lowers any body.
---@param nodeCount integer
---@return nil
function emit.reserveCapacity(nodeCount)
	if nodeCount > reservedNodes then emit.reserve(nodeCount, 1) end
end

---@param nodeCount integer
---@param nodeFirst integer
---@return nil
function emit.reserve(nodeCount, nodeFirst)
	local n = nodeCount < 1 and 1 or nodeCount
	if n > reservedNodes then
		reservedNodes = n
	else
		L.instrCount = 0
		L.operandCount = 0
		L.operandListCount = 0
		L.overflowCount = 0
		L.constantCount = 0
		L.blockCount = 0
		L.edgeCount = 0
		L.factCount = 0
		L.slotCount = 0
		L.bindingCount = 0
		L.upvalueCount = 0
		L.aliasCount = 0
		L.childCount = 0
		L.loopCount = 0
		L.succCount = 0
		L.tempTop = 0
		L.localHigh = 0
		L.block = 0
		L.freeTop = 0
		L.scopeTop = 0
		L.bindScopeTop = 0
		L.nodeFirst = nodeFirst
		emit.fieldRefCount = 0
		if nodeCount > 0 then ffi.fill(columns.instrOfNode, nodeCount * 4) end
		return
	end
	local instrCap = 4 * n + 64
	local operandCap = 4 * n + 64
	local constantCap = n + 64
	local blockCap = 2 * n + 64
	local edgeCap = 6 * n + 128
	local factCap = 16 * n + 128
	local slotCap = 3 * n + 128
	local bindingCap = 2 * n + 64
	local miscCap = 2 * n + 64
	local loopCap = n + 64
	columns.op = grow("op", "uint8_t", instrCap)
	columns.dst = grow("dst", "uint32_t", instrCap)
	columns.a = grow("a", "uint32_t", instrCap)
	columns.b = grow("b", "uint32_t", instrCap)
	columns.c = grow("c", "uint32_t", instrCap)
	columns.node = grow("node", "uint32_t", instrCap)
	columns.decl = grow("decl", "uint32_t", instrCap)
	columns.callOf = grow("callOf", "uint32_t", instrCap)
	columns.closureStart = grow("closureStart", "uint32_t", instrCap)
	columns.instrFlags = grow("instrFlags", "uint32_t", instrCap)
	columns.argMap = grow("argMap", "uint32_t", instrCap)
	columns.argFacts = grow("argFacts", "uint32_t", instrCap)
	columns.operands = grow("operands", "uint32_t", operandCap)
	columns.overflowStart = grow("overflowStart", "uint32_t", 64)
	columns.overflowLen = grow("overflowLen", "uint32_t", 64)
	columns.constKind = grow("constKind", "uint8_t", constantCap)
	columns.constNumber = grow("constNumber", "double", constantCap)
	columns.constString = grow("constString", "uint32_t", constantCap)
	columns.constText = grow("constText", "uint32_t", constantCap)
	columns.blockFirst = grow("blockFirst", "uint32_t", blockCap)
	columns.blockLast = grow("blockLast", "uint32_t", blockCap)
	columns.blockTerminator = grow("blockTerminator", "uint32_t", blockCap)
	columns.blockLoopEnd = grow("blockLoopEnd", "uint32_t", blockCap)
	columns.blockSuccStart = grow("blockSuccStart", "uint32_t", blockCap)
	columns.blockSuccLen = grow("blockSuccLen", "uint32_t", blockCap)
	columns.blockPredStart = grow("blockPredStart", "uint32_t", blockCap)
	columns.blockPredLen = grow("blockPredLen", "uint32_t", blockCap)
	columns.blockBackStart = grow("blockBackStart", "uint32_t", blockCap)
	columns.blockBackLen = grow("blockBackLen", "uint32_t", blockCap)
	columns.blockLiveTop = grow("blockLiveTop", "uint32_t", blockCap)
	columns.blockFlags = grow("blockFlags", "uint32_t", blockCap)
	columns.blockSucc = grow("blockSucc", "uint32_t", edgeCap)
	columns.blockPred = grow("blockPred", "uint32_t", edgeCap)
	columns.blockBack = grow("blockBack", "uint32_t", edgeCap)
	columns.edgeFrom = grow("edgeFrom", "uint32_t", edgeCap)
	columns.edgeTo = grow("edgeTo", "uint32_t", edgeCap)
	columns.edgeKind = grow("edgeKind", "uint32_t", edgeCap)
	columns.edgeFactStart = grow("edgeFactStart", "uint32_t", edgeCap)
	columns.edgeFactLen = grow("edgeFactLen", "uint32_t", edgeCap)
	columns.edgeInstr = grow("edgeInstr", "uint32_t", edgeCap)
	columns.factKind = grow("factKind", "uint32_t", factCap)
	columns.factSlot = grow("factSlot", "uint32_t", factCap)
	columns.factField = grow("factField", "uint32_t", factCap)
	columns.factValue = grow("factValue", "uint32_t", factCap)
	columns.factAux = grow("factAux", "uint32_t", factCap)
	columns.slotName = grow("slotName", "uint32_t", slotCap)
	columns.slotNode = grow("slotNode", "uint32_t", slotCap)
	columns.slotDecl = grow("slotDecl", "uint32_t", slotCap)
	columns.slotStart = grow("slotStart", "uint32_t", slotCap)
	columns.slotStop = grow("slotStop", "uint32_t", slotCap)
	columns.slotAnnot = grow("slotAnnot", "uint32_t", slotCap)
	columns.slotFieldBase = grow("slotFieldBase", "uint32_t", slotCap)
	columns.slotFieldName = grow("slotFieldName", "uint32_t", slotCap)
	columns.slotFlags = grow("slotFlags", "uint32_t", slotCap)
	if emit.fieldSlotCapacity < slotCap then
		emit.fieldSlotCapacity = slotCap
		emit.fieldSlots = ffi.new("int32_t[?]", slotCap + 1)
	end
	columns.bindingSlot = grow("bindingSlot", "uint32_t", bindingCap)
	columns.bindingDecl = grow("bindingDecl", "uint32_t", bindingCap)
	columns.bindingFirst = grow("bindingFirst", "uint32_t", bindingCap)
	columns.bindingLast = grow("bindingLast", "uint32_t", bindingCap)
	columns.bindingName = grow("bindingName", "uint32_t", bindingCap)
	columns.bindingNode = grow("bindingNode", "uint32_t", bindingCap)
	columns.bindingFlags = grow("bindingFlags", "uint32_t", bindingCap)
	columns.bindingAnnot = grow("bindingAnnot", "uint32_t", bindingCap)
	columns.bindingAnnotStart = grow("bindingAnnotStart", "uint32_t", bindingCap)
	columns.bindingAnnotStop = grow("bindingAnnotStop", "uint32_t", bindingCap)
	columns.upDecl = grow("upDecl", "uint32_t", miscCap)
	columns.upDeclStart = grow("upDeclStart", "uint32_t", miscCap)
	columns.upDepth = grow("upDepth", "uint32_t", miscCap)
	columns.upFlags = grow("upFlags", "uint32_t", miscCap)
	columns.aliasSlot = grow("aliasSlot", "uint32_t", miscCap)
	columns.aliasNode = grow("aliasNode", "uint32_t", miscCap)
	columns.aliasInstr = grow("aliasInstr", "uint32_t", miscCap)
	columns.aliasTrueStart = grow("aliasTrueStart", "uint32_t", miscCap)
	columns.aliasTrueLen = grow("aliasTrueLen", "uint32_t", miscCap)
	columns.aliasFalseStart = grow("aliasFalseStart", "uint32_t", miscCap)
	columns.aliasFalseLen = grow("aliasFalseLen", "uint32_t", miscCap)
	columns.childNode = grow("childNode", "uint32_t", miscCap)
	columns.childStart = grow("childStart", "uint32_t", miscCap)
	columns.childStop = grow("childStop", "uint32_t", miscCap)
	columns.childInstr = grow("childInstr", "uint32_t", miscCap)
	columns.loopKind = grow("loopKind", "uint32_t", loopCap)
	columns.loopNode = grow("loopNode", "uint32_t", loopCap)
	columns.loopHeader = grow("loopHeader", "uint32_t", loopCap)
	columns.loopExit = grow("loopExit", "uint32_t", loopCap)
	columns.loopLatchStart = grow("loopLatchStart", "uint32_t", loopCap)
	columns.loopLatchLen = grow("loopLatchLen", "uint32_t", loopCap)
	columns.latches = grow("latches", "uint32_t", edgeCap)
	columns.envBlocks = grow("envBlocks", "uint32_t", blockCap)
	columns.instrOfNode = grow("instrOfNode", "uint32_t", 2 * n + 8)
	columns.freeSlot = grow("freeSlot", "uint32_t", slotCap)
	columns.slotFree = grow("slotFree", "uint32_t", slotCap)
	columns.scopeStart = grow("scopeStart", "uint32_t", slotCap)
	columns.bindScopeStart = grow("bindScopeStart", "uint32_t", slotCap)
	columns.upvalueDecl = grow("upvalueDecl", "uint32_t", miscCap)
	columns.planDecl = grow("planDecl", "uint32_t", miscCap)
	columns.rpo = grow("rpo", "uint32_t", blockCap)
	columns.tempStart = grow("tempStart", "uint32_t", slotCap)
	capacity = instrCap
	L.instrCount = 0
	L.operandCount = 0
	L.operandListCount = 0
	L.overflowCount = 0
	L.constantCount = 0
	L.blockCount = 0
	L.edgeCount = 0
	L.factCount = 0
	L.slotCount = 0
	L.bindingCount = 0
	L.upvalueCount = 0
	L.aliasCount = 0
	L.childCount = 0
	L.loopCount = 0
	L.succCount = 0
	L.tempTop = 0
	L.localHigh = 0
	L.block = 0
	L.freeTop = 0
	L.scopeTop = 0
	L.bindScopeTop = 0
	L.nodeFirst = nodeFirst
	emit.fieldRefCount = 0
	if nodeCount > 0 then ffi.fill(columns.instrOfNode, nodeCount * 4) else columns.instrOfNode[0] = 0 end
end

---@return lye.lower.Columns
function emit.columns()
	return columns
end

---@return lye.lower.PoolCounts
function emit.counts()
	return {
		instrCount = L.instrCount,
		operandCount = L.operandCount,
		operandListCount = L.operandListCount,
		overflowCount = L.overflowCount,
		constantCount = L.constantCount,
		blockCount = L.blockCount,
		edgeCount = L.edgeCount,
		factCount = L.factCount,
		slotCount = L.slotCount,
		localHigh = L.localHigh,
		bindingCount = L.bindingCount,
		upvalueCount = L.upvalueCount,
		aliasCount = L.aliasCount,
		childCount = L.childCount,
		loopCount = L.loopCount,
		latchCount = 0,
		succCount = L.succCount,
		predCount = 0,
		backCount = 0,
		envCount = 0,
		envBlockCount = 0,
		entry = 0,
		nodeCount = 0,
	}
end

--- Emit one instruction and return its 1-based index.
---@param op integer
---@param dst integer
---@param a integer
---@param b integer
---@param c integer
---@param node integer
---@return integer
function emit.emit(op, dst, a, b, c, node)
	local index = L.instrCount + 1
	L.instrCount = index
	columns.op[index] = op
	columns.dst[index] = dst
	columns.a[index] = a
	columns.b[index] = b
	columns.c[index] = c
	columns.node[index] = node
	columns.decl[index] = 0
	columns.callOf[index] = 0
	columns.closureStart[index] = 0
	columns.instrFlags[index] = 0
	columns.argMap[index] = 0
	columns.argFacts[index] = 0
	return index
end

--- Emit an instruction that names a declaration (GETUPVALUE/SETUPVALUE).
---@param op integer
---@param dst integer
---@param a integer
---@param b integer
---@param c integer
---@param node integer
---@param decl integer
---@return integer
function emit.emitDecl(op, dst, a, b, c, node, decl)
	local index = emit.emit(op, dst, a, b, c, node)
	columns.decl[index] = decl
	return index
end

---@param node integer
---@param instruction integer
---@return nil
function emit.nodeInstr(node, instruction)
	columns.instrOfNode[node - L.nodeFirst] = instruction
end

--- Add a constant, reusing the index of an equal one. Constants are few per body; the linear
--- scan replaces the per-body hash tables the old IR kept.
---@param kind integer
---@param number number
---@param stringId integer
---@param textId integer
---@return integer
function emit.constant(kind, number, stringId, textId)
	local count = L.constantCount
	local kinds, numbers, strings, texts = columns.constKind, columns.constNumber,
		columns.constString, columns.constText
	for index = 1, count do
		if kinds[index] == kind then
			if kind == ops.K_NUMBER then
				if numbers[index] == number then return index end
			elseif strings[index] == stringId and texts[index] == textId then
				return index
			end
		end
	end
	local index = count + 1
	L.constantCount = index
	kinds[index] = kind
	numbers[index] = kind == ops.K_NUMBER and number or 0
	strings[index] = stringId
	texts[index] = textId
	return index
end

--- Start an operand list.
---@return integer
function emit.listStart()
	return L.operandCount + 1
end

---@param entry integer
---@return nil
function emit.listPush(entry)
	local index = L.operandCount + 1
	L.operandCount = index
	columns.operands[index] = entry
end

--- Finish an operand list and return its packed word.
---@param start integer
---@return integer
function emit.listCommit(start)
	local length = L.operandCount - start + 1
	if length > ops.LIST_LENGTH_MASK then
		local index = L.overflowCount + 1
		local sizeTable = sizes
		if index > (sizeTable.overflowStart or 0) then error("operand list overflow") end
		L.overflowCount = index
		columns.overflowStart[index] = start
		columns.overflowLen[index] = length
		return ops.LIST_OVERFLOW | index
	end
	return start * 256 + length
end

---@param kind integer
---@param slot integer
---@param field integer
---@param value integer
---@param aux integer
---@return integer
function emit.fact(kind, slot, field, value, aux)
	local index = L.factCount + 1
	L.factCount = index
	columns.factKind[index] = kind
	columns.factSlot[index] = slot
	columns.factField[index] = field
	columns.factValue[index] = value
	columns.factAux[index] = aux
	return index
end

---@return integer
function emit.factTop()
	return L.factCount
end

--- Append the facts of one range after another and return the new range.
---@param firstStart integer
---@param firstLength integer
---@param secondStart integer
---@param secondLength integer
---@return integer
---@return integer
function emit.concatFacts(firstStart, firstLength, secondStart, secondLength)
	local start = L.factCount + 1
	local kind, slot, field, value, aux =
		columns.factKind, columns.factSlot, columns.factField, columns.factValue, columns.factAux
	for offset = 0, firstLength - 1 do
		local at = firstStart + offset
		emit.fact(kind[at], slot[at], field[at], value[at], aux[at])
	end
	for offset = 0, secondLength - 1 do
		local at = secondStart + offset
		emit.fact(kind[at], slot[at], field[at], value[at], aux[at])
	end
	return start, firstLength + secondLength
end

--- The facts both ranges guarantee.
---@param leftStart integer
---@param leftLength integer
---@param rightStart integer
---@param rightLength integer
---@return integer
---@return integer
function emit.intersectFacts(leftStart, leftLength, rightStart, rightLength)
	local start = L.factCount + 1
	local kind, slot, field, value, aux =
		columns.factKind, columns.factSlot, columns.factField, columns.factValue, columns.factAux
	local length = 0
	for offset = 0, leftLength - 1 do
		local at = leftStart + offset
		for rightOffset = 0, rightLength - 1 do
			local right = rightStart + rightOffset
			if kind[right] == kind[at] and slot[right] == slot[at]
				and field[right] == field[at] and value[right] == value[at]
				and aux[right] == aux[at] then
				emit.fact(kind[at], slot[at], field[at], value[at], aux[at])
				length = length + 1
				break
			end
		end
	end
	return start, length
end

---@return integer
function emit.newBlock()
	local id = L.blockCount + 1
	L.blockCount = id
	columns.blockFirst[id] = 0
	columns.blockLast[id] = 0
	columns.blockTerminator[id] = 0
	columns.blockLoopEnd[id] = 0
	columns.blockSuccStart[id] = 0
	columns.blockSuccLen[id] = 0
	columns.blockPredStart[id] = 0
	columns.blockPredLen[id] = 0
	columns.blockBackStart[id] = 0
	columns.blockBackLen[id] = 0
	columns.blockFlags[id] = 0
	columns.blockLiveTop[id] = L.localHigh
	return id
end

---@param block integer
---@param liveTop integer
---@return nil
function emit.startBlock(block, liveTop)
	if columns.blockFirst[block] == 0 then
		columns.blockFirst[block] = L.instrCount + 1
		columns.blockLiveTop[block] = liveTop
	end
	L.block = block
end

---@param block integer
---@param instruction integer
---@return nil
function emit.endBlock(block, instruction)
	columns.blockLast[block] = L.instrCount
	columns.blockTerminator[block] = instruction
	L.block = 0
end

---@param from integer
---@param to integer
---@param kind integer
---@param factStart integer
---@param factLength integer
---@param instruction integer
---@return integer
function emit.addEdge(from, to, kind, factStart, factLength, instruction)
	local index = L.edgeCount + 1
	L.edgeCount = index
	columns.edgeFrom[index] = from
	columns.edgeTo[index] = to
	columns.edgeKind[index] = kind
	columns.edgeFactStart[index] = factStart
	columns.edgeFactLen[index] = factLength
	columns.edgeInstr[index] = instruction
	if columns.blockFlags[to] & ops.BLOCK_LOOP_HEADER ~= 0 then
		columns.edgeKind[index] = ops.EK_BACK
	end
	local succIndex = L.succCount + 1
	L.succCount = succIndex
	columns.blockSucc[succIndex] = index
	if columns.blockSuccLen[from] == 0 then columns.blockSuccStart[from] = succIndex end
	columns.blockSuccLen[from] = columns.blockSuccLen[from] + 1
	return index
end

---@param kind integer
---@param node integer
---@param header integer
---@param exit integer
---@return integer
function emit.addLoop(kind, node, header, exit)
	local index = L.loopCount + 1
	L.loopCount = index
	columns.loopKind[index] = kind
	columns.loopNode[index] = node
	columns.loopHeader[index] = header
	columns.loopExit[index] = exit
	columns.loopLatchStart[index] = 0
	columns.loopLatchLen[index] = 0
	columns.blockFlags[header] = columns.blockFlags[header] | ops.BLOCK_LOOP_HEADER
	return index
end

---@param name integer
---@param node integer
---@param decl integer
---@param flags integer
---@param annot integer
---@param fieldBase integer
---@param fieldName integer
---@return lye.SlotId
function emit.newSlot(name, node, decl, flags, annot, fieldBase, fieldName)
	local index = L.slotCount + 1
	L.slotCount = index
	if flags & ops.SLOT_FIELDREF ~= 0 then
		-- A pseudo slot is created in the middle of emission, after some temps were reserved.
		-- The temp cursor has to move past it, or the next temp is handed this slot's id.
		if index > L.tempTop then L.tempTop = index end
		local at = emit.fieldRefCount + 1
		emit.fieldRefCount = at
		if at > emit.fieldSlotCapacity then
			local size = emit.fieldSlotCapacity > 0 and emit.fieldSlotCapacity or 64
			while size < at do size = size * 2 end
			local fresh = ffi.new("int32_t[?]", size + 1)
			ffi.copy(fresh, emit.fieldSlots, (at - 1) * 4)
			emit.fieldSlots = fresh
			emit.fieldSlotCapacity = size
		end
		emit.fieldSlots[at] = index
	end
	columns.slotName[index] = name
	columns.slotNode[index] = node
	columns.slotDecl[index] = decl
	columns.slotStart[index] = 0
	columns.slotStop[index] = 0
	columns.slotAnnot[index] = annot
	columns.slotFieldBase[index] = fieldBase
	columns.slotFieldName[index] = fieldName
	columns.slotFlags[index] = flags
	return index --[[@as lye.SlotId]]
end

---@param slot integer
---@param name integer
---@param node integer
---@param decl integer
---@param flags integer
---@param annot integer
---@param fieldBase integer
---@param fieldName integer
---@return nil
function emit.setSlot(slot, name, node, decl, flags, annot, fieldBase, fieldName)
	columns.slotName[slot] = name
	columns.slotNode[slot] = node
	columns.slotDecl[slot] = decl
	columns.slotAnnot[slot] = annot
	columns.slotFieldBase[slot] = fieldBase
	columns.slotFieldName[slot] = fieldName
	columns.slotFlags[slot] = flags
end

---@param slot integer
---@param first integer
---@param last integer
---@return nil
function emit.extendSlot(slot, first, last)
	local starts, stops = columns.slotStart, columns.slotStop
	if starts[slot] == 0 or (first > 0 and first < starts[slot]) then starts[slot] = first end
	if last > stops[slot] then stops[slot] = last end
end

---@param slot integer
---@return integer
function emit.slotFlags(slot)
	return columns.slotFlags[slot]
end


---@param slot integer
---@return integer
function emit.slotName(slot)
	return columns.slotName[slot]
end


---@param slot integer
---@param node integer
---@param decl integer
---@param flags integer
---@param annot integer
---@param annotStart integer
---@param annotStop integer
---@param name integer
---@return integer
function emit.addBinding(slot, node, decl, flags, annot, annotStart, annotStop, name)
	local index = L.bindingCount + 1
	L.bindingCount = index
	columns.bindingSlot[index] = slot
	columns.bindingDecl[index] = decl
	columns.bindingFirst[index] = 0
	columns.bindingLast[index] = 0
	columns.bindingName[index] = name
	columns.bindingNode[index] = node
	columns.bindingFlags[index] = flags
	columns.bindingAnnot[index] = annot
	columns.bindingAnnotStart[index] = annotStart
	columns.bindingAnnotStop[index] = annotStop
	return index
end


---@param binding integer
---@param first integer
---@return nil
function emit.setBindingFirst(binding, first)
	if columns.bindingFirst[binding] == 0 then columns.bindingFirst[binding] = first end
end

---@param binding integer
---@param last integer
---@return nil
function emit.setBindingLast(binding, last)
	columns.bindingLast[binding] = last
end

---@param decl integer
---@param declStart integer
---@param depth integer
---@param isWrite boolean
---@return integer
function emit.upvalueFor(decl, declStart, depth, isWrite)
	local decls, starts, depths, flags =
		columns.upDecl, columns.upDeclStart, columns.upDepth, columns.upFlags
	for index = 1, L.upvalueCount do
		if decls[index] == decl then
			if isWrite then flags[index] = flags[index] | ops.UP_WRITE else flags[index] = flags[index] | ops.UP_READ end
			return index
		end
	end
	local index = L.upvalueCount + 1
	L.upvalueCount = index
	decls[index] = decl
	starts[index] = declStart
	depths[index] = depth
	flags[index] = isWrite and ops.UP_WRITE or ops.UP_READ
	return index
end

---@param slot integer
---@param node integer
---@param instruction integer
---@param trueStart integer
---@param trueLength integer
---@param falseStart integer
---@param falseLength integer
---@return integer
function emit.addAlias(slot, node, instruction, trueStart, trueLength, falseStart, falseLength)
	local index = L.aliasCount + 1
	L.aliasCount = index
	columns.aliasSlot[index] = slot
	columns.aliasNode[index] = node
	columns.aliasInstr[index] = instruction
	columns.aliasTrueStart[index] = trueStart
	columns.aliasTrueLen[index] = trueLength
	columns.aliasFalseStart[index] = falseStart
	columns.aliasFalseLen[index] = falseLength
	return index
end

---@param node integer
---@param start integer
---@param stop integer
---@param instruction integer
---@return integer
function emit.addChild(node, start, stop, instruction)
	local index = L.childCount + 1
	L.childCount = index
	columns.childNode[index] = node
	columns.childStart[index] = start
	columns.childStop[index] = stop
	columns.childInstr[index] = instruction
	return index
end

---@param node integer
---@return integer
function emit.instrOf(node)
	return columns.instrOfNode[node - L.nodeFirst]
end

---@param instruction integer
---@param callInstruction integer
---@return nil
function emit.setCallOf(instruction, callInstruction)
	columns.callOf[instruction] = callInstruction
end

---@param instruction integer
---@param flag integer
---@return nil
function emit.orInstrFlag(instruction, flag)
	columns.instrFlags[instruction] = columns.instrFlags[instruction] | flag
end

---@param instruction integer
---@param list integer
---@return nil
function emit.setArgMap(instruction, list)
	columns.argMap[instruction] = list
end

---@param instruction integer
---@param list integer
---@return nil
function emit.setArgFacts(instruction, list)
	columns.argFacts[instruction] = list
end

---@param instruction integer
---@param value integer
---@return nil
function emit.setA(instruction, value)
	columns.a[instruction] = value
end

---@param instruction integer
---@param value integer
---@return nil
function emit.setB(instruction, value)
	columns.b[instruction] = value
end





---@param index integer
---@return integer
function emit.scopeStartAt(index)
	return columns.scopeStart[index]
end

---@param index integer
---@param value integer
---@return nil
function emit.setBindScopeStart(index, value)
	columns.bindScopeStart[index] = value
end

---@param index integer
---@return integer
function emit.bindScopeStartAt(index)
	return columns.bindScopeStart[index]
end




---@param body lye.lower.Body
---@param nodeCount integer
---@return nil
function emit.commit(body, nodeCount)
	local counts = emit.counts()
	counts.nodeCount = nodeCount
	ir.commit(body, columns, counts)
end

emit.capacity = capacity

return emit
