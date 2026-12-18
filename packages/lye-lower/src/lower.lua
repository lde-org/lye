--[[
	The public lowering entry points. One function body is lowered at a time: `lower.body` owns
	exactly one function (or the main chunk) and returns the committed IR. A nested function is
	emitted as CLOSURE and is lowered by its own call, so editing one closure never re-lowers
	its parent.
]]

local ast = require("lye-parser.ast")
local ffi = require("ffi")
local ops = require("lye-lower.ops")
local ir = require("lye-lower.ir")
local emit = require("lye-lower.emit")
local state = require("lye-lower.state")
local liveness = require("lye-lower.liveness")
local events = require("lye-lower.events")
local scan = require("lye-lower.scan")
local binder = require("lye-lower.binder")
local names = require("lye-lower.names")

local K = ast.KIND


local lower = {}

-- TEMP invariant --------------------------------------------------------------------------
--
-- The checker's environment stores only slots whose value lives across a block boundary; a
-- TEMP is written and read inside one basic block and is not part of a saved environment. A
-- value that a branch can carry into another block (a short-circuit or ternary result, the left
-- operand a short-circuit reads in its right block, and the staging slots of a statement whose
-- sub-expressions branch) is a JOINTEMP pseudo-slot instead: it keeps its slot number and its
-- position in the IR, it only joins the persistent environment.
--
-- `scanTemps` walks every slot use once and turns each TEMP used in two blocks into a
-- JOINTEMP (the lowering contract).

---@class lye.lower.TempScan
---@field slotCount integer
---@field slotFlags ffi.array<ffi.uint32_t>
---@field blockOf ffi.array<ffi.uint32_t>
---@field firstBlock ffi.array<ffi.uint32_t>
---@field op ffi.array<ffi.uint8_t>
---@field operands ffi.array<ffi.uint32_t>
---@field overflowStart ffi.array<ffi.uint32_t>
---@field overflowLen ffi.array<ffi.uint32_t>

local blockMap = ffi.new("uint32_t[1]")
local blockMapCapacity = 0
local firstBlockMap = ffi.new("uint32_t[1]")
local firstBlockCapacity = 0

---@param column ffi.array<ffi.uint32_t>
---@param capacity integer
---@param needed integer
---@return ffi.array<ffi.uint32_t>
---@return integer
local function growScratch(column, capacity, needed)
	if needed <= capacity then return column, capacity end
	local size = capacity > 0 and capacity or 16
	while size < needed do size = size * 2 end
	return ffi.new("uint32_t[?]", size + 1), size
end

--- Record one use of a slot. A TEMP used in two blocks is promoted, or reported when the scan
--- is the assertion pass.
---@param scan lye.lower.TempScan
---@param slot integer
---@param instruction integer
---@return nil
local function touchSlot(scan, slot, instruction)
	if slot < 1 or slot > scan.slotCount then return end
	local flags = scan.slotFlags[slot]
	if flags & ops.SLOT_TEMP == 0 then return end
	local block = scan.blockOf[instruction]
	local first = scan.firstBlock[slot]
	if first == 0 then
		scan.firstBlock[slot] = block
		return
	end
	if first == block then return end
	scan.slotFlags[slot] = (flags & ~ops.SLOT_TEMP) | ops.SLOT_JOINTEMP
end

---@param scan lye.lower.TempScan
---@param word integer
---@param instruction integer
---@return nil
local function touchList(scan, word, instruction)
	if word == 0 then return end
	local start, length
	if word & ops.LIST_OVERFLOW ~= 0 then
		local index = word - ops.LIST_OVERFLOW
		start = scan.overflowStart[index]
		length = scan.overflowLen[index]
	else
		start = math.floor(word / 256)
		length = word % 256
	end
	for offset = 0, length - 1 do
		local entry = scan.operands[start + offset]
		if entry ~= ops.ENTRY_VARARG then
			touchSlot(scan, entry & ops.ENTRY_MASK, instruction)
		end
	end
end

