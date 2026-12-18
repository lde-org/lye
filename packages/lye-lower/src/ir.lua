--[[
	The committed form of one lowered body: a right-sized FFI buffer per body, with every
	column the checker reads named here.

	The lowering pools are reserved once and reused across bodies; `commit` copies their used
	prefix into one word buffer (and one byte buffer for the `u8` columns), so a body holds no
	reference to the tree, to another body or to the lowering scratch.

	`finish` computes the control-flow facts the checker reads: reverse post-order (the block
	numbers are remapped so RPO is the identity), the saved-environment rule, joins, loop ends
	and predecessor lists.

	An `OP_CLOSURE` names the function it creates by the parser's function node id in `c`; the
	node stays the stable handle, never a body index. The same function's source byte is in
	`closureStart[instruction]` (0 on every other instruction), and a body's own function node
	starts at `fnStart` (0 for the chunk). A consumer maps a closure to its source location with
	one column read and never has to walk the tree.

	`instrFlags` carries `ops.INSTR_SAFE` on a GETFIELD/GETINDEX/CALL/CALLM that safe navigation
	(`a?.b`, `a?:m()`) produced; the nil guard itself is already an explicit BRANCH, so the flag
	only says where the guard came from. A CALL/CALLM `argMap` is an operand list of
	(node, position) pairs, parallel to its argument list: two entries per operand, the argument
	tree node id and the parameter position (1 is the receiver of a method call). A vararg or
	multi-value argument contributes one pair at the position where its expansion starts.
]]

local ffi = require("ffi")
local ops = require("lye-lower.ops")

ffi.cdef[[
	struct lye_lower_block {
		uint32_t first, last, terminator, loopEnd;
		uint32_t succStart, succLen, predStart, predLen, backStart, backLen;
		uint32_t liveTop, flags, start, stop;

	};
	struct lye_lower_edge {
		uint32_t from, to, kind, factStart, factLen, instr;
	};
	struct lye_lower_fact {
		uint32_t kind, slot, field, value, aux;
	};
	struct lye_lower_slot {
		uint32_t name, node, decl, start, stop, annot, fieldBase, fieldName, flags;
	};
	struct lye_lower_binding {
		uint32_t slot, decl, first, last, name, node, flags, annot, annotStart, annotStop;
	};
	struct lye_lower_upvalue {
		uint32_t decl, declStart, depth, flags;
	};
	struct lye_lower_alias {
		uint32_t slot, node, instr, trueStart, trueLen, falseStart, falseLen;
	};
	struct lye_lower_child {
		uint32_t node, start, stop, instr;
	};
	struct lye_lower_loop {
		uint32_t kind, node, header, exit, latchStart, latchLen;
	};
]]

-- `ffi.new` parses its type string on every call. A body's committed columns are twelve
-- variable-length arrays plus the block-level scratch in `finish`, so the parse ran that many
-- times per lowered body; a constructor built once does the same allocation without it. The
-- allocation still goes through `ffi.new`, so a test's guarded allocator replaces it.
local UINT8 = ffi.typeof("uint8_t[?]")
local UINT32 = ffi.typeof("uint32_t[?]")
local DOUBLE = ffi.typeof("double[?]")
local BLOCK = ffi.typeof("struct lye_lower_block[?]")
local EDGE = ffi.typeof("struct lye_lower_edge[?]")
local FACT = ffi.typeof("struct lye_lower_fact[?]")
local SLOT = ffi.typeof("struct lye_lower_slot[?]")
local BINDING = ffi.typeof("struct lye_lower_binding[?]")
local UPVALUE = ffi.typeof("struct lye_lower_upvalue[?]")
local ALIAS = ffi.typeof("struct lye_lower_alias[?]")
local CHILD = ffi.typeof("struct lye_lower_child[?]")
local LOOP = ffi.typeof("struct lye_lower_loop[?]")

