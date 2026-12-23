--[[
	A resumable body check: the state at a block boundary, kept so a later edit that changed only
	the body after that boundary can continue from it instead of running the body again.

	A checkpoint is taken at depth 0 before a block outside every loop that no later block can
	reach. `record` clones the runner, result and environment state (one memo, so aliases such as
	ctx.cur == env.cur survive); `verify` compares the setup a fresh run computed against the one
	the snapshot was taken with; `restore` writes the clone back and answers the block to continue
	at.

	Everything keyed by a type id is invalid after a store compaction, so the engine drops
	checkpoints when the store is renumbered.
]]

local ffi = require("ffi")
local envModule = require("lye-check.env")

local checkpoint = {}

-- The runner columns that are plain typed arrays, with the context field that counts their
-- capacity. The save columns are sized by the runner's save path.
local RUNNER_COLUMNS = {
	"declared", "readCount", "localObject", "localOrigin", "metatable", "isTypeCall",
	"optionalSlot", "nameSlot", "nameOwner", "nameField", "initialized", "implicit",
	"explicitUnknown", "arrayCount", "tuplePosStart", "tuplePosCount", "literalShape", "escaped",
	"fieldRefStart", "fieldRefNext", "closureOfSlot", "closureLiteral", "resultNode", "producer",
	"localUp", "fnSlot",
	"bindStart", "bindSingle", "bindCount", "bindingFirst",
	"callSlot", "fieldWriteBase", "fieldWriteName", "fieldWriteValue", "callCallee",
	"argTypes", "argSlots", "finalTypes", "retSlots", "scratchExplicit", "contextParamScratch",
	"scratchTypes",
	"upTypes", "upAnnot", "upCur",
	"bindNext", "bindingReads", "bindWrites", "bindingDeclared",
	"castInstr", "castStart", "castSlot", "castType", "castMarker", "castUp",
	"multiCount", "tuplePosPool", "diagSeen", "diagSeenSlot",
	-- The save columns are the child-check scratch pool: at a block boundary `saveDepth` is 0
	-- and their contents are dead, and setup sizes them lazily, so a snapshot of them cannot be
	-- restored into the fresh context.
}

-- Env module columns and the thing that counts them.
local ENV_COLUMNS = {
	{ "cur", "slotCount" }, { "scratch", "slotCount" },
	{ "arrived", "blocks" }, { "iter", "blocks" },
	{ "diagMark", "blocks" }, { "retMark", "blocks" },
}

-- Inputs and position tables: an answer that names a tree, a signature query or a node belongs to
-- the run, not to a snapshot. `partial*` and the capture axes describe a query, which never
-- checkpoints.
local RUNNER_EXCLUDED = {
	ws = true, ir = true, req = true, store = true, tree = true, options = true, stats = true,
	parent = true, save = true, severity = true, res = true, depth = true, fn = true, file = true,
	partial = true, partialStopped = true, partialLimit = true, partialTarget = true,
	targetInstr = true, stopBlock = true, captureAt = true, captured = true, silent = true,
	definitionQuiet = true, capturedSlots = true, castList = true, castSkeleton = true,
	castVersion = true, functionSkeleton = true, functionStarts = true, annotationSkeleton = true,
	annotationStarts = true, classStarts = true, classStartSkeleton = true,
	upvalueOverride = true, paramOverride = true, paramOverrideCount = true, openParams = true,
	signatureOverride = true, signatureGiven = true,
	checkChild = true, childFnOf = true, ensureAliases = true, fieldOfName = true,
	slotCount = true, blockCount = true, instrCount = true, localHigh = true,
	typeOf = true, slotEntry = true, upWrite = true, cur = true, scratch = true, arrived = true, iter = true,
	diagMark = true, retMark = true, envPool = true, originPool = true,
	inlineChildren = true, inlineUsed = true, inlineParamUsed = true, inlineStamp = true,
}