---@param columns lye.lower.Columns
---@param counts lye.lower.PoolCounts
---@return nil
local function scanTemps(columns, counts)
	local instrCount, blockCount = counts.instrCount, counts.blockCount
	if instrCount == 0 then return end
	blockMap, blockMapCapacity = growScratch(blockMap, blockMapCapacity, instrCount)
	firstBlockMap, firstBlockCapacity =
		growScratch(firstBlockMap, firstBlockCapacity, counts.slotCount)
	ffi.fill(firstBlockMap, (counts.slotCount + 1) * 4)
	for block = 1, blockCount do
		-- An empty block has `first == 0` and owns no instruction.
		local first = columns.blockFirst[block]
		if first ~= 0 then
			for instruction = first, columns.blockLast[block] do
				blockMap[instruction] = block
			end
		end
	end
	---@type lye.lower.TempScan
	local scan = {
		slotCount = counts.slotCount, slotFlags = columns.slotFlags, blockOf = blockMap,
		firstBlock = firstBlockMap, op = columns.op,
		operands = columns.operands, overflowStart = columns.overflowStart,
		overflowLen = columns.overflowLen,
	}
	local dsts, as, bs, cs, opcodes = columns.dst, columns.a, columns.b, columns.c, columns.op
	for instruction = 1, instrCount do
		local op = opcodes[instruction]
		local dst, a, b, c = dsts[instruction], as[instruction], bs[instruction], cs[instruction]
		if op == ops.OP_CONST then
			touchSlot(scan, dst, instruction)
		elseif op == ops.OP_MOVE or op == ops.OP_GETLOCAL then
			touchSlot(scan, dst, instruction)
			touchSlot(scan, a, instruction)
		elseif op == ops.OP_SETLOCAL then
			touchSlot(scan, a, instruction)
			touchSlot(scan, b, instruction)
		elseif op == ops.OP_GETUPVALUE then
			touchSlot(scan, dst, instruction)
		elseif op == ops.OP_SETUPVALUE then
			touchSlot(scan, b, instruction)
		elseif op == ops.OP_GETGLOBAL then
			touchSlot(scan, dst, instruction)
		elseif op == ops.OP_SETGLOBAL then
			touchSlot(scan, b, instruction)
		elseif op == ops.OP_GETFIELD then
			touchSlot(scan, dst, instruction)
			touchSlot(scan, a, instruction)
			touchSlot(scan, c, instruction)
		elseif op == ops.OP_SETFIELD then
			touchSlot(scan, a, instruction)
			touchSlot(scan, c, instruction)
		elseif op == ops.OP_GETINDEX then
			touchSlot(scan, dst, instruction)
			touchSlot(scan, a, instruction)
			touchSlot(scan, b, instruction)
		elseif op == ops.OP_SETINDEX then
			touchSlot(scan, a, instruction)
			touchSlot(scan, b, instruction)
			touchSlot(scan, c, instruction)
		elseif op == ops.OP_SELF then
			touchSlot(scan, dst, instruction)
			touchSlot(scan, a, instruction)
			touchSlot(scan, c, instruction)
		elseif op == ops.OP_CALL or op == ops.OP_CALLM then
			touchSlot(scan, a, instruction)
			touchList(scan, b, instruction)
			local results = c >> ops.CALL_COUNT_SHIFT
			for index = 0, results - 1 do
				touchSlot(scan, dst + index, instruction)
			end
		elseif op == ops.OP_VARARG then
			local results = c >= 1 and c or 1
			for index = 0, results - 1 do touchSlot(scan, dst + index, instruction) end
		elseif op == ops.OP_RETURN then
			touchList(scan, a, instruction)
		elseif op == ops.OP_NEWTABLE then
			touchSlot(scan, dst, instruction)
		elseif op == ops.OP_TABLEELEM then
			touchSlot(scan, a, instruction)
			touchSlot(scan, b, instruction)
			if c >= ops.ENTRY_VARARG then
				if c ~= ops.ENTRY_VARARG then touchSlot(scan, c & ops.ENTRY_MASK, instruction) end
			end
		elseif op == ops.OP_TABLENAME then
			touchSlot(scan, a, instruction)
			touchSlot(scan, c, instruction)
		elseif op == ops.OP_TABLEKEY then
			touchSlot(scan, a, instruction)
			touchSlot(scan, b, instruction)
			touchSlot(scan, c, instruction)
		elseif op == ops.OP_CLOSURE then
			touchSlot(scan, dst, instruction)
		elseif op == ops.OP_ARITH or op == ops.OP_COMPARE then
			touchSlot(scan, dst, instruction)
			touchSlot(scan, b, instruction)
			touchSlot(scan, c, instruction)
		elseif op == ops.OP_UNARY then
			touchSlot(scan, dst, instruction)
			touchSlot(scan, b, instruction)
		elseif op == ops.OP_BRANCH then
			touchSlot(scan, a, instruction)
		elseif op == ops.OP_FORINIT then
			touchSlot(scan, dst, instruction)
			touchSlot(scan, a, instruction)
			touchSlot(scan, b, instruction)
			touchSlot(scan, c, instruction)
		elseif op == ops.OP_FORSTEP then
			touchSlot(scan, a, instruction)
			touchSlot(scan, b, instruction)
			touchSlot(scan, c, instruction)
		elseif op == ops.OP_GITER then
			touchSlot(scan, a, instruction)
		elseif op == ops.OP_INVALIDATE then
			touchList(scan, b, instruction)
		end
	end
