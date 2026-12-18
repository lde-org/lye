--[[
	Body setup and teardown: the pooled checker contexts, the per-body reset and clear, the
	context's column sizing, and the parameter and partial-run helpers `execute` reads once per
	body.

	A context keeps its grown FFI columns between bodies; `resetBody` clears every per-body
	counter, flag, scratch table and cursor before the next body starts.
]]

local ffi = require("ffi")
local types = require("lye-types")
local sig = require("lye-signature")
local columns = require("lye-skeleton.columns")
local env = require("lye-check.env")
local facts = require("lye-check.facts")
local calls = require("lye-check.calls")
local diag = require("lye-check.diag")

local KIND = types.KIND
local CODE = diag.CODE
local body = {}

local contexts = {}

---@param depth integer
---@return lye.check.Context
local function newContext(depth)
	local ctx = {
		depth = depth, silent = false, dead = false, restart = 0, retTypes = {},
		targetInstr = 0, stopBlock = 0, partial = false,
		retMax = 0, retVariadic = false, hasReturn = false, emptyObject = 0,
		declared = ffi.new("uint32_t[1]"), readCount = ffi.new("uint32_t[1]"),
		localObject = ffi.new("uint8_t[1]"), localOrigin = ffi.new("uint32_t[1]"),
		metatable = ffi.new("uint8_t[1]"),
		isTypeCall = ffi.new("uint8_t[1]"),
		arrayCount = ffi.new("uint32_t[1]"),
		tuplePosStart = ffi.new("uint32_t[1]"),
		tuplePosCount = ffi.new("uint32_t[1]"),
		tuplePosPool = ffi.new("uint32_t[1]"),
		literalShape = ffi.new("uint32_t[1]"),
		escaped = ffi.new("uint8_t[1]"), fieldRefStart = ffi.new("uint32_t[1]"), fieldRefNext = ffi.new("uint32_t[1]"),
		callCallee = ffi.new("int32_t[1]"), multiCount = ffi.new("int32_t[1]"),
		closureOfSlot = ffi.new("int32_t[1]"), closureLiteral = ffi.new("int32_t[1]"),
		argTypes = ffi.new("uint32_t[1]"),
		argSlots = ffi.new("uint32_t[1]"), finalTypes = ffi.new("uint32_t[1]"),
		contextParamScratch = ffi.new("uint32_t[1]"), scratchTypes = ffi.new("uint32_t[1]"),
		upTypes = ffi.new("uint32_t[1]"), upAnnot = ffi.new("uint32_t[1]"),
		upCur = ffi.new("uint32_t[1]"), upFn = ffi.new("uint32_t[1]"), localUp = ffi.new("uint32_t[1]"),
		fnSlot = ffi.new("uint32_t[1]"),
		declaredReturns = ffi.new("uint32_t[1]"),
		bindStart = ffi.new("uint32_t[1]"), bindNext = ffi.new("uint32_t[1]"),
		bindingDeclared = ffi.new("int32_t[1]"),
		bindingReads = ffi.new("uint32_t[1]"), bindSingle = ffi.new("uint32_t[1]"),
		bindCount = ffi.new("uint8_t[1]"),
		dCap = 0, rCap = 0, dclCap = 0, locCap = 0, metaCap = 0, typeCap = 0,
		arrCap = 0, refsCap = 0, nextRefCap = 0, callCap = 0, multiCap = 0,
		closureCap = 0, argCap = 0, slotArgCap = 0, finalCap = 0, paramCap = 0,
		scratchCap = 0, upCap = 0, upCap2 = 0, bindingFirstCap = 0, readCap = 0,
		saveCap = 0, saveCap2 = 0, saveCap3 = 0, saveCap4 = 0, saveCap5 = 0,
		saveCap6 = 0, saveCap7 = 0, saveCap8 = 0, captureAt = 0, captureAfter = false, captured = nil,
		bindCap2 = 0, bindCap3 = 0, bindCap4 = 0, bindCap5 = 0, bindWritesCap = 0,
		originCap = 0, returnCap = 0, bindCap = 0, requireCap = 0, optionalCap = 0,
		nameCap = 0, ownerCap = 0, fieldCap = 0, initCap = 0, implicitCap = 0, callSlotCap = 0,
		fwBaseCap = 0, fwNameCap = 0, fwValueCap = 0, fieldWriteCount = 0,
		castCap = 0, castSlotCap = 0, castTypeCap = 0, castMarkerCap = 0, castUpCap = 0,
		castStartCap = 0, castCount = 0,
		resultNode = ffi.new("uint32_t[1]"),
		producer = ffi.new("uint32_t[1]"),
		globalTypes = {},
		pendingIndex = 0,
		indexBounds = nil,
		lengthBases = nil,
		oneSlots = {},
		oneSlotCount = 0,
	} --[[@as lye.check.Context]]
	return ctx