---@class lye.lower.Body
---@field kind string "chunk" or "function"
---@field index integer body number assigned by lower.file
---@field fnNode integer the AST function node, or 0 for a chunk
---@field fnStart integer the start byte of `fnNode`, 0 for the chunk
---@field spanStart integer first source byte
---@field spanStop integer last source byte
---@field nodeFirst integer first AST node id of the body's range
---@field nodeCount integer nodes in the range
---@field text table<integer, string> tree string id -> text, only the ids this body uses
---@field instrCount integer
---@field op ffi.array<ffi.uint8_t> uint8 op per instruction
---@field dst ffi.array<ffi.uint32_t>
---@field a ffi.array<ffi.uint32_t>
---@field b ffi.array<ffi.uint32_t>
---@field c ffi.array<ffi.uint32_t>
---@field node ffi.array<ffi.uint32_t>
---@field decl ffi.array<ffi.uint32_t> declaration id for GETUPVALUE/SETUPVALUE
---@field callOf ffi.array<ffi.uint32_t> for OP_CLOSURE, the receiving CALL instruction
---@field closureStart ffi.array<ffi.uint32_t> start byte of the function node OP_CLOSURE.c names, 0 elsewhere
---@field instrFlags ffi.array<ffi.uint32_t> ops.INSTR_* bits per instruction, 0 elsewhere
---@field argMap ffi.array<ffi.uint32_t> for OP_CALL/OP_CALLM, an operand list of (node, position) pairs
---@field argFacts ffi.array<ffi.uint32_t> for OP_CALL/OP_CALLM, an operand list of (position, factStart, factLen) triples
---@field operandCount integer
---@field operands ffi.array<ffi.uint32_t>
---@field operandListCount integer
---@field overflowStart ffi.array<ffi.uint32_t>
---@field overflowLen ffi.array<ffi.uint32_t>
---@field constantCount integer
---@field constKind ffi.array<ffi.uint8_t>
---@field constNumber ffi.array<ffi.double>
---@field constString ffi.array<ffi.uint32_t>
---@field constText ffi.array<ffi.uint32_t>
---@field blockCount integer
---@field blocks ffi.array<lye_lower_block> struct lye_lower_block[] each block has its source span in start/stop
---@field blockSucc ffi.array<ffi.uint32_t> flat edge ids, per block ranges
---@field blockPred ffi.array<ffi.uint32_t>
---@field blockBack ffi.array<ffi.uint32_t>
---@field edgeCount integer
---@field edges ffi.array<lye_lower_edge> struct lye_lower_edge[]
---@field factCount integer
---@field facts ffi.array<lye_lower_fact> struct lye_lower_fact[]
---@field slotCount integer
---@field localHigh integer
---@field slots ffi.array<lye_lower_slot> struct lye_lower_slot[]
---@field bindingCount integer
---@field bindings ffi.array<lye_lower_binding> struct lye_lower_binding[]
---@field upvalueCount integer
---@field upvalues ffi.array<lye_lower_upvalue> struct lye_lower_upvalue[]
---@field aliasCount integer
---@field aliases ffi.array<lye_lower_alias> struct lye_lower_alias[]
---@field childCount integer
---@field children ffi.array<lye_lower_child> struct lye_lower_child[]
---@field loopCount integer
---@field loops ffi.array<lye_lower_loop> struct lye_lower_loop[]
---@field latchCount integer
---@field latches ffi.array<ffi.uint32_t>
---@field entry integer
---@field rpo ffi.array<ffi.uint32_t>
---@field envBlocks ffi.array<ffi.uint32_t>
---@field envBlockCount integer
---@field blockLiveStart ffi.array<ffi.uint32_t> per block: pool word offset of its entry slot list
---@field blockLiveLen ffi.array<ffi.uint32_t> per block: number of slots in its saved slice
---@field liveSlots ffi.array<ffi.uint32_t> the concatenated entry slot lists, in block order
---@field liveSlotCount integer total entries in `liveSlots`
---@field instrOfNode ffi.array<ffi.uint32_t>
---@field words ffi.array<ffi.uint32_t> the word buffer every pointer above points into
---@field bytes ffi.array<ffi.uint8_t> the byte buffer the u8 columns point into
---@field doubles ffi.array<ffi.double> the double buffer the number constants point into

---@class lye.lower.block
---@field first integer
---@field last integer
---@field terminator integer
---@field loopEnd integer
---@field succStart integer
---@field succLen integer
---@field predStart integer
---@field predLen integer
---@field backStart integer
---@field backLen integer
---@field liveTop integer
---@field flags integer

---@class lye.lower.edge
---@field from integer
---@field to integer
---@field kind integer
---@field factStart integer
---@field factLen integer
---@field instr integer

---@class lye.lower.fact
---@field kind integer
---@field slot integer
---@field field integer
---@field value integer
---@field aux integer

---@class lye.lower.slot
---@field name integer
---@field node integer
---@field decl integer
---@field start integer
---@field stop integer
---@field annot integer
---@field fieldBase integer
---@field fieldName integer
---@field flags integer

---@class lye.lower.binding
---@field slot integer
---@field decl integer
---@field first integer
---@field last integer
---@field name integer
---@field node integer
---@field flags integer
---@field annot integer
---@field annotStart integer
---@field annotStop integer

---@class lye.lower.upvalue
---@field decl integer
---@field declStart integer
---@field depth integer
---@field flags integer

---@class lye.lower.alias
---@field slot integer
---@field node integer
---@field instr integer
---@field trueStart integer
---@field trueLen integer
---@field falseStart integer
---@field falseLen integer

---@class lye.lower.child
---@field node integer
---@field start integer
---@field stop integer
---@field instr integer