-- Columns a checkpoint does not carry and a fresh run rebuilds or a query owns. A cdata column
-- outside both this table and the count rules below is a bug in `record`, not data.
local RUNNER_SHARED = {
	inlineNodes = true, inlineTuples = true, inlineGens = true, inlineValues = true,
	inlineParamStart = true, inlineParamCount = true, inlineParamIds = true,
	snapshotRow = true, snapshotColumn = true, snapshotFirst = true, snapshotLast = true,
	snapshotValues = true, snapshotSlot = true,
	saveCur = true, saveScratch = true, savePool = true, saveOriginPool = true,
	saveDiagMark = true, saveRetMark = true, saveArrived = true, saveIter = true,
	liveSlots = true, liveStart = true, liveLen = true, capOwner = true, upFn = true,
	declaredReturns = true, bindSingle = true, bindingFirst = true, origin = true,
}
-- Query-only columns and the block-arrival column are rebuilt by the live run; a checkpoint
-- never keeps a pointer into them (they may be casts into an owner buffer).
local RESULT_EXCLUDED_QUERY = {
	blockReached = true,
}
local RESULT_SHARED = {}

local RESULT_EXCLUDED = {
	ir = true, req = true, store = true, options = true, text = true, file = true, fn = true,
	instrCount = true, partial = true, partialLimit = true, partialTarget = true,
	checkpoints = true, blockReached = true, upInputs = true, upInputCount = true,
	envWords = true, envPoolCapacity = true, originPoolCapacity = true,
}

-- Element type of each column, so a snapshot is raw bytes: the guarded test allocator hands out
-- pointers, not VLA arrays, and `ffi.new(ffi.typeof(value))` cannot size one.
local COLUMN_TYPE = {
	declared="uint32_t", readCount="uint32_t", localObject="uint8_t",
	localOrigin="uint32_t", metatable="uint8_t", isTypeCall="uint8_t",
	optionalSlot="uint8_t", nameSlot="uint32_t", nameOwner="uint32_t", nameField="uint32_t",
	initialized="uint8_t", implicit="uint8_t", explicitUnknown="uint8_t", arrayCount="uint32_t",
	tuplePosStart="uint32_t", tuplePosCount="uint32_t", literalShape="uint32_t", escaped="uint8_t",
	fieldRefStart="uint32_t", fieldRefNext="uint32_t", closureOfSlot="int32_t",
	closureLiteral="int32_t", resultNode="uint32_t", producer="uint32_t",
	localUp="uint32_t", fnSlot="uint32_t", bindStart="uint32_t",
	bindSingle="uint32_t", bindCount="uint8_t", bindingFirst="uint32_t",
	callSlot="uint32_t", fieldWriteBase="uint32_t", fieldWriteName="uint32_t",
	fieldWriteValue="uint32_t", callCallee="int32_t", argTypes="uint32_t", argSlots="uint32_t",
	finalTypes="uint32_t", retSlots="uint32_t", scratchExplicit="uint8_t",
	contextParamScratch="uint32_t", scratchTypes="uint32_t", upTypes="uint32_t",
	upAnnot="uint32_t", upCur="uint32_t", bindNext="uint32_t", bindingReads="uint32_t",
	bindWrites="uint32_t", bindingDeclared="int32_t", castInstr="uint32_t", castStart="uint32_t",
	castSlot="uint32_t", castType="uint32_t", castMarker="uint32_t", castUp="uint32_t",
	multiCount="int32_t", tuplePosPool="uint32_t", diagSeen="uint32_t", diagSeenSlot="uint32_t",
	saveCur="uint32_t", saveScratch="uint32_t", savePool="uint32_t", saveOriginPool="uint32_t",
	saveDiagMark="uint32_t", saveRetMark="uint32_t", saveArrived="uint8_t", saveIter="uint8_t",
	cur="uint32_t", scratch="uint32_t", arrived="uint8_t", iter="uint8_t",
	diagMark="uint32_t", retMark="uint32_t", envPool="uint32_t", originPool="uint32_t",
	typeOf="int32_t", slotEntry="int32_t", upWrite="uint32_t", dCode="uint8_t", dSeverity="uint8_t",
	dTag="uint8_t", dStart="uint32_t", dStop="uint32_t", dArgs="uint32_t",
	blockReached="uint8_t",
	captureRow="int32_t", captureColumn="int32_t", captureSlot="int32_t",
	captureFirst="int32_t", captureLast="int32_t", captureValues="uint32_t",
}