end

---@param depth integer
---@return lye.check.Context
function body.at(depth)
	local ctx = contexts[depth]
	if ctx then return ctx end
	ctx = newContext(depth)
	contexts[depth] = ctx
	return ctx
end

-- A type query re-executes a parent body to read a narrowed slot. It must not use the top-level
-- context a check runs in: the execution would replace that context's columns and environment
-- while the check still reads them. Queries run between checks, so a private context (and the
-- child contexts its inline calls use) is free, and a private one cannot alias a later check.
---@type lye.check.Context?
local queryContext

---@return lye.check.Context
function body.query()
	local ctx = queryContext
	if ctx == nil then
		ctx = newContext(0)
		queryContext = ctx
	end
	return ctx
end

-- Every per-body integer counter. `execute` owns this state; reused contexts are cleared before
-- each body so no counter, cursor or cache can outlive the file that set it.
local BODY_COUNTERS = {
	"fieldWriteCount", "castCount", "pendingFieldName", "pendingFieldValue", "pendingFieldRoot",
	"restart", "deadName", "deadStart", "retPrev", "retMax", "tuplePosUsed", "corrGroupUsed",
	"oneSlotCount",
}
local BODY_FLAGS = { "dead", "deadReport", "deadHandled", "retVariadic", "hasReturn", "implicitReturn", "hasArrayCount" }

--- Reset every per-body field of a reused context. `execute` calls it at its single entry, so no
--- counter, capture cursor, correlation row or narrowing scratch can outlive the body that set it.
---@param ctx lye.check.Context
---@return nil
function body.resetBody(ctx)
	for index = 1, #BODY_COUNTERS do ctx[BODY_COUNTERS[index]] = 0 end
	for index = 1, #BODY_FLAGS do ctx[BODY_FLAGS[index]] = false end
	if ctx.retTypes then
		for index = 1, #ctx.retTypes do ctx.retTypes[index] = nil end
	else
		ctx.retTypes = {}
	end
	if ctx.corrRestore then
		for block in pairs(ctx.corrRestore) do ctx.corrRestore[block] = nil end
	else
		ctx.corrRestore = {}
	end
	if ctx.corrGroup then
		for slot in pairs(ctx.corrGroup) do ctx.corrGroup[slot] = nil end
	else
		ctx.corrGroup = {}
	end
	-- `corrGroupList` is the pool behind `corrGroupUsed`; the counter reset above frees it.
	ctx.corrGroupList = ctx.corrGroupList or {}
	ctx.corrKept = ctx.corrKept or {}
	for index = 1, #ctx.corrKept do ctx.corrKept[index] = nil end
	ctx.corrKeptTested = ctx.corrKeptTested or {}
	for index = 1, #ctx.corrKeptTested do ctx.corrKeptTested[index] = nil end
	ctx.corrMemberScratch = ctx.corrMemberScratch or {}
	for index = 1, #ctx.corrMemberScratch do ctx.corrMemberScratch[index] = nil end
	if ctx.callVector then
		for slot in pairs(ctx.callVector) do ctx.callVector[slot] = nil end
	else
		ctx.callVector = {}
	end
	ctx.pairFlow = nil
	if ctx.calleeTexts then
		for id in pairs(ctx.calleeTexts) do ctx.calleeTexts[id] = nil end
	end
	if ctx.nameCopies then
		for owner in pairs(ctx.nameCopies) do ctx.nameCopies[owner] = nil end
	end
	ctx.restartBudget = 512
	-- A reused context keeps the checkpoint state of the body that set it unless it is cleared
	-- here: a stale `resumed` would suppress every later recording, and a stale plan would record
	-- a small body at the previous body's blocks.
	ctx.resumed = false
	ctx.checkpointPlan = nil
	ctx.checkpointNext = nil
	ctx.checkpointSetup = nil
	facts.resetState()