---@class lye.lower.loop
---@field kind integer
---@field node integer
---@field header integer
---@field exit integer
---@field latchStart integer
---@field latchLen integer

local Body = {}
Body.__index = Body

---@param self lye.lower.Body
---@param index integer
---@return string
function Body:string(index)
	if index == 0 then return "" end
	return self.text[index] or ""
end

local ir = {}

local commitWord
local commitCursor = 1

---@param count integer
---@return ffi.array<ffi.uint32_t>
local function take(count)
	local pointer = ffi.cast("uint32_t*", commitWord + commitCursor - 1)
	commitCursor = commitCursor + count
	return pointer --[[@as ffi.array<ffi.uint32_t>]]
end


---@param kind string
---@param fnNode integer
---@param spanStart integer
---@param spanStop integer
---@param nodeFirst integer
---@param nodeCount integer
---@return lye.lower.Body
function ir.newBody(kind, fnNode, spanStart, spanStop, nodeFirst, nodeCount)
	local body = setmetatable({
		kind = kind,
		fnNode = fnNode,
		fnStart = fnNode ~= 0 and spanStart or 0,
		spanStart = spanStart,
		spanStop = spanStop,
		nodeFirst = nodeFirst,
		nodeCount = nodeCount,
		text = {},
		instrCount = 0,
		operandCount = 0,
		operandListCount = 0,
		constantCount = 0,
		blockCount = 0,
		edgeCount = 0,
		factCount = 0,
		slotCount = 0,
		localHigh = 0,
		bindingCount = 0,
		upvalueCount = 0,
		aliasCount = 0,
		childCount = 0,
		loopCount = 0,
		latchCount = 0,
		liveSlotCount = 0,
		entry = 0,
		envBlockCount = 0,
	}, Body)
	---@cast body lye.lower.Body
	return body
end

---@class lye.lower.Pool
---@field op ffi.array<ffi.uint8_t>
---@field dst ffi.array<ffi.uint32_t>
---@field a ffi.array<ffi.uint32_t>
---@field b ffi.array<ffi.uint32_t>
---@field c ffi.array<ffi.uint32_t>
---@field node ffi.array<ffi.uint32_t>
---@field decl ffi.array<ffi.uint32_t>
---@field callOf ffi.array<ffi.uint32_t>
---@field closureStart ffi.array<ffi.uint32_t>
---@field instrFlags ffi.array<ffi.uint32_t>
---@field argMap ffi.array<ffi.uint32_t>
---@field argFacts ffi.array<ffi.uint32_t>
---@field operands ffi.array<ffi.uint32_t>
---@field overflowStart ffi.array<ffi.uint32_t>
---@field overflowLen ffi.array<ffi.uint32_t>
---@field rpo ffi.array<ffi.uint32_t>
---@field constKind ffi.array<ffi.uint8_t>
---@field constNumber ffi.array<ffi.double>
---@field constString ffi.array<ffi.uint32_t>
---@field constText ffi.array<ffi.uint32_t>
---@field blockFirst ffi.array<ffi.uint32_t>
---@field blockLast ffi.array<ffi.uint32_t>
---@field blockTerminator ffi.array<ffi.uint32_t>
---@field blockLoopEnd ffi.array<ffi.uint32_t>
---@field blockSuccStart ffi.array<ffi.uint32_t>
---@field blockSuccLen ffi.array<ffi.uint32_t>
---@field blockPredStart ffi.array<ffi.uint32_t>
---@field blockPredLen ffi.array<ffi.uint32_t>
---@field blockBackStart ffi.array<ffi.uint32_t>
---@field blockBackLen ffi.array<ffi.uint32_t>
---@field blockLiveTop ffi.array<ffi.uint32_t>
---@field blockFlags ffi.array<ffi.uint32_t>
---@field blockSucc ffi.array<ffi.uint32_t>
---@field blockPred ffi.array<ffi.uint32_t>
---@field blockBack ffi.array<ffi.uint32_t>
---@field edgeFrom ffi.array<ffi.uint32_t>
---@field edgeTo ffi.array<ffi.uint32_t>
---@field edgeKind ffi.array<ffi.uint32_t>
---@field edgeFactStart ffi.array<ffi.uint32_t>
---@field edgeFactLen ffi.array<ffi.uint32_t>
---@field edgeInstr ffi.array<ffi.uint32_t>
---@field factKind ffi.array<ffi.uint32_t>
---@field factSlot ffi.array<ffi.uint32_t>
---@field factField ffi.array<ffi.uint32_t>
---@field factValue ffi.array<ffi.uint32_t>
---@field factAux ffi.array<ffi.uint32_t>
---@field slotName ffi.array<ffi.uint32_t>
---@field slotNode ffi.array<ffi.uint32_t>
---@field slotDecl ffi.array<ffi.uint32_t>
---@field slotStart ffi.array<ffi.uint32_t>
---@field slotStop ffi.array<ffi.uint32_t>
---@field slotAnnot ffi.array<ffi.uint32_t>
---@field slotFieldBase ffi.array<ffi.uint32_t>
---@field slotFieldName ffi.array<ffi.uint32_t>
---@field slotFlags ffi.array<ffi.uint32_t>
---@field bindingSlot ffi.array<ffi.uint32_t>
---@field bindingDecl ffi.array<ffi.uint32_t>
---@field bindingFirst ffi.array<ffi.uint32_t>
---@field bindingLast ffi.array<ffi.uint32_t>
---@field bindingName ffi.array<ffi.uint32_t>
---@field bindingNode ffi.array<ffi.uint32_t>
---@field bindingFlags ffi.array<ffi.uint32_t>
---@field bindingAnnot ffi.array<ffi.uint32_t>
---@field bindingAnnotStart ffi.array<ffi.uint32_t>
---@field bindingAnnotStop ffi.array<ffi.uint32_t>
---@field upDecl ffi.array<ffi.uint32_t>
---@field upDeclStart ffi.array<ffi.uint32_t>
---@field upDepth ffi.array<ffi.uint32_t>
---@field upFlags ffi.array<ffi.uint32_t>
---@field aliasSlot ffi.array<ffi.uint32_t>
---@field aliasNode ffi.array<ffi.uint32_t>
---@field aliasInstr ffi.array<ffi.uint32_t>
---@field aliasTrueStart ffi.array<ffi.uint32_t>
---@field aliasTrueLen ffi.array<ffi.uint32_t>
---@field aliasFalseStart ffi.array<ffi.uint32_t>
---@field aliasFalseLen ffi.array<ffi.uint32_t>
---@field childNode ffi.array<ffi.uint32_t>
---@field childStart ffi.array<ffi.uint32_t>
---@field childStop ffi.array<ffi.uint32_t>
---@field childInstr ffi.array<ffi.uint32_t>
---@field loopKind ffi.array<ffi.uint32_t>
---@field loopNode ffi.array<ffi.uint32_t>
---@field loopHeader ffi.array<ffi.uint32_t>
---@field loopExit ffi.array<ffi.uint32_t>
---@field loopLatchStart ffi.array<ffi.uint32_t>
---@field loopLatchLen ffi.array<ffi.uint32_t>
---@field latches ffi.array<ffi.uint32_t>
---@field envBlocks ffi.array<ffi.uint32_t>
---@field instrOfNode ffi.array<ffi.uint32_t>