end

local sortTree
---@param left integer
---@param right integer
---@return boolean
local function compareStart(left, right)
	return sortTree:start(left) < sortTree:start(right)
end

---@class lye.lower.File
---@field tree lye.Tree
---@field bodies lye.lower.Body[]
---@field bodyCount integer
---@field chunk integer
---@field bodyOfNode table<integer, lye.lower.Body>


--- Lower exactly one function body, or the main chunk when `fnNode` is 0.
--- Drop every module-level lowering column and tree reference. Called when a workspace's last
--- document closes: the scratch is sized for the file that was open and outlives nothing else.
---@return nil
function lower.resetState()
	require("lye-lower.emit").release()
	require("lye-lower.conditions").release()
	require("lye-lower.events").release()
	require("lye-lower.scan").release()
	liveness.resetState()
	names.reset()
	state.release()
end

---@param tree lye.Tree
---@param fnNode integer
---@return lye.lower.Body
local function bodyImpl(tree, fnNode)
	local index = binder.new(tree)
	local hi = fnNode ~= 0 and fnNode or tree:nodeCount()
	local lo = fnNode ~= 0 and binder.firstOf(index, fnNode) or 1
	local spanStart = fnNode ~= 0 and tree:start(fnNode) or 1
	local spanStop = fnNode ~= 0 and tree:stop(fnNode) or #tree.source
	state.reserve(tree:nodeCount(), tree:declarationCount())
	state.resetState(tree, lo, hi)
	local body = ir.newBody(fnNode ~= 0 and "function" or "chunk", fnNode, spanStart, spanStop,
		hi, 1)
	local start = events.plan(tree, body, lo, hi, fnNode, index.first)
	local nodeCount = hi - start + 1
	body.nodeFirst = start
	body.nodeCount = nodeCount
	emit.reserve(nodeCount, start)
	events.planSlots(tree, body, start, hi, fnNode)
	emit.L.localHigh = emit.L.slotCount
	emit.L.tempTop = emit.L.localHigh
	scan.run(tree, body, index, start, hi, fnNode)
	local counts = emit.counts()
	counts.localHigh = emit.L.slotCount
	counts.entry = 1
	counts.nodeCount = nodeCount
	scanTemps(emit.columns(), counts)
	ir.finish(emit.columns(), counts)
	ir.commit(body, emit.columns(), counts)
	-- The scan recorded spans under its own block numbers; `ir.finish` renumbered the blocks.
	local order = counts.blockOrder
	if order ~= nil then
		for index = 1, body.blockCount do
			local spanStart, spanStop = scan.blockSpan(assert(order[index]))
		if spanStart ~= nil and spanStop ~= nil then
			local held = body.blocks[index]
			held.start = spanStart
			held.stop = spanStop
		end
	end
	end
	-- The parser's ids are cold-equal but edit-dependent. Rewrite every name the IR carries to
	-- the process-global id, so a retained body and its checkpoints keep naming the same texts
	-- across edits that permute the tree.
	local strings = tree.strings
	---@param id integer
	---@return integer
	local function intern(id)
		if id == 0 then return 0 end
		local text = strings[id]
		if text == nil then return 0 end
		return names.id(text)
	end
	local op = body.op
	local a, b = body.a, body.b
	for at = 1, body.instrCount do
		local held = op[at]
		if held == ops.OP_GETGLOBAL or held == ops.OP_SETGLOBAL or held == ops.OP_ARITH
			or held == ops.OP_COMPARE or held == ops.OP_UNARY then
			a[at] = intern(a[at])
		elseif held == ops.OP_GETFIELD or held == ops.OP_SETFIELD or held == ops.OP_SELF
			or held == ops.OP_TABLENAME then
			b[at] = intern(b[at])
		end
	end
	for slot = 1, body.slotCount do
		local held = body.slots[slot]
		if held.flags & ops.SLOT_INDEXREF == 0 then
			held.name = intern(held.name)
		else
			-- An index pseudo-slot carries a key tag, not a tree string id, in fieldName/name.
			held.name = 0
		end
		-- An index pseudo-slot's fieldName is a key tag, not a tree string id.
		if held.flags & ops.SLOT_INDEXREF == 0 then held.fieldName = intern(held.fieldName) end
		held.annot = intern(held.annot)
	end
	for binding = 1, body.bindingCount do
		local held = body.bindings[binding]
		held.name = intern(held.name)
		held.annot = intern(held.annot)
	end
	local constString, constText = body.constString, body.constText
	for index = 1, body.constantCount do
		constString[index] = intern(constString[index])
		constText[index] = intern(constText[index])
	end
	local facts = body.facts
	for index = 1, body.factCount do
		local held = facts[index]
		local kind = held.kind
		if kind == ops.F_FIELD_TRUTHY or kind == ops.F_FIELD_FALSY
			or kind == ops.F_FIELDEQ or kind == ops.F_FIELDNE or kind == ops.F_PLATFORM
			or kind == ops.F_TYPEIS or kind == ops.F_NOTTYPE then
			held.field = intern(held.field)
		end
		if kind == ops.F_TYPEIS or kind == ops.F_NOTTYPE or kind == ops.F_PLATFORM then
			held.value = intern(held.value)
		end
	end
	liveness.compute(body)
	body.text = names.text
	body.intern = names.id
	return body