end

--- Clear the per-file references a retained context carries while keeping its FFI columns and
--- reusable scratch tables for the next body in this process.
---@param ctx lye.check.Context
---@return nil
function body.clearContext(ctx)
	body.resetBody(ctx)
	calls.resetInlineMemo(ctx)
	ctx.inlineChildAt = nil
	ctx.res, ctx.ir, ctx.req, ctx.tree, ctx.ws, ctx.options, ctx.parent = nil, nil, nil, nil, nil, nil, nil
	ctx.fn = 0
	ctx.captured = nil
	ctx.capturedSlots = nil
	ctx.liveStart, ctx.liveLen, ctx.liveSlots = nil, nil, nil
	ctx.castSkeleton, ctx.castList = nil, nil
	ctx.annotationSkeleton, ctx.annotationStarts = nil, nil
	ctx.functionSkeleton, ctx.functionStarts = nil, nil
	ctx.classStartSkeleton, ctx.classStarts = nil, nil
	ctx.positivePaths = nil
	ctx.severity = nil
end

--- Drop every module-level checker scratch: the reused contexts and the narrowing scratch.
--- `Workspace:close` calls it when the last document closes, so a large file's arrays do not
--- outlive it.
---@return nil
function body.resetAll()
	contexts = {}
	queryContext = nil
	facts.resetState()
	env.release()
end

--- Reset the checker between files without throwing away its persistent arenas: contexts keep
--- their grown FFI columns, and `lye-check.env` keeps its high-water columns for the next body.
---@return nil
function body.reuseState()
	for index = 1, #contexts do
		local ctx = contexts[index]
		if ctx ~= nil then body.clearContext(ctx) end
	end
	if queryContext ~= nil then body.clearContext(queryContext) end
	facts.resetState()
	env.resetReuse()
end

--- Every written parameter needs a type source under strict mode: an annotation, a declared
--- callable or contextual parameter, a receiver inherited from a known class, or an ignored
--- `_`-prefixed name. A parameter left at the implicit `any` placeholder had none. The
--- immutable value `...` is not reported: an unannotated vararg is `unknown` in strict mode.
---@param ctx lye.check.Context
---@param record lye.skeleton.Function?
---@param params integer
---@return nil
function body.checkUntypedParams(ctx, record, params)
	if record == nil or ctx.definitionQuiet or not (ctx.options and ctx.options.strict == true) then
		return
	end
	local tree, fnNode = ctx.tree, ctx.ir.fnNode
	local nodeCount = tree ~= nil and fnNode ~= 0 and tree:parameterCount(fnNode) or 0
	for index = 1, params do
		local name = columns.paramName(record, index)
		if name ~= nil and name:sub(1, 1) ~= "_" and calls.isImplicitAny(ctx, ctx.cur[index]) then
			local start, stop = record.start, record.start
			if nodeCount >= index then
				local parameterTree = tree --[[@as lye.Tree]]
				local declaration = parameterTree:parameterIdAt(fnNode, index)
				local row = parameterTree.declarations[declaration]
				if row ~= nil and row.start ~= 0 then start, stop = row.start, row.stop end
			end
			local text = diag.pushString(ctx, name)
			diag.emitSpan(ctx, CODE["untyped-param"], start, stop, 0, text)
		end
	end
end