---@class lye.lower.PoolCounts
---@field instrCount integer
---@field operandCount integer
---@field operandListCount integer
---@field constantCount integer
---@field blockCount integer
---@field edgeCount integer
---@field factCount integer
---@field slotCount integer
---@field localHigh integer
---@field bindingCount integer
---@field upvalueCount integer
---@field aliasCount integer
---@field childCount integer
---@field loopCount integer
---@field latchCount integer
---@field succCount integer
---@field predCount integer
---@field backCount integer
---@field envCount integer
---@field overflowCount integer
---@field entry integer
---@field nodeCount integer
---@field envBlockCount integer
---@field blockLiveStart ffi.array<ffi.uint32_t>? per block: pool word offset of its entry slot list
---@field blockLiveLen ffi.array<ffi.uint32_t>? per block: number of slots in its saved slice
---@field blockOrder ffi.array<ffi.uint32_t>? per new block number: the block number the scan created it under
---@field liveSlots ffi.array<ffi.uint32_t>? the concatenated entry slot lists, in block order
---@field liveSlotCount integer? total entries in `liveSlots`

--- Copy the used prefix of the lowering pools into a right-sized per-body buffer.
---@param body lye.lower.Body
---@param pool lye.lower.Pool
---@param counts lye.lower.PoolCounts
---@return nil
function ir.commit(body, pool, counts)
	local instrCount = counts.instrCount
	local operandCount = counts.operandCount
	local constantCount = counts.constantCount
	local blockCount = counts.blockCount
	local edgeCount = counts.edgeCount
	local factCount = counts.factCount
	local slotCount = counts.slotCount
	local bindingCount = counts.bindingCount
	local upvalueCount = counts.upvalueCount
	local aliasCount = counts.aliasCount
	local childCount = counts.childCount
	local loopCount = counts.loopCount
	local succCount = counts.succCount
	local predCount = counts.predCount
	local backCount = counts.backCount
	local latchCount = counts.latchCount
	local envCount = counts.envBlockCount
	local overflowCount = counts.overflowCount
	local nodeCount = counts.nodeCount
	local total = 11 * instrCount + operandCount + 2 * overflowCount + 2 * constantCount
		+ 12 * blockCount + 6 * edgeCount + 5 * factCount + 9 * slotCount
		+ 10 * bindingCount + 4 * upvalueCount + 7 * aliasCount + 4 * childCount
		+ 6 * loopCount + succCount + predCount + backCount + latchCount + envCount
		+ blockCount
	local words = ffi.new(UINT32, total + 32)
	local bytes = ffi.new(UINT8, instrCount + constantCount + 2)
	local doubles = ffi.new(DOUBLE, constantCount + 2)
	local nodeInstr = ffi.new(UINT32, nodeCount + 1)
	body.words, body.bytes, body.doubles = words, bytes, doubles
	body.instrOfNode = nodeInstr
	commitWord = ffi.cast("uint32_t*", words)
	commitCursor = 16
	body.op = ffi.cast("uint8_t*", bytes) --[[@as ffi.array<ffi.uint8_t>]]
	body.dst = take(instrCount)
	body.a = take(instrCount)
	body.b = take(instrCount)
	body.c = take(instrCount)
	body.node = take(instrCount)
	body.decl = take(instrCount)
	body.callOf = take(instrCount)
	body.closureStart = take(instrCount)
	body.instrFlags = take(instrCount)
	body.argMap = take(instrCount)
	body.argFacts = take(instrCount)
	body.operands = take(operandCount)
	body.overflowStart = take(overflowCount)
	body.overflowLen = take(overflowCount)
	body.constString = take(constantCount)
	body.constText = take(constantCount)
	body.blocks = ffi.new(BLOCK, blockCount + 1)
	body.edges = ffi.new(EDGE, edgeCount + 1)
	body.facts = ffi.new(FACT, factCount + 1)
	body.slots = ffi.new(SLOT, slotCount + 1)
	body.bindings = ffi.new(BINDING, bindingCount + 1)
	body.upvalues = ffi.new(UPVALUE, upvalueCount + 1)
	body.aliases = ffi.new(ALIAS, aliasCount + 1)
	body.children = ffi.new(CHILD, childCount + 1)
	body.loops = ffi.new(LOOP, loopCount + 1)
	body.blockSucc = take(succCount)
	body.blockPred = take(predCount)
	body.blockBack = take(backCount)
	body.latches = take(latchCount)
	body.envBlocks = take(envCount)
	body.rpo = take(blockCount)
	body.constKind = ffi.cast("uint8_t*", bytes + instrCount) --[[@as ffi.array<ffi.uint8_t>]]
	body.constNumber = ffi.cast("double*", doubles) --[[@as ffi.array<ffi.double>]]
	if instrCount > 0 then
		ffi.copy(body.op + 1, pool.op + 1, instrCount)
		ffi.copy(body.dst + 1, pool.dst + 1, instrCount * 4)
		ffi.copy(body.a + 1, pool.a + 1, instrCount * 4)
		ffi.copy(body.b + 1, pool.b + 1, instrCount * 4)
		ffi.copy(body.c + 1, pool.c + 1, instrCount * 4)
		ffi.copy(body.node + 1, pool.node + 1, instrCount * 4)
		ffi.copy(body.decl + 1, pool.decl + 1, instrCount * 4)
		ffi.copy(body.callOf + 1, pool.callOf + 1, instrCount * 4)
		ffi.copy(body.closureStart + 1, pool.closureStart + 1, instrCount * 4)
		ffi.copy(body.instrFlags + 1, pool.instrFlags + 1, instrCount * 4)
		ffi.copy(body.argMap + 1, pool.argMap + 1, instrCount * 4)
		ffi.copy(body.argFacts + 1, pool.argFacts + 1, instrCount * 4)
	end
	if constantCount > 0 then
		ffi.copy(body.constKind + 1, pool.constKind + 1, constantCount)
		ffi.copy(body.constNumber + 1, pool.constNumber + 1, constantCount * 8)
		ffi.copy(body.constString + 1, pool.constString + 1, constantCount * 4)
		ffi.copy(body.constText + 1, pool.constText + 1, constantCount * 4)
	end
	if operandCount > 0 then ffi.copy(body.operands + 1, pool.operands + 1, operandCount * 4) end
	if overflowCount > 0 then
		ffi.copy(body.overflowStart + 1, pool.overflowStart + 1, overflowCount * 4)
		ffi.copy(body.overflowLen + 1, pool.overflowLen + 1, overflowCount * 4)
	end
	local block = body.blocks
	for index = 1, blockCount do
		local held = block[index]
		held.first = pool.blockFirst[index]
		held.last = pool.blockLast[index]
		held.terminator = pool.blockTerminator[index]
		held.loopEnd = pool.blockLoopEnd[index]
		held.succStart = pool.blockSuccStart[index]
		held.succLen = pool.blockSuccLen[index]
		held.predStart = pool.blockPredStart[index]
		held.predLen = pool.blockPredLen[index]
		held.backStart = pool.blockBackStart[index]
		held.backLen = pool.blockBackLen[index]
		held.liveTop = pool.blockLiveTop[index]
		held.flags = pool.blockFlags[index]
		held.start = 0
		held.stop = 0
	end
	local edge = body.edges
	for index = 1, edgeCount do
		local held = edge[index]
		held.from = pool.edgeFrom[index]
		held.to = pool.edgeTo[index]
		held.kind = pool.edgeKind[index]
		held.factStart = pool.edgeFactStart[index]
		held.factLen = pool.edgeFactLen[index]
		held.instr = pool.edgeInstr[index]
	end
	local fact = body.facts
	for index = 1, factCount do
		local held = fact[index]
		held.kind = pool.factKind[index]
		held.slot = pool.factSlot[index]
		held.field = pool.factField[index]
		held.value = pool.factValue[index]
		held.aux = pool.factAux[index]
	end
	local slot = body.slots
	for index = 1, slotCount do
		local held = slot[index]
		held.name = pool.slotName[index]
		held.node = pool.slotNode[index]
		held.decl = pool.slotDecl[index]
		held.start = pool.slotStart[index]
		held.stop = pool.slotStop[index]
		held.annot = pool.slotAnnot[index]
		held.fieldBase = pool.slotFieldBase[index]
		held.fieldName = pool.slotFieldName[index]
		held.flags = pool.slotFlags[index]
	end
	local binding = body.bindings
	for index = 1, bindingCount do
		local held = binding[index]
		held.slot = pool.bindingSlot[index]
		held.decl = pool.bindingDecl[index]
		held.first = pool.bindingFirst[index]
		held.last = pool.bindingLast[index]
		held.name = pool.bindingName[index]
		held.node = pool.bindingNode[index]
		held.flags = pool.bindingFlags[index]
		held.annot = pool.bindingAnnot[index]
		held.annotStart = pool.bindingAnnotStart[index]
		held.annotStop = pool.bindingAnnotStop[index]
	end
	local upvalue = body.upvalues
	for index = 1, upvalueCount do
		local held = upvalue[index]
		held.decl = pool.upDecl[index]
		held.declStart = pool.upDeclStart[index]
		held.depth = pool.upDepth[index]
		held.flags = pool.upFlags[index]
	end
	local alias = body.aliases
	for index = 1, aliasCount do
		local held = alias[index]
		held.slot = pool.aliasSlot[index]
		held.node = pool.aliasNode[index]
		held.instr = pool.aliasInstr[index]
		held.trueStart = pool.aliasTrueStart[index]
		held.trueLen = pool.aliasTrueLen[index]
		held.falseStart = pool.aliasFalseStart[index]
		held.falseLen = pool.aliasFalseLen[index]
	end
	local child = body.children
	for index = 1, childCount do
		local held = child[index]
		held.node = pool.childNode[index]
		held.start = pool.childStart[index]
		held.stop = pool.childStop[index]
		held.instr = pool.childInstr[index]
	end
	local loop = body.loops
	for index = 1, loopCount do
		local held = loop[index]
		held.kind = pool.loopKind[index]
		held.node = pool.loopNode[index]
		held.header = pool.loopHeader[index]
		held.exit = pool.loopExit[index]
		held.latchStart = pool.loopLatchStart[index]
		held.latchLen = pool.loopLatchLen[index]
	end
	if succCount > 0 then ffi.copy(body.blockSucc + 1, pool.blockSucc + 1, succCount * 4) end
	if predCount > 0 then ffi.copy(body.blockPred + 1, pool.blockPred + 1, predCount * 4) end
	if backCount > 0 then ffi.copy(body.blockBack + 1, pool.blockBack + 1, backCount * 4) end
	if latchCount > 0 then ffi.copy(body.latches + 1, pool.latches + 1, latchCount * 4) end
	if envCount > 0 then ffi.copy(body.envBlocks + 1, pool.envBlocks + 1, envCount * 4) end
	if blockCount > 0 then ffi.copy(body.rpo + 1, pool.rpo + 1, blockCount * 4) end
	for index = 0, nodeCount - 1 do nodeInstr[index] = pool.instrOfNode[index] end
	body.instrCount = instrCount
	body.operandCount = operandCount
	body.operandListCount = counts.operandListCount
	body.constantCount = constantCount
	body.blockCount = blockCount
	body.edgeCount = edgeCount
	body.factCount = factCount
	body.slotCount = slotCount
	body.bindingCount = bindingCount
	body.upvalueCount = upvalueCount
	body.aliasCount = aliasCount
	body.childCount = childCount
	body.loopCount = loopCount
	body.latchCount = latchCount
	body.entry = counts.entry
	body.envBlockCount = envCount
	body.localHigh = counts.localHigh