--- Raw bytes of an array, and a typed view over a fresh raw allocation. Neither asks the array
--- for its type: a guarded array is a plain pointer.
---@param value ffi.cdata
---@param count integer
---@param size integer
---@return ffi.cdata
local function copyBytes(value, count, size)
	if count <= 0 then count = 1 end
	local raw = ffi.new("uint8_t[?]", count * size) --[[@as ffi.cdata]]
	ffi.copy(raw, value, count * size)
	return raw
end



---@param value unknown
---@param memo table<unknown, unknown>
---@return unknown
local function clone(value, memo)
	local held = memo[value]
	if held ~= nil then return held end
	local kind = type(value)
	if kind == "cdata" then
		error("checkpoint: a snapshot table holds a live cdata column", 0)
	end
	if kind ~= "table" then return value end
	---@type table<unknown, unknown>
	local copy = {}
	memo[value] = copy
	for key, item in pairs(value) do
		if type(item) == "table" then copy[key] = clone(item, memo)
		else copy[key] = item end
	end
	return copy
end

---@class lye.check.Checkpoint
---@field frame lye.check.EnvFrame
---@field depth integer
---@field block integer
---@field first integer
---@field runner table<string, unknown>
---@field columns table<string, lye.check.CheckpointColumn>
---@field result table<string, unknown>
---@field resultColumns table<string, lye.check.CheckpointColumn>
---@field envColumns table<string, lye.check.CheckpointColumn>
---@field env { blockCount: integer, slotCount: integer, envWords: integer }
---@field pool { start: integer, length: integer, slots: ffi.cdata, values: ffi.cdata, origins: ffi.cdata }
---@field setup lye.check.CheckpointSetup
---@field slotCount integer
---@field blockCount integer