---@param ctx lye.check.Context
---@param record lye.skeleton.Function
---@return nil
function body.checkWrittenParams(ctx, record)
	if not record then return end
	local written = columns.annotationParamCount(record)
	if written == 0 then return end
	local params = columns.paramCount(record)
	for index = 1, written do
		local name = columns.annotationParam(record, index)
		if name and name ~= "..." then
			local found = false
			for paramIndex = 1, params do
				if columns.paramName(record, paramIndex) == name then found = true; break end
			end
			if not found then
				local text = diag.pushString(ctx, name)
				local node = ctx.ir.fnNode
				if node == 0 and ctx.ir.instrCount > 0 then node = ctx.ir.node[1] end
				diag.emit(ctx, CODE["unknown-param"], node, 0, text)
			end
		end
	end
end

--- The inline `--[[@as T]]` cast written on an upvalue's declaration initializer. A body checked
--- on its own resolves a capture from the signature layer, which does not see inline casts; the
--- declaration's own initializer is what the cast names.
---@param ctx lye.check.Context
---@param declStart integer
---@return integer
function body.upvalueInlineCast(ctx, declStart)
	local casts = sig.castsOf(ctx.ws, ctx.file, nil, declStart)
	if #casts == 0 then return 0 end
	local fileRecord = ctx.ws.files[ctx.file]
	local text = fileRecord and fileRecord.text
	if not text then return 0 end
	-- The cast belongs to the declaration whose initializer it is written after, not to every
	-- declaration its span contains: `f(function() … end) --[[@as T]]` must not type the
	-- closure's captured locals with T. The declaration's initializer span is the widest node
	-- ending before the comment, so its start is the declaration row's start.
	local valueStop = nil
	local tree = ctx.tree
	if tree == nil then return 0 end
	for declaration = 1, tree:declarationCount() do
		local row = tree.declarations[declaration]
		if row.start == declStart and row.value ~= 0 then
			valueStop = tree:stop(row.value)
			break
		end
	end
	if valueStop == nil then return 0 end
	for index = 1, #casts do
		local cast = casts[index]
		if cast.exprStart == declStart and cast.exprStop == valueStop
			and cast.type and cast.type ~= 0 then
			return cast.type
		end
	end
	return 0
end

--- The last block a partial run must execute for `instruction`: its own block inside no loop,
--- or the outermost enclosing loop's end block.
---@param ir lye.lower.Body
---@param instruction integer
---@return integer stop block, 0 when the instruction is outside the body
function body.stopBlockFor(ir, instruction)
	local low, high, target = 1, ir.blockCount, 0
	while low <= high do
		local middle = math.floor((low + high) / 2)
		local held = ir.blocks[middle]
		if held.last < instruction then low = middle + 1
		elseif held.first > instruction then high = middle - 1
		else target = middle; break end
	end
	if target == 0 then return 0, 0 end
	-- Any path that reaches a block after the target and comes back to it or before it is a
	-- back edge the prefix must follow. Walk the CFG's edges to a fixpoint instead of reading
	-- `ir.loops`: a backward `goto` is a back edge too, and lowering does not register it as a
	-- loop. The stop block is the highest source of such an edge.
	local stop = target
	local changed = true
	while changed do
		changed = false
		for index = 1, ir.edgeCount do
			local edge = ir.edges[index]
			if edge.to <= stop and edge.from > stop then
				stop = edge.from
				changed = true
			end
		end
	end
	return stop, target
end

--- The built-in `Self` generic a signature mentions in its parameter or return rows.
---@param store lye.types.Store
---@param signature integer
---@return integer
function body.signatureSelfGeneric(store, signature)
	if signature == 0 then return 0 end
	for vector = 1, 2 do
		local count = store:vecCount(vector, signature)
		for index = 1, count do
			local id = store:vecAt(vector, signature, index)
			if store:kindOf(id) == KIND.generic
				and store:nameTextOf(store:wordAt(id, 1)) == "Self" then
				return id
			end
		end
	end
	return 0
end

return body