end

--- Lower every body of a tree. The query layer lowers on demand; tests and the bench use this.
--- Reserve the persistent emitter columns for the whole file's worst body once, before lowering
--- individual functions, so a file does not reallocate them as its function sizes increase.
---@param nodeCount integer
---@return nil
function lower.reserveCapacity(nodeCount)
	require("lye-lower.emit").reserveCapacity(nodeCount)
end

---@param tree lye.Tree
---@return lye.lower.File
function lower.file(tree)
	lower.reserveCapacity(tree:nodeCount())
	local file = { tree = tree, bodies = {}, bodyCount = 0, chunk = 0, bodyOfNode = {} }
	local body = lower.body(tree, 0)
	file.bodyCount = 1
	body.index = 1
	file.bodies[1] = body
	file.bodyOfNode[0] = body
	file.chunk = 1
	local count = tree:kindCount(K["function"])
	local nodes = {}
	for index = 1, count do nodes[index] = tree:kindAt(K["function"], index) end
	sortTree = tree
	table.sort(nodes, compareStart)
	for index = 1, count do
		local fnNode = assert(nodes[index])
		local child = lower.body(tree, fnNode)
		file.bodyCount = file.bodyCount + 1
		child.index = file.bodyCount
		file.bodies[file.bodyCount] = child
		file.bodyOfNode[fnNode] = child
	end
	return file
end

---@param tree lye.Tree
---@return lye.lower.Body
function lower.chunk(tree)
	local body = lower.body(tree, 0)
	body.index = 1
	return body
end

---@param tree lye.Tree
---@param fnNode integer
---@return lye.lower.Body
function lower.body(tree, fnNode)
	return bodyImpl(tree, fnNode)
end

---@param tree lye.Tree
---@param fnNode integer
---@return lye.lower.Body
lower["function"] = function(tree, fnNode)
	local body = lower.body(tree, fnNode)
	body.index = 1
	return body
end

return lower