end


--- Compute RPO, remap every block reference so `rpo[i] == i`, then compute predecessor
--- lists, joins, loop ends and the saved-environment flag rule.
---@param pool lye.lower.Pool
---@param counts lye.lower.PoolCounts
---@return nil
function ir.finish(pool, counts)
	local blockCount = counts.blockCount
	local edgeCount = counts.edgeCount
	if blockCount == 0 then return end
	local first = pool.blockFirst
	local succStart, succLen = pool.blockSuccStart, pool.blockSuccLen
	local edgeTo = pool.edgeTo
	local succPool = pool.blockSucc
	-- Iterative DFS from the entry, in successor order, to get reverse post-order. A loop
	-- header visits its exit first: a block finished earlier lands later in RPO, so the exit
	-- path follows the whole loop and `[header, loopEnd]` holds exactly the loop's blocks.
	local exitOf = ffi.new(UINT32, blockCount + 1)
	for loop = 1, counts.loopCount do
		local header, exit = pool.loopHeader[loop], pool.loopExit[loop]
		for index = 1, succLen[header] do
			if edgeTo[succPool[succStart[header] + index - 1]] == exit then exitOf[header] = exit end
		end
	end
	local seen = ffi.new(UINT8, blockCount + 1)
	local stack = ffi.new(UINT32, blockCount + 2)
	local stackNext = ffi.new(UINT32, blockCount + 2)
	local post = ffi.new(UINT32, blockCount + 1)
	local postCount = 0
	local top = 1
	stack[1] = counts.entry
	stackNext[1] = 1
	seen[counts.entry] = 1
	while top > 0 do
		local block = stack[top]
		local next = stackNext[top]
		local exit = exitOf[block]
		if exit ~= 0 and seen[exit] == 0 then
			seen[exit] = 1
			top = top + 1
			stack[top] = exit
			stackNext[top] = 1
		elseif next <= succLen[block] then
			stackNext[top] = next + 1
			local to = edgeTo[succPool[succStart[block] + (succLen[block] - next)]]
			if seen[to] == 0 then
				seen[to] = 1
				top = top + 1
				stack[top] = to
				stackNext[top] = 1
			end
		else
			postCount = postCount + 1
			post[postCount] = block
			top = top - 1
		end
	end
	local newOf = ffi.new(UINT32, blockCount + 1)
	local order = ffi.new(UINT32, blockCount + 1)
	local at = 0
	for index = postCount, 1, -1 do
		at = at + 1
		local old = post[index]
		order[at] = old
		newOf[old] = at
	end
	for block = 1, blockCount do
		if seen[block] == 0 then
			at = at + 1
			order[at] = block
			newOf[block] = at
		end
	end
	-- Copy the block columns into RPO order.
	local copyFirst = ffi.new(UINT32, blockCount + 1)
	local copyLast = ffi.new(UINT32, blockCount + 1)
	local copyTerm = ffi.new(UINT32, blockCount + 1)
	local copySuccStart = ffi.new(UINT32, blockCount + 1)
	local copySuccLen = ffi.new(UINT32, blockCount + 1)
	local copyLiveTop = ffi.new(UINT32, blockCount + 1)
	local copyFlags = ffi.new(UINT32, blockCount + 1)
	for new = 1, blockCount do
		local old = order[new]
		copyFirst[new] = first[old]
		copyLast[new] = pool.blockLast[old]
		copyTerm[new] = pool.blockTerminator[old]
		copySuccStart[new] = succStart[old]
		copySuccLen[new] = succLen[old]
		copyLiveTop[new] = pool.blockLiveTop[old]
		copyFlags[new] = pool.blockFlags[old]
	end
	for new = 1, blockCount do
		first[new] = copyFirst[new]
		pool.blockLast[new] = copyLast[new]
		pool.blockTerminator[new] = copyTerm[new]
		succStart[new] = copySuccStart[new]
		succLen[new] = copySuccLen[new]
		pool.blockLiveTop[new] = copyLiveTop[new]
		pool.blockFlags[new] = copyFlags[new]
	end
	-- Rewrite the edge endpoints and the instruction targets that name a block.
	for edge = 1, edgeCount do
		pool.edgeFrom[edge] = newOf[pool.edgeFrom[edge]]
		edgeTo[edge] = newOf[edgeTo[edge]]
	end
	for instruction = 1, counts.instrCount do
		-- Only an unconditional jump carries a block number in `a`; FORINIT/FORSTEP/GITER
		-- carry slot numbers there and put their two targets on edges.
		if pool.op[instruction] == ops.OP_JUMP then
			pool.a[instruction] = newOf[pool.a[instruction]]
		end
	end
	for loop = 1, counts.loopCount do
		pool.loopHeader[loop] = newOf[pool.loopHeader[loop]]
		pool.loopExit[loop] = newOf[pool.loopExit[loop]]
	end
	counts.entry = newOf[counts.entry]
	counts.blockOrder = order
	-- Predecessor lists in the new numbering.
	local predLen, predStart = pool.blockPredLen, pool.blockPredStart
	for block = 1, blockCount do predLen[block] = 0 end
	for edge = 1, edgeCount do predLen[edgeTo[edge]] = predLen[edgeTo[edge]] + 1 end
	local total = 0
	for block = 1, blockCount do
		predStart[block] = total + 1
		total = total + predLen[block]
	end
	counts.predCount = total
	local cursor = ffi.new(UINT32, blockCount + 1)
	for block = 1, blockCount do cursor[block] = predStart[block] end
	for edge = 1, edgeCount do
		local to = edgeTo[edge]
		pool.blockPred[cursor[to]] = edge
		cursor[to] = cursor[to] + 1
	end
	-- Back edges per block.
	local backLen, backStart = pool.blockBackLen, pool.blockBackStart
	for block = 1, blockCount do backLen[block] = 0 end
	for edge = 1, edgeCount do
		if pool.edgeKind[edge] == ops.EK_BACK then
			local from = pool.edgeFrom[edge]
			backLen[from] = backLen[from] + 1
		end
	end
	total = 0
	for block = 1, blockCount do
		backStart[block] = total + 1
		total = total + backLen[block]
	end
	counts.backCount = total
	for block = 1, blockCount do cursor[block] = backStart[block] end
	for edge = 1, edgeCount do
		if pool.edgeKind[edge] == ops.EK_BACK then
			local from = pool.edgeFrom[edge]
			pool.blockBack[cursor[from]] = edge
			cursor[from] = cursor[from] + 1
		end
	end
	-- Loop latches (from back edges whose target is the header).
	local headerLoop = ffi.new(UINT32, blockCount + 1)
	for loop = 1, counts.loopCount do headerLoop[pool.loopHeader[loop]] = loop end
	local latchLen, latchStart = pool.loopLatchLen, pool.loopLatchStart
	for loop = 1, counts.loopCount do latchLen[loop] = 0 end
	for edge = 1, edgeCount do
		if pool.edgeKind[edge] == ops.EK_BACK then
			local loop = headerLoop[edgeTo[edge]]
			if loop ~= 0 then latchLen[loop] = latchLen[loop] + 1 end
		end
	end
	total = 0
	for loop = 1, counts.loopCount do
		latchStart[loop] = total + 1
		total = total + latchLen[loop]
	end
	counts.latchCount = total
	for loop = 1, counts.loopCount do cursor[loop] = latchStart[loop] end
	for edge = 1, edgeCount do
		if pool.edgeKind[edge] == ops.EK_BACK then
			local loop = headerLoop[edgeTo[edge]]
			if loop ~= 0 then
				pool.latches[cursor[loop]] = pool.edgeFrom[edge]
				cursor[loop] = cursor[loop] + 1
			end
		end
	end
	-- Flags: join, loop header, saved environment.
	local envCount = 0
	local envBlocks = pool.envBlocks
	for block = 1, blockCount do
		local flags = pool.blockFlags[block]
		if predLen[block] >= 2 then flags = flags | ops.BLOCK_JOIN end
		if block ~= counts.entry and predLen[block] == 0 then
			flags = flags | ops.BLOCK_UNREACHABLE_BY_CONST
		end
		pool.blockFlags[block] = flags
	end
	for loop = 1, counts.loopCount do
		local header = pool.loopHeader[loop]
		pool.blockFlags[header] = pool.blockFlags[header] | ops.BLOCK_LOOP_HEADER
	end
	for block = 1, blockCount do
		local flags = pool.blockFlags[block]
		local needs = block == counts.entry
			or (flags & ops.BLOCK_JOIN) ~= 0
			or (flags & ops.BLOCK_LOOP_HEADER) ~= 0
		if not needs then
			for index = 1, predLen[block] do
				local from = pool.edgeFrom[pool.blockPred[predStart[block] + index - 1]]
				if from + 1 ~= block then needs = true; break end
			end
		end
		if needs then
			flags = flags | ops.BLOCK_ENV
			envCount = envCount + 1
			envBlocks[envCount] = block
		end
		pool.blockFlags[block] = flags
	end
	counts.envBlockCount = envCount
	-- Loop end: the last block of the loop in RPO is the largest latch (the exit is after it).
	for loop = 1, counts.loopCount do
		local header = pool.loopHeader[loop]
		local last = header
		local start, length = latchStart[loop], latchLen[loop]
		for index = 0, length - 1 do
			local latch = pool.latches[start + index]
			if latch > last then last = latch end
		end
		pool.blockLoopEnd[header] = last
	end
	for block = 1, blockCount do
		if pool.blockLoopEnd[block] == 0 then pool.blockLoopEnd[block] = block end
		pool.rpo[block] = block
	end
end

ir.Body = Body




return ir