--- Blocks a checkpoint may be taken at, in order: outside every loop, reachable only from blocks
--- before them, and starting a stride after the previous one.
---@param ir lye.lower.Body
---@return integer[]
function checkpoint.plan(ir)
	local out = {}
	if ir.instrCount < 2048 then return out end
	local stride = math.max(512, math.floor(ir.instrCount / 14))
	local lastFirst = 0
	for block = 2, ir.blockCount do
		local held = ir.blocks[block]
		if held.first ~= 0 and held.first - lastFirst >= stride then
			local insideLoop = false
			for loop = 1, ir.loopCount do
				local range = ir.loops[loop]
				if range.header < block and block <= ir.blocks[range.header].loopEnd then insideLoop = true; break end
			end
			local reachable = true
			if not insideLoop then
				for other = 1, block - 1 do
					local from = ir.blocks[other]
					for at = 0, from.succLen - 1 do
						local edge = ir.edges[ir.blockSucc[from.succStart + at]]
						if edge.to > block then reachable = false; break end
					end
					if not reachable then break end
				end
			end
			if not insideLoop and reachable then
				out[#out + 1] = block
				lastFirst = held.first
			end
		end
	end
	return out
end

---@param field unknown
---@param name string
---@param columns table<string, lye.check.CheckpointColumn>
---@param count integer?
local function grab(field, name, columns, count)
	local fields = field --[[@as table<string, unknown>]]
	local value = fields[name]
	if value == nil or type(value) ~= "cdata" or count == nil or count <= 0 then return end
	local ctype = COLUMN_TYPE[name]
	if ctype == nil then return end
	local size = ctype == "uint8_t" and 1 or 4
	local valueCount = count
	columns[name] = { data = copyBytes(value --[[@as ffi.cdata]], valueCount, size), count = valueCount, size = size,
		ctype = ctype }
end

--- The state a fresh run computes before its first block. Every checkpoint of one run shares it;
--- a resumed run's own setup must reproduce it exactly (same signature, same seeded columns),
--- otherwise the saved flow state would name another variable or another callable.
---@param ctx lye.check.Context
---@return lye.check.CheckpointSetup
function checkpoint.captureSetup(ctx)
	---@type table<string, lye.check.CheckpointColumn>
	local columns = {}
	local names = {
		"declared", "upAnnot", "upCur", "bindingDeclared", "castInstr", "castSlot", "castType",
		"castMarker", "castUp", "multiCount",
	}
	for index = 1, #names do
		local name = names[index]
		grab(ctx, name, columns, ctx[name .. "Cap"] --[[@as integer?]])
	end
	grab(envModule, "cur", columns, envModule.slotCount)
	return {
		columns = columns,
		signature = ctx.signature, varargType = ctx.varargType, classId = ctx.classId,
		selfDeclStart = ctx.selfDeclStart, snapshotColumns = ctx.snapshotColumns,
		upFieldHead = ctx.upFieldHead,
	}
end

---@param ctx lye.check.Context
---@param block integer
---@return lye.check.Checkpoint
function checkpoint.record(ctx, block)
	---@type table<string, lye.check.CheckpointColumn>
	local columns = {}
	for index = 1, #RUNNER_COLUMNS do
		local name = RUNNER_COLUMNS[index] --[[@as string]]
		grab(ctx, name, columns, ctx[name .. "Cap"] --[[@as integer?]])
	end
	---@type table<string, unknown>
	local runner = {}
	for key, value in pairs(ctx --[[@as table<string, unknown>]]) do
		if not RUNNER_EXCLUDED[key] and columns[key] == nil then
			if key == "inlineChildren" then
				---@type table<unknown, unknown>
				local copy = {}
				local entries = value --[[@as table<unknown, unknown>]]
				for childKey, child in pairs(entries) do copy[childKey] = child end
				runner[key] = copy
			elseif type(value) == "table" then runner[key] = clone(value, {})
			elseif type(value) == "cdata" then
				if not RUNNER_SHARED[key] then
					error("checkpoint: runner column `" .. tostring(key) .. "` is neither snapshotted nor shared", 0)
				end
			else runner[key] = value end
		end
	end
	local env = {
		blockCount = ctx.blockCount, slotCount = ctx.slotCount, envWords = envModule.envWords,
	}
	---@type table<string, lye.check.CheckpointColumn>
	local envColumns = {}
	for index = 1, #ENV_COLUMNS do
		local held = ENV_COLUMNS[index]
		local key = held[1] --[[@as string]]
		---@type integer?
		local count
		if held[2] == "slotCount" then count = ctx.slotCount
		elseif held[2] == "blocks" then count = ctx.blockCount
		else count = envModule.envWords end
		grab(envModule, key, envColumns, count)
	end
	---@type table<string, unknown>
	local result = {}
	---@type table<string, lye.check.CheckpointColumn>
	local resultColumns = {}
	for key, value in pairs(ctx.res --[[@as table<string, unknown>]]) do
		if not RESULT_EXCLUDED[key] then
			if key == "children" then
				---@type lye.check.Result[]
				local list = {}
				local children = value --[[@as lye.check.Result[] ]]
				for index = 1, #children do list[index] = children[index] --[[@as lye.check.Result]] end
				result[key] = list
			elseif type(value) == "table" then
				result[key] = clone(value, {})
			elseif type(value) == "cdata" then
				local count
				if key == "typeOf" or key == "slotEntry" or key == "upWrite"
					or key == "captureRow" then
					count = ctx.res.instrCount + 2
				elseif key == "captureColumn" or key == "captureFirst"
					or key == "captureLast" then count = ctx.slotCount + 1
				elseif key == "captureSlot" then count = (ctx.res.captureColumns or 0) + 1
				elseif key == "captureValues" then count = (ctx.res.captureValueCount or 0) + 1
				elseif key == "dCode" or key == "dSeverity" or key == "dTag" then count = ctx.res.dCapacity + 1
				elseif key == "dStart" or key == "dStop" then count = ctx.res.dCapacity + 1
				elseif key == "dArgs" then count = ctx.res.dArgsLength
				elseif key == "blockReached" then count = ctx.blockCount end
				if count ~= nil then grab(ctx.res, key, resultColumns, count)
				elseif RESULT_SHARED[key] then result[key] = value
				else error("checkpoint: result column `" .. tostring(key) .. "` is neither snapshotted nor shared", 0) end
			else result[key] = value end
		end
	end
	-- The saved environment pool: a plan block lies outside every loop and no edge from an
	-- earlier block passes it, so from here on the run reads only the slices of this block and
	-- later ones, and none of the later ones has been written yet. This block's slice, with the
	-- slots it lists, is the whole pool state a resumed run needs.
	local poolStart, poolLength = envModule.liveStart[block], envModule.liveLen[block]
	local pool = {
		start = poolStart, length = poolLength,
		slots = copyBytes(envModule.liveSlots + poolStart, poolLength, 4),
		values = copyBytes(envModule.envPool + poolStart, poolLength, 4),
		origins = copyBytes(envModule.originPool + poolStart, poolLength, 4),
	}
	return {
		frame = envModule.currentFrame(), depth = envModule.depth,
		block = block, first = ctx.ir.blocks[block].first,
		runner = runner, columns = columns, result = result, resultColumns = resultColumns,
		env = env, envColumns = envColumns, pool = pool, setup = ctx.checkpointSetup or checkpoint.captureSetup(ctx),
		slotCount = ctx.slotCount, blockCount = ctx.blockCount,
	}
end

---@param a unknown
---@param b unknown
---@param count integer
---@param size integer
---@return boolean
local function arrayEqual(a, b, count, size)
	if a == nil or b == nil then return a == b end
	if count <= 0 then return true end
	local bytes = count * size
	local left = ffi.cast("const uint8_t*", a)
	local right = ffi.cast("const uint8_t*", b)
	for index = 0, bytes - 1 do
		if left[index] ~= right[index] then return false end
	end
	return true
end

---@param ctx lye.check.Context
---@param cp lye.check.Checkpoint
---@return boolean
function checkpoint.verify(ctx, cp)
	if cp.depth ~= envModule.depth or cp.frame ~= envModule.currentFrame() then
		return false
	end
	-- The saved environment's arrays are sized by the live run's env.begin; a snapshot taken for
	-- another slot/block/word layout cannot be restored into them.
	if cp.env.slotCount ~= envModule.slotCount or cp.env.blockCount ~= envModule.blockCount
		or cp.env.envWords ~= envModule.envWords then
		return false
	end
	-- The new lowering must save the same slots at the block, or the slice names other slots.
	local pool = cp.pool
	if envModule.liveStart[cp.block] ~= pool.start or envModule.liveLen[cp.block] ~= pool.length
		or not arrayEqual(envModule.liveSlots + pool.start, pool.slots, pool.length, 4) then
		return false
	end
	local setup = cp.setup
	if ctx.signature ~= setup.signature or ctx.varargType ~= setup.varargType
		or ctx.classId ~= setup.classId or ctx.selfDeclStart ~= setup.selfDeclStart
		or ctx.snapshotColumns ~= setup.snapshotColumns or ctx.upFieldHead ~= setup.upFieldHead then
		return false
	end
	local ctxFields = ctx --[[@as table<string, unknown>]]
	for name, held in pairs(setup.columns) do
		local current
		if name == "cur" then current = envModule.cur else current = ctxFields[name] end
		if not arrayEqual(current, held.data, held.count, held.size) then return false end
	end
	return true
end

--- Copy a snapshot column into the live array it belongs to. Restore never allocates or
--- reassigns: the resumed run's setup and `env.begin` already sized every column for the new
--- layout, and the owners' capacity scalars must keep describing the very arrays they do.
---@param target unknown
---@param name string
---@param held lye.check.CheckpointColumn?
---@param capacity integer?
---@return boolean
local function restoreInto(target, name, held, capacity)
	if held == nil then return true end
	local values = target --[[@as table<string, unknown>]]
	local current = values[name]
	if current == nil or capacity == nil or held.count > capacity then return false end
	ffi.copy(current --[[@as ffi.cdata]], held.data, held.count * held.size)
	return true
end

--- The live capacity of a runner column, or nil when the column is not there.
---@param ctx lye.check.Context
---@param name string
---@return integer?
local function runnerCapacity(ctx, name)
	return ctx[name .. "Cap"] --[[@as integer?]]
end

---@param name string
---@return integer?
local function envCapacity(name)
	if name == "cur" or name == "scratch" or name == "arrived" or name == "iter"
		or name == "diagMark" or name == "retMark" then
		return envModule.capacity(name)
	end
	return nil
end

---@param ctx lye.check.Context
---@param name string
---@return integer?
local function resultCapacity(ctx, name)
	if name == "typeOf" or name == "slotEntry" or name == "upWrite" or name == "captureRow" then
		return ctx.res.instrCount + 2
	end
	if name == "captureColumn" or name == "captureFirst" or name == "captureLast" then
		return ctx.slotCount + 1
	end
	if name == "captureSlot" then return (ctx.res.captureColumns or 0) + 1 end
	if name == "captureValues" then return (ctx.res.captureValueCount or 0) + 1 end
	if name == "blockReached" then return ctx.blockCount end
	if name == "dCode" or name == "dSeverity" or name == "dTag"
		or name == "dStart" or name == "dStop" then
		return ctx.res.dCapacity + 1
	end
	if name == "dArgs" then return ctx.res.dArgsLength end
	return nil
end

--- Size the result's lazily grown columns for a checkpoint before restoring it. This is setup:
--- the result columns start empty because most bodies raise no diagnostic, so a checkpoint whose
--- prefix already published rows needs the rows' capacity back before the bytes can be copied.
---@param ctx lye.check.Context
---@param cp lye.check.Checkpoint
---@return boolean
function checkpoint.reserve(ctx, cp)
	local rows = 0
	for name, held in pairs(cp.resultColumns) do
		if name == "dCode" or name == "dSeverity" or name == "dTag"
			or name == "dStart" or name == "dStop" then
			if held.count - 1 > rows then rows = held.count - 1 end
		elseif name == "typeOf" or name == "slotEntry" or name == "upWrite" then
			if held.count > ctx.res.instrCount + 2 then return false end
		end
	end
	if rows > 0 then require("lye-check.diag").reserve(ctx.res, rows) end
	return true
end

---@param ctx lye.check.Context
---@param request { checkpoint: lye.check.Checkpoint, nodeDelta: integer?, declDelta: integer?, bodyDelta: integer?, log: { start: integer, delta: integer }[]? }
---@return integer block, ready to continue; 0 when the checkpoint does not fit and a fresh run is required
function checkpoint.restore(ctx, request)
	local cp = request.checkpoint
	local envFields = envModule --[[@as table<string, unknown>]]
	-- Check every column before writing any: a partial restore would leave a context that is
	-- neither the old state nor the fresh setup.
	for name, held in pairs(cp.columns) do
		local capacity = runnerCapacity(ctx, name)
		if ctx[name] == nil or capacity == nil or held.count > capacity then
			return 0
		end
	end
	for name, held in pairs(cp.envColumns) do
		local capacity = envCapacity(name)
		if envFields[name] == nil or capacity == nil or held.count > capacity then
			return 0
		end
	end
	for name, held in pairs(cp.resultColumns) do
		if name ~= "slotEntry" then
			local capacity = resultCapacity(ctx, name)
			if ctx.res[name] == nil or capacity == nil or held.count > capacity then
				return 0
			end
		end
	end
	for name, held in pairs(cp.columns) do
		if not restoreInto(ctx, name, held, runnerCapacity(ctx, name)) then return 0 end
	end
	for name, held in pairs(cp.envColumns) do
		if not restoreInto(envModule, name, held, envCapacity(name)) then return 0 end
	end
	local pool = cp.pool
	if pool.length > 0 then
		ffi.copy(envModule.envPool + pool.start, pool.values, pool.length * 4)
		ffi.copy(envModule.originPool + pool.start, pool.origins, pool.length * 4)
	end
	for name, held in pairs(cp.resultColumns) do
		if name ~= "slotEntry" then
			if not restoreInto(ctx.res, name, held, resultCapacity(ctx, name)) then return 0 end
		end
	end
	-- Only after the columns copied cleanly: the scalar/table state that describes them.
	local ctxFields = ctx --[[@as table<string, unknown>]]
	for key, value in pairs(cp.runner) do
		local capacity = type(key) == "string" and key:match("Cap$")
		if not capacity and type(value) ~= "cdata" then
			if type(value) == "table" then ctxFields[key] = clone(value, {})
			else ctxFields[key] = value end
		end
	end
	local resFields = ctx.res --[[@as table<string, unknown>]]
	for key, value in pairs(cp.result) do
		if key == "children" then
			---@type lye.check.Result[]
			local list = {}
			local children = value --[[@as lye.check.Result[] ]]
			for index = 1, #children do list[index] = children[index] --[[@as lye.check.Result]] end
			ctx.res.children = list
		end
	end
	for key, value in pairs(cp.result) do
		-- Capacity scalars describe the live arrays setup/reserve sized; restoring the old ones
		-- would make the next grow or write trust a capacity the array does not have.
		local capacity = type(key) == "string" and (key:match("Capacity$") or key:match("Length$")
			or key:match("Cap$"))
		-- `children` was copied element-by-element above; cloning the table here deep-copies every
		-- child Result (282k entries on the corpus body) for no change in state.
		if key ~= "children" and not capacity and type(value) ~= "cdata" then
			if type(value) == "table" then resFields[key] = clone(value, {})
			else resFields[key] = value end
		end
	end
	-- Ids and positions the restored state names are the previous tree's.
	local nodeDelta = request.nodeDelta or 0
	local bodyDelta = request.bodyDelta or 0
	if nodeDelta ~= 0 and ctx.resultNode ~= nil then
		for slot = 0, ctx.slotCount do
			local node = ctx.resultNode[slot]
			if node ~= 0 then ctx.resultNode[slot] = node + nodeDelta end
		end
	end
	if nodeDelta ~= 0 and ctx.inlineChildAt ~= nil then
		local mapped = {}
		for node, child in pairs(ctx.inlineChildAt) do mapped[node + nodeDelta] = child end
		ctx.inlineChildAt = mapped
	end
	local log = request.log
	if log ~= nil and #log > 0 then
		local entries = log
		-- The snapshot predates every edit in the log; each stored position moves through all of
		-- them in order, not by one uniform delta.
		---@param position integer
		---@return integer
		local function shift(position)
			if position <= 0 then return position end
			for index = 1, #entries do
				local held = entries[index]
				if position >= held.start then position = position + held.delta end
			end
			return position
		end
		if ctx.deadStart ~= nil and ctx.deadStart > 0 then ctx.deadStart = shift(ctx.deadStart) end
		for row = 1, ctx.res.diagCount do
			if ctx.res.dStart[row] > 0 then
				ctx.res.dStart[row] = shift(ctx.res.dStart[row])
				ctx.res.dStop[row] = shift(ctx.res.dStop[row])
			end
		end
	elseif bodyDelta ~= 0 then
		if ctx.deadStart ~= nil and ctx.deadStart > 0 then ctx.deadStart = ctx.deadStart + bodyDelta end
		for row = 1, ctx.res.diagCount do
			if ctx.res.dStart[row] > 0 then
				ctx.res.dStart[row] = ctx.res.dStart[row] + bodyDelta
				ctx.res.dStop[row] = ctx.res.dStop[row] + bodyDelta
			end
		end
	end
	return cp.block
end

return checkpoint
