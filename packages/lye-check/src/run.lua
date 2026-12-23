--[[
	The body checker: one forward pass over a lowered body in RPO.

	`transfer` is the only instruction walker. It branches on the opcode, types the instruction,
	applies the fused checks and writes `typeOf`. `leave` pushes the current environment along
	each out-edge, applying that edge's facts and joining into saved environments. Loops re-run
	their header until the entry state stops changing; diagnostics from a re-run are truncated to
	the mark taken at the header, so only the final pass is published.

	Nested inline function literals are checked in the parent's call typing, with the shared
	environment state saved and restored around the child.
]]

local ffi = require("ffi")
local ast = require("lye-parser.ast")
local lower = require("lye-lower")
local ops = require("lye-lower.ops")
local types = require("lye-types")
local compareTypes = require("lye-types.compare")
local sig = require("lye-signature")
local sigFfi = require("lye-signature.ffi")
local sigFields = require("lye-signature.fields")
local operators = require("lye-signature.operators")
local columns = require("lye-skeleton.columns")
local sigQuery = require("lye-signature.query")
local env = require("lye-check.env")
local facts = require("lye-check.facts")
local calls = require("lye-check.calls")
local diag = require("lye-check.diag")
local indexOps = require("lye-check.index_ops")
local checkpoint = require("lye-check.checkpoint")
local result = require("lye-check.result")
local flow = require("lye-check.flow")
local body = require("lye-check.body")
local transferGlobals = require("lye-check.transfer.globals")

local branchTruthFallback, applyCorrRestore, restart = flow.branchTruthFallback, flow.applyCorrRestore, flow.restart
local contextAt, queryContext = body.at, body.query
local resetBody = body.resetBody
local checkUntypedParams, checkWrittenParams = body.checkUntypedParams, body.checkWrittenParams
local upvalueInlineCast, stopBlockFor, signatureSelfGeneric = body.upvalueInlineCast, body.stopBlockFor, body.signatureSelfGeneric
local loops = require("lye-check.loops")

-- Loop convergence is asserted in tests only: the checker never truncates a fixpoint to a pass
-- count, so the bound must not change an answer. A body that does not converge is a checker bug.
local TEST_SETUP = package.loaded["lye-lexer.testing.setup"]
local CHECK_PASSES = TEST_SETUP ~= nil
local LOOP_PASS_LIMIT = 64

local KIND = types.KIND
local FLAG = types.FLAG
local CODE = diag.CODE

--- Whether a read's node is part of a safe-navigation chain: the guarded suffix and every later
--- access written on it. The chain gives nil when the guarded receiver was absent, and every
--- later access runs on the present part, so its receiver is never the nil the chain may produce.
---@param ctx lye.check.Context
---@param node integer?
---@return boolean
local function inSafeChain(ctx, node)
	return node ~= nil and node ~= 0 and ctx.tree ~= nil and ctx.tree:inSafeChain(node)
end

--- Make a chain read's value optional: the guard may skip it and give nil. An error, nil or an
--- already-optional value is left as it is.
---@param store lye.types.Store
---@param id integer
---@return integer
local function optionalChainValue(store, id)
	local kind = store:kindOf(id)
	if kind == KIND.error or kind == KIND["nil"] or store:containsNil(id) then return id end
	return store:union2(id, store:nilType())
end

local run = {}
run.stats = {}

local MAX_INLINE_DEPTH = 16
local EMPTY_FIELDS = {}
local METAMETHODS = {
	__add = true, __sub = true, __mul = true, __div = true, __mod = true, __pow = true,
	__unm = true, __idiv = true, __band = true, __bor = true, __bxor = true, __bnot = true,
	__shl = true, __shr = true, __concat = true, __len = true, __eq = true, __lt = true,
	__le = true, __index = true, __newindex = true, __call = true, __tostring = true,
	__metatable = true, __name = true, __pairs = true, __ipairs = true, __gc = true,
	__close = true, __mode = true,
}
--- Builtins that only read their arguments. A table passed to one keeps the field facts a
--- guard proved; every other call may write through the argument, so the facts end there.
local PURE_CALLS = {
	type = true, tostring = true, tonumber = true, pairs = true, ipairs = true,
	next = true, rawget = true, rawlen = true, select = true, assert = true, error = true,
	print = true,
}
local TYPE_NAMES = {
	["nil"] = true, ["boolean"] = true, ["number"] = true, ["string"] = true,
	["table"] = true, ["function"] = true, ["thread"] = true, ["userdata"] = true,
	["cdata"] = true,
}
local ARITH_META = {
	["+"] = "__add", ["-"] = "__sub", ["*"] = "__mul", ["/"] = "__div", ["%"] = "__mod",
	["^"] = "__pow", ["//"] = "__idiv",
}

---@class lye.check.ReturnGroup
---@field slots integer[] member slot per result position, 0 when the member was written
---@field position table<integer, integer> slot -> the result position it holds
---@field rows integer[][] the answers a call can give, position-wise
---@field base integer[] the position-wise value the call wrote, per position
---@field scoped integer[] 1 for a row visible only in the region its edge dominates
---@field declared integer[] 1 for a position a written `---@return` governs

---@class lye.check.Save
---@field saveCur ffi.array<ffi.uint32_t>
---@field saveScratch ffi.array<ffi.uint32_t>
---@field savePool ffi.array<ffi.uint32_t>
---@field saveOriginPool ffi.array<ffi.uint32_t>
---@field saveDiagMark ffi.array<ffi.uint32_t>
---@field saveRetMark ffi.array<ffi.uint32_t>
---@field saveArrived ffi.array<ffi.uint8_t>
---@field saveIter ffi.array<ffi.uint8_t>
---@field poolSize integer
---@field blocks integer?

---@class lye.check.Cast
---@field name string?
---@field offset integer?
---@field spec string?
---@field marker string?
---@field type integer?
---@field exprStart integer?
---@field exprStop integer?
---@field typeText string?
---@field declaration integer?

---@class lye.check.CheckpointColumn
---@field data ffi.cdata
---@field count integer
---@field size integer
---@field ctype string?

---@class lye.check.CheckpointSetup
---@field columns table<string, lye.check.CheckpointColumn>
---@field signature integer
---@field varargType integer
---@field classId integer
---@field selfDeclStart integer?
---@field snapshotColumns integer
---@field upFieldHead integer

---@class lye.check.Context
---@field optionalSlot ffi.array<ffi.uint8_t>
---@field explicitUnknown ffi.array<ffi.uint8_t>
---@field retSlots ffi.array<ffi.uint32_t>
---@field scratchExplicit ffi.array<ffi.uint8_t>
---@field bindingDeclared ffi.array<ffi.int32_t>
---@field req lye.check.Request
---@field ws lye.sig.Workspace
---@field file lye.FileId
---@field fn integer
---@field ir lye.lower.Body
---@field store lye.types.Store
---@field tree lye.Tree?
---@field options lye.check.Options
---@field res lye.check.Result
---@field cur ffi.array<ffi.uint32_t>
---@field liveStart ffi.array<ffi.uint32_t>?
---@field liveLen ffi.array<ffi.uint32_t>?
---@field liveSlots ffi.array<ffi.uint32_t>?
---@field typeOf ffi.array<ffi.int32_t>
---@field slotEntry ffi.array<ffi.int32_t>
---@field snapshotRow ffi.array<ffi.int32_t> closure instruction -> capture row, 0 when not recorded
---@field snapshotColumn ffi.array<ffi.int32_t> captured slot -> column in a capture row, 0 when not captured
---@field snapshotSlot ffi.array<ffi.int32_t> capture column -> slot
---@field snapshotFirst ffi.array<ffi.int32_t> captured slot -> first instruction its binding covers
---@field snapshotLast ffi.array<ffi.int32_t> captured slot -> last instruction its binding covers
---@field snapshotValues ffi.array<ffi.uint32_t> capture rows, `captureColumns` words per row
---@field snapshotColumns integer
---@field snapshotRows integer
---@field slotCount integer
---@field localOriginCap integer?
---@field literalShapeCap integer?
---@field blockCount integer
---@field instrCount integer
---@field varargType integer
---@field dead boolean
---@field deadName integer
---@field restart integer
---@field silent boolean
---@field depth integer
---@field parent lye.check.Context?
---@field envEpoch integer?
---@field envScalars { slotCount: integer, blockCount: integer, localHigh: integer, envWords: integer, poolHigh: integer }?
---@field closureInstr integer
---@field paramOverride integer[]?
---@field classId integer
---@field classStarts table<integer, integer>? declaration start -> class id
---@field classStartSkeleton lye.skeleton.Skeleton?
---@field upvalueOverride integer[]? enclosing body's type per upvalue at the closure
---@field capturedSlots { slot: integer, start: integer, held: integer }[]? captured locals, their declaration starts, and the closures' writes (-1 until a call first asks)
---@field scarcity table<integer, integer>
---@field severity table<integer, integer>
---@field globalTypes table<integer, integer>? global writes this body has typed, by name id
---@field stats table<string, integer>
---@field inlineStamp integer? generation of the inline memo slots
---@field inlineCap integer? slots in the inline memo table
---@field inlineUsed integer? keys in the current generation
---@field inlineNodes ffi.array<ffi.uint32_t>? literal node per slot
---@field inlineTuples ffi.array<ffi.uint32_t>? hash of the contextual parameter ids per slot
---@field inlineGens ffi.array<ffi.uint32_t>? generation per slot, so a reset needs no clear
---@field inlineValues ffi.array<ffi.int32_t>? checked child index per slot
---@field inlineParamStart ffi.array<ffi.uint32_t>? first pool index of the slot's parameter ids
---@field inlineParamCount ffi.array<ffi.uint32_t>? number of parameter ids for the slot
---@field inlineParamIds ffi.array<ffi.uint32_t>? flat pool of parameter type ids
---@field inlineParamCap integer? ids the pool holds
---@field inlineParamUsed integer? ids written in the current generation
---@field inlineChildren table<integer, lye.check.Result>? checked children for the memo
---@field inlineChildAt table<integer, integer>? literal node -> child index in this parent's results
---@field callCallee ffi.array<ffi.int32_t>
---@field diagSeen ffi.array<ffi.uint32_t>? open-addressed (location, code, args) rows already written in this body
---@field diagSeenCap integer?
---@field diagSeenSlot ffi.array<ffi.uint32_t>? row -> slot in `diagSeen`, so a restart can drop just its rows
---@field diagSeenSlotCap integer?
---@field multiCount ffi.array<ffi.int32_t>
---@field corrGroup table<integer, lye.check.ReturnGroup>? per-path result rows by slot
---@field corrGroupList lye.check.ReturnGroup[]? pooled groups, indexed up to `corrGroupUsed`
---@field corrGroupUsed integer? groups taken from the pool in this body
---@field corrKept integer[][]
---@field corrKeptTested integer[] the tested position's value of each kept row, narrowed by the fact
---@field corrMemberScratch integer[]
---@field callVector table<integer, integer[]>? complete result vector a call produced
---@field pairFlow table<integer, integer>? lazy pairs(source) provenance: negative type id -> source, positive slot -> source*4+role
---@field closureOfSlot ffi.array<ffi.int32_t>
---@field closureLiteral ffi.array<ffi.int32_t> OP_CLOSURE instruction behind every slot a literal was written to
---@field argTypes ffi.array<ffi.uint32_t>
---@field argSlots ffi.array<ffi.uint32_t>
---@field finalTypes ffi.array<ffi.uint32_t>
---@field contextParamScratch ffi.array<ffi.uint32_t>
---@field scratchTypes ffi.array<ffi.uint32_t>
---@field declared ffi.array<ffi.uint32_t>
---@field readCount ffi.array<ffi.uint32_t>
---@field localObject ffi.array<ffi.uint8_t>
---@field metatable ffi.array<ffi.uint8_t>
---@field isTypeCall ffi.array<ffi.uint8_t>
---@field arrayCount ffi.array<ffi.uint32_t>
---@field tuplePosStart ffi.array<ffi.uint32_t> per slot: pool offset of a constructor's written positions
---@field tuplePosCount ffi.array<ffi.uint32_t> per slot: number of written positions
---@field tuplePosPool ffi.array<ffi.uint32_t> flat pool of positional types, reused per body
---@field literalShape ffi.array<ffi.uint32_t> per slot: the constructor's shape with pre-widen literal fields
---@field escaped ffi.array<ffi.uint8_t>
---@field fieldRefStart ffi.array<ffi.uint32_t>
---@field fieldRefNext ffi.array<ffi.uint32_t>
---@field upFieldHead integer first upvalue-field pseudo-slot, chained through fieldRefNext
---@field upTypes ffi.array<ffi.uint32_t>
---@field upAnnot ffi.array<ffi.uint32_t>
---@field upCur ffi.array<ffi.uint32_t> narrowed type of each upvalue in the current environment
---@field upFn ffi.array<ffi.uint32_t> skeleton function an upvalue captures, 0 when not a function declaration
---@field localUp ffi.array<ffi.uint32_t> upvalue index a slot was read from, 0 for an ordinary slot
---@field upWrite ffi.array<ffi.uint32_t> upvalue an index write evolved, per instruction, 0 for another write
---@field fnSlot ffi.array<ffi.uint32_t> skeleton function index a slot's closure was built from, 0 otherwise
---@field localOrigin ffi.array<ffi.uint32_t>
---@field nameSlot ffi.array<ffi.uint32_t> root name id of the value in each slot, 0 when unnamed
---@field nameOwner ffi.array<ffi.uint32_t> slot id of a composed name's prefix, 0 at the root
---@field nameField ffi.array<ffi.uint32_t> field name id of a composed name
---@field initialized ffi.array<ffi.uint8_t> slot has had an explicit write
---@field implicit ffi.array<ffi.uint8_t> slot holds the lowering's implicit nil for an uninitialized read
---@field pendingFieldName integer field name of the last field write, replayed after lowering invalidation
---@field pendingFieldValue integer value of the last field write
---@field pendingFieldRoot integer object identity of the last field write
---@field pendingIndex integer index-key tag of the last index write, 0 when none
---@field indexBounds table<integer, { decl: integer, pathKey: integer, baseRoot: integer, baseUp: integer, fromField: boolean, literalUpper: integer? }>?
---@field lengthBases table<integer, { pathKey: integer, baseRoot: integer, baseUp: integer, fromField: boolean }>?
---@field fieldWriteBase ffi.array<ffi.uint32_t> object identity of each recorded field write
---@field fieldWriteName ffi.array<ffi.uint32_t> field name of each recorded field write
---@field fieldWriteValue ffi.array<ffi.uint32_t> value of each recorded field write
---@field fieldWriteCount integer recorded field writes
---@field resultNode ffi.array<ffi.uint32_t> AST node that produced the value in each slot
---@field producer ffi.array<ffi.uint32_t> instruction that produced the value in each slot
---@field castCount integer casts active in this body
---@field castInstr ffi.array<ffi.uint32_t> cast application instruction, 0 for a named cast waiting on its offset
---@field castStart ffi.array<ffi.uint32_t> named-cast directive offset
---@field castSlot ffi.array<ffi.uint32_t> named-cast slot, 0 for inline @as
---@field castUp ffi.array<ffi.uint32_t> named-cast upvalue index, 0 for a slot or inline @as
---@field castType ffi.array<ffi.uint32_t> parsed cast type
---@field castMarker ffi.array<ffi.uint32_t> cast marker string id, 0 for replace
---@field callSlot ffi.array<ffi.uint32_t> name id of each CALL's callee, 0 when unnamed
---@field bindingFirst ffi.array<ffi.uint32_t>
---@field bindingFirstCap integer
---@field bindStart ffi.array<ffi.uint32_t>
---@field bindNext ffi.array<ffi.uint32_t>
---@field bindingReads ffi.array<ffi.uint32_t>
---@field bindSingle ffi.array<ffi.uint32_t>
---@field bindCount ffi.array<ffi.uint8_t>
---@field bindWrites ffi.array<ffi.uint32_t> syntactic writes per binding
---@field declaredReturns ffi.array<ffi.uint32_t>
---@field signature integer
---@field save lye.check.Save?
---@field retPrev integer
---@field restartBudget integer restarts left; a test-only assertion, never truncates the fixpoint
---@field targetInstr integer? stop the run at the outermost loop enclosing this instruction
---@field stopBlock integer? block the run stops after, 0 for a full run
---@field partial boolean? the result answers only the prefix up to targetInstr
---@field deadReport boolean
---@field deadHandled boolean
---@field captureSlot integer
---@field captureAt integer
---@field captureAny boolean? capture a slot without requiring its binding to cover the instruction
---@field captureAfter boolean? record the state after the instruction's transfer, not before
---@field captured integer?
---@field checkChild fun(parent: lye.check.Context, closureInstr: integer, childFn: integer, overrideParams: integer[]?, signatureOverride: integer?, noescape: boolean?): lye.check.Result
---@field childFnOf fun(ctx: lye.check.Context, closureInstr: integer): integer
---@field ensureAliases fun(ctx: lye.check.Context, id: integer): nil
---@field retTypes integer[]
---@field retMax integer
---@field retVariadic boolean
---@field hasReturn boolean
---@field emptyObject integer
---@field retCount integer
---@field castSkeleton lye.skeleton.Skeleton?
---@field castVersion number
---@field castList lye.check.Cast[]?
---@field annotationSkeleton lye.skeleton.Skeleton?
---@field annotationStarts table<integer, string>?
---@field functionSkeleton lye.skeleton.Skeleton?
---@field functionStarts table<integer, integer>?
---@field saveCur ffi.array<ffi.uint32_t>
---@field saveScratch ffi.array<ffi.uint32_t>
---@field savePool ffi.array<ffi.uint32_t>
---@field saveOriginPool ffi.array<ffi.uint32_t>
---@field saveDiagMark ffi.array<ffi.uint32_t>
---@field saveRetMark ffi.array<ffi.uint32_t>
---@field saveArrived ffi.array<ffi.uint8_t>
---@field saveIter ffi.array<ffi.uint8_t>
---@field fieldWriteValueCap integer?
---@field tuplePosPoolCap integer?
---@field signatureGiven integer?
---@field selfDeclStart integer?
---@field functionRevision number?
---@field currentBlock integer?
---@field classStartRevision number?
---@field checkpointSetup lye.check.CheckpointSetup?
---@field checkpointPlan integer[]?
---@field checkpointNext integer?
---@field castRevision number?
---@field annotationRevision number?
---@field calleeTexts table<integer, string>?
---@field fieldOfName fun(ctx: lye.check.Context, base: integer, name: string): integer
---@field corrRestore table<integer, integer[]>
---@field bindPools table<integer, { result: table<string, integer>, names: table<string, boolean>, preferred: table<string, boolean>, conflicts: table<integer, boolean>, exact: table<string, boolean>, omitted: table<string, boolean>, members: integer[] }>?
---@field inCallArg boolean?
---@field paramOverrideCount integer?
---@field openParams integer? a bit for each contextual parameter whose type the call learned from its arguments
---@field stopInstr integer
---@field tuplePosUsed integer
---@field implicitReturn boolean
---@field deadStart integer
---@field nameCopies table<integer, integer[]>?
---@field positivePaths table<integer, boolean>?
---@field oneSlotCount integer
---@field oneSlots integer[]
---@field hasArrayCount boolean

---@class lye.check.Column
---@field name string
---@field capKey string
---@field array string

---@param ctx lye.check.Context
---@param column lye.check.Column
---@param count integer
---@return ffi.array<unknown>
local function ensure(ctx, column, count)
	local fields = ctx --[[@as table<string, unknown>]]
	local need = count > 0 and count or 1
	local cap = fields[column.capKey] --[[@as integer?]] or 0
	if cap >= need then return fields[column.name] --[[@as ffi.array<unknown>]] end
	local next = cap > 0 and cap or 1
	while next < need do next = next * 2 end
	local columnValue = ffi.new(column.array, next + 1) --[[@as ffi.array<unknown>]]
	fields[column.name] = columnValue
	fields[column.capKey] = next
	return columnValue
end

-- Every FFI column the checker sizes, grouped by what the count means. Capacity lives beside
-- each column (`ctx[column .. "Cap"]`); a reused context grows one group at a time.
local COLUMN_GROUPS = {
	slot = {
		{ "declared", "uint32_t" }, { "readCount", "uint32_t" }, { "localObject", "uint8_t" },
		{ "localOrigin", "uint32_t" }, { "metatable", "uint8_t" }, { "isTypeCall", "uint8_t" },
		{ "optionalSlot", "uint8_t" }, { "nameSlot", "uint32_t" },
		{ "nameOwner", "uint32_t" }, { "nameField", "uint32_t" }, { "initialized", "uint8_t" },
		{ "implicit", "uint8_t" }, { "explicitUnknown", "uint8_t" }, { "arrayCount", "uint32_t" },
		{ "tuplePosStart", "uint32_t" }, { "tuplePosCount", "uint32_t" },
		{ "literalShape", "uint32_t" },
		{ "escaped", "uint8_t" }, { "fieldRefStart", "uint32_t" },
		{ "fieldRefNext", "uint32_t" }, { "closureOfSlot", "int32_t" },
		{ "closureLiteral", "int32_t" }, { "localUp", "uint32_t" },
		{ "fnSlot", "uint32_t" },
		{ "bindStart", "uint32_t" }, { "bindSingle", "uint32_t" }, { "bindCount", "uint8_t" },
		{ "bindingFirst", "uint32_t" }, { "resultNode", "uint32_t" }, { "producer", "uint32_t" },
	},
	instruction = {
		{ "callSlot", "uint32_t" }, { "fieldWriteBase", "uint32_t" },
		{ "fieldWriteName", "uint32_t" }, { "fieldWriteValue", "uint32_t" },
		{ "callCallee", "int32_t" },
	},
	argument = {
		{ "argTypes", "uint32_t" }, { "argSlots", "uint32_t" }, { "finalTypes", "uint32_t" },
		{ "retSlots", "uint32_t" },
		{ "scratchExplicit", "uint8_t" },
		{ "contextParamScratch", "uint32_t" }, { "scratchTypes", "uint32_t" },
	},
	upvalue = { { "upTypes", "uint32_t" }, { "upAnnot", "uint32_t" }, { "upCur", "uint32_t" },
		{ "upFn", "uint32_t" } },
	binding = {
		{ "bindNext", "uint32_t" }, { "bindingReads", "uint32_t" }, { "bindWrites", "uint32_t" },
		{ "bindingDeclared", "int32_t" },
	},
	cast = {
		{ "castInstr", "uint32_t" }, { "castStart", "uint32_t" }, { "castSlot", "uint32_t" },
		{ "castType", "uint32_t" }, { "castMarker", "uint32_t" }, { "castUp", "uint32_t" },
	},
	multi = { { "multiCount", "int32_t" } },
	saveSlot = { { "saveCur", "uint32_t" }, { "saveScratch", "uint32_t" } },
	tuplePool = { { "tuplePosPool", "uint32_t" } },
	savePool = { { "savePool", "uint32_t" }, { "saveOriginPool", "uint32_t" } },
	saveBlock = {
		{ "saveDiagMark", "uint32_t" },
		{ "saveRetMark", "uint32_t" }, { "saveArrived", "uint8_t" }, { "saveIter", "uint8_t" },
	},
}

-- One descriptor per column, built once: `ensure` reads `ctx[column.name]` and
-- `ctx[column.capKey]` and never builds a string on the per-body path.
	for _, columns in pairs(COLUMN_GROUPS) do
		for index = 1, #columns do
			local column = columns[index]
			local name, element = column[1], column[2]
			if name == nil or element == nil then
				error("checker column group has an incomplete column descriptor")
			end
			columns[index] = { name = name, capKey = name .. "Cap", array = element .. "[?]" }
		end
	end

---@param ctx lye.check.Context
---@param group string
---@param count integer
local function sizeColumns(ctx, group, count)
	local columns = assert(COLUMN_GROUPS[group], "unknown checker column group " .. group)
	for index = 1, #columns do
		ensure(ctx, columns[index] --[[@as lye.check.Column]], count)
	end
end


---@param ctx lye.check.Context
---@return nil
local function saveEnv(ctx)
	env.push()
	ctx.envScalars = {
		slotCount = env.slotCount,
		blockCount = env.blockCount,
		localHigh = env.localHigh,
		envWords = env.envWords,
		poolHigh = env.poolHigh,
	}
end

---@param ctx lye.check.Context
---@return nil
local function restoreEnv(ctx)
	local held = ctx.envScalars
	env.pop()
	if held ~= nil then
		env.slotCount = held.slotCount
		env.blockCount = held.blockCount
		env.localHigh = held.localHigh
		env.envWords = held.envWords
		env.poolHigh = held.poolHigh
		ctx.envScalars = nil
	end
end

--- A write or cast to a correlated member ends its membership: the member now has its own
--- narrower value, and a later restore of the call's row group must not put the old base back.
---@param ctx lye.check.Context
---@param slot integer
---@return nil
local function leaveCorrelation(ctx, slot)
	local group = ctx.corrGroup and ctx.corrGroup[slot]
	if group ~= nil then
		local position = group.position[slot]
		group.position[slot] = nil
		ctx.corrGroup[slot] = nil
		-- The group's slot column is read positionally when fitting a sibling write; a member
		-- that left the group must not be read there as a stale participant.
		if position ~= nil and group.slots[position] == slot then group.slots[position] = 0 end
	end
	local restores = ctx.corrRestore
	if restores ~= nil then
		for block in pairs(restores) do
			local list = restores[block] --[[@as integer[] ]]
			local write = 1
			for read = 1, #list, 2 do
				if list[read] ~= slot then
					list[write] = list[read]
					list[write + 1] = list[read + 1]
					write = write + 2
				end
			end
			for stale = write, #list do list[stale] = nil end
		end
	end
end

---@param ctx lye.check.Context
---@param slot integer
---@return nil
local function clearPairRole(ctx, slot)
	if ctx.pairFlow ~= nil then ctx.pairFlow[slot] = nil end
end

---@param ctx lye.check.Context
---@param from integer
---@param to integer
---@return nil
local function copyPairRole(ctx, from, to)
	if ctx.pairFlow ~= nil then ctx.pairFlow[to] = ctx.pairFlow[from] end
end

---@param ctx lye.check.Context
---@param instruction integer
---@param id integer
---@return nil
local function setResult(ctx, instruction, id)
	ctx.typeOf[instruction] = id
	local dst = ctx.ir.dst[instruction]
	if dst ~= 0 then
		clearPairRole(ctx, dst)
		-- A result written into a member of a call's row group is a new value, not that call's
		-- answer: a copy re-joins the group right after (`copyCorrelation`), anything else
		-- (`r = ok` then `r = 1` in `ok and 1 or 2`) must not stay the position's register.
		if ctx.corrGroup ~= nil and ctx.corrGroup[dst] ~= nil then leaveCorrelation(ctx, dst) end
		ctx.cur[dst] = id
		ctx.resultNode[dst] = ctx.ir.node[instruction]
		ctx.producer[dst] = instruction
		ctx.nameSlot[dst] = 0
		ctx.nameOwner[dst] = 0
		ctx.nameField[dst] = 0
		ctx.implicit[dst] = 0
		ctx.localUp[dst] = 0
		ctx.localObject[dst] = 0
		ctx.localOrigin[dst] = 0
		ctx.metatable[dst] = 0
		ctx.isTypeCall[dst] = 0
		ctx.optionalSlot[dst] = 0
		ctx.initialized[dst] = 0
		ctx.explicitUnknown[dst] = 0
		ctx.fnSlot[dst] = 0
	end
end

---@param ctx lye.check.Context
---@param base integer
---@return nil
local function invalidateBase(ctx, base)
	local slot = ctx.fieldRefStart[base]
	while slot ~= 0 do
		ctx.cur[slot] = 0
		slot = ctx.fieldRefNext[slot]
	end
end



--- Clear every field path reached through one slot: the slot's value is being replaced, so any
--- longer path that read a field of the old value has to be answered again from the new one.
---@param ctx lye.check.Context
---@param base integer
---@param depth integer
---@return nil
local function clearFieldRefs(ctx, base, depth)
	local slot = ctx.fieldRefStart[base]
	while slot ~= 0 do
		ctx.cur[slot] = 0
		if depth < 8 then clearFieldRefs(ctx, slot, depth + 1) end
		slot = ctx.fieldRefNext[slot]
	end
end

--- The object identity a slot's field facts are keyed on: the local an alias points at, else the
--- slot itself when it is a declaration or a field path.
---@param ctx lye.check.Context
---@param slot integer
---@return integer
local function identityOf(ctx, slot)
	local origin = ctx.localOrigin[slot]
	if origin ~= 0 then return origin end
	local record = ctx.ir.slots[slot]
	if record ~= nil and (record.decl ~= 0 or record.flags & ops.SLOT_FIELDREF ~= 0) then
		return slot
	end
	return 0
end

--- The narrowed type of one field path, when a guard proved it. `baseSlot` is the slot the
--- read names; aliases (a temporary copied from the local) share the local's identity.
---@param ctx lye.check.Context
---@param baseSlot integer
---@param nameId integer
---@return integer
local function narrowedFieldValue(ctx, baseSlot, nameId)
	local root = identityOf(ctx, baseSlot)
	local slot = root ~= 0 and ctx.fieldRefStart[root] or 0
	while slot ~= 0 do
		local record = ctx.ir.slots[slot]
		if record.fieldName == nameId and record.flags & ops.SLOT_FIELDUP == 0
			and record.flags & ops.SLOT_INDEXREF == 0 then
			local held = ctx.cur[slot]
			if held ~= 0 then return held end
		end
		slot = ctx.fieldRefNext[slot]
	end
	return 0
end

--- End the recorded field writes of a slot and of every field path read through it. A local store
--- replaces the value, so a write the old value saw must not answer for the new one: without this
--- a write inside a loop body survives the back edge and strips the nil from the next iteration's
--- freshly declared local (`local piece = pieces[i]; local shaped = piece.shaped`).
---@param ctx lye.check.Context
---@param slot integer
---@param depth integer
---@return nil
local function forgetFieldWrites(ctx, slot, depth)
	local capacity = ctx.fieldWriteValueCap or 0
	if capacity <= 0 then return end
	local identity = identityOf(ctx, slot)
	local total = ctx.fieldWriteCount
	local limit = total < capacity and total or capacity
	for offset = 1, limit do
		local index = (total - offset) % capacity + 1
		local base = ctx.fieldWriteBase[index]
		if base == slot or (identity ~= 0 and base == identity) then
			ctx.fieldWriteName[index] = 0
		end
	end
	if depth < 8 then
		local child = ctx.fieldRefStart[slot]
		while child ~= 0 do
			forgetFieldWrites(ctx, child, depth + 1)
			child = ctx.fieldRefNext[child]
		end
	end
end

--- End the field facts a local's old value owned when the local is stored to.
---@param ctx lye.check.Context
---@param slot integer
---@return nil
local function rebindLocal(ctx, slot)
	forgetFieldWrites(ctx, slot, 0)
	invalidateBase(ctx, slot)
end

--- End the facts about a field path when a write can change it: the path itself, or a path that
--- reaches through it. A write deeper than the path (`a.b.x = 1`) leaves the value `a.b` holds
--- alone, so only the matching slot and the paths built on top of it are cleared.
---@param ctx lye.check.Context
---@param base integer
---@param nameId integer
---@return nil
local function invalidateField(ctx, base, nameId)
	local slot = ctx.fieldRefStart[base]
	while slot ~= 0 do
		if ctx.ir.slots[slot].fieldName == nameId
			and ctx.ir.slots[slot].flags & ops.SLOT_INDEXREF == 0 then
			ctx.cur[slot] = 0
			clearFieldRefs(ctx, slot, 0)
		end
		slot = ctx.fieldRefNext[slot]
	end
	-- A copied discriminant (`local k = e.kind`) is a snapshot of the field too: writing that
	-- field ends the fact the copy would prove, exactly as reassigning `e` does.
	local root = identityOf(ctx, base)
	local copies = ctx.nameCopies and ctx.nameCopies[root]
	if copies ~= nil then
		for copyIndex = 1, #copies do
			local copy = copies[copyIndex]
			if ctx.nameOwner[copy] == root and ctx.nameField[copy] == nameId then
				ctx.nameOwner[copy] = 0
				ctx.nameField[copy] = 0
			end
		end
	end
	-- A temp copy of a parameter is another root for the same object: its field reads are keyed
	-- on the copy's slot, so a write through one alias must end the facts on every equal probe.
	local wanted = ctx.cur[base]
	if wanted == 0 then return end
	for other = 1, ctx.ir.slotCount do
		local record = ctx.ir.slots[other]
		if record.flags & ops.SLOT_FIELDREF ~= 0 and record.fieldName == nameId
			and record.flags & ops.SLOT_INDEXREF == 0 then
			local otherBase = record.fieldBase
			if otherBase ~= 0 and otherBase ~= base and ctx.cur[otherBase] == wanted then
				ctx.cur[other] = 0
				clearFieldRefs(ctx, other, 0)
			end
		end
	end
end

---@param ctx lye.check.Context
---@param root integer
---@param nameId integer
---@param value integer
---@return nil
local function setFieldRefs(ctx, root, nameId, value)
	local slot = ctx.fieldRefStart[root]
	while slot ~= 0 do
		if ctx.ir.slots[slot].fieldName == nameId
			and ctx.ir.slots[slot].flags & ops.SLOT_INDEXREF == 0 then
			ctx.cur[slot] = value
		end
		slot = ctx.fieldRefNext[slot]
	end
end

local nameOf
local localAnnotationAt

---@param ctx lye.check.Context
---@param nameId integer
---@param nameText string
---@return integer
local function nameArg(ctx, nameId, nameText)
	if nameId ~= 0 then return nameId end
	return diag.pushString(ctx, nameText)
end

---@param ctx lye.check.Context
---@param base integer
---@param name string
---@return integer
--- A field of the string library: the prelude's `string` module when the definitions name one,
--- otherwise the global table the definitions structure (`---@class stringlib` + `string = {}`).
--- A fixture prelude declares only the second, and a string method must still resolve through it.
---@param ctx lye.check.Context
---@param name string
---@return integer
local function stringLibraryField(ctx, name)
	local modules = ctx.ws.prelude.modules
	local module = modules and modules.string
	local found = module and ctx.store:fieldOf(module, name)
	if found and found ~= 0 then return found end
	local global = sig.globalOf(ctx.ws, "string")
	if global ~= 0 then
		found = ctx.store:fieldOf(global, name)
		if found and found ~= 0 then return found end
	end
	return 0
end

--- Resolve a written annotation into a checker value and bind the classes it names. The kernel
--- comparison reads a class's declaration directly, while the signature layer binds its fields
--- lazily; a resolved annotation must not reach a body check before that binding exists.
---@param ctx lye.check.Context
---@param text string
---@param fn integer
---@param start integer?
---@param stop integer?
---@return integer
local function annotationType(ctx, text, fn, start, stop)
	return sig.typeOfText(ctx.ws, ctx.file, text, fn, start, stop)
end

---@param ctx lye.check.Context
---@param base integer
---@param name string
---@return integer
local function fieldOfType(ctx, base, name)
	local kind = ctx.store:kindOf(base)
	if kind == KIND.class then
		local sourceFile, classIndex = sigFields.sourceOf(ctx.ws, base, ctx.store)
		if sourceFile ~= 0 then
			local found = sigFields.fieldOf(ctx.ws, sourceFile, classIndex, name)
			if found and found ~= 0 then
				return sigFields.instanceField(ctx.ws, base, found, ctx.store)
			end
		end
	end
	if kind == KIND.class then
		-- A class field is read through its declaration's contents query. Only a prelude
		-- declaration is declaration-keyed: its row is the encoded definition, not a class
		-- binding another file could have filled. The key is the declaration's name, marker
		-- included, exactly as the prelude recorded it.
		local declaration = ctx.store:declOf(base)
		local declaredName = declaration ~= 0 and ctx.store:nameText(ctx.store:declNameOf(declaration)) or nil
		-- The C namespace's fields are the cdef declarations, not prelude class rows: read the
		-- symbol's synthesized signature before the declaration-keyed fallback.
		if declaredName == "ffi.namespace" or (declaredName and declaredName:match("^ffi%.namespace%*?$")) then
			local symbol = sigFfi.namespaceField(ctx.ws, ctx.file, name)
			if symbol ~= 0 then return symbol end
		end
		if declaredName ~= nil and ctx.ws.prelude.decls[declaredName] == base then
			return ctx.store:fieldOf(base, name) or 0
		end
		-- A class row with no workspace skeleton (an inline ffi.cast callback class) still
		-- carries its `__call` and its inherited fields on its own definition.
		local direct = ctx.store:fieldOf(base, name)
		if direct ~= nil and direct ~= 0 then return direct end
		return 0
	end
	return ctx.store:fieldOf(base, name) or 0
end

--- Whether an index signature keyed by `key` answers the written field name `name`.
--- A literal key names one key; a union of literals answers each of its members; `string`
--- answers every name. An alias is resolved so `table<Color, V>` reads `t.reset`.
---@param store lye.types.Store
---@param key integer
---@param name string
---@param depth integer
---@return boolean
local function keyAcceptsName(store, key, name, depth)
	if key == 0 or depth > 8 then return false end
	local kind = store:kindOf(key)
	if kind == KIND.string then return true end
	if kind == KIND.stringLiteral then return store:textOf(key) == name end
	if kind == KIND.union then
		for index = 1, store:vecCount(1, key) do
			if keyAcceptsName(store, store:vecAt(1, key, index), name, depth + 1) then return true end
		end
		return false
	end
	if kind == KIND.alias then
		local body = store:aliasBody(key)
		if body ~= 0 and body ~= nil then return keyAcceptsName(store, body, name, depth + 1) end
	end
	return false
end

--- The type a read or write on a generic value sees: its written constraint. `Self: Builder`
--- reads `self.values` as the field `Builder` declares and a chain returning `Self` keeps
--- looking members up on the builder.
---@param store lye.types.Store
---@param base integer
---@return integer
local function constraintBase(store, base)
	for _ = 1, 16 do
		if store:kindOf(base) ~= KIND.generic then return base end
		local constraint = store:aOf(base)
		if constraint == 0 or constraint == base then return base end
		base = constraint
	end
	return base
end

--- Whether this body is one of the class's constructors: a `new`/`init` method or a function
--- that builds an instance with `setmetatable(_, Class)`. The skeleton records both.
---@param ctx lye.check.Context
---@param base integer
---@return boolean
local function constructorWritesClass(ctx, base)
	if ctx.fn == 0 then return false end
	local fileRecord = ctx.ws.files[ctx.file]
	local skeleton = fileRecord and fileRecord.skeleton
	if skeleton == nil then return false end
	local sourceFile, sourceClass = sigFields.sourceOf(ctx.ws, base, ctx.store)
	local className = sourceFile ~= 0 and ctx.ws.files[sourceFile]
		and ctx.ws.files[sourceFile].skeleton.classes[sourceClass]
		and ctx.ws.files[sourceFile].skeleton.classes[sourceClass].name
	if className == nil then className = ctx.store:textOf(base) end
	if className == nil then return false end
	for classIndex = 1, #skeleton.classes do
		local class = skeleton.classes[classIndex]
		if class.name == className then
			local constructors = class.constructorIndex
			for index = 1, #constructors do
				if constructors[index] == ctx.fn then return true end
			end
		end
	end
	return false
end

--- Whether a field is readonly on this type, through any union member or class parent.
---@param ctx lye.check.Context
---@param base integer
---@param name string
---@param depth integer?
---@return boolean
local function constFieldOn(ctx, base, name, depth)
	local store = ctx.store
	local level = depth or 0
	if base == 0 or level > 16 then return false end
	local typeKind = store:kindOf(base)
	if typeKind == KIND.class then return store:fieldConstOf(base, name) end
	if typeKind == KIND.union or typeKind == KIND.intersection then
		for index = 1, store:vecCount(1, base) do
			if constFieldOn(ctx, store:vecAt(1, base, index), name, level + 1) then return true end
		end
		return false
	end
	if typeKind == KIND.generic then
		local constraint = store:aOf(base)
		if constraint ~= 0 and constraint ~= base then
			return constFieldOn(ctx, constraint, name, level + 1)
		end
	end
	return false
end

--- Report a write to a const field outside the class's constructor.
---@param ctx lye.check.Context
---@param base integer
---@param nameId integer
---@param name string
---@param node integer
---@return nil
local function checkConstFieldWrite(ctx, base, nameId, name, node)
	if base == 0 or name == nil or name == "" then return end
	base = constraintBase(ctx.store, base)
	if not constFieldOn(ctx, base, name) then return end
	if constructorWritesClass(ctx, base) then return end
	diag.emit(ctx, CODE["const-field"], node, 0, nameArg(ctx, nameId, name))
end

---@param ctx lye.check.Context
---@param base integer
---@param nameId integer
---@param nameText string
---@param node integer
---@param allowOpen boolean
---@return integer type, boolean isOpen
local function memberField(ctx, base, nameId, nameText, node, allowOpen)
	local store = ctx.store
	base = constraintBase(store, base)
	local typeKind = store:kindOf(base)
	if typeKind == KIND.generic then return store:anyType(), true end
	if typeKind == KIND.any then return store:anyType(), true end
	if typeKind == KIND.unknown then return store:unknownType(), true end
	if typeKind == KIND.table then return store:anyType(), true end
	if typeKind == KIND.array then return 0, false end
	if typeKind == KIND.string or typeKind == KIND.stringLiteral then
		local foundString = stringLibraryField(ctx, nameText)
		return foundString ~= 0 and foundString or store:anyType(), true
	end
	local found = fieldOfType(ctx, base, nameText)
	if found ~= 0 then
		local meta = store:fieldMetaOf(base, nameText)
		if meta then
			if meta.visibility and meta.visibility ~= "public" and ctx.classId ~= base
				and store:kindOf(base) == KIND.class then
				local visibility = meta.visibility == "protected" and "protected" or "private"
				diag.emit(ctx, CODE.visibility, node, 0, nameArg(ctx, nameId, nameText),
					diag.pushString(ctx, visibility),
					diag.pushString(ctx, store:textOf(base) or ""))
			end
			if meta.deprecated then
				-- A call through a field whose type is itself marked deprecated names the callee
				-- at the call; the read is not a second finding. A field marked deprecated whose
				-- value is not (a class field annotation) is reported here, where it is read.
				local byCall = store:kindOf(found) == KIND.fn
					and store:hasFlag(found, FLAG.DEPRECATED)
				if not byCall then
					diag.emit(ctx, CODE.deprecated, node, 0, nameArg(ctx, nameId, nameText))
				end
			end
		end
		return found, false
	end
	local index = store:indexOf(base)
	if index == nil and typeKind == KIND.class then
		-- A class declaration binds its `---@field [string]`/quoted-name index lazily; a name
		-- that is not one of its plain fields still has to read that index.
		sigFields.bindForId(ctx.ws, base, ctx.store)
		index = store:indexOf(base)
	end
	if index then
		local keyType = store:indexKeyTypeOf(base, index)
		if keyType and keyAcceptsName(store, keyType, nameText, 0) then
			return index.type, false
		end
	end

	if allowOpen then
		if typeKind == KIND.object then return store:anyType(), true
		elseif typeKind == KIND.class then
			local sourceFile, classIndex = sigFields.sourceOf(ctx.ws, base, ctx.store)
			local classRecord = sourceFile ~= 0 and (ctx.ws.files[sourceFile] --[[@as lye.sig.File]]).skeleton.classes[classIndex]
			if not classRecord or #classRecord.fields == 0 then return store:anyType(), true end
		end
	end
	return 0, false
end

--- Whether a class declares its whole field set: one written with `---@class` and its fields, or
--- one whose methods write `self` fields, or any class a definition file declares (`tablelib`:
--- the file is the library's whole API, functions and all). A name it does not carry is missing.
--- A class built by assigning to a local (`---@class C local C = {}`) grows with its writes and
--- stays open.
---@param ctx lye.check.Context
---@param base integer
---@return boolean
local function closedClass(ctx, base)
	local sourceFile, classIndex = sigFields.sourceOf(ctx.ws, base, ctx.store)
	if sourceFile == 0 then
		-- A standard library class (`tablelib`) is declared by the prelude, built from the
		-- definition files, and has no workspace source to read the record from. One that names
		-- no members (`ffi.cdata*`) is a base for values whose fields the program decides.
		local name = ctx.store:textOf(base)
		return name ~= nil and ctx.ws.prelude.decls[name] == base and ctx.store:fieldCount(base) > 0
			and ctx.store:indexOf(base) == nil
	end
	local skeleton = (ctx.ws.files[sourceFile] --[[@as lye.sig.File]]).skeleton
	local classRecord = skeleton.classes[classIndex]
	if classRecord == nil or classRecord.declaredBy ~= "annotation" then return false end
	if skeleton.definition == true then return true end
	return (#classRecord.fields > 0 and not classRecord.annotatedLocal) or #classRecord.selfWrites > 0
end

---@param ctx lye.check.Context
---@param base integer
---@param nameId integer
---@param nameText string
---@param node integer
---@param allowOpen boolean
---@param sealed boolean?
---@return integer
local function fieldReadNamed(ctx, base, nameId, nameText, node, allowOpen, sealed)
	local store = ctx.store
	base = constraintBase(store, base)
	local typeKind = store:kindOf(base)
	-- An alias reads its fields from its body: a union alias is the union it names, with the
	-- same holes and the same report as the union written out.
	local depth = 0
	while typeKind == KIND.alias and depth < 16 do
		local body = store:aliasBody(base)
		if body == nil or body == 0 then break end
		base = body
		typeKind = store:kindOf(base)
		depth = depth + 1
	end
	if typeKind == KIND.union then
		local found, count = {}, 0
		local hole = false
		-- Only a member that declares its fields promises the name is absent. A literal the
		-- program built into the union (`type = { kind = "typedef", ... }`) reads it as nil.
		local declaredHole = false
		local lacking = 0
		-- The solver's literal unions do not always carry the flag themselves, so read it off the
		-- members: a union whose alternatives were all inferred from table literals is an object
		-- literal union, and a field one alternative lacks is optional there.
		local inferred = store:vecCount(1, base) > 0
		local shapes = true
		for index = 1, store:vecCount(1, base) do
			local member = store:vecAt(1, base, index)
			local memberKind = store:kindOf(member)
			-- A class that declares its fields is as closed as a declared shape: `v.a` on
			-- `UA|UB` is a branch mistake when `UB` has no `a`.
			if memberKind ~= KIND.object and not (memberKind == KIND.class and closedClass(ctx, member)) then
				shapes = false
			end
			inferred = inferred and memberKind == KIND.object and store:hasFlag(member, FLAG.INFERRED)
			-- A shape the annotation declared is closed even for an ordinary read: its written
			-- fields are the promise, so a name one alternative omits is a hole in the union.
			local memberOpen = allowOpen
			if memberKind == KIND.object and store:fieldCount(member) > 0
				and not store:hasFlag(member, FLAG.INFERRED) and store:indexOf(member) == nil then
				memberOpen = false
			end
			local one = memberField(ctx, member, nameId, nameText, node, memberOpen)
			if one ~= 0 then
				count = count + 1
				found[count] = one
			else
				hole = true
				local literal = memberKind == KIND.object and store:hasFlag(member, FLAG.INFERRED)
				if not literal and not declaredHole then
					declaredHole = true
					lacking = member
				end
			end
		end
		if declaredHole and shapes and not inferred then
			-- A declared union writes its alternatives down, so reading a field only some carry is
			-- a branch mistake. Only an inferred object-literal union reads the missing field as
			-- nil instead.
			if count == 0 then
				diag.emit(ctx, CODE["missing-field"], node, 0, nameId, base)
				return store:errorType()
			end
			diag.emit(ctx, CODE["missing-field"], node, 1, nameId, base, lacking)
		end
		if count == 0 then return store:anyType() end
		-- A member without the field reads it as nil at run time. The value is the carriers' types
		-- or nil whether or not the hole is reported: without the nil, the falsy edge of
		-- `if r.skipped then` over a union only one member of which declares `skipped: true` was
		-- unreachable, and every statement after the test went unchecked.
		if hole then
			count = count + 1
			found[count] = store:nilType()
		end
		return count == 1 and found[1] or store:union(found, count)
	end
	if typeKind == KIND.intersection then
		local found, count = {}, 0
		-- A member's open `any` answer is not the field another member declares; only when no
		-- member carries the name does an open member keep the read unknown-but-allowed.
		local open = false
		for index = 1, store:memberCount(base) do
			local member = store:memberAt(base, index)
			local memberDepth = 0
			while store:kindOf(member) == KIND.alias and memberDepth < 16 do
				local body = store:aliasBody(member)
				if body == nil or body == 0 then break end
				member = body
				memberDepth = memberDepth + 1
			end
			local one, isOpen = memberField(ctx, member, nameId, nameText, node, allowOpen)
			if one ~= 0 and not isOpen then
				count = count + 1
				found[count] = one
			else
				local memberKind = store:kindOf(member)
				local closed = (memberKind == KIND.object and store:fieldCount(member) > 0
					and not store:hasFlag(member, FLAG.INFERRED) and store:indexOf(member) == nil)
					or (memberKind == KIND.class and closedClass(ctx, member))
				if not closed then open = true end
			end
		end
		if count == 0 then
			if open then return store:anyType() end
			diag.emit(ctx, CODE["missing-field"], node, 0, nameId, base)
			return store:errorType()
		end
		return count == 1 and found[1] or store:intersection(found, #(found))
	end
	local one, isOpen = memberField(ctx, base, nameId, nameText, node, allowOpen)
	if typeKind == KIND.object and (one == 0 or isOpen)
		and ((store:fieldCount(base) > 0 and not store:hasFlag(base, FLAG.INFERRED)) or sealed)
		and store:indexOf(base) == nil then
		-- A declared shape is closed: a name it does not carry is missing. A shape the solver
		-- inferred from a literal grows with its writes and stays open, unless every write is in
		-- view: a local table that never leaves this body holds the fields its flow wrote, so a
		-- name none of them wrote is a misspelling, not a field added elsewhere.
		diag.emit(ctx, CODE["missing-field"], node, 0, nameId, base)
		return store:errorType()
	end
	if one ~= 0 or isOpen then return one ~= 0 and one or store:anyType() end
	if store:kindOf(base) == KIND.class and closedClass(ctx, base) then
		diag.emit(ctx, CODE["missing-field"], node, 0, nameId, base)
		return store:errorType()
	end
	return store:anyType()
end

---@param ctx lye.check.Context
---@param base integer
---@param nameId integer
---@param node integer
---@param allowOpen boolean
---@param sealed boolean?
---@return integer
local function fieldRead(ctx, base, nameId, node, allowOpen, sealed)
	return fieldReadNamed(ctx, base, nameId, nameOf(ctx, nameId), node, allowOpen, sealed)
end

--- An `any` read from an implicit `any` stays implicit: the placeholder is not the writer's
--- word, so using it is not a use to report.
---@param store lye.types.Store
---@param value integer
---@return integer
local function anyLike(store, value)
	if value ~= 0 and store:hasFlag(value, FLAG.IMPLICIT) then return store:implicitAny() end
	return store:anyType()
end

---@param kind integer
---@return boolean
local function isOpenTypeKind(kind)
	return kind == KIND.any or kind == KIND.unknown or kind == KIND.generic
		or kind == KIND.infer or kind == KIND.extern or kind == KIND.error
end

--- Whether a value declares an index family that holds only numbers. An `ffi.array`, an
--- `ffi.ptr` or a `table<number, T>` is such a value; a plain shape is not, because Lua's own
--- tables accept any key and only a declared family is a promise a key can contradict.
---@param store lye.types.Store
---@param base integer
---@return boolean
local function numericIndexFamily(store, base)
	local signature = store:indexOf(base)
	if signature == nil then return false end
	local family = signature.key
	if family == "integer" or family == "number" then return true end
	local keyType = signature.keyType
	local keyTypeKind = keyType and store:kindOf(keyType) or nil
	return keyTypeKind == KIND.integer or keyTypeKind == KIND.number
		or keyTypeKind == KIND.numberLiteral
end

--- Report a string field read or key on a value whose index family is numeric, unless the value
--- declares that name as a field: `p.x` is how a struct member is read whatever its family says.
---@param ctx lye.check.Context
---@param base integer
---@param text string
---@param node integer
---@return boolean reported
local function stringFieldOnNumericIndex(ctx, base, text, node)
	local store = ctx.store
	if not numericIndexFamily(store, base) then return false end
	if store:fieldOf(base, text) ~= nil then return false end
	diag.emit(ctx, CODE.index, node, 2, base)
	return true
end

---@param ctx lye.check.Context
---@param base integer
---@param key integer
---@param node integer
---@return boolean reported
local function stringKeyOnNumericIndex(ctx, base, key, node)
	if key == 0 then return false end
	local store = ctx.store
	local keyKind = store:kindOf(key)
	if keyKind ~= KIND.string and keyKind ~= KIND.stringLiteral then return false end
	local text = keyKind == KIND.stringLiteral and store:textOf(key) or ""
	return stringFieldOnNumericIndex(ctx, base, text or "", node)
end

---@type fun(ctx: lye.check.Context, base: integer, nameId: integer, node: integer, allowOpen: boolean, knownName: string?, silent: boolean?, isWritten: boolean?): integer
local writableField
---@type fun(ctx: lye.check.Context, declaration: integer): integer
local parameterDeclType

--- Whether a declared shape is all a value of it holds: written fields and no index signature. A
--- shape the solver read from a constructor grows with its writes.
---@param store lye.types.Store
---@param id integer
---@return boolean
local function closedShape(store, id)
	return store:kindOf(id) == KIND.object and store:fieldCount(id) > 0
		and not store:hasFlag(id, FLAG.INFERRED) and store:indexOf(id) == nil
end

--- Whether a value's type is one the program wrote: an annotated local, parameter or capture, or a
--- declared field of one. A type read from the value itself (a returned table, a list's element)
--- describes what the program has put in it so far, and a table may be given more.
---@param ctx lye.check.Context
---@param slot integer
---@param depth integer?
---@return boolean
local function hasWrittenType(ctx, slot, depth)
	local level = depth or 0
	if slot == 0 or level > 16 then return false end
	local owner, field = ctx.nameOwner[slot], ctx.nameField[slot]
	if owner ~= 0 and field ~= 0 then
		local held = ctx.cur[owner]
		if held ~= 0 then held = ctx.store:unalias(ctx.store:nonNil(held) or held) end
		if held ~= 0 and ctx.store:kindOf(held) == KIND.class then
			-- The class of a module's own table takes its fields from the values written to it.
			local sourceFile, classIndex = sigFields.sourceOf(ctx.ws, held, ctx.store)
			local source = sourceFile ~= 0 and ctx.ws.files[sourceFile] or nil
			local class = source and source.skeleton.classes[classIndex]
			if class and class.declaredBy ~= "annotation" then return false end
			return indexOps.declaresField(ctx, held, nameOf(ctx, field))
		end
		return hasWrittenType(ctx, owner, level + 1)
	end
	local up = ctx.localUp[slot]
	if up ~= 0 then
		if ctx.upAnnot[up] ~= 0 then return true end
		local id = parameterDeclType(ctx, ctx.ir.upvalues[up].decl)
		return id ~= 0 and not calls.isImplicitAny(ctx, id)
	end
	local root = ctx.localOrigin[slot]
	if root == 0 then root = slot end
	if ctx.declared[root] ~= 0 then return true end
	if ctx.fn == 0 or ctx.ir.slots[root].flags & ops.SLOT_PARAM == 0 then return false end
	local signature = sig.signatureOf(ctx.ws, ctx.file, ctx.fn)
	if signature ~= 0 and root <= ctx.store:vecCount(1, signature)
		and not calls.isImplicitAny(ctx, ctx.store:vecAt(1, signature, root)) then return true end
	return root <= (ctx.paramOverrideCount or 0) and root <= 31
		and (ctx.openParams or 0) & bit.lshift(1, root - 1) == 0
end

---@param ctx lye.check.Context
---@param base integer
---@param nameId integer
---@param node integer
---@param allowOpen boolean
---@param knownName string?
---@param silent boolean? probe a union member without emitting its missing-field finding
---@param isWritten boolean? the program wrote the value's type, so a plain shape is closed
---@return integer type 0 means open
writableField = function(ctx, base, nameId, node, allowOpen, knownName, silent, isWritten)
	local store = ctx.store
	base = constraintBase(store, base)
	local typeKind = store:kindOf(base)
	if typeKind == KIND.any or typeKind == KIND.unknown then return 0 end
	if typeKind == KIND.table then
		local signature = store:indexOf(base)
		return signature and signature.type or 0
	end
	if typeKind == KIND.union then
		local count = store:vecCount(1, base)
		-- Probe every member before reporting: whether a union is open must not depend on member order.
		local found = 0
		for index = 1, count do
			local member = store:vecAt(1, base, index)
			local one = writableField(ctx, member, nameId, node, allowOpen, knownName, true, isWritten)
			if one == 0 then return 0 end
			-- A member that lacks the field is given it; only a name no member has is missing.
			if found == 0 or store:kindOf(found) == KIND.error then
				found = one
			elseif store:kindOf(one) ~= KIND.error then
				found = store:combine(found, one)
			end
		end
		if not silent and store:kindOf(found) == KIND.error then
			diag.emit(ctx, CODE["missing-field"], node, 0, nameId, base)
		end
		return found
	end
	if typeKind == KIND.alias then
		local body = store:unalias(base)
		if body == base then return 0 end
		return writableField(ctx, body, nameId, node, allowOpen, knownName, silent, isWritten)
	end
	if typeKind == KIND.intersection then
		-- A value of `A & B` is both at once, so what is written has to fit every part that names
		-- the field. A part that is open takes a name none of them declares.
		local found, count, isOpen = {}, 0, false
		for index = 1, store:memberCount(base) do
			local one = writableField(ctx, store:memberAt(base, index), nameId, node, allowOpen, knownName, true,
				isWritten)
			if one == 0 then
				isOpen = true
			elseif store:kindOf(one) ~= KIND.error then
				count = count + 1
				found[count] = one
			end
		end
		if count > 0 then return count == 1 and found[1] or store:intersection(found, count) end
		if isOpen then return 0 end
		if not silent then diag.emit(ctx, CODE["missing-field"], node, 0, nameId, base) end
		return store:errorType()
	end
	if typeKind == KIND.class and store:textOf(base) == "ffi.dynamic*" then
		-- A dynamic cdata's concrete C layout was only named at run time; its fields accept
		-- whatever Lua converts to them and are not a declared shape to check writes against.
		return 0
	end
	if typeKind == KIND.class or typeKind == KIND.object then
		local name = knownName or ctx.ir.text[nameId] or ""
		-- A class table carries its metatable keys itself (`Synthetic.__index =
		-- Synthetic`); a metamethod is how the table behaves, not an annotated data field.
		local found = fieldOfType(ctx, base, name)
		if found ~= 0 then
			local foundKind = store:kindOf(found)
			-- Only an unsubstituted generic is open here. A field whose generic argument is
			-- `unknown`/`any` is the declaration's answer (`__record R?` on `Slot<unknown>` is
			-- `unknown?`), not a reason to borrow the index signature's element type.
			if foundKind == KIND.generic or foundKind == KIND.infer then
				local value = store:indexedAccess(base, store:stringLiteral(name))
				if value ~= 0 and not isOpenTypeKind(store:kindOf(value)) then return value end
				local signature = store:indexOf(base)
				if signature and signature.type and signature.type ~= 0 then return signature.type end
			end
			return found
		end
		local signature = store:indexOf(base)
		if signature then
			local signatureKind = store:kindOf(signature.type or 0)
			if isOpenTypeKind(signatureKind) then
				local value = store:indexedAccess(base, store:stringLiteral(name))
				if value ~= 0 and not isOpenTypeKind(store:kindOf(value)) then return value end
			end
			return signature.type
		end
		if typeKind == KIND.class then
			local sourceFile, classIndex = sigFields.sourceOf(ctx.ws, base, ctx.store)
			local classRecord = sourceFile ~= 0
				and (ctx.ws.files[sourceFile] --[[@as lye.sig.File]]).skeleton.classes[classIndex]
			-- A class table declared above a local accepts the table's own writes. A module table
			-- has a file table record for them; a class table inside a function has none, so its
			-- writes stay open here rather than turning into missing-field findings.
			if classRecord and classRecord.declaredBy == "annotation"
				and (classRecord.annotatedLocal or classRecord.annotatedStart) then return 0 end
			if allowOpen then
				-- A class a local declares with `---@class` learns the fields values of it are
				-- given. The write is kept in this body's flow, never in the signature.
				if not classRecord or #classRecord.fields == 0 then return 0 end
			end
		elseif (allowOpen and not isWritten) or not closedShape(store, base) then
			return 0
		end
		if silent then return store:errorType() end
		diag.emit(ctx, CODE["missing-field"], node, 0, nameId, base)
		return store:errorType()
	end
	return 0
end

---@param ctx lye.check.Context
---@param nameId integer
---@return string
nameOf = function(ctx, nameId)
	return ctx.ir.text[nameId] or ""
end


---@param ctx lye.check.Context
---@param base integer
---@param name string
---@param value integer
---@param arrayCount integer? the positions the array holds, when the caller knows its slot
---@return integer
local function withFieldName(ctx, base, name, value, arrayCount)
	local store = ctx.store
	local objectKind = store:kindOf(base)
	if objectKind == KIND.array then
		local count = arrayCount or 0
		local fields = {}
		local element = store:aOf(base)
		for index = 1, count do fields[tostring(index)] = element end
		fields[name] = value
		return store:object(fields, nil, FLAG.INFERRED)
	end
	return store:withField(base, store:nameId(name), value)
end

---@param ctx lye.check.Context
---@param base integer
---@param nameId integer
---@param value integer
---@param arrayCount integer? the positions the array holds, when the caller knows its slot
---@return integer
local function withField(ctx, base, nameId, value, arrayCount)
	return withFieldName(ctx, base, nameOf(ctx, nameId), value, arrayCount)
end

---@param ctx lye.check.Context
---@param base integer
---@param keyType integer
---@param value integer
---@return integer
local function withIndex(ctx, base, keyType, value)
	local store = ctx.store
	local fields = {}
	local typeKind = store:kindOf(base)
	if typeKind == KIND.object then
		for index = 1, store:fieldCount(base) do
			fields[store:fieldNameAt(base, index)] = store:fieldTypeAt(base, index)
		end
	end
	local index = store:indexOf(base)
	local keyName = index and index.key or "integer"
	-- A map's first write names its key family: string keys (`t[k]` with `k: "a"|"b"`) make a
	-- string-keyed map, so a later `t.a` reads it instead of indexing a list with a name.
	if index == nil and keyType ~= 0 then
		local family = store:kindOf(store:widenLiterals(keyType))
		if family == KIND.string then
			keyName = "string"
		elseif family == KIND.number then
			keyName = "number"
		end
	end
	-- An inferred map's key is every key written to it, not the first one: a later write with a
	-- wider key family widens the index instead of being forced into the first write's family.
	local keyId = index and index.keyType or keyType
	if index and keyType ~= 0 and keyId ~= 0 and not store:equal(keyType, keyId) then
		keyId = store:combine(keyId, keyType)
	end
	-- So is its value: `{ [0] = 1, [1] = "b" }` holds both, not the last one written.
	if index then value = store:combine(index.type, value) end
	return store:object(fields, { key = keyName, keyType = keyId, type = value },
		FLAG.INFERRED)
end

--- The metamethod a value's metatable carries. Only a shape, class, table or a union can have
--- one: primitives have fixed behavior, and asking a primitive's row for `__lt` reads a module
--- table's field rather than a metamethod.
---@param ctx lye.check.Context
---@param base integer
---@param name string
---@return integer
local function explicitMetamethod(ctx, base, name)
	local store = ctx.store
	local kind = store:kindOf(base)
	if kind == KIND.object or kind == KIND.table or kind == KIND.array then
		-- An index signature answers every name with its value type, but that value is data a
		-- table may hold, not a metamethod the table was given. Only a named field is one.
		for index = 1, store:fieldCount(base) do
			if store:fieldNameAt(base, index) == name then
				return store:fieldTypeAt(base, index)
			end
		end
		return 0
	end
	if kind == KIND.alias then
		local body = store:aliasBody(base)
		if body ~= nil and body ~= 0 and body ~= base then return explicitMetamethod(ctx, body, name) end
		return 0
	end
	if kind == KIND.union then
		local found = 0
		for index = 1, store:vecCount(1, base) do
			local held = explicitMetamethod(ctx, store:vecAt(1, base, index), name)
			if held == 0 or store:kindOf(held) ~= KIND.fn then return 0 end
			found = found == 0 and held or store:union({ found, held }, 2)
		end
		return found
	end
	if kind == KIND.class then
		-- A class field is explicit when the class declares it; an index signature is not a
		-- metamethod declaration, so it must not answer `__add` for every name.
		local held = 0
		local sourceFile, classIndex = sigFields.sourceOf(ctx.ws, base, store)
		if sourceFile ~= 0 then held = sigFields.fieldOf(ctx.ws, sourceFile, classIndex, name) or 0 end
		if held == 0 then
			for index = 1, store:fieldCount(base) do
				if store:fieldNameAt(base, index) == name then
					held = store:fieldTypeAt(base, index)
					break
				end
			end
		end
		if held == 0 then return 0 end
		local heldKind = store:kindOf(held)
		if heldKind == KIND.fn or heldKind == KIND.any or heldKind == KIND.unknown then return held end
	end
	return 0
end

---@param ctx lye.check.Context
---@param base integer
---@param name string
---@return integer
local function metamethodOf(ctx, base, name)
	return explicitMetamethod(ctx, base, name)
end

--- The result of an operator a class operand declares with `---@operator`, or 0 when neither side
--- declares it. Lua asks the left operand's metamethod and reads the right one's only when the
--- left has none, so the side that answers is the one whose declarations the other must fit.
---@param ctx lye.check.Context
---@param instruction integer
---@param left integer
---@param right integer
---@return integer
local function declaredOperator(ctx, instruction, left, right)
	local op = nameOf(ctx, ctx.ir.a[instruction])
	local name = operators.BINARY[op]
	if name == nil then return 0 end
	-- `a > b` is `b < a`: the right operand is asked first.
	local isSwapped = op == ">" or op == ">="
	if isSwapped then left, right = right, left end
	local result, expected = operators.resolve(ctx.ws, ctx.store, left, name, right)
	local operand, isRight = right, not isSwapped
	if result == 0 then
		if metamethodOf(ctx, left, "__" .. name) ~= 0 then return 0 end
		result, expected = operators.resolve(ctx.ws, ctx.store, right, name, left)
		operand, isRight = left, isSwapped
	end
	if result ~= 0 and expected ~= 0 then
		diag.emit(ctx, CODE.operator, ctx.ir.node[instruction], isRight and 8 or 9, ctx.ir.a[instruction],
			operand, expected)
	end
	return result
end

---@param ctx lye.check.Context
---@param id integer
---@param depth integer
---@return nil
local function prepareAlias(ctx, id, depth)
	if depth > 8 or id == 0 then return end
	local store = ctx.store
	local kind = store:kindOf(id)
	if kind == KIND.alias then
		if store:aliasBody(id) then return end
		local name = store:textOf(id)
		local list = name and ctx.ws.typeIndex[name]
		if not list then return end
		for index = 1, #list do
			local fileIndex = list[index]
			local fileRecord = ctx.ws.files[fileIndex]
			local aliasIndex = fileRecord and fileRecord.declaredAliases[name]
			if aliasIndex then
				sigQuery.get(ctx.ws, sigQuery.Q_ALIAS, fileIndex, aliasIndex)
				return
			end
		end
	elseif kind == KIND.union or kind == KIND.intersection or kind == KIND.array then
		for index = 1, store:vecCount(1, id) do
			prepareAlias(ctx, store:vecAt(1, id, index), depth + 1)
		end
	elseif kind == KIND.object then
		-- A field written with a named type from another file keeps that alias id: the fit has
		-- to see the alias's body, or the shape refuses a field the class declares with the same
		-- function type written inline.
		for index = 1, store:fieldCount(id) do
			prepareAlias(ctx, store:fieldTypeAt(id, index), depth + 1)
		end
		local signature = store:indexOf(id)
		if signature then
			if signature.type then prepareAlias(ctx, signature.type, depth + 1) end
			if signature.keyType then prepareAlias(ctx, signature.keyType, depth + 1) end
		end
	end
end

---@param ctx lye.check.Context
---@param id integer
---@return nil
local function ensureAliases(ctx, id)
	prepareAlias(ctx, id, 0)
end

---@param store lye.types.Store
---@param id integer
---@return boolean
local function isNumericId(store, id)
	local kind = store:kindOf(id)
	if kind == KIND.any or kind == KIND.unknown or kind == KIND.error or kind == KIND["nil"] then
		return false
	end
	-- The algebra's subtype test, not a kind switch: an intersection such as `number & integer`
	-- is a number as surely as `integer` is, and a union is numeric when every member is.
	return store:isAssignable(id, types.NUMBER)
end

---@param store lye.types.Store
---@param id integer
---@return integer
local function opaqueBase(store, id)
	if store:kindOf(id) ~= KIND.alias or not store:hasFlag(id, types.FLAG.OPAQUE) then return id end
	local base = store:aliasBody(id)
	if base == nil or base == 0 or base == id then return id end
	return base
end

---@param store lye.types.Store
---@param id integer
---@return integer
local function arithmeticKind(store, id)
	return store:kindOf(opaqueBase(store, id))
end

---@param store lye.types.Store
---@param id integer
---@param depth integer
---@return integer
local function comparisonType(store, id, depth)
	if depth > 16 then return id end
	local typeKind = store:kindOf(id)
	if typeKind == KIND.alias then
		local base = store:aliasBody(id)
		if base == nil or base == 0 or base == id then return id end
		return comparisonType(store, base, depth + 1)
	end
	if typeKind == KIND.union then
		local members = {}
		for index = 1, store:vecCount(1, id) do
			members[index] = comparisonType(store, store:vecAt(1, id, index), depth + 1)
		end
		return store:union(members, #members)
	end
	return id
end

--- Whether a declared target is a literal or a union of literals, so a written literal has to
--- keep its value instead of widening to its base type.
---@param store lye.types.Store
---@param id integer
---@param depth integer
---@return boolean
local function keepsLiteral(store, id, depth)
	if depth > 4 or id == 0 then return false end
	local kind = store:kindOf(id)
	if kind == KIND.booleanLiteral or kind == KIND.stringLiteral or kind == KIND.numberLiteral then
		return true
	end
	if kind == KIND.alias then
		local body = store:aliasBody(id)
		return body ~= nil and body ~= 0 and keepsLiteral(store, body, depth + 1)
	end
	if kind ~= KIND.union then return false end
	for index = 1, store:vecCount(1, id) do
		local member = store:vecAt(1, id, index)
		local memberKind = store:kindOf(member)
		if memberKind ~= KIND["nil"] and not keepsLiteral(store, member, depth + 1) then
			return false
		end
	end
	return true
end

---@param store lye.types.Store
---@param id integer
---@return boolean
local function isTextId(store, id)
	local kind = store:kindOf(id)
	if kind == KIND.any or kind == KIND.unknown or kind == KIND.error or kind == KIND["nil"] then
		return false
	end
	-- Same rule for text: the subtype test sees through intersections and unions.
	return store:isAssignable(id, types.STRING)
end

---@param store lye.types.Store
---@param id integer
---@return boolean
local function isConcatOperand(store, id)
	return isTextId(store, id) or isNumericId(store, id)
end

---@param store lye.types.Store
---@param id integer
---@param depth integer
---@return boolean
local function concatCompatible(store, id, depth)
	if depth > 8 then return true end
	if isConcatOperand(store, id) then return true end
	local kind = store:kindOf(id)
	if kind == KIND.any or kind == KIND.unknown or kind == KIND.error then return true end
	if kind == KIND.generic or kind == KIND.alias or kind == KIND.extern
		or kind == KIND.infer then return true end
	if kind == KIND.union then
		for index = 1, store:vecCount(1, id) do
			if not concatCompatible(store, store:vecAt(1, id, index), depth + 1) then
				return false
			end
		end
		return true
	end
	return false
end

---@param store lye.types.Store
---@param id integer
---@return boolean
local function isLiteralId(store, id)
	local kind = store:kindOf(id)
	return kind == KIND.booleanLiteral or kind == KIND.stringLiteral
		or kind == KIND.numberLiteral or kind == KIND["nil"]
end

---@param store lye.types.Store
---@param id integer
---@return boolean
local function isRequiredType(store, id)
	if id == 0 then return false end
	local kind = store:kindOf(id)
	if kind == KIND["nil"] or kind == KIND.void then return false end
	if kind == KIND.any or kind == KIND.unknown or kind == KIND.error then return false end
	-- A nil member can be written directly, through a union, or through an alias (`ValueType`
	-- is `Table|Value|Callable|function|number|string|boolean|nil`); a missing trailing return
	-- is nil, so every one of those is optional.
	if store:containsNil(id) then return false end
	return true
end

--- Move a correlated call member when a local copy is written. A read (`GETLOCAL`, `MOVE`) only
--- adds the destination as another name for the position; a store (`SETLOCAL`) makes the local
--- the position's register, so sibling fits keep addressing the value the writer named.
---@param ctx lye.check.Context
---@param source integer
---@param destination integer
---@param isRead boolean?
local function copyCorrelation(ctx, source, destination, isRead)
	local group = ctx.corrGroup and ctx.corrGroup[source]
	local position = group ~= nil and group.position[source] or nil
	local oldGroup = ctx.corrGroup and ctx.corrGroup[destination]
	if oldGroup ~= nil and oldGroup ~= group then
		for member in pairs(oldGroup.position) do ctx.corrGroup[member] = nil end
	end
	if group == nil or position == nil then return end
	ctx.corrGroup[destination] = group
	group.position[destination] = position
	if not isRead and group.slots[position] == source then group.slots[position] = destination end
end

--- Whether a binding is written later by a plain field read, whose type may be a literal union.
---@param ctx lye.check.Context
---@param binding integer
---@param index integer
---@return boolean
local function laterFieldWrite(ctx, binding, index)
	local ir = ctx.ir
	local held = ir.bindings[binding]
	for at = index + 1, held.last do
		if ir.op[at] == ops.OP_SETLOCAL then
			local valueSlot = ir.b[at]
			local valueOp = ir.op[valueSlot]
			if valueOp == ops.OP_GETFIELD or valueOp == ops.OP_GETINDEX then return true end
			-- The field read may land in a temporary first and the assignment copy it from there.
			for previous = at - 1, 1, -1 do
				if ir.dst[previous] == valueSlot then
					local produced = ir.op[previous]
					if produced == ops.OP_GETFIELD or produced == ops.OP_GETINDEX then return true end
					break
				end
			end
		end
	end
	return false
end

--- The class a `---@class` block above a local declaration links to that local, or 0.
---@param ctx lye.check.Context
---@param start integer source offset of the declaration
---@return integer
local function classOfLocal(ctx, start)
	local file = ctx.ws.files[ctx.file]
	local skeleton = file and file.skeleton
	if not skeleton or not skeleton.classes or #skeleton.classes == 0 then return 0 end
	local revision = skeleton.revision or 0
	if ctx.classStartSkeleton ~= skeleton or ctx.classStartRevision ~= revision then
		local cached = {}
		local classIds = file.classId
		local localCount = columns.fileLocalCount(skeleton)
		for index = 1, #skeleton.classes do
			local class = skeleton.classes[index]
			local localIndex = class.annotatedLocal
			local start = class.annotatedStart
			if localIndex and localIndex <= localCount then
				start = columns.fileLocalStart(skeleton, localIndex)
			end
			-- The declaration pass fills `classId`; a caller that runs a body before it (a query
			-- on an already analyzed file) still gets the id from the class name.
			if start and start ~= 0 then
				local classId = classIds and classIds[index] or 0
				if classId == 0 then classId = sigFields.classOf(ctx.ws, ctx.file, class.name) end
				if classId ~= 0 then cached[start] = classId end
			end
		end
		ctx.classStartSkeleton, ctx.classStartRevision, ctx.classStarts = skeleton, revision, cached
	end
	return ctx.classStarts[start] or 0
end

--- Whether a table literal's fields fit what a declared class promises. A class keeps its
--- fields in the signatures that declared it, so the shape's own row is empty and the ordinary
--- assignment comparison cannot see the callable a field requires.
---@param ctx lye.check.Context
---@param declared integer
---@param value integer
---@param depth integer
---@return boolean
local function shapeFieldsFit(ctx, declared, value, depth)
	local store = ctx.store
	local count = store:fieldCount(value)
	if depth > 3 or count == 0 then return true end
	for index = 1, count do
		local name = store:fieldNameAt(value, index)
		local wanted = fieldOfType(ctx, declared, name)
		if wanted ~= 0 and not isOpenTypeKind(store:kindOf(wanted)) then
			local held = store:fieldTypeAt(value, index)
			if store:kindOf(wanted) == KIND.class and store:kindOf(held) == KIND.object then
				if not shapeFieldsFit(ctx, wanted, held, depth + 1) then return false end
			elseif not store:isAssignable(held, wanted) then
				return false
			end
		end
	end
	return true
end

--- Record the contextual types a call site gives an inline literal. This is separate from
--- checking the child: a hover inside the literal reads the map and checks its own body on
--- demand with these inputs, so the parent does not have to check a body it only passes types to.
---@param parent lye.check.Context
---@param childFn integer
---@param overrideParams integer[]|ffi.array<ffi.uint32_t>?
---@param signatureOverride integer?
---@param clearSignature boolean? clear a signature the previous check recorded when none is given
---@return integer
local function recordContext(parent, childFn, overrideParams, signatureOverride, clearSignature)
	local overrideCount = overrideParams == nil and 0
		or (type(overrideParams) == "table" and #overrideParams or parent.paramOverrideCount or 0)
	if overrideCount > 0 then
		local map = parent.res.overrideParams
		if map == nil then map = {}; parent.res.overrideParams = map end
		local copy = map[childFn]
		if copy == nil then copy = {}; map[childFn] = copy end
		local given = overrideParams --[[@as integer[] ]]
		for index = 1, overrideCount do copy[index] = given[index] end
		for index = overrideCount + 1, #copy do copy[index] = nil end
		parent.res.overrideRevision = parent.ws.revision
	end
	local signatures = parent.res.overrideSignature
	if signatureOverride ~= nil and signatureOverride ~= 0 then
		if signatures == nil then signatures = {}; parent.res.overrideSignature = signatures end
		signatures[childFn] = { signatureOverride }
	elseif clearSignature and signatures ~= nil then
		signatures[childFn] = nil
	end
	return overrideCount
end

--- Re-check an inline literal against the callable a declared target promises: its parameters
--- come from the declaration, as an inline argument's do from the callee.
---@param ctx lye.check.Context
---@param closureInstr integer
---@param wanted integer
---@return nil
local function contextClosure(ctx, closureInstr, wanted)
	local store = ctx.store
	if ctx.ir.b[closureInstr] & ops.CLOSURE_CALL_ARG ~= 0 then return end
	local count = store:vecCount(1, wanted)
	if count == 0 then return end
	local childFn = ctx.childFnOf(ctx, closureInstr)
	if childFn == 0 then return end
	-- A literal written without a receiver takes the parameters after the callable's `self`:
	-- `x.call = function(y)` is written for `---@field call fun(self: X, y: string)`. The
	-- literal's own written parameters are what the body checks, not its declared callable:
	-- `---@type fun(self: M, x: number)` above `function M.b(x)` declares the member, and the
	-- body's one parameter is the second of the two.
	local shift = 0
	local fileRecord = ctx.ws.files[ctx.file]
	local functionRecord = fileRecord and fileRecord.skeleton.functions[childFn]
	local bodyParams = functionRecord and columns.paramCount(functionRecord) or 0
	if count == bodyParams + 1 then shift = 1 end
	local list = ctx.contextParamScratch
	local written = count - shift
	for index = 1, written do list[index] = store:vecAt(1, wanted, index + shift) end
	-- The scratch array outlives one child: the child applies exactly these parameter positions,
	-- so a written parameter the declared callable does not name stays implicit any instead of
	-- reading the previous child's type left in the scratch slot.
	ctx.paramOverrideCount = written
	if ctx.options ~= nil and ctx.options.deferContextClosure == true then
		-- The child body is checked by the query that needs it; the contextual parameters are still
		-- recorded for `contextualParams`, so that check uses the declared callable. The direct
		-- corpus checker keeps the eager child because its result is the whole published answer.
		recordContext(ctx, childFn, list, nil, false)
	else
		ctx.checkChild(ctx, closureInstr, childFn, list)
	end
end

--- Report a declared/assigned mismatch. A declaration's own start and name are what the message
--- names: a reused slot's record can belong to another scope, so it is never used for one.
--- The pre-widen constructor shape a slot holds, 0 when the value was not a written literal.
---@param ctx lye.check.Context
---@param slot integer
---@return integer
local function literalShapeAt(ctx, slot)
	if slot == 0 then return 0 end
	local origin = ctx.localOrigin[slot]
	if origin == 0 then origin = slot end
	return ctx.literalShape[origin]
end

--- Whether a node is a table constructor a structural reason can point into.
---@param ctx lye.check.Context
---@param node integer
---@return boolean
local function isConstructor(ctx, node)
	return ctx.tree ~= nil and node ~= 0 and ctx.tree:kind(node) == ast.KIND.table
end

--- The literal written on the right of a single-value assignment, 0 otherwise.
---@param ctx lye.check.Context
---@param node integer
---@return integer
local function assignmentValueNode(ctx, node)
	local tree = ctx.tree
	if tree == nil or node == 0 or tree:kind(node) ~= ast.KIND.assignment then return 0 end
	if tree:targetCount(node) ~= 1 or tree:assignedValueCount(node) ~= 1 then return 0 end
	return tree:assignedValueAt(node, 1) or 0
end

---@param ctx lye.check.Context
---@param valueNode integer
---@param start integer declaration start, or -1 to report at the value's node
---@param stop integer last byte of the declared name
---@param label integer
---@param wanted integer
---@param assigned integer
---@param reason lye.types.Reason?
---@return nil
local function emitMismatch(ctx, valueNode, start, stop, label, wanted, assigned, reason)
	if reason ~= nil then
		diag.emitReason(ctx, CODE.type, valueNode, 1, reason, label, wanted, assigned)
		return
	end
	if start >= 0 then
		-- The whole name the annotation declares, not its first byte.
		diag.emitSpan(ctx, CODE.type, start, math.max(start, stop), 1, label, wanted, assigned)
	else
		diag.emit(ctx, CODE.type, valueNode, 1, label, wanted, assigned)
	end
end

--- The structural reason a constructor literal does not fit its declared target, or nil.
---@param ctx lye.check.Context
---@param valueSlot integer
---@param valueNode integer
---@param wanted integer
---@return lye.types.Reason?
local function assignmentReason(ctx, valueSlot, valueNode, wanted)
	local store = ctx.store
	local literal = literalShapeAt(ctx, valueSlot)
	if literal ~= 0 and isConstructor(ctx, valueNode)
		and (store:hasExcess(literal, wanted) or not store:isAssignable(literal, wanted)) then
		return store:explainAssignability(literal, wanted, true)
	end
	return nil
end

--- Give a closure or table literal its declared function or table target, returning the
--- contextual value. `stripNil` is the field rule, which narrows an optional target first.
---@param ctx lye.check.Context
---@param valueSlot integer
---@param valueNode integer
---@param wanted integer
---@param value integer
---@param stripNil boolean
---@return integer
local function contextualizeAssigned(ctx, valueSlot, valueNode, wanted, value, stripNil)
	if wanted == 0 then return value end
	local closed = ctx.closureLiteral[valueSlot]
	if closed ~= 0 then
		local promised = wanted
		if stripNil then
			promised = ctx.store:containsNil(wanted) and (ctx.store:nonNil(wanted) or 0) or wanted
		end
		local callable = promised ~= 0 and calls.callableType(ctx, promised) or 0
		if callable ~= 0 then
			local contextual = calls.contextualInline(ctx, closed, promised)
			if contextual ~= 0 then
				value = contextual
				ctx.cur[valueSlot] = contextual
			else
				contextClosure(ctx, closed, callable)
			end
		end
	end
	if valueNode ~= 0 and ctx.tree ~= nil and ctx.tree:kind(valueNode) == ast.KIND.table then
		local contextualTable = calls.contextualizeTable(ctx, valueSlot, valueNode, wanted)
		if contextualTable ~= 0 then
			value = contextualTable
			ctx.cur[valueSlot] = contextualTable
		end
	end
	return value
end

--- The binding a slot's write at an instruction owns, when the slot has several: kept out of
--- `transferSetLocal`'s hot path so its loop cannot become the trace root's loop.
---@param ctx lye.check.Context
---@param slot integer
---@param instruction integer
---@return integer
local function ownedBinding(ctx, slot, instruction)
	local binding = ctx.bindStart[slot]
	while binding ~= 0 do
		local held = ctx.ir.bindings[binding]
		if instruction >= held.first and instruction <= held.last then return binding end
		binding = ctx.bindNext[binding]
	end
	return 0
end

--- The binding a read at an instruction belongs to, for a slot with several: the rare arm of
--- `transferBody`'s GETLOCAL, hoisted so the loop is not part of the hot trace.
---@param ctx lye.check.Context
---@param slot integer
---@param instruction integer
---@return integer
local function readBinding(ctx, slot, instruction)
	local binding = ctx.bindStart[slot]
	while binding ~= 0 do
		local held = ctx.ir.bindings[binding]
		if instruction >= held.first and instruction <= held.last then return binding end
		binding = ctx.bindNext[binding]
	end
	return 0
end

--- The shape a table local holds from its declaration: the constructor's own fields plus every
--- field the file writes to it. A field the constructor did not write may be absent where the
--- write does not dominate the read, so it is optional; a method the table carries is written
--- once at load time and stays definite. The writes are the skeleton's table record, so the shape
--- is a function of the sources and not of the check order.
---@param ctx lye.check.Context
---@param name string? the declared name
---@param value integer the constructor's shape
---@return integer
local function observedTableShape(ctx, name, value)
	local store = ctx.store
	if name == nil or store:kindOf(value) ~= KIND.object
		or store:flagsOf(value) & FLAG.INFERRED == 0 then
		return value
	end
	local fileRecord = ctx.ws.files[ctx.file]
	local tableIndex = fileRecord ~= nil and fileRecord.tableByName ~= nil
		and fileRecord.tableByName[name] or nil
	if tableIndex == nil then return value end
	local tableRecord = fileRecord.skeleton.tables[tableIndex]
	if tableRecord == nil then return value end
	-- A computed-key write makes the table a map: its fields are keys of an index signature,
	-- not named fields of a shape, and a seeded name would turn the map into a shape.
	if tableRecord.dynamicWrites then return value end
	local writes = tableRecord.writes
	if writes == nil or #writes == 0 then return value end
	local shape = value
	for index = 1, #writes do
		local field = writes[index]
		if field ~= nil and field ~= "" and (store:fieldOf(shape, field) or 0) == 0 then
			local held = sigFields.tableFieldOf(ctx.ws, ctx.file, tableIndex, field)
			if held ~= 0 then
				if store:kindOf(held) ~= KIND.fn then held = store:union2(held, store:nilType()) end
				shape = store:withField(shape, store:nameId(field), held)
			end
		end
	end
	return shape
end

--- Whether the slot's declaration gives it a function literal. `local function f` and
--- `local f = function` keep their signature, so a later write is checked against it. A flow
--- narrowed a union to its function member is not such a declaration.
---@param ctx lye.check.Context
---@param slot { decl: integer }
---@return boolean
local function declaredFunction(ctx, slot)
	if ctx.tree == nil or slot == nil then return false end
	local declaration = slot.decl
	if declaration == 0 then return false end
	local row = ctx.tree.declarations[declaration]
	if row == nil then return false end
	local value = row.value or 0
	return value ~= 0 and ctx.tree:kind(value) == ast.KIND["function"]
end

--- The stable path key of a value read through `slot`: a local root, an upvalue, or a hash
--- of the field chain from that root (so `self.entries` read twice is one path).
---@param ctx lye.check.Context
---@param slot integer
---@param depth integer
---@return integer pathKey
---@return integer baseRoot
---@return integer baseUp
---@return boolean fromField
local function pathKeyOfSlot(ctx, slot, depth)
	if slot == 0 or depth > 8 then return 0, 0, 0, false end
	local owner = ctx.nameOwner[slot]
	local field = ctx.nameField[slot]
	if owner ~= 0 and field ~= 0 then
		local baseKey, root, up = pathKeyOfSlot(ctx, owner, depth + 1)
		if baseKey == 0 then return 0, root, up, true end
		local hashed = (baseKey * 31 + field) % 0x10000000
		return 0x80000000 + hashed, root, up, true
	end
	local record = ctx.ir.slots[slot]
	if record ~= nil and record.flags & ops.SLOT_FIELDREF ~= 0 then
		local baseKey, root, up
		if record.flags & ops.SLOT_FIELDUP ~= 0 then
			baseKey, root, up = 0x40000000 + record.fieldBase, 0, record.fieldBase
		else
			baseKey, root, up = pathKeyOfSlot(ctx, record.fieldBase, depth + 1)
		end
		if baseKey == 0 then return 0, root, up, true end
		local hashed = (baseKey * 31 + record.fieldName) % 0x10000000
		return 0x80000000 + hashed, root, up, true
	end
	local root = ctx.localOrigin[slot]
	if root == 0 then
		local inner = ctx.ir.slots[slot]
		if inner ~= nil and inner.decl ~= 0 then root = slot end
	end
	if root ~= 0 then return root, root, 0, false end
	local up = ctx.localUp[slot]
	if up ~= 0 then return 0x40000000 + up, 0, up, false end
	return 0, 0, 0, false
end

--- The local base whose length (`#base`) a slot holds, directly or through a local alias.
---@param ctx lye.check.Context
---@param slot integer
---@param depth integer
---@return integer pathKey
---@return integer baseRoot
---@return integer baseUp
---@return boolean fromField
local function lengthBaseOfSlot(ctx, slot, depth)
	if slot == 0 or depth > 8 then return 0, 0, 0, false end
	local root = ctx.localOrigin[slot]
	if root == 0 then
		local record = ctx.ir.slots[slot]
		if record ~= nil and record.decl ~= 0 then root = slot end
	end
	if root ~= 0 and ctx.lengthBases ~= nil and ctx.lengthBases[root] ~= nil then
		local held = ctx.lengthBases[root]
		if held.pathKey ~= 0 then return held.pathKey, held.baseRoot, held.baseUp, held.fromField end
	end
	local producer = ctx.producer[slot] or 0
	if producer ~= 0 then
		local ir = ctx.ir
		local op = ir.op[producer]
		if op == ops.OP_UNARY and nameOf(ctx, ir.a[producer]) == "#" then
			local operand = ir.b[producer]
			local pathKey, baseRoot, baseUp, fromField = pathKeyOfSlot(ctx, operand, 0)
			if pathKey ~= 0 then return pathKey, baseRoot, baseUp, fromField end
		elseif op == ops.OP_MOVE or op == ops.OP_GETLOCAL then
			local pathKey, baseRoot, baseUp, fromField = lengthBaseOfSlot(ctx, ir.a[producer], depth + 1)
			if pathKey ~= 0 then return pathKey, baseRoot, baseUp, fromField end
		end
	end
	return 0, 0, 0, false
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferSetLocal(ctx, instruction)
	local ir = ctx.ir
	local store = ctx.store
	local index = instruction
	local dst = ir.a[index]
	clearPairRole(ctx, dst)
	copyPairRole(ctx, ir.b[index], dst)
	if ctx.indexBounds ~= nil then
		for _, bound in pairs(ctx.indexBounds) do
			if bound.baseRoot == dst then bound.baseRoot = 0; bound.baseUp = 0 end
		end
	end
	local lengthKey, lengthRoot, lengthUp, lengthField = lengthBaseOfSlot(ctx, ir.b[index], 0)
	if lengthKey ~= 0 then
		ctx.lengthBases = ctx.lengthBases or {}
		ctx.lengthBases[dst] = {
			pathKey = lengthKey, baseRoot = lengthRoot, baseUp = lengthUp, fromField = lengthField,
		}
	elseif ctx.lengthBases ~= nil then
		ctx.lengthBases[dst] = nil
	end
	if ctx.lengthBases ~= nil then
		for _, held in pairs(ctx.lengthBases) do
			if held.baseRoot == dst then held.pathKey = 0; held.baseRoot = 0; held.baseUp = 0 end
		end
	end
	-- A written member is no longer the call's row: its own value is the truth from here on, and
	-- a later restore of the call snapshot must not widen it back over this write.
	if ctx.corrGroup ~= nil and ctx.corrGroup[dst] ~= nil then leaveCorrelation(ctx, dst) end
	-- A write to a value ends every copy of one of its fields: `local name = e.name` is a
	-- snapshot of `e`, and it no longer describes what `e` holds after `e = other`. Copies are
	-- indexed by the owner slot so a body with many stores does not scan every slot per store.
	local copies = ctx.nameCopies and ctx.nameCopies[dst]
	if copies ~= nil then
		for copyIndex = 1, #copies do
			local copy = copies[copyIndex]
			if ctx.nameOwner[copy] == dst then
				ctx.nameOwner[copy] = 0
				ctx.nameField[copy] = 0
			end
		end
	end
	local value = ctx.cur[ir.b[index]]
	if value == 0 then value = store:anyType() end
	local valueNode = ctx.resultNode[ir.b[index]] or 0
	if valueNode == 0 then valueNode = ir.node[index] end
	ctx.isTypeCall[dst] = ctx.isTypeCall[ir.b[index]]
	ctx.fnSlot[dst] = ctx.fnSlot[ir.b[index]]
	-- A store replaces the value, so the field path it had copied no longer names it. A
	-- declaration's own initializer may set a path again below.
	local writeBinding = ctx.bindCount[dst] == 1 and ctx.bindSingle[dst]
		or ownedBinding(ctx, dst, index)
	if not (writeBinding ~= 0 and index == ir.bindings[writeBinding].first) then
		ctx.nameOwner[dst] = 0
		ctx.nameField[dst] = 0
	end
	if ctx.explicitUnknown[ir.b[index]] ~= 0 then ctx.explicitUnknown[dst] = 1 end
	copyCorrelation(ctx, ir.b[index], dst)
	local slot = ir.slots[dst]
	local owned = 0
	local slotConst = false
	ctx.initialized[dst] = 1
	if ctx.bindCount[dst] == 1 then
		owned = ctx.bindSingle[dst]
	else
		owned = ownedBinding(ctx, dst, index)
	end
	if owned ~= 0 then
		local held = ir.bindings[owned]
		local isConst = held.flags & ops.SLOT_CONST ~= 0
		if ctx.tree then
			local row = ctx.tree.declarations[held.decl]
			if row then isConst = row.flags & 2 ~= 0 end
		end
		slotConst = isConst
		if isConst and held.flags & ops.SLOT_LOOP == 0 and index ~= held.first then
			diag.emit(ctx, CODE["const"], ir.node[index], 0, held.name)
		end
	end
	local isDeclaration = owned ~= 0 and index == ir.bindings[owned].first
	local declStart, declStop, declLabel = -1, -1, 0
	if isDeclaration then
		-- Registers are reused once a scope closes: a fresh declaration in a slot another
		-- scope's table escaped through must not inherit the previous binding's escape. The
		-- slot is reset, but the slot an alias points at is left alone: that table may still be
		-- live there, and a captured binding is reachable from its closure from the start, so a
		-- field that closure adds is a real field of the table.
		local binding = ir.bindings[owned]
		-- The slot's static name is the last declaration that used the register. The declaration
		-- running now names the value it binds: a later scope's reuse of the register must not
		-- answer for an earlier local (`font:getRun` reported as `isRow:getRun`).
		ctx.nameSlot[dst] = binding.name
		ctx.nameOwner[dst] = 0
		ctx.nameField[dst] = 0
		-- `local name = e.name` keeps the path it copied: a comparison on the local is a
		-- discriminant test on `e`. Unlike an env-saved slot type, this metadata is not restored
		-- at block joins, and a later store clears it like any write.
		local copiedOwner = ctx.nameOwner[ir.b[index]]
		if copiedOwner ~= 0 then
			-- The read may go through a temporary (`GETLOCAL e` then `GETFIELD`), so the owner
			-- is resolved to the root a write to `e` names.
			local root = identityOf(ctx, copiedOwner)
			if root == 0 then root = copiedOwner end
			ctx.nameOwner[dst] = root
			ctx.nameField[dst] = ctx.nameField[ir.b[index]]
			local copies = ctx.nameCopies
			if copies == nil then copies = {}; ctx.nameCopies = copies end
			local list = copies[root]
			if list == nil then list = {}; copies[root] = list end
			list[#list + 1] = dst
		end
		local slotRecord = ir.slots[dst]
		ctx.escaped[dst] = slotRecord.flags & ops.SLOT_CAPTURED ~= 0 and 1 or 0
		declLabel = binding.name
		local row = ctx.tree and ctx.tree.declarations[binding.decl]
		if row then declStart, declStop = row.start, row.stop end
		-- The annotation is the one attached to this declaration. A reused slot record can carry
		-- another scope's slot annotation, so it is only consulted when it names this declaration.
		local annotation = localAnnotationAt and localAnnotationAt(ctx, binding.decl)
		if not annotation and binding.annot ~= 0 then
			annotation = ir.text[binding.annot]
		end
		if not annotation and slotRecord.decl == binding.decl and slotRecord.annot ~= 0 then
			annotation = ir.text[slotRecord.annot]
		end
		if annotation and annotation ~= "" then
			local text = annotation:match("^%-%-%-@type%s+(.+)$")
				or annotation:match("^%-%-%-@param%s+%S+%s+(.+)$") or annotation
			local annotStart = binding.annotStart ~= 0 and binding.annotStart or declStart
			local annotStop = binding.annotStart ~= 0 and binding.annotStop or declStart
			ctx.declared[dst] = annotationType(ctx, text,
				ctx.fn ~= 0 and ctx.fn or 0,
				annotStart >= 0 and annotStart or nil, annotStop >= 0 and annotStop or nil)
		else
			ctx.declared[dst] = 0
		end
		ctx.optionalSlot[dst] = ctx.declared[dst] ~= 0
			and ctx.store:containsNil(ctx.declared[dst]) and 1 or 0
		ctx.bindingDeclared[owned] = ctx.declared[dst]
		-- `---@class C` above `local C = {}` links the local to the class (decision 7): the
		-- local is the class value, and the table's own writes are the class's fields.
		if not annotation or annotation == "" then
			local start = ctx.tree and ctx.tree.declarations[binding.decl].start or 0
			local classId = start ~= 0 and classOfLocal(ctx, start) or 0
			if classId ~= 0 then
				-- The block declares the local's type. A scalar initializer cannot be that class,
				-- so the declaration is where the mismatch belongs; a table or call value is a
				-- value the class's own writes and constructor build, and is not compared here.
				local valueKind = store:kindOf(value)
				if (valueKind == KIND.number or valueKind == KIND.integer
						or valueKind == KIND.numberLiteral or valueKind == KIND.string
						or valueKind == KIND.stringLiteral or valueKind == KIND.boolean
						or valueKind == KIND.booleanLiteral or valueKind == KIND.fn)
					and not store:isAssignable(value, classId) then
					emitMismatch(ctx, valueNode, declStart, declStop, declLabel, classId, value)
				end
				ctx.declared[dst] = classId
				ctx.bindingDeclared[owned] = classId
				ctx.cur[dst] = classId
				ctx.optionalSlot[dst] = store:containsNil(classId) and 1 or 0
				ctx.localObject[dst] = 0
				ctx.localOrigin[dst] = 0
				ctx.localUp[dst] = ctx.localUp[ir.b[index]]
				rebindLocal(ctx, dst)
				ctx.typeOf[index] = classId
				return
			end
		end
	end
	local declared
	if owned ~= 0 and ctx.bindingDeclared[owned] >= 0 then
		declared = ctx.bindingDeclared[owned]
	else
		declared = ctx.declared[dst]
	end
	if declared ~= 0 and (ctx.closureLiteral[ir.b[index]] ~= 0
		or (valueNode ~= 0 and ctx.tree ~= nil and ctx.tree:kind(valueNode) == ast.KIND.table)) then
		value = contextualizeAssigned(ctx, ir.b[index], valueNode, declared, value, false)
	end
	if declared == 0 then
		-- A constructor's field literals stay literal in the shape; a later field write widens
		-- that field, and an annotated target is read against the declared type directly. A
		-- captured table can be written through its closure, so its fields start widened.
		local slotRecord = ctx.ir.slots[dst]
		if slotRecord ~= nil and slotRecord.flags & ops.SLOT_CAPTURED ~= 0 then
			value = store:widenObjectFields(value)
		end
		-- The shape a table local holds carries the fields the file writes to it: a read at a
		-- point the write does not dominate may find the field absent, so the constructor's
		-- own fields are definite and the writes it did not make are optional.
		if isDeclaration and slotRecord ~= nil and slotRecord.name ~= 0 then
			value = observedTableShape(ctx, ir.text[slotRecord.name], value)
		end
		-- A function keeps the signature it was written with: unlike an unannotated local, its
		-- writes cannot widen it, so a later incompatible write is refused.
		-- A declaration store starts from nothing: a reused slot's previous scope type is not a
		-- promise this declaration made.
		local current = isDeclaration and 0 or ctx.cur[dst]
		-- Only a closure written into the slot is a promise its later writes keep. A flow that
		-- narrowed a union to its function member (`type(x) == "function"`) says what the value
		-- is on this edge, not what the declaration holds; assigning the call's result there is
		-- checked against the declaration, which an unannotated local leaves open.
		if current ~= 0 and store:kindOf(current) == KIND.fn
			and (ctx.fnSlot[dst] ~= 0 or declaredFunction(ctx, slot))
			and not store:isAssignable(value, current)
			and not calls.tupleFits(ctx, ir.b[index], current) then
			emitMismatch(ctx, valueNode, declStart, declStop, isDeclaration and declLabel or slot.name, current, value)
		end
	end
	if declared ~= 0 and valueNode ~= 0 then
		local constructorShape = literalShapeAt(ctx, ir.b[index])
		if constructorShape ~= 0 then
			calls.checkFiniteRecordLiteral(ctx, declared, constructorShape, valueNode)
		end
	end
	if declared ~= 0 then
		if isDeclaration and store:kindOf(value) == KIND["nil"] then
			ctx.initialized[dst] = ctx.implicit[ir.b[index]] == 0 and 1 or 0
			ctx.implicit[dst] = ctx.implicit[ir.b[index]]
			-- An annotation on a local without an initializer is the local's type: `---@type
			-- fun()` then a branch-only assignment is read as that callable under the same guard
			-- that assigned it. Only an unannotated local starts as nil.
			ctx.cur[dst] = ctx.implicit[ir.b[index]] ~= 0 and declared == 0 and types.NIL or declared
			ctx.localObject[dst] = ctx.localObject[ir.b[index]]
			ctx.localOrigin[dst] = ctx.localObject[dst] ~= 0 and dst or 0
			ctx.optionalSlot[dst] = ctx.optionalSlot[ir.b[index]]
			rebindLocal(ctx, dst)
			return
		end
		local declaredKind = store:kindOf(declared)
		local valueKind = store:kindOf(value)
		if (declaredKind == KIND.array or declaredKind == KIND.class
			or declaredKind == KIND.object)
			and (valueKind == KIND.object or valueKind == KIND.table
				or valueKind == KIND.array or valueKind == KIND.class) then
			local target = store:containsNil(declared)
				and (store:nonNil(declared) or declared) or declared
			local fieldMismatch = declaredKind == KIND.class
				and valueKind == KIND.object and not shapeFieldsFit(ctx, target, value, 0)
			-- A declared element family (`Kind[]`, `table<K, Kind>`) promises the literals the
			-- constructor wrote; the evolved shape has already widened them, so the pre-widen
			-- shape is what the declaration is checked against.
			local literalMismatch = false
			local source = ctx.localOrigin[ir.b[index]]
			if source == 0 then source = ir.b[index] end
			local literal = ctx.literalShape[source]
			if literal ~= 0 then
				local literalKind = store:kindOf(literal)
				if declaredKind == KIND.array then
					local wantedElement = store:aOf(target)
					if literalKind == KIND.array then
						if not store:isAssignable(store:aOf(literal), wantedElement) then
							literalMismatch = true
						end
					elseif literalKind == KIND.object then
						-- `table<number, V>` reads and displays as `V[]`; a computed-key
						-- constructor keeps its values as numeric fields.
						for fieldIndex = 1, store:fieldCount(literal) do
							if not store:isAssignable(store:fieldTypeAt(literal, fieldIndex), wantedElement) then
								literalMismatch = true
								break
							end
						end
					end
				elseif declaredKind == KIND.object and store:indexOf(target) ~= nil then
					local targetSignature = store:indexOf(target) --[[@as lye.types.IndexSignature]]
					local wantedValue = targetSignature.type
					if wantedValue ~= nil and wantedValue ~= 0 then
						if literalKind == KIND.object then
							for fieldIndex = 1, store:fieldCount(literal) do
								local fieldName = store:fieldNameAt(literal, fieldIndex)
								local declaredField = nil
								for targetIndex = 1, store:fieldCount(target) do
									if store:fieldNameAt(target, targetIndex) == fieldName then
										declaredField = store:fieldTypeAt(target, targetIndex)
										break
									end
								end
								if declaredField == nil
									and not store:isAssignable(store:fieldTypeAt(literal, fieldIndex), wantedValue) then
									literalMismatch = true
									break
								end
							end
						elseif literalKind == KIND.array
							and not store:isAssignable(store:aOf(literal), wantedValue) then
							literalMismatch = true
						end
					end
				end
			end
			local reason = nil
			if literal ~= 0 and isConstructor(ctx, valueNode)
				and (store:hasExcess(literal, target) or not store:isAssignable(literal, target)) then
				reason = store:explainAssignability(literal, target, true)
			end
			local assignable = store:isAssignable(value, target)
			-- A class value that fits a pointer target is the C address conversion; its fields
			-- are not a table key family, so the shape-based key check does not apply.
			local keyMismatch = calls.tableKeyMismatch(store, value, target)
				and not (assignable and valueKind == KIND.class and declaredKind == KIND.class)
			if valueKind ~= KIND["nil"]
				and (literalMismatch or not (valueKind == KIND.object and store:fieldCount(value) == 0))
				and ((declaredKind == KIND.object or (declaredKind == KIND.class and valueKind == KIND.class))
						and (not assignable and not calls.tupleFits(ctx, ir.b[index], target))
					or keyMismatch or fieldMismatch or literalMismatch
					or (reason ~= nil and reason.kind == types.REASON.missing)) then
				emitMismatch(ctx, valueNode, declStart, declStop, isDeclaration and declLabel or slot.name, target,
					value, reason)
			elseif reason ~= nil and reason.kind == types.REASON.excess
				and declaredKind ~= KIND.class then
				emitMismatch(ctx, valueNode, declStart, declStop, isDeclaration and declLabel or slot.name, target,
					value, reason)
			end
			ctx.cur[dst] = target
			ctx.localObject[dst] = ctx.localObject[ir.b[index]]
			ctx.localOrigin[dst] = ctx.localObject[dst] ~= 0 and dst or 0
			if ir.b[index] ~= dst then
				local source = ir.b[index]
				local count = ctx.arrayCount[source]
				if count == 0 then
					local sourceRoot = ctx.localOrigin[source]
					if sourceRoot ~= 0 then count = ctx.arrayCount[sourceRoot] end
				end
				ctx.arrayCount[dst] = count
				if count > 0 then ctx.hasArrayCount = true end
			end
			ctx.optionalSlot[dst] = ctx.optionalSlot[ir.b[index]]
			rebindLocal(ctx, dst)
			ctx.typeOf[index] = ctx.cur[dst]
			return
		end
		local declaredName = declaredKind == KIND.class and store:textOf(declared) or nil
		local skipTable = declaredName == "table"
			and (store:kindOf(value) == KIND.object or store:kindOf(value) == KIND.table
				or store:kindOf(value) == KIND.array or store:kindOf(value) == KIND.class)
		local valueSettledUnknown = ctx.explicitUnknown[ir.b[index]] ~= 0
			and store:kindOf(value) == KIND.unknown
			and declaredKind ~= KIND.unknown
			and not store:hasFlag(value, FLAG.TRUTHY) and not store:hasFlag(value, FLAG.NONNIL)
		local reason = nil
		if valueNode ~= 0 and ctx.tree ~= nil and ctx.tree:kind(valueNode) == ast.KIND.table then
			reason = assignmentReason(ctx, ir.b[index], valueNode, declared)
		end
		if (valueSettledUnknown or (not store:isAssignable(value, declared)
				and not calls.tupleFits(ctx, ir.b[index], declared))) and not skipTable
			and not (ctx.store:containsNil(declared) and ctx.store:containsNil(value)) then
			emitMismatch(ctx, valueNode, declStart, declStop, isDeclaration and declLabel or slot.name, declared,
				value, reason)
		elseif reason ~= nil and reason.kind == types.REASON.excess
			and declaredKind ~= KIND.class then
			-- A class value may carry fields its declaration does not list: the table literal's
			-- own keys are the value's, and a later `s.token = "t"` makes them just the same.
			emitMismatch(ctx, valueNode, declStart, declStop, isDeclaration and declLabel or slot.name, declared,
				value, reason)
		end
		calls.noteUnsafeAny(ctx, declared, value, valueNode)
		if isDeclaration or store:kindOf(declared) == KIND.unknown then
			ctx.cur[dst] = declared
		else
			-- The declared type is where the name starts. A write that fits it is the member
			-- family it belongs to (`3` into `string|number` is `number`); a write that does not
			-- fit is reported and its own literal is what the code after it sees (v2's flow).
			-- A write is read as its widened family only when the declaration still accepts that
			-- family: `3` into `string|number` is `number`, `false` into `V[]|false` stays
			-- `false` (a boolean is not in the promise), and a rejected `"foo"` into `number`
			-- keeps its literal for the code after it.
			local written = value
			local widened = store:widenLiterals(value)
			if widened ~= value and store:isAssignable(widened, declared) then written = widened end
			ctx.cur[dst] = written
		end
	else
		if isDeclaration and store:kindOf(value) == KIND["nil"] then
			ctx.implicit[dst] = ctx.implicit[ir.b[index]]
			ctx.initialized[dst] = 1
			ctx.cur[dst] = ctx.implicit[ir.b[index]] ~= 0 and types.NIL or value
			ctx.localObject[dst] = ctx.localObject[ir.b[index]]
			ctx.localOrigin[dst] = ctx.localObject[dst] ~= 0 and dst or 0
			ctx.optionalSlot[dst] = 0
			rebindLocal(ctx, dst)
			ctx.typeOf[index] = ctx.cur[dst]
			return
		end
		local held = ctx.cur[dst]
		if ctx.implicit[dst] ~= 0 then
			value = store:widenLiterals(value)
		elseif owned ~= 0 and ctx.bindWrites[owned] > 1
			and store:kindOf(value) ~= KIND.union then
			-- A single literal widens like any mutable location; a union of literals is what a
			-- branch join or a disjunction proved, and keeps its members. A later write that is a
			-- field read may itself be such a union (`visibility = annotation.tag`), so the
			-- declaration's literal stays one of its members.
			if not laterFieldWrite(ctx, owned, index) then
				value = store:widenLiterals(value)
			end
		end
		ctx.cur[dst] = value
	end
	ctx.localObject[dst] = ctx.localObject[ir.b[index]]
	ctx.localOrigin[dst] = ctx.localObject[dst] ~= 0 and dst or 0
	if ir.b[index] ~= dst then
		local source = ir.b[index]
		local count = ctx.arrayCount[source]
		if count == 0 then
			local sourceRoot = ctx.localOrigin[source]
			if sourceRoot ~= 0 then count = ctx.arrayCount[sourceRoot] end
		end
		ctx.arrayCount[dst] = count
		if count > 0 then ctx.hasArrayCount = true end
	end
	ctx.optionalSlot[dst] = ctx.optionalSlot[ir.b[index]]
	ctx.localUp[dst] = ctx.localUp[ir.b[index]]
	rebindLocal(ctx, dst)
	ctx.typeOf[index] = ctx.cur[dst]

end

---@param ctx lye.check.Context
---@param slot integer
---@return nil
local function markEscaped(ctx, slot)
	if slot == 0 then return end
	local root = ctx.localOrigin[slot]
	if root == 0 then root = slot end
	ctx.escaped[root] = 1
	ctx.escaped[slot] = 1
end

---@param ctx lye.check.Context
---@param slot integer
---@return boolean
local function sealedObject(ctx, slot)
	if slot == 0 or ctx.localObject[slot] == 0 then return false end
	local root = ctx.localOrigin[slot]
	if root == 0 then root = slot end
	if ctx.declared[root] ~= 0 or ctx.declared[slot] ~= 0 then return false end
	return ctx.escaped[root] == 0
end

---@param ctx lye.check.Context
---@param slot integer
---@return integer
local function objectIdentity(ctx, slot)
	local origin = ctx.localOrigin[slot]
	if origin ~= 0 then return origin end
	local record = ctx.ir.slots[slot]
	if record and (record.decl ~= 0 or record.flags & ops.SLOT_FIELDREF ~= 0) then
		return slot
	end
	return 0
end

---@param ctx lye.check.Context
---@param base integer
---@param nameId integer
---@return integer
local recordedFieldValue

---@param ctx lye.check.Context
---@param base integer
---@param nameId integer
---@param value integer
---@return nil
local function recordFieldWrite(ctx, base, nameId, value)
	if base == 0 or nameId == 0 or ctx.store:kindOf(value) == KIND["nil"] then return end
	local capacity = ctx.fieldWriteValueCap or 0
	if capacity <= 0 then return end
	-- Read the previous write before the count moves: the slot this write will occupy still holds
	-- a record from an earlier body, and scanning it would combine an id from another store.
	local previous = recordedFieldValue(ctx, base, nameId)
	local total = ctx.fieldWriteCount + 1
	ctx.fieldWriteCount = total
	local index = (total - 1) % capacity + 1
	local written = ctx.store:widenLiterals(value)
	if previous ~= 0 then written = ctx.store:combine(previous, written) end
	ctx.fieldWriteBase[index] = base
	ctx.fieldWriteName[index] = nameId
	ctx.fieldWriteValue[index] = written
end

---@param ctx lye.check.Context
---@param base integer
---@param nameId integer
---@return integer
function recordedFieldValue(ctx, base, nameId)
	local total = ctx.fieldWriteCount
	local capacity = ctx.fieldWriteValueCap or 0
	if capacity <= 0 then return 0 end
	local limit = total < capacity and total or capacity
	local found = 0
	for offset = 1, limit do
		local index = (total - offset) % capacity + 1
		if ctx.fieldWriteBase[index] == base and ctx.fieldWriteName[index] == nameId then
			local value = ctx.fieldWriteValue[index]
			found = found ~= 0 and ctx.store:union2(found, value) or value
		end
	end
	return found
end

---@param store lye.types.Store
---@param id integer
---@param depth integer?
---@return boolean
local function isOpenType(store, id, depth)
	local level = depth or 0
	if id == 0 or level > 8 then return true end
	local kind = store:kindOf(id)
	if kind == KIND.any or kind == KIND.unknown or kind == KIND.generic
		or kind == KIND.infer or kind == KIND.extern or kind == KIND.error then
		return true
	end
	if kind == KIND.union or kind == KIND.intersection then
		for index = 1, store:vecCount(1, id) do
			if isOpenType(store, store:vecAt(1, id, index), level + 1) then return true end
		end
	end
	return false
end

--- Whether a parent of a class declares a field.
---@param ctx lye.check.Context
---@param classType integer
---@param name string
---@param depth integer
---@return boolean
local function inheritsDeclared(ctx, classType, name, depth)
	local def = depth <= 16 and ctx.store:classDef(classType) or nil
	if def == nil then return false end
	for _, parent in ipairs(def.parentIds) do
		if indexOps.declaresField(ctx, parent, name) or inheritsDeclared(ctx, parent, name, depth + 1) then
			return true
		end
	end
	return false
end

--- Whether the checked file is one that declares the class.
---@param ctx lye.check.Context
---@param className string
---@return boolean
local function writtenByClass(ctx, className)
	for _, source in ipairs(sigFields.classSet(ctx.ws, className)) do
		if source.file == ctx.file then return true end
	end
	return false
end

--- Whether an assignment to an undeclared field of a class value is data the class's own code
--- gives it (`self.cache = x`) rather than a missing declaration. The signature answers such a
--- field from the class's candidate writes (`Q_LEARNED`); this decides only the diagnostic, and
--- the write itself joins this body's flow. A class that is only a declaration (`---@class` and
--- its fields, no table) has no code outside of its file: an undeclared field written elsewhere is
--- a mistake, as reading it there is. A function statement (`function value.extra()`) declares
--- what it adds. Declared and inherited fields belong to the declaration. `__newindex` computes
--- the assignment, so nothing is written through the shape.
---@param ctx lye.check.Context
---@param classType integer
---@param nameId integer
---@param value integer
---@param isStatement boolean whether a function statement writes the field
---@return boolean
local function classDataWrite(ctx, classType, nameId, value, isStatement)
	local store = ctx.store
	if classType == 0 or store:kindOf(classType) ~= KIND.class then return false end
	if store:kindOf(value) == KIND["nil"] then return false end
	local name = ctx.ir.text[nameId] or ""
	if name:sub(1, 2) == "__" then return false end
	local sourceFile, classIndex = sigFields.sourceOf(ctx.ws, classType, ctx.store)
	if sourceFile == 0 then return false end
	local record = ctx.ws.files[sourceFile]
	-- A synthetic cdef or definition file describes an external layout, so an undeclared member
	-- is a mistake, not data the class's Lua code adds. A Lua dependency's class values are
	-- ordinary tables and may be extended the same way a workspace table is.
	if record == nil or record.path == "lye-defs" or record.path:sub(1, 9) == "lye-defs:"
		or record.path:sub(-9) == ".ffi-cdef" or record.skeleton.definition == true then
		return false
	end
	local class = record.skeleton.classes[classIndex]
	if class == nil then return false end
	-- A declared `---@field` is the contract the write is checked against.
	local isDeclared = false
	for _, declared in ipairs(class.fields) do
		if declared.name == name then isDeclared = true; break end
	end
	if (isDeclared or inheritsDeclared(ctx, classType, name, 0)) and fieldOfType(ctx, classType, name) ~= 0 then
		return false
	end
	if not isStatement and class.annotatedLocal == nil and class.annotatedStart == nil
		and closedClass(ctx, classType) and not writtenByClass(ctx, class.name) then
		return false
	end
	local newindex = fieldOfType(ctx, classType, "__newindex")
	return newindex == 0 or store:kindOf(newindex) ~= KIND.fn
end

--- Whether a write instruction was written with an index target (`t["x"] = v`), as opposed to
--- a named field (`t.x = v`). A constant string key lowers to SETFIELD, and the table's map is
--- what such a write builds.
---@param ctx lye.check.Context
---@param node integer
---@return boolean
local function indexWritten(ctx, node)
	local tree = ctx.tree
	if tree == nil or node == 0 or tree:kind(node) ~= ast.KIND.assignment then return false end
	local target = tree:targetAt(node, 1)
	return target ~= 0 and tree:kind(target) == ast.KIND.index
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferSetField(ctx, instruction)
	local ir = ctx.ir
	local store = ctx.store
	local bounds = ctx.indexBounds
	if bounds ~= nil then
		local baseKey, baseRoot, baseUp = pathKeyOfSlot(ctx, ir.a[instruction], 0)
		local field = ir.b[instruction]
		local writeKey = 0
		if baseKey ~= 0 and field ~= 0 then
			writeKey = 0x80000000 + ((baseKey * 31 + field) % 0x10000000)
		end
		for _, bound in pairs(bounds) do
			if bound.fromField and writeKey ~= 0 then
				local affected = bound.pathKey == writeKey
					or (baseRoot ~= 0 and bound.baseRoot == baseRoot)
					or (baseUp ~= 0 and bound.baseUp == baseUp)
				if affected then
					bound.pathKey = 0; bound.baseRoot = 0; bound.baseUp = 0
				end
			end
		end
	end
	local base = ctx.cur[ir.a[instruction]]
	if base == 0 then base = store:anyType() end
	local value = ctx.cur[ir.c[instruction]]
	if value == 0 then value = store:anyType() end
	base = constraintBase(store, base)
	local nameId = ir.b[instruction]
	local node = ir.node[instruction]
	local baseNode = diag.valueNode(ctx, ir.a[instruction], node)
	local isStatement = ctx.tree ~= nil and node ~= 0 and ctx.tree:is(node, ast.FLAG.FUNCTION_STATEMENT)
	if ctx.localObject[ir.c[instruction]] ~= 0 then markEscaped(ctx, ir.c[instruction]) end
	if store:kindOf(base) == KIND.error then
		ctx.typeOf[instruction] = base
		return
	end
	if store:kindOf(base) == KIND.any then
		calls.noteAnyUse(ctx, base, baseNode)
		return
	end
	if ctx.store:containsNil(base) then
		local exactNil = store:kindOf(base) == KIND["nil"]
		if exactNil then diag.emit(ctx, CODE.index, baseNode, 0, base) end
		if ir.instrFlags[instruction] & ops.INSTR_SAFE == 0 then
			diag.emit(ctx, CODE["nil-read"], baseNode, exactNil and 1 or 0, diag.nodeText(ctx, baseNode))
		end
		base = store:nonNil(base) or store:anyType()
	end
	if store:kindOf(base) == KIND.unknown then
		diag.emit(ctx, CODE.unknown, baseNode, 0)
		return
	end
	if stringFieldOnNumericIndex(ctx, base, nameOf(ctx, nameId), baseNode) then return end
	local baseKind = store:kindOf(base)
	if baseKind == KIND.number or baseKind == KIND.integer or baseKind == KIND.numberLiteral
		or baseKind == KIND.fn or baseKind == KIND.boolean or baseKind == KIND.booleanLiteral then
		diag.emit(ctx, CODE.index, baseNode, 0, base)
		return
	end
	local name = nameOf(ctx, nameId)
	checkConstFieldWrite(ctx, base, nameId, name, node)
	if ctx.metatable[ir.a[instruction]] ~= 0 and name:sub(1, 2) == "__"
		and not METAMETHODS[name] then
		diag.emitAs(ctx, CODE.metamethod, 3, node, 0, nameId)
	end
	-- A metamethod belongs to the class its table names: a written receiver of another class is
	-- the same mistake whichever spelling (`:` or a dot with `self`) declared the function.
	if baseKind == KIND.class and name:sub(1, 2) == "__"
		and store:kindOf(value) == KIND.fn then
		local receiver = store:vecAt(1, value, 1)
		local receiverKind = receiver ~= 0 and store:kindOf(receiver) or KIND.any
		if receiver ~= 0 and receiverKind ~= KIND.any and receiverKind ~= KIND.unknown
			and not store:isAssignable(base, receiver) then
			diag.emit(ctx, CODE.metamethod, node, 2, nameArg(ctx, 0, name), receiver)
		end
	end
	local baseSlot = ir.a[instruction]
	local rootSlot = ctx.localOrigin[baseSlot]
	if rootSlot == 0 then rootSlot = baseSlot end
	local declared = ctx.declared[rootSlot]
	if declared ~= 0 then declared = constraintBase(store, declared) end
	if declared ~= 0 then
		-- The declaration says what the local may hold; the flow says what it holds here. A write
		-- through a value the flow narrowed to a class below the declared one is checked against
		-- the narrower class, which is the shape the write actually touches.
		local declaredType = store:nonNil(declared) or declared
		local flowType = store:nonNil(base) or base
		if store:kindOf(declaredType) == KIND.class and store:kindOf(flowType) == KIND.class
			and flowType ~= declaredType and store:isAssignable(flowType, declaredType) then
			declared = flowType
		end
	end
	if declared ~= 0 then
		local classBase = store:kindOf(declared) == KIND.class and declared or 0
		local wanted = 0
		if classBase ~= 0 and fieldOfType(ctx, classBase, name) == 0
			and classDataWrite(ctx, classBase, nameId, value, isStatement) then
			-- An undeclared field of a class value is data the class's own code gives it, not a
			-- missing declaration. The write joins this body's flow below.
		else
			wanted = writableField(ctx, declared, nameId, node, false, name)
		end
		local valueNode = assignmentValueNode(ctx, node)
		if wanted ~= 0 and (ctx.closureLiteral[ir.c[instruction]] ~= 0
			or (valueNode ~= 0 and ctx.tree ~= nil and ctx.tree:kind(valueNode) == ast.KIND.table)) then
			value = contextualizeAssigned(ctx, ir.c[instruction], valueNode, wanted, value, true)
		end
		local reason = nil
		if wanted ~= 0 and valueNode ~= 0 and ctx.tree ~= nil
			and ctx.tree:kind(valueNode) == ast.KIND.table then
			reason = assignmentReason(ctx, ir.c[instruction], valueNode, wanted)
		end
		local excess = reason ~= nil and reason.kind == types.REASON.excess
		if wanted ~= 0 and store:kindOf(wanted) ~= KIND.error
			and not isOpenType(store, wanted) and not store:containsNil(value)
			and (not store:isAssignable(value, wanted) or excess)
			and not calls.tupleFits(ctx, ir.c[instruction], wanted) then
			-- The field is declared, so the message names the declaration, not a call parameter.
			if reason ~= nil then
				diag.emitReason(ctx, CODE.type, valueNode, 1, reason, nameId, wanted, value)
			else
				diag.emit(ctx, CODE.type, node, 1, nameId, wanted, value)
			end
		end
		if wanted ~= 0 and store:kindOf(wanted) ~= KIND.error then
			calls.noteUnsafeAny(ctx, wanted, value, node)
		end
		invalidateField(ctx, rootSlot, nameId)
		ctx.pendingFieldName = nameId
		ctx.pendingFieldValue = value
		ctx.pendingFieldRoot = objectIdentity(ctx, rootSlot)
		recordFieldWrite(ctx, ctx.pendingFieldRoot, nameId, value)
		if store:kindOf(declared) == KIND.class then
			-- A class field's type is its declaration; a definite write only proves it is not nil.
			local fact = wanted ~= 0 and wanted or value
			if not store:containsNil(value) then fact = store:nonNil(fact) or fact end
			setFieldRefs(ctx, rootSlot, nameId, fact)
		else
			setFieldRefs(ctx, rootSlot, nameId, store:widenLiterals(value))
		end
		return
	end
	if declared == 0 and store:kindOf(base) == KIND.class then
		if classDataWrite(ctx, base, nameId, value, isStatement) then
			local root = ctx.localOrigin[baseSlot]
			if root == 0 then root = baseSlot end
			invalidateField(ctx, root, nameId)
			ctx.pendingFieldName = nameId
			ctx.pendingFieldValue = value
			ctx.pendingFieldRoot = objectIdentity(ctx, root)
			recordFieldWrite(ctx, ctx.pendingFieldRoot, nameId, value)
			setFieldRefs(ctx, root, nameId, store:nonNil(value) or value)
			return
		end
	end
	if ctx.localObject[ir.a[instruction]] ~= 0 then
		local root = ctx.localOrigin[baseSlot]
		if root == 0 then root = baseSlot end
		local rootType = ctx.cur[root]
		if rootType == 0 then rootType = base end
		local closureInstr = ctx.closureLiteral[ir.c[instruction]]
		if closureInstr ~= 0 then
			local promised = fieldOfType(ctx, rootType, nameOf(ctx, nameId))
			local callable = promised ~= 0 and calls.callableType(ctx, promised) or 0
			if callable ~= 0 then
				contextClosure(ctx, closureInstr, callable)
			end
		end
		local written = store:widenLiterals(value)
		-- A `---@type` written on the field assignment is the field's type, not the inferred
		-- literal. The skeleton records it by table and write; use it for the flow shape too.
		local rootSlotRecord = ir.slots[root]
		local rootName = rootSlotRecord ~= nil and ir.text[rootSlotRecord.name] or nil
		local fileRecord = ctx.ws.files[ctx.file]
		local tableIndex = rootName and fileRecord.tableByName[rootName] or nil
		local tableRecord = tableIndex and fileRecord.skeleton.tables[tableIndex] or nil
		if tableRecord ~= nil then
			local fieldName = nameOf(ctx, nameId)
			for index = 1, #tableRecord.writes do
				local text = tableRecord.writeTypes and tableRecord.writeTypes[index]
				if tableRecord.writes[index] == fieldName and text and text ~= "" then
					local parsed = annotationType(ctx, text,
						ctx.fn ~= 0 and ctx.fn or 0, 0, 0)
					if parsed ~= 0 then written = parsed end
					break
				end
			end
		end
		local identity = objectIdentity(ctx, root)
		if identity == 0 then identity = root end
		local previous = recordedFieldValue(ctx, identity, nameId)
		if previous ~= 0 then written = store:combine(previous, written) end
		local evolved
		if store:kindOf(rootType) == KIND.array then
			evolved = withIndex(ctx, rootType, store:stringLiteral(nameOf(ctx, nameId)),
				store:combine(store:aOf(rootType), written))
		else
			-- A data write is the field's flow, not the table's shape: the shape already carries
			-- every field the file writes, and the read after the write takes the field's flow.
			-- A method is part of the table's value and is added by its write.
			local heldField = store:fieldOf(rootType, nameOf(ctx, nameId)) or 0
			if heldField == 0 or store:kindOf(value) == KIND.fn then
				local shapeValue = written
				-- A dotted write adds a named field the constructor did not write, so it may be
				-- absent where the write does not dominate the read. A string-keyed index write
				-- builds the table's map instead, and the map's value is what the write stored.
				local namedWrite = store:kindOf(value) ~= KIND.fn
					and not indexWritten(ctx, node)
				if heldField == 0 and namedWrite and not store:containsNil(written) then
					shapeValue = store:union2(written, store:nilType())
				end
				evolved = withField(ctx, rootType, nameId, shapeValue, ctx.arrayCount[root])
			else
				evolved = rootType
			end
		end
		ctx.cur[root] = evolved
		ctx.cur[baseSlot] = evolved
		-- Another name for the same table sees the field write too: aliases share the object id
		-- until a write gives one of them a different shape.
		for aliasSlot = 1, ctx.ir.slotCount do
			if aliasSlot ~= root and aliasSlot ~= baseSlot and ctx.cur[aliasSlot] == rootType then
				ctx.cur[aliasSlot] = evolved
			end
		end
		invalidateField(ctx, root, nameId)
		ctx.pendingFieldName = nameId
		ctx.pendingFieldValue = value
		ctx.pendingFieldRoot = objectIdentity(ctx, rootSlot)
		recordFieldWrite(ctx, identity, nameId, value)
		-- The ref answers every write the field may see, not only the one just made.
		setFieldRefs(ctx, root, nameId, written)
		return
	end
	-- `A.B.f = v` writes through a field read: each plain table on the path is rebuilt with the
	-- field the level below now holds, from the written object up to the root local. A declared
	-- class or interface is never rebuilt: its fields are its declaration, and the write only
	-- adds this body's field fact (the `writableField` path below records it).
	local ownerSlot = ctx.nameOwner[baseSlot]
	if ownerSlot ~= 0 then
		local ownerType = ctx.cur[ownerSlot]
		local ownerField = ctx.nameField[baseSlot]
		if ownerType ~= 0 and ownerField ~= 0 then
			local inner = fieldOfType(ctx, ownerType, nameOf(ctx, ownerField))
			local innerKind = inner ~= 0 and store:kindOf(inner) or 0
			if innerKind == KIND.object or innerKind == KIND.array then
				local carry = withField(ctx, inner, nameId, value)
				local current = baseSlot
				while ctx.nameOwner[current] ~= 0 do
					local owner = ctx.nameOwner[current]
					local field = ctx.nameField[current]
					local heldOwner = ctx.cur[owner]
					local heldKind = heldOwner ~= 0 and store:kindOf(heldOwner) or 0
					if heldOwner == 0 or field == 0
						or (heldKind ~= KIND.object and heldKind ~= KIND.array) then
						break
					end
					local rebuilt = withField(ctx, heldOwner, field, carry)
					ctx.cur[owner] = rebuilt
					ctx.cur[current] = carry
					carry = rebuilt
					current = owner
				end
			end
		end
	end
	local wanted = writableField(ctx, base, nameId, node, true, nil, nil, hasWrittenType(ctx, baseSlot))
	if wanted == 0 then
		if baseKind == KIND.class or baseKind == KIND.object then
			-- Adding a field to a class value or a shape is legal Lua: record it for the rest of
			-- this body so the read after the write is the value the write made. A table a call
			-- returned (`local handler = base()`) gets its handlers assigned this way.
			local root = ctx.localOrigin[ir.a[instruction]]
			if root == 0 then root = ir.a[instruction] end
			recordFieldWrite(ctx, objectIdentity(ctx, root), nameId, value)
			-- The ref carries the literal the write made; the read after it is that value.
			setFieldRefs(ctx, root, nameId, value)
		end
		return
	end
	if store:kindOf(wanted) == KIND.error then return end
	local fieldNode = assignmentValueNode(ctx, node)
	if wanted ~= 0 and (ctx.closureLiteral[ir.c[instruction]] ~= 0
		or (fieldNode ~= 0 and ctx.tree ~= nil and ctx.tree:kind(fieldNode) == ast.KIND.table)) then
		value = contextualizeAssigned(ctx, ir.c[instruction], fieldNode, wanted, value, true)
	end
	-- An inferred shape's field is a mutable location: its constructor literal is the family
	-- the field belongs to, so a later write is checked against that widened family. A declared
	-- literal (a class field or an annotated shape) keeps the literal it names.
	local wantedForWrite = wanted
	if baseKind == KIND.object and store:hasFlag(base, FLAG.INFERRED)
		and store:kindOf(wanted) ~= KIND.union then
		wantedForWrite = store:widenLiterals(wanted)
	end
	if not isOpenType(store, wantedForWrite) and not store:isAssignable(value, wantedForWrite) then
		-- A class field the declaration names reads as a declaration, not a parameter.
		diag.emit(ctx, CODE.type, node, baseKind == KIND.class and 1 or 4, nameId,
			wantedForWrite, value)
	end
	calls.noteUnsafeAny(ctx, wanted, value, node)
	invalidateField(ctx, ir.a[instruction], nameId)
	ctx.pendingFieldName = nameId
	ctx.pendingFieldValue = value
	ctx.pendingFieldRoot = objectIdentity(ctx, ir.a[instruction])
	recordFieldWrite(ctx, ctx.pendingFieldRoot, nameId, value)
	local root = ctx.localOrigin[ir.a[instruction]]
	if root == 0 then root = ir.a[instruction] end
	if store:kindOf(base) == KIND.class then
		-- The declaration is the field's type; the write only proves it is not nil.
		local fact = wanted ~= 0 and wanted or value
		if not store:containsNil(value) then fact = store:nonNil(fact) or fact end
		setFieldRefs(ctx, root, nameId, fact)
	else
		setFieldRefs(ctx, root, nameId, store:widenLiterals(value))
	end
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
--- The literal a single incoming comparison proves for a slot's value. A plain string keeps
--- its family for an ordinary read, but a constructor field inside the guarded block holds the
--- proved literal, which is what a declared literal-union field is checked against.
---@param ctx lye.check.Context
---@param slot integer
---@return integer
local function guardedLiteral(ctx, slot)
	local block = ctx.currentBlock
	if block == nil or slot == 0 then return 0 end
	local ir = ctx.ir
	local held = ir.blocks[block]
	if held.predLen ~= 1 then return 0 end
	local origin = ctx.localOrigin[slot]
	if origin == 0 then origin = slot end
	local edge = ir.edges[ir.blockPred[held.predStart]]
	for offset = 0, edge.factLen - 1 do
		local fact = ir.facts[edge.factStart + offset]
		if fact.kind == ops.F_EQLIT and fact.slot == origin then
			return facts.constant(ctx, fact.value)
		end
	end
	return 0
end

--- The shape a constructor wrote, ready to take one more key: a list becomes the positions it
--- wrote, so a key beside them (`{ "a", x = 1 }`) does not drop them.
---@param ctx lye.check.Context
---@param root integer
---@return integer
local function keyedLiteral(ctx, root)
	local store = ctx.store
	local literal = ctx.literalShape[root]
	if literal == 0 then return ctx.emptyObject end
	if store:kindOf(literal) ~= KIND.array then return literal end
	local fields = {}
	local start = ctx.tuplePosStart[root]
	for index = 1, ctx.tuplePosCount[root] do
		fields[tostring(index)] = ctx.tuplePosPool[start + index - 1]
	end
	return store:object(fields, nil, FLAG.INFERRED)
end

---@param ctx lye.check.Context
---@param instruction integer
local function transferTableName(ctx, instruction)
	local ir = ctx.ir
	local store = ctx.store
	local baseSlot = ir.a[instruction]
	local nameId = ir.b[instruction]
	local valueSlot = ir.c[instruction]
	local value = ctx.cur[valueSlot]
	if value == 0 then value = store:anyType() end
	local guarded = guardedLiteral(ctx, valueSlot)
	if guarded ~= 0 then value = guarded end
	local base = ctx.cur[baseSlot]
	if base == 0 then base = ctx.emptyObject end
	local name = nameOf(ctx, nameId)
	if ctx.metatable[baseSlot] ~= 0 and name:sub(1, 2) == "__" and not METAMETHODS[name] then
		diag.emitAs(ctx, CODE.metamethod, 3, ir.node[instruction], 0, nameId)
	end
	if ctx.localObject[baseSlot] ~= 0 then
		local root = ctx.localOrigin[baseSlot]
		if root == 0 then root = baseSlot end
		local rootType = ctx.cur[root]
		if rootType == 0 then rootType = base end
		local held = withField(ctx, rootType, nameId, value, ctx.arrayCount[root])
		ctx.cur[root] = held
		ctx.cur[baseSlot] = held
		ctx.arrayCount[baseSlot] = ctx.arrayCount[root]
		if ctx.arrayCount[baseSlot] > 0 then ctx.hasArrayCount = true end
		local inner = ctx.literalShape[valueSlot]
		local literalValue = inner ~= 0 and inner or value
		ctx.literalShape[root] = withField(ctx, keyedLiteral(ctx, root), nameId, literalValue)
	end
end

---@param ctx lye.check.Context
---@param instruction integer
---@return integer
local function tableElementType(ctx, instruction)
	local ir = ctx.ir
	local entry = ir.c[instruction]
	if entry >= ops.ENTRY_MULTI then
		local slot = entry - ops.ENTRY_MULTI
		local many = ctx.multiCount[slot]
		local vector = assert(ctx.callVector)[slot]
		if vector ~= nil and #vector > many then many = #vector end
		if many == 0 then many = 1 end
		local found, count = {}, 0
		for index = 0, many - 1 do
			local one = vector ~= nil and vector[index + 1] or ctx.cur[slot + index]
			if one ~= 0 then count = count + 1; found[count] = one end
		end
		if count == 0 then return ctx.store:anyType() end
		return count == 1 and found[1] or ctx.store:union(found, #(found))
	end
	return ctx.cur[ir.b[instruction]]
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferTableElem(ctx, instruction)
	local ir = ctx.ir
	local store = ctx.store
	local baseSlot = ir.a[instruction]
	local value = tableElementType(ctx, instruction)
	if value == 0 then value = store:anyType() end
	-- A written position keeps its literal for a tuple target (`false` is not `boolean`);
	-- the list's own element type widens as it always did.
	local positional = value
	-- `ir.b` is the value slot of a single element; `ir.c` is the operand list, not a slot.
	local innerLiteral = ctx.literalShape[ir.b[instruction]]
	if innerLiteral ~= 0 then positional = innerLiteral end
	value = store:widenLiterals(value)
	local base = ctx.cur[baseSlot]
	if base == 0 then base = ctx.emptyObject end
	if ctx.localObject[baseSlot] == 0 then return end
	local root = ctx.localOrigin[baseSlot]
	if root == 0 then root = baseSlot end
	-- The constructor's declared target is checked against the literals the writer typed, so
	-- keep the un-widened shape beside the widened one.
	local literal = ctx.literalShape[root]
	if literal == 0 then
		literal = store:array(positional)
	elseif store:kindOf(literal) == KIND.array then
		literal = store:array(store:combine(store:aOf(literal), positional))
	elseif ir.c[instruction] >= ops.ENTRY_MULTI then
		literal = withIndex(ctx, literal, store:integerType(), positional)
	else
		literal = withFieldName(ctx, literal, tostring(ctx.tuplePosCount[root] + 1), positional)
	end
	ctx.literalShape[root] = literal
	-- Keep the written positions in the body's flat pool: a constructor handed to a tuple
	-- target is checked position by position instead of against its joined element type.
	local position = ctx.tuplePosCount[root]
	if ctx.tuplePosUsed < ctx.tuplePosPoolCap then
		if position == 0 then ctx.tuplePosStart[root] = ctx.tuplePosUsed end
		ctx.tuplePosPool[ctx.tuplePosUsed] = positional
		ctx.tuplePosUsed = ctx.tuplePosUsed + 1
		ctx.tuplePosCount[root] = position + 1
	end
	base = ctx.cur[root]
	if base == 0 then base = ctx.emptyObject end
	local typeKind = store:kindOf(base)
	local evolved
	if typeKind == KIND.array then
		local element = store:aOf(base)
		local count = ctx.arrayCount[root] + 1
		-- A list of records stays a list: two constructors of the same kind (`{tool="a"}` and
		-- `{tool="b"}`) are members of one element family, not a tuple position each. Only a
		-- change of kind makes the written positions a tuple. The accumulated element is a
		-- union as soon as the second record joins it, so its members' kinds are what count.
		local elementKind, valueKind = store:kindOf(element), store:kindOf(value)
		local sameFamily = elementKind == valueKind
		if not sameFamily and elementKind == KIND.union then
			sameFamily = true
			for member = 1, store:vecCount(1, element) do
				if store:kindOf(store:vecAt(1, element, member)) ~= valueKind then
					sameFamily = false
					break
				end
			end
		end
		if element == value or sameFamily then
			evolved = base
			ctx.arrayCount[root] = count
			ctx.hasArrayCount = true
		else
			-- Written positions of different types keep their positions: the constructor is a
			-- tuple, not a list whose element is their union. `{ "a", "b", msg }` indexed at 3
			-- is the message, indexed at 1 the text.
			local start = ctx.tuplePosStart[root]
			local fields, literalFields = {}, {}
			local elementType = 0
			for index = 1, count do
				local held = ctx.tuplePosPool[start + index - 1]
				if held == 0 then held = index < count and element or positional end
				local written = index < count and store:widenLiterals(held) or value
				fields[tostring(index)] = written
				elementType = elementType == 0 and written or store:combine(elementType, written)
				literalFields[tostring(index)] = held
			end
			-- The integer index keeps the tuple usable where a list is: passing it to `T[]`,
			-- `table.insert`, `table.concat` or `unpack` reads the positions through it.
			evolved = store:object(fields,
				{ key = "integer", keyType = store:integerType(), type = elementType }, FLAG.INFERRED)
			ctx.literalShape[root] = store:object(literalFields,
				{ key = "integer", keyType = store:integerType(), type = elementType }, FLAG.INFERRED)
			ctx.arrayCount[root] = count
			ctx.hasArrayCount = true
		end
	elseif typeKind == KIND.object and store:fieldCount(base) == 0 then
		evolved = store:array(value)
		ctx.arrayCount[root] = 1
		ctx.hasArrayCount = true
	elseif typeKind == KIND.object and ctx.arrayCount[root] > 0
		and store:fieldOf(base, tostring(ctx.arrayCount[root])) ~= nil then
		-- A tuple already built keeps each written position.
		local position = ctx.arrayCount[root] + 1
		local start = ctx.tuplePosStart[root]
		local fields, literalFields = {}, {}
		local elementType = 0
		local signature = store:indexOf(base)
		if signature and signature.type and signature.type ~= 0 then elementType = signature.type end
		for index = 1, position do
			local held = ctx.tuplePosPool[start + index - 1]
			if held == 0 then held = index < position and store:aOf(base) or positional end
			local written = index < position and store:widenLiterals(held) or value
			fields[tostring(index)] = written
			elementType = elementType == 0 and written or store:combine(elementType, written)
			literalFields[tostring(index)] = held
		end
		evolved = store:object(fields,
			{ key = "integer", keyType = store:integerType(), type = elementType }, FLAG.INFERRED)
		ctx.literalShape[root] = store:object(literalFields,
			{ key = "integer", keyType = store:integerType(), type = elementType }, FLAG.INFERRED)
		ctx.arrayCount[root] = position
		ctx.hasArrayCount = true
	else
		evolved = withIndex(ctx, base, store:numberType(), value)
	end
	ctx.cur[root] = evolved
	ctx.cur[baseSlot] = evolved
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferTableKey(ctx, instruction)
	local ir = ctx.ir
	local store = ctx.store
	local baseSlot = ir.a[instruction]
	local keyType = ctx.cur[ir.b[instruction]]
	local raw = ctx.cur[ir.c[instruction]]
	local value = raw
	if value == 0 then value = store:anyType() end
	value = store:widenLiterals(value)
	if ctx.localObject[baseSlot] == 0 then return end
	local root = ctx.localOrigin[baseSlot]
	if root == 0 then root = baseSlot end
	local base = ctx.cur[root]
	if base == 0 then base = ctx.emptyObject end
	local evolved
	if keyType ~= 0 and store:kindOf(keyType) == KIND.stringLiteral then
		evolved = withFieldName(ctx, base, store:textOf(keyType) or "", value, ctx.arrayCount[root])
	elseif keyType ~= 0 and (store:kindOf(keyType) == KIND.number
		or store:kindOf(keyType) == KIND.integer or store:kindOf(keyType) == KIND.numberLiteral) then
		evolved = withIndex(ctx, base, store:numberType(), value)
	else
		evolved = withIndex(ctx, base, keyType ~= 0 and keyType or store:anyType(), value)
	end
	-- The constructor's declared target is checked against the literal written here.
	local literalRaw = raw
	local innerLiteral = ctx.literalShape[ir.c[instruction]]
	if innerLiteral ~= 0 then literalRaw = innerLiteral end
	if literalRaw ~= 0 then
		local keyKind = keyType ~= 0 and store:kindOf(keyType) or 0
		local literal = keyedLiteral(ctx, root)
		if keyKind == KIND.stringLiteral then
			literal = withFieldName(ctx, literal, store:textOf(keyType) or "", literalRaw)
		elseif keyKind == KIND.numberLiteral then
			-- The value names the key, not its spelling: `[0x10]` and `[16]` are one.
			literal = withFieldName(ctx, literal, tostring(store:valueOf(keyType)), literalRaw)
		else
			literal = withIndex(ctx, literal, store:integerType(), literalRaw)
		end
		ctx.literalShape[root] = literal
	end
	ctx.cur[root] = evolved
	ctx.cur[baseSlot] = evolved
end


---@param ctx lye.check.Context
---@param keySlot integer
---@param baseSlot integer
---@param baseType integer
---@return boolean
local function loopBoundsIndex(ctx, keySlot, baseSlot, baseType)
	local bounds = ctx.indexBounds
	if bounds == nil then return false end
	local keyRoot = ctx.localOrigin[keySlot]
	if keyRoot == 0 then
		local record = ctx.ir.slots[keySlot]
		if record ~= nil and record.decl ~= 0 then keyRoot = keySlot end
	end
	if keyRoot == 0 then return false end
	local bound = bounds[keyRoot]
	if bound == nil or bound.decl ~= ctx.ir.slots[keyRoot].decl then return false end
	local baseKey, baseRoot = pathKeyOfSlot(ctx, baseSlot, 0)
	if bound.literalUpper ~= nil and bound.literalUpper > 0 then
		if baseRoot ~= 0 and (ctx.arrayCount[baseRoot] or 0) >= bound.literalUpper then return true end
		return indexOps.tupleCovers(ctx, baseType, bound.literalUpper)
	end
	if bound.pathKey == 0 then return false end
	return baseKey == bound.pathKey
end
--- Whether a path gives one of the table's own indexes a proven non-nil value, rooted at the
--- enclosing closure or at a body slot. Shared by positive-length proofs and modulo indexes.
---@param ctx lye.check.Context
---@param slot integer
---@param depth integer
---@return integer
local function pseudoPathKey(ctx, slot, depth)
	if slot == 0 or depth > 8 then return 0 end
	local record = ctx.ir.slots[slot]
	if record == nil or record.flags & ops.SLOT_FIELDREF == 0 then
		return (pathKeyOfSlot(ctx, slot, 0))
	end
	local parent
	if record.flags & ops.SLOT_FIELDUP ~= 0 then
		parent = 0x40000000 + record.fieldBase
	else
		parent = pseudoPathKey(ctx, record.fieldBase, depth + 1)
	end
	if parent == 0 then return 0 end
	return 0x80000000 + ((parent * 31 + record.fieldName) % 0x10000000)
end

--- Whether `baseSlot`'s table has a positive length at this point: a parent-carried positive
--- path, a built non-empty array or tuple, or a fact narrowing its first index to non-nil.
---@param ctx lye.check.Context
---@param baseSlot integer
---@param baseType integer
---@return boolean
function run.lengthIsPositive(ctx, baseSlot, baseType)
	if baseSlot == 0 or baseType == 0 then return false end
	local store = ctx.store
	local base = indexOps.unwrapAlias(store, baseType)
	local kind = store:kindOf(base)
	if kind ~= KIND.array and kind ~= KIND.object and kind ~= KIND.class and kind ~= KIND.table then
		return false
	end
	local baseKey, baseRoot = pathKeyOfSlot(ctx, baseSlot, 0)
	if baseKey == 0 then return false end
	local positive = ctx.positivePaths
	if positive ~= nil and positive[baseKey] then return true end
	if baseRoot ~= 0 and (ctx.arrayCount[baseRoot] or 0) > 0 then return true end
	if (ctx.arrayCount[baseSlot] or 0) > 0 then return true end
	if indexOps.tupleCovers(ctx, baseType, 1) then return true end
	if (ctx.oneSlotCount or 0) == 0 then return false end
	for index = 1, ctx.oneSlotCount do
		local slot = ctx.oneSlots[index]
		local record = ctx.ir.slots[slot]
		local parent
		if record.flags & ops.SLOT_FIELDUP ~= 0 then
			parent = 0x40000000 + record.fieldBase
		else
			parent = pseudoPathKey(ctx, record.fieldBase, 0)
		end
		if parent == baseKey then
			local held = ctx.cur[slot]
			if held ~= 0 then
				local heldKind = store:kindOf(held)
				if heldKind ~= KIND.any and heldKind ~= KIND.unknown and heldKind ~= KIND.error
					and heldKind ~= KIND.never and not store:containsNil(held) then
					return true
				end
			end
		end
	end
	return false
end
calls.setPositiveLength(run.lengthIsPositive)

--- Whether `key` is `(i % #t) + 1` (or `(i - 1) % #t + 1`) indexing the same table `t`, with
--- the length known positive: the divisor is the table's own length, and the modulo leaves a
--- remainder in `0 .. #t - 1`, so adding one lands in `1 .. #t`.
---@param ctx lye.check.Context
---@param baseSlot integer
---@param baseType integer
---@param keySlot integer
---@return boolean
function run.moduloBoundedIndex(ctx, baseSlot, baseType, keySlot)
	local ir = ctx.ir
	local keyProducer = keySlot ~= 0 and ctx.producer[keySlot] or 0
	if keyProducer == 0 or ir.op[keyProducer] ~= ops.OP_ARITH
		or nameOf(ctx, ir.a[keyProducer]) ~= "+" then
		return false
	end
	local store = ctx.store
	local left, right = ir.b[keyProducer], ir.c[keyProducer]
	local leftType, rightType = ctx.cur[left], ctx.cur[right]
	local rightIsOne = rightType ~= 0 and store:kindOf(rightType) == KIND.numberLiteral
		and store:valueOf(rightType) == 1
	local leftIsOne = leftType ~= 0 and store:kindOf(leftType) == KIND.numberLiteral
		and store:valueOf(leftType) == 1
	local moduloSlot
	if rightIsOne then
		moduloSlot = left
	elseif leftIsOne then
		moduloSlot = right
	else
		return false
	end
	local moduloProducer = ctx.producer[moduloSlot] or 0
	if moduloProducer == 0 or ir.op[moduloProducer] ~= ops.OP_ARITH
		or nameOf(ctx, ir.a[moduloProducer]) ~= "%" then
		return false
	end
	local valueSlot, divisorSlot = ir.b[moduloProducer], ir.c[moduloProducer]
	if not isNumericId(store, ctx.cur[valueSlot]) then return false end
	if not isNumericId(store, ctx.cur[divisorSlot]) then return false end
	local lengthKey = lengthBaseOfSlot(ctx, divisorSlot, 0)
	if lengthKey == 0 then return false end
	local baseKey = pathKeyOfSlot(ctx, baseSlot, 0)
	if baseKey == 0 or baseKey ~= lengthKey then return false end
	return run.lengthIsPositive(ctx, baseSlot, baseType)
end

local EMPTY_FIELDS = {}

--- Record the paths whose length is known positive at a closure point, rooted at the parent
--- slot or upvalue they start from. A separately checked child translates them to its own
--- upvalue-rooted keys, so a top-level `assert(t[1])` or `if #t > 0` still proves a modulo
--- index inside a later callback that captures `t`.
---@param ctx lye.check.Context
---@param instruction integer
---@return nil
function run.recordPositivePaths(ctx, instruction)
	if (ctx.oneSlotCount or 0) == 0 and not ctx.hasArrayCount then return end
	local ir = ctx.ir
	local store = ctx.store
	local list
	---@param rootUp boolean
	---@param root integer
	---@param fields integer[]
	---@return nil
	local function add(rootUp, root, fields)
		if root == 0 then return end
		if list == nil then list = {} end
		list[#list + 1] = { rootUp = rootUp, root = root, fields = fields }
	end
	---@param held integer
	---@return boolean
	local function proven(held)
		if held == 0 then return false end
		local kind = store:kindOf(held)
		return kind ~= KIND.any and kind ~= KIND.unknown and kind ~= KIND.error
			and kind ~= KIND.never and not store:containsNil(held)
	end
	if (ctx.oneSlotCount or 0) > 0 then
		for index = 1, ctx.oneSlotCount do
			local slot = ctx.oneSlots[index]
			local record = ir.slots[slot]
			if proven(ctx.cur[slot]) then
				local rootUp = record.flags & ops.SLOT_FIELDUP ~= 0
				local root
				local fields
				if rootUp then
					root = record.fieldBase
				else
					local base = record.fieldBase
					local guard = 0
					while guard < 8 do
						guard = guard + 1
						local inner = ir.slots[base]
						if inner == nil or inner.flags & ops.SLOT_FIELDREF == 0 then
							root = base
							break
						end
						if fields == nil then fields = {} end
						fields[#fields + 1] = inner.fieldName
						if inner.flags & ops.SLOT_FIELDUP ~= 0 then
							rootUp = true
							root = inner.fieldBase
							break
						end
						base = inner.fieldBase
					end
					if root == nil then root = base end
					if fields ~= nil then
						local low, high = 1, #fields
						while low < high do
							fields[low], fields[high] = fields[high], fields[low]
							low = low + 1
							high = high - 1
						end
					end
				end
				add(rootUp, root, fields or EMPTY_FIELDS)
			end
		end
	end
	for slot = 1, ir.slotCount do
		local record = ir.slots[slot]
		if ctx.hasArrayCount and record ~= nil and record.flags & ops.SLOT_FIELDREF == 0
			and (ctx.arrayCount[slot] or 0) > 0 then
			add(false, slot, EMPTY_FIELDS)
		end
	end
	if list ~= nil then
		local map = ctx.res.positivePaths
		if map == nil then map = {}; ctx.res.positivePaths = map end
		map[instruction] = list
	end
end

---@param ctx lye.check.Context
---@param instruction integer
---@param baseSlot integer
---@param base integer
---@param key integer
---@param resultType integer
---@param safe boolean
---@return integer
local function finishIndexRead(ctx, instruction, baseSlot, base, key, resultType, safe)
	local store = ctx.store
	local pseudo = ctx.ir.c[instruction]
	if pseudo ~= 0 and ctx.cur[pseudo] ~= 0 then
		resultType = ctx.cur[pseudo]
	else
		if resultType ~= 0 then
			local keySlot = ctx.ir.b[instruction]
			local proven = loopBoundsIndex(ctx, keySlot, baseSlot, ctx.cur[baseSlot])
				or run.moduloBoundedIndex(ctx, baseSlot, base, keySlot)
			if not proven and key ~= 0 and store:kindOf(key) == KIND.numberLiteral then
				local value = store:valueOf(key)
				local root = ctx.localOrigin[baseSlot]
				if root == 0 then
					local record = ctx.ir.slots[baseSlot]
					if record ~= nil and record.decl ~= 0 then root = baseSlot end
				end
				if root ~= 0 and type(value) == "number" and value >= 1
					and value == math.floor(value) and value <= (ctx.arrayCount[root] or 0) then
					proven = true
				end
			end
			if proven then
				if store:containsNil(resultType) then
					resultType = store:nonNil(resultType) or resultType
				end
			else
				resultType = indexOps.optionalIndexRead(ctx, base, key, resultType)
			end
		end
		if pseudo ~= 0 then ctx.cur[pseudo] = resultType end
	end
	if safe then resultType = optionalChainValue(store, resultType) end
	return resultType
end

--- The indexed read of one non-union alternative, without diagnostics. A union of arrays
--- (`A[] | B[]`) was joined by a branch from two array types; indexing it yields the union of
--- its members' element types instead of falling through to `any`.
---@param ctx lye.check.Context
---@param base integer
---@param key integer
---@return integer
local function memberIndexedType(ctx, base, key)
	local store = ctx.store
	for _ = 1, 16 do
		if store:kindOf(base) ~= KIND.alias then break end
		local body = store:aliasBody(base)
		if body == nil or body == 0 then break end
		base = body
	end
	local kind = store:kindOf(base)
	if kind == KIND.error then return base end
	if kind == KIND.any then return store:anyType() end
	if kind == KIND.unknown then return store:errorType() end
	if kind == KIND.number or kind == KIND.integer or kind == KIND.numberLiteral
		or kind == KIND.fn or kind == KIND.boolean or kind == KIND.booleanLiteral then
		return store:errorType()
	end
	if kind == KIND.array then return store:aOf(base) end
	if kind == KIND.object and key ~= 0 then
		local keyKind = store:kindOf(key)
		if keyKind == KIND.numberLiteral then
			local exact = store:fieldOf(base, tostring(store:valueOf(key) or 0))
			if exact then return exact end
		end
		if keyKind == KIND.numberLiteral or keyKind == KIND.number or keyKind == KIND.integer then
			local held = 0
			for index = 1, store:fieldCount(base) do
				local name = store:fieldNameAt(base, index)
				if tonumber(name) then
					local one = store:fieldTypeAt(base, index)
					held = held == 0 and one or store:combine(held, one)
				end
			end
			if held ~= 0 then return held end
		elseif keyKind == KIND.string or keyKind == KIND.extern
			or keyKind == KIND.union or keyKind == KIND.unknown then
			local held = 0
			for index = 1, store:fieldCount(base) do
				local one = store:fieldTypeAt(base, index)
				held = held == 0 and one or store:combine(held, one)
			end
			if held ~= 0 then return store:combine(held, store:nilType()) end
		end
	end
	local index = store:indexOf(base)
	if index then return index.type end
	if kind == KIND.string or kind == KIND.stringLiteral then return store:stringType() end
	if kind == KIND.object and key ~= 0 then
		local keyKind = store:kindOf(key)
		if keyKind == KIND.number or keyKind == KIND.integer or keyKind == KIND.numberLiteral then
			return store:unknownType()
		end
	end
	if kind == KIND["nil"] then return 0 end
	return store:anyType()
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferIndex(ctx, instruction)
	local ir = ctx.ir
	local store = ctx.store
	local base = ctx.cur[ir.a[instruction]]
	if base == 0 then base = store:anyType() end
	base = constraintBase(store, base)
	local key = ctx.cur[ir.b[instruction]]
	local node = ir.node[instruction]
	local baseNode = diag.valueNode(ctx, ir.a[instruction], node)
	local safe = inSafeChain(ctx, node)
	-- An alias is the shape it names: `number[]` reads its element like the array does.
	if store:kindOf(base) == KIND.alias and key ~= 0 then
		local resultType = store:indexedAccess(base, key)
		resultType = finishIndexRead(ctx, instruction, ir.a[instruction], base, key, resultType, safe)
		setResult(ctx, instruction, resultType)
		return
	end
	if store:kindOf(base) == KIND.error then
		setResult(ctx, instruction, base)
		return
	end
	if store:kindOf(base) == KIND.any then
		calls.noteAnyUse(ctx, base, baseNode)
		setResult(ctx, instruction, anyLike(store, base))
		return
	end
	if store:kindOf(base) == KIND.unknown then
		setResult(ctx, instruction, store:errorType())
		return
	end
	if ctx.store:containsNil(base) then
		if not safe and ir.instrFlags[instruction] & ops.INSTR_SAFE == 0 then
			diag.emit(ctx, CODE["nil-read"], baseNode,
				store:kindOf(base) == KIND["nil"] and 1 or 0, diag.nodeText(ctx, baseNode))
		end
		base = store:nonNil(base) or store:anyType()
	end
	if indexOps.ffiVoidPointer(store, base) then
		diag.emit(ctx, CODE.index, baseNode, 3, base)
		setResult(ctx, instruction, store:errorType())
		return
	end
	indexOps.ffiBounds(ctx, base, key, ir.b[instruction], baseNode)
	if key ~= 0 and store:kindOf(key) == KIND.stringLiteral then
		if stringKeyOnNumericIndex(ctx, base, key, baseNode) then
			setResult(ctx, instruction, store:errorType())
			return
		end
		local held = fieldReadNamed(ctx, base, 0, store:textOf(key) or "", node,
			ctx.localObject[ir.a[instruction]] == 0)
		held = finishIndexRead(ctx, instruction, ir.a[instruction], base, key, held, safe)
		setResult(ctx, instruction, held)
		return
	end
	local resultType
	if store:kindOf(base) == KIND.union then
		local found, count = {}, 0
		for index = 1, store:vecCount(1, base) do
			local one = memberIndexedType(ctx, store:vecAt(1, base, index), key)
			if one ~= 0 then count = count + 1; found[count] = one end
		end
		if count > 0 then
			resultType = count == 1 and found[1] or store:union(found, count)
		end
	elseif store:kindOf(base) == KIND.number or store:kindOf(base) == KIND.integer
		or store:kindOf(base) == KIND.numberLiteral or store:kindOf(base) == KIND.fn then
		diag.emit(ctx, CODE.index, baseNode, 0, base)
		resultType = store:errorType()
	elseif store:kindOf(base) == KIND.boolean or store:kindOf(base) == KIND.booleanLiteral then
		diag.emit(ctx, CODE.index, baseNode, 0, base)
		resultType = store:errorType()
	elseif store:kindOf(base) == KIND.array then
		resultType = store:aOf(base)
	elseif store:kindOf(base) == KIND.object and key ~= 0 then
		-- A list built by a constructor then given a name keeps its positions as numeric
		-- fields; a constant index is that exact position, a computed one their union.
		local keyKind = store:kindOf(key)
		if keyKind == KIND.numberLiteral then
			local exact = store:fieldOf(base, tostring(store:valueOf(key) or 0))
			if exact then resultType = exact end
		elseif keyKind == KIND.union then
			resultType = indexOps.exactPositions(store, base, key)
		end
		if resultType == nil and (keyKind == KIND.numberLiteral or keyKind == KIND.number
			or keyKind == KIND.integer) then
			local held = 0
			for index = 1, store:fieldCount(base) do
				local name = store:fieldNameAt(base, index)
				if tonumber(name) then
					local one = store:fieldTypeAt(base, index)
					held = held == 0 and one or store:combine(held, one)
				end
			end
			if held ~= 0 then resultType = held end
		elseif resultType == nil and (keyKind == KIND.string or keyKind == KIND.extern
			or keyKind == KIND.union or keyKind == KIND.unknown) then
			-- A computed string key may name any field, and may name none: the read is the union
			-- of the record's values, or nil.
			local held = 0
			for index = 1, store:fieldCount(base) do
				local one = store:fieldTypeAt(base, index)
				held = held == 0 and one or store:combine(held, one)
			end
			if held ~= 0 then resultType = store:combine(held, store:nilType()) end
		end
	end
	if resultType == nil then
		local index = store:indexOf(base)
		if index then
			local keyKind = key ~= 0 and store:kindOf(key) or 0
			-- The key type comes from the index signature. `table<integer, V>` keeps its key as
			-- the written name `integer` with no row, so a bare `stringType()` default reported
			-- every integer-keyed map read as a string key (and vice versa).
			local wantedKey = store:indexKeyTypeOf(base, index) or store:stringType()
			local keyValue = key
			if keyValue ~= 0 and store:kindOf(keyValue) == KIND.alias and not indexOps.opaqueAliasType(store, keyValue) then
				keyValue = indexOps.unwrapAlias(store, keyValue)
			end
			-- A read through a total opaque-key map with a key of another type (a raw number or a
			-- nullable key) keeps the ordinary nullable read rule: no key diagnostic, and the
			-- result is made optional below because the key is not the nominal key type.
			local totalOpaqueKey = index.total and indexOps.opaqueAliasType(store, wantedKey)
			if not totalOpaqueKey and keyValue ~= 0 and not ctx.store:containsNil(keyValue)
				and keyKind ~= KIND.generic and keyKind ~= KIND.extern and keyKind ~= KIND.infer
				and not isOpenType(store, wantedKey)
				and not store:isAssignable(keyValue, wantedKey) then
				diag.emit(ctx, CODE.type, node, 6, 0, wantedKey, keyValue)
			end
			resultType = index.type
		elseif store:kindOf(base) == KIND.string or store:kindOf(base) == KIND.stringLiteral then
			-- `("abc")[1]` is read as text, the way a string method's result is.
			resultType = store:stringType()
		elseif store:kindOf(base) == KIND.object and key ~= 0
			and (store:kindOf(key) == KIND.number or store:kindOf(key) == KIND.integer
				or store:kindOf(key) == KIND.numberLiteral) then
			-- A shape with no numeric field and no index signature says nothing about the
			-- position: an empty table read at `t[1]` is `unknown`, not `any`. A computed key
			-- keeps the shape open, because the key is not known here.
			resultType = store:unknownType()
		elseif store:kindOf(base) ~= KIND["nil"] then
			resultType = store:anyType()
		else
			diag.emit(ctx, CODE.index, baseNode, 1, base)
			resultType = store:errorType()
		end
	end
	resultType = finishIndexRead(ctx, instruction, ir.a[instruction], base, key, resultType, safe)
	setResult(ctx, instruction, resultType)
end

run.POINTER_CLASSES = { ["ffi.ptr"] = true, ["ffi.array"] = true, ["ffi.cdata*"] = true }

---@param store lye.types.Store
---@param id integer
---@return integer
function run.unwrapAlias(store, id)
	local depth = 0
	while id ~= 0 and depth < 16 and store:kindOf(id) == KIND.alias do
		local body = store:aliasBody(id)
		if body == nil or body == 0 or body == id then break end
		id = body
		depth = depth + 1
	end
	return id
end

---@param store lye.types.Store
---@param id integer
---@param names table<string, boolean>
---@return boolean
function run.ffiClass(store, id, names)
	id = run.unwrapAlias(store, id)
	if store:kindOf(id) ~= KIND.class then return false end
	local text = store:textOf(id) or ""
	return names[text:match("^([^<]+)") or text] == true
end

---@param store lye.types.Store
---@param id integer
---@return boolean
function run.isCNumberClass(store, id)
	id = run.unwrapAlias(store, id)
	local pending, visited = { id }, 0
	while #pending > 0 and visited < 16 do
		local nextPending = {}
		for index = 1, #pending do
			local one = pending[index]
			visited = visited + 1
			if store:kindOf(one) ~= KIND.class then
				if index == 1 then return false end
			elseif store:textOf(one) == "ffi.cnum*" then
				return true
			else
				local def = store:classDef(one)
				if def ~= nil then
					for parent = 1, #def.parentIds do
						nextPending[#nextPending + 1] = def.parentIds[parent]
					end
				end
			end
		end
		pending = nextPending
	end
	return false
end

---@param store lye.types.Store
---@param id integer
---@param depth integer
---@return boolean
function run.tableLike(store, id, depth)
	if depth > 8 or id == 0 then return false end
	local kind = store:kindOf(id)
	if kind == KIND.object or kind == KIND.table or kind == KIND.array
		or kind == KIND.class then
		return true
	end
	if kind == KIND.alias then
		local body = store:aliasBody(id)
		return body ~= nil and body ~= 0 and body ~= id and run.tableLike(store, body, depth + 1)
	end
	if kind == KIND.union then
		for index = 1, store:vecCount(1, id) do
			if run.tableLike(store, store:vecAt(1, id, index), depth + 1) then return true end
		end
	end
	return false
end

---@param store lye.types.Store
---@param id integer
---@return boolean
function run.compareCData(store, id)
	id = run.unwrapAlias(store, id)
	if store:kindOf(id) ~= KIND.class then return false end
	local name = store:textOf(id) or ""
	return name == "ffi.ptr" or name == "ffi.array" or name == "ffi.cdata*"
		or name == "ffi.cb*" or name == "ffi.cnum*" or name == "ffi.cnum"
		or compareTypes.isCData(store, id)
end

---@param ctx lye.check.Context
---@param slot integer
---@return number?
function run.numberValue(ctx, slot)
	local id = slot ~= 0 and ctx.cur[slot] or 0
	if id ~= 0 and ctx.store:kindOf(id) == KIND.numberLiteral then return ctx.store:valueOf(id) end
	return nil
end

---@param ctx lye.check.Context
---@param slot integer
---@return integer
---@return integer
---@return integer
---@return boolean
function run.lengthBase(ctx, slot)
	if slot == 0 then return 0, 0, 0, false end
	local ir, store = ctx.ir, ctx.store
	local origin = ctx.localOrigin[slot]
	if origin == 0 then
		local record = ir.slots[slot]
		if record ~= nil and record.decl ~= 0 then origin = slot end
	end
	if origin ~= 0 and ctx.lengthBases ~= nil and ctx.lengthBases[origin] ~= nil then
		local held = ctx.lengthBases[origin]
		if held.pathKey ~= 0 then
			return held.pathKey, held.baseRoot, held.baseUp, held.fromField
		end
	end
	local producer = ctx.producer[slot] or 0
	if producer == 0 or ir.op[producer] ~= ops.OP_UNARY then return 0, 0, 0, false end
	if nameOf(ctx, ir.a[producer]) ~= "#" then return 0, 0, 0, false end
	local operand = ir.b[producer]
	return pathKeyOfSlot(ctx, operand, 0)
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferArith(ctx, instruction)
	local ir = ctx.ir
	local store = ctx.store
	local op = nameOf(ctx, ir.a[instruction])
	local left = ctx.cur[ir.b[instruction]]
	local right = ctx.cur[ir.c[instruction]]
	local node = ir.node[instruction]
	if store:kindOf(left) == KIND.error or store:kindOf(right) == KIND.error then
		setResult(ctx, instruction, store:errorType())
		return
	end
	if store:kindOf(left) == KIND.any or store:kindOf(right) == KIND.any then
		local anyOperand = store:kindOf(left) == KIND.any and left or right
		calls.noteAnyUse(ctx, anyOperand, node)
		setResult(ctx, instruction, anyLike(store, anyOperand))
		return
	end
	local leftExactNil = store:kindOf(left) == KIND["nil"]
	local rightExactNil = store:kindOf(right) == KIND["nil"]
	if (ctx.store:containsNil(left) or ctx.store:containsNil(right))
		and not leftExactNil and not rightExactNil then
		-- The operand that may be nil is what the reader has to fix, not the expression around it:
		-- `user.name .. user.age` points at `user.age`.
		local tree = ctx.tree
		local operandNode
		if tree ~= nil then
			operandNode = ctx.store:containsNil(right) and tree:right(node) or tree:left(node)
		end
		if operandNode == nil then operandNode = node end
		diag.emit(ctx, CODE["nil-read"], operandNode, 0, diag.nodeText(ctx, operandNode))
		left = store:nonNil(left) or store:numberType()
		right = store:nonNil(right) or store:numberType()
	end
	if op == ".." then
		if leftExactNil or rightExactNil then
			local bad = leftExactNil and left or right
			diag.emit(ctx, CODE.operator, node, 7, ir.a[instruction], bad)
			setResult(ctx, instruction, store:errorType())
			return
		end
		if concatCompatible(store, left, 0) and concatCompatible(store, right, 0) then
			setResult(ctx, instruction, store:stringType())
			return
		end
		local declared = declaredOperator(ctx, instruction, left, right)
		if declared ~= 0 then
			setResult(ctx, instruction, declared)
			return
		end
		local meta = metamethodOf(ctx, left, "__concat")
		if meta == 0 and store:kindOf(right) ~= KIND["nil"] then
			meta = metamethodOf(ctx, right, "__concat")
		end
		if meta ~= 0 then
			setResult(ctx, instruction, store:returnsOf(meta))
			return
		end
		local bad = isConcatOperand(store, left) and right or left
		diag.emit(ctx, CODE.operator, node, 7, ir.a[instruction], bad)
		setResult(ctx, instruction, store:errorType())
		return
	end
	if store:kindOf(left) == KIND.unknown or store:kindOf(right) == KIND.unknown then
		diag.emit(ctx, CODE.unknown, node, 2, ir.a[instruction])
		setResult(ctx, instruction, store:errorType())
		return
	end
	if isNumericId(store, left) and isNumericId(store, right) then
		local leftKind, rightKind = store:kindOf(left), store:kindOf(right)
		if leftKind == KIND.alias then leftKind = arithmeticKind(store, left) end
		if rightKind == KIND.alias then rightKind = arithmeticKind(store, right) end
		local bothInteger = leftKind == KIND.integer and rightKind == KIND.integer
		local resultKind = bothInteger and op ~= "/" and op ~= "^" and op ~= "//"
			and KIND.integer or KIND.number
		setResult(ctx, instruction, resultKind == KIND.integer and types.INTEGER or types.NUMBER)
		return
	end
	local declared = declaredOperator(ctx, instruction, left, right)
	if declared ~= 0 then
		setResult(ctx, instruction, declared)
		return
	end
	-- LuaJIT pointer and cdata arithmetic: pointer + integer/pointer-sized number stays the
	-- same pointer; pointer - pointer is a ptrdiff; a cnum keeps its C class through +/-.
	local leftPointer, rightPointer = run.ffiClass(store, left, run.POINTER_CLASSES),
		run.ffiClass(store, right, run.POINTER_CLASSES)
	if op == "+" or op == "-" then
		if leftPointer then
			if isNumericId(store, right) or run.isCNumberClass(store, right) then
				setResult(ctx, instruction, left)
				return
			end
			if op == "-" and rightPointer then
				setResult(ctx, instruction, require("lye-types").global:extern("ffi.ptrdiff_t"))
				return
			end
		end
		if op == "+" and rightPointer and (isNumericId(store, left) or run.isCNumberClass(store, left)) then
			setResult(ctx, instruction, right)
			return
		end
		if run.isCNumberClass(store, left) and isNumericId(store, right) then
			setResult(ctx, instruction, left)
			return
		end
	end
	local metaName = ARITH_META[op]
	if metaName then
		local meta = metamethodOf(ctx, left, metaName)
		if meta == 0 then meta = metamethodOf(ctx, right, metaName) end
		if meta ~= 0 then
			setResult(ctx, instruction, store:returnsOf(meta))
			return
		end
	end
	if isTextId(store, left) or isTextId(store, right) then
		local bad = isTextId(store, left) and left or right
		diag.emit(ctx, CODE.operator, node, 0, ir.a[instruction], bad)
		setResult(ctx, instruction, store:numberType())
		return
	end
	local bad = (not isNumericId(store, left)) and left or right
	local badKind = store:kindOf(bad)
	-- A union of non-table values keeps the earlier open answer: arithmetic on `integer|string`
	-- is not the table-without-a-metamethod mistake this reports.
	if badKind == KIND.union or badKind == KIND.alias then
		if not run.tableLike(store, bad, 0) then
			setResult(ctx, instruction, store:anyType())
			return
		end
	end
	-- A table operand needs the metamethod the operator calls (`__add`, `__lt`, `__concat`).
	-- The checks above found none on either side, so a plain shape, class, array or map cannot
	-- answer the operator merely because it is a table.
	diag.emit(ctx, CODE.operator, node, 0, ir.a[instruction], bad)
	setResult(ctx, instruction, store:errorType())
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
--- Whether a comparison operand is one of the platform constants (`jit.os`, `ffi.arch`).
--- A string compared with one is a target gate, not a value from the declared union.
---@param tree lye.Tree
---@param idx integer
---@return boolean
--- Whether a type mentions a spelling a platform fold chose for this target.
---@param store lye.types.Store
---@param id integer
---@param folded table<string, boolean>
---@return boolean
local function mentionsFolded(store, id, folded)
	local kind = store:kindOf(id)
	if kind == KIND.stringLiteral then
		return folded[store:textOf(id) or ""] == true
	end
	if kind == KIND.union then
		for index = 1, store:vecCount(1, id) do
			if mentionsFolded(store, store:vecAt(1, id, index), folded) then return true end
		end
	end
	return false
end

---@param tree lye.Tree
---@param idx integer
---@return boolean
local function platformSelector(tree, idx)
	if idx == 0 or tree:kind(idx) ~= ast.KIND.index then return false end
	local field = tree:field(idx)
	if field ~= "os" and field ~= "arch" then return false end
	local base = tree:target(idx)
	if not base or tree:kind(base) ~= ast.KIND.prefix or tree:group(base) then return false end
	local callee = tree:callee(base)
	return callee == "jit" or callee == "ffi"
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferCompare(ctx, instruction)
	local ir = ctx.ir
	local store = ctx.store
	local op = nameOf(ctx, ir.a[instruction])
	local left = ctx.cur[ir.b[instruction]]
	local right = ctx.cur[ir.c[instruction]]
	local node = ir.node[instruction]
	if store:kindOf(left) == KIND.error or store:kindOf(right) == KIND.error then
		setResult(ctx, instruction, store:errorType())
		return
	end
	if store:kindOf(left) == KIND.any or store:kindOf(right) == KIND.any then
		-- Equality is how a value nothing is known about is narrowed, not an operation on it.
		if op ~= "==" and op ~= "~=" and op ~= "!=" then
			calls.noteAnyUse(ctx, store:kindOf(left) == KIND.any and left or right, node)
		end
		setResult(ctx, instruction, types.BOOLEAN)
		return
	end
	--- The spellings a platform guard is written with. A file that already folded a platform
	--- arm compares these; they name targets, not values of the checked union.
	local PLATFORM_SPELLING = {
		windows = true, linux = true, macos = true, osx = true, darwin = true, freebsd = true,
		win32 = true, unix = true, posix = true, bsd = true, other = true,
	}


	if op == "==" or op == "~=" then
		local literal, other = 0, 0
		if isLiteralId(store, left) then literal, other = left, right
		elseif isLiteralId(store, right) then literal, other = right, left end
		local skipLiteral = ctx.isTypeCall[ir.b[instruction]] ~= 0
			or ctx.isTypeCall[ir.c[instruction]] ~= 0
		if literal ~= 0 and other ~= 0 and not skipLiteral then
			local otherKind = store:kindOf(other)
			local otherIsLiteral = otherKind == KIND.booleanLiteral
				or otherKind == KIND.stringLiteral or otherKind == KIND.numberLiteral
				or otherKind == KIND["nil"]
			-- An alias a module wrote but this check never bound has no body to hold the literal
			-- set; its values are unknown here, so a literal comparison says nothing.
			local unresolvedAlias = otherKind == KIND.alias and store:aliasBody(other) == nil
			local spellingGated = ctx.tree ~= nil and ctx.tree.platformPlan ~= nil
				and PLATFORM_SPELLING[(store:textOf(literal) or ""):lower()] == true
			if otherIsLiteral then
				-- Two literals that differ can never be equal: report the one that is not the
				-- value in hand. A platform gate never reaches here with two stock spellings.
				-- Only a named value is a gate the writer asserted; a call's result (a function
				-- that always returns `"number"`, say) is a computed value, not a platform name.
				local literalSlot = literal == left and ir.b[instruction] or ir.c[instruction]
				local named = ctx.nameField[literalSlot] ~= 0 or ctx.nameSlot[literalSlot] ~= 0
				local folded = ctx.tree ~= nil and ctx.tree.platformPlan ~= nil
					and ctx.tree.platformPlan.foldedLiterals or nil
				local gated = folded ~= nil
					and (folded[store:textOf(literal) or ""] or folded[store:textOf(other) or ""]
						or mentionsFolded(store, other, folded))
				if not gated and ctx.tree ~= nil and node ~= 0 then
					gated = platformSelector(ctx.tree, ctx.tree:left(node))
						or platformSelector(ctx.tree, ctx.tree:right(node))
				end
				if not gated and spellingGated then gated = true end
				if named and not gated
					and store:kindOf(literal) == KIND.stringLiteral
					and store:kindOf(other) == KIND.stringLiteral
					and not store:equal(literal, other) then
					diag.emit(ctx, CODE.type, node, 3, literal)
				end
			elseif otherKind ~= KIND.any and otherKind ~= KIND.unknown
				and not unresolvedAlias and store:kindOf(literal) ~= KIND["nil"]
				and not spellingGated then
				if not store:isAssignable(literal, comparisonType(store, other, 0)) then
					diag.emit(ctx, CODE.type, node, 3, literal)
				end
			end
		end
		local leftSlot, rightSlot = ir.b[instruction], ir.c[instruction]
		if ctx.isTypeCall[leftSlot] ~= 0 then
			local nameType = ctx.cur[rightSlot]
			if store:kindOf(nameType) == KIND.stringLiteral
				and not TYPE_NAMES[store:textOf(nameType) or ""] then
				diag.emit(ctx, CODE.type, node, 2, nameType)
			end
		elseif ctx.isTypeCall[rightSlot] ~= 0 then
			local nameType = ctx.cur[leftSlot]
			if store:kindOf(nameType) == KIND.stringLiteral
				and not TYPE_NAMES[store:textOf(nameType) or ""] then
				diag.emit(ctx, CODE.type, node, 2, nameType)
			end
		end
		setResult(ctx, instruction, types.BOOLEAN)
		return
	end
	if store:kindOf(left) == KIND.unknown or store:kindOf(right) == KIND.unknown then
		diag.emit(ctx, CODE.unknown, node, 2, ir.a[instruction])
		setResult(ctx, instruction, store:errorType())
		return
	end
	if ctx.store:containsNil(left) then left = store:nonNil(left) or left end
	if ctx.store:containsNil(right) then right = store:nonNil(right) or right end
	if (isNumericId(store, left) and isNumericId(store, right))
		or (isTextId(store, left) and isTextId(store, right)) then
		setResult(ctx, instruction, types.BOOLEAN)
		return
	end
	--- Pointers and cdata compare by address in LuaJIT: every ordering operator is defined.
	if run.compareCData(store, left) and run.compareCData(store, right) then
		setResult(ctx, instruction, types.BOOLEAN)
		return
	end
	local meta = metamethodOf(ctx, left, "__lt")
	if meta == 0 then meta = metamethodOf(ctx, left, "__le") end
	if meta ~= 0 then
		setResult(ctx, instruction, types.BOOLEAN)
		return
	end
	if declaredOperator(ctx, instruction, left, right) ~= 0 then
		setResult(ctx, instruction, types.BOOLEAN)
		return
	end
	diag.emit(ctx, CODE.operator, node, 3, ir.a[instruction], left, right)
	setResult(ctx, instruction, store:errorType())
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferUnary(ctx, instruction)
	local ir = ctx.ir
	local store = ctx.store
	local op = nameOf(ctx, ir.a[instruction])
	local operand = ctx.cur[ir.b[instruction]]
	local node = ir.node[instruction]
	if store:kindOf(operand) == KIND.error then
		setResult(ctx, instruction, operand)
		return
	end
	if op == "not" or op == "!" then
		setResult(ctx, instruction, types.BOOLEAN)
		return
	end
	local operandExactNil = store:kindOf(operand) == KIND["nil"]
	if ctx.store:containsNil(operand) and not operandExactNil then
		local tree = ctx.tree
		local operandNode = tree ~= nil and tree:operand(node) or node
		diag.emit(ctx, CODE["nil-read"], operandNode, 0, diag.nodeText(ctx, operandNode))
		operand = store:nonNil(operand) or store:anyType()
	end
	if operandExactNil and (op == "#" or op == "-" or op == "~") then
		diag.emit(ctx, CODE.operator, node, op == "#" and 5 or 4, ir.a[instruction], operand)
		setResult(ctx, instruction, store:errorType())
		return
	end
	if store:kindOf(operand) == KIND.unknown then
		diag.emit(ctx, CODE.unknown, node, 2, ir.a[instruction])
		setResult(ctx, instruction, store:errorType())
		return
	end
	if store:kindOf(operand) == KIND.any then
		calls.noteAnyUse(ctx, operand, node)
		setResult(ctx, instruction, anyLike(store, operand))
		return
	end
	if op == "-" or op == "~" then
		if isNumericId(store, operand) then
			if op == "-" and store:kindOf(operand) == KIND.numberLiteral then
				local value = store:valueOf(operand)
				local text = store:textOf(operand) or tostring(value)
				setResult(ctx, instruction, store:numberLiteral(-value, "-" .. text))
				return
			end
			setResult(ctx, instruction, types.NUMBER)
			return
		end
		local declared = operators.resolve(ctx.ws, store, operand, assert(operators.UNARY[op]), 0)
		if declared ~= 0 then setResult(ctx, instruction, declared); return end
		local meta = metamethodOf(ctx, operand, "__unm")
		if meta ~= 0 then setResult(ctx, instruction, store:returnsOf(meta)); return end
		diag.emit(ctx, CODE.operator, node, 4, ir.a[instruction], operand)
		setResult(ctx, instruction, store:errorType())
		return
	end
	if op == "#" then
		local kind = store:kindOf(operand)
		if kind == KIND.generic or kind == KIND.alias or kind == KIND.intersection
			or kind == KIND.infer or kind == KIND.extern then
			setResult(ctx, instruction, types.NUMBER)
			return
		end
		if kind == KIND.union then
			for index = 1, store:vecCount(1, operand) do
				local memberKind = store:kindOf(store:vecAt(1, operand, index))
				if memberKind ~= KIND.array and memberKind ~= KIND.table
					and memberKind ~= KIND.object and memberKind ~= KIND.class
					and memberKind ~= KIND.string and memberKind ~= KIND.stringLiteral
					and memberKind ~= KIND.generic and memberKind ~= KIND.alias
					and memberKind ~= KIND.extern and memberKind ~= KIND.infer then
					diag.emit(ctx, CODE.operator, node, 5, ir.a[instruction], operand)
					setResult(ctx, instruction, store:errorType())
					return
				end
			end
			setResult(ctx, instruction, types.NUMBER)
			return
		end
		if kind == KIND.array then
			setResult(ctx, instruction, types.NUMBER)
			return
		end
		if kind == KIND.string or kind == KIND.stringLiteral or kind == KIND.table
			or kind == KIND.object or kind == KIND.class then
			if kind == KIND.class or kind == KIND.object then
				local declared = operators.resolve(ctx.ws, store, operand, "len", 0)
				if declared ~= 0 then setResult(ctx, instruction, declared); return end
				local meta = metamethodOf(ctx, operand, "__len")
				if meta ~= 0 then setResult(ctx, instruction, store:returnsOf(meta)); return end
			end
			setResult(ctx, instruction, types.NUMBER)
			return
		end
		local meta = fieldOfType(ctx, operand, "__len")
		if meta ~= 0 then setResult(ctx, instruction, store:returnsOf(meta)); return end
		diag.emit(ctx, CODE.operator, node, 5, ir.a[instruction], operand)
		setResult(ctx, instruction, store:errorType())
		return
	end
	setResult(ctx, instruction, store:anyType())
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferForInit(ctx, instruction)
	local ir, store = ctx.ir, ctx.store
	local control = ir.dst[instruction]
	if control ~= 0 then
		local fromSlot, limitSlot, stepSlot = ir.a[instruction], ir.b[instruction], ir.c[instruction]
		local fromValue, limitValue, stepValue = run.numberValue(ctx, fromSlot),
			run.numberValue(ctx, limitSlot), run.numberValue(ctx, stepSlot)
		local baseKey, baseRoot, baseUp, fromField = 0, 0, 0, false
		if stepValue ~= nil and stepValue > 0 and (fromValue == nil or fromValue >= 1) then
			baseKey, baseRoot, baseUp, fromField = run.lengthBase(ctx, limitSlot)
		elseif limitValue == 1 and stepValue ~= nil and stepValue < 0 then
			baseKey, baseRoot, baseUp, fromField = run.lengthBase(ctx, fromSlot)
		end
		local literalUpper = nil
		if baseKey == 0 and stepValue ~= nil then
			if stepValue > 0 and (fromValue == nil or fromValue >= 1)
				and limitValue ~= nil and limitValue == math.floor(limitValue) and limitValue > 0 then
				literalUpper = limitValue
			elseif stepValue < 0 and (limitValue == nil or limitValue >= 1)
				and fromValue ~= nil and fromValue == math.floor(fromValue) and fromValue > 0 then
				literalUpper = fromValue
			end
		end
		if baseKey ~= 0 or literalUpper ~= nil then
			ctx.indexBounds = ctx.indexBounds or {}
			ctx.indexBounds[control] = {
				decl = ir.slots[control].decl,
				pathKey = baseKey,
				baseRoot = baseRoot,
				baseUp = baseUp,
				fromField = fromField,
				literalUpper = literalUpper,
			}
		end
	end
	setResult(ctx, instruction, store:numberType())
end

-- Sort keys for `castDeclarations`, set before each sort so the comparators are not closures.
---@type table<integer, integer>
local castSortStart = {}
---@type table<integer, integer>
local castSortStop = {}

---@param left integer
---@param right integer
---@return boolean
local function castStartOrder(left, right)
	local leftStart = castSortStart[left] --[[@as integer]]
	local rightStart = castSortStart[right] --[[@as integer]]
	if leftStart ~= rightStart then return leftStart < rightStart end
	return left < right
end

---@param left integer
---@param right integer
---@return boolean
local function castScopeOrder(left, right)
	local leftStart = castSortStart[left] --[[@as integer]]
	local rightStart = castSortStart[right] --[[@as integer]]
	if leftStart ~= rightStart then return leftStart < rightStart end
	return (castSortStop[left] --[[@as integer]]) > (castSortStop[right] --[[@as integer]])
end

--- The declaration each named cast's annotation names, written to `cast.declaration`. Casts bind
--- to a declaration, not to a name: a local declared later in the same block shadows an upvalue,
--- and only one of them is in scope at the annotation. A declaration in a sibling branch owns a
--- different scope and cannot answer. One pass over the declarations serves every cast, and only
--- a declaration whose name a cast names is placed in its scope.
---@param ctx lye.check.Context
---@param list lye.check.Cast[]
---@return nil
local function castDeclarations(ctx, list)
	local tree = ctx.tree
	---@type table<integer, lye.check.Cast[]>
	local byName = {}
	for index = 1, #list do
		local cast = list[index]
		if cast.name then
			cast.declaration = 0
			local nameId = tree and tree.stringIds[cast.name]
			if nameId ~= nil then
				local held = byName[nameId]
				if held == nil then held = {}; byName[nameId] = held end
				held[#held + 1] = cast
			end
		end
	end
	if tree == nil or next(byName) == nil then return end
	-- The declarations a cast names, each with its innermost scope. Scopes nest, so one sweep in
	-- start order with a stack of the open scopes answers every declaration.
	local matched, starts = {}, {}
	for id = 1, tree:declarationCount() do
		local row = tree.declarations[id]
		if byName[row.name] ~= nil then
			matched[#matched + 1] = id
			starts[id] = row.start
		end
	end
	local byStart = {}
	for index = 1, #matched do byStart[index] = matched[index] end
	castSortStart = starts
	table.sort(byStart, castStartOrder)
	local scopes, scopeStart, scopeStop = {}, {}, {}
	for scope = 1, tree:scopeCount() do
		scopes[scope] = scope
		scopeStart[scope], scopeStop[scope] = tree:scopeStartAt(scope), tree:scopeStopAt(scope)
	end
	castSortStart, castSortStop = scopeStart, scopeStop
	table.sort(scopes, castScopeOrder)
	castSortStart, castSortStop = {}, {}
	---@type table<integer, integer>
	local ownStart = {}
	---@type table<integer, integer>
	local ownStop = {}
	local stack, top, nextScope = {}, 0, 1
	for index = 1, #byStart do
		local id = byStart[index]
		local declStart = starts[id]
		while nextScope <= #scopes and scopeStart[scopes[nextScope]] <= declStart do
			local scope = scopes[nextScope]
			while top > 0 and scopeStop[stack[top]] < scopeStart[scope] do top = top - 1 end
			top = top + 1
			stack[top] = scope
			nextScope = nextScope + 1
		end
		while top > 0 and scopeStop[stack[top]] < declStart do top = top - 1 end
		if top > 0 then
			ownStart[id], ownStop[id] = scopeStart[stack[top]], scopeStop[stack[top]]
		else
			ownStart[id], ownStop[id] = 0, math.huge
		end
	end
	---@type table<lye.check.Cast, integer>
	local bestStart = {}
	for index = 1, #matched do
		local id = matched[index]
		local declStart = starts[id]
		local held = byName[tree.declarations[id].name] --[[@as lye.check.Cast[] ]]
		for castIndex = 1, #held do
			local cast = held[castIndex]
			local offset = cast.offset or 0
			if declStart <= offset and declStart > (bestStart[cast] or -1)
				and (ownStart[id] == 0 or (ownStart[id] <= offset and offset <= ownStop[id])) then
				cast.declaration, bestStart[cast] = id, declStart
			end
		end
	end
end

---@param ctx lye.check.Context
---@return lye.check.Cast[]
local function castsFor(ctx)
	local file = ctx.ws.files[ctx.file]
	local skeleton = file and file.skeleton
	if not skeleton then return {} end
	if (not skeleton.casts or #skeleton.casts == 0)
		and (not skeleton.inlineCasts or #skeleton.inlineCasts == 0) then
		return {}
	end
	local version = skeleton.hash or skeleton.textLength or 0
	if ctx.castSkeleton == skeleton and ctx.castVersion == version
		and ctx.castRevision == (skeleton.revision or 0) and ctx.castList ~= nil then
		return ctx.castList
	end
	local list = sig.castsOf(ctx.ws, ctx.file) --[[@as lye.check.Cast[] ]]
	castDeclarations(ctx, list)
	ctx.castSkeleton, ctx.castVersion, ctx.castRevision, ctx.castList = skeleton, version,
		skeleton.revision or 0, list
	return list
end

---@param ctx lye.check.Context
---@param skeleton lye.skeleton.Skeleton
---@return table<integer, string>
local function annotationByStart(ctx, skeleton)
	local revision = skeleton.revision or 0
	if ctx.annotationSkeleton == skeleton and ctx.annotationRevision == revision and ctx.annotationStarts ~= nil then
		return ctx.annotationStarts
	end
	local cached = {}
	for index = 1, columns.fileLocalCount(skeleton) do
		local annotation = columns.fileLocalAnnotation(skeleton, index)
		if annotation and annotation ~= "" then
			cached[columns.fileLocalStart(skeleton, index)] = annotation
		end
	end
	ctx.annotationSkeleton, ctx.annotationRevision, ctx.annotationStarts = skeleton, revision, cached
	return cached
end

--- The `---@type`/`---@param` text attached to this exact declaration, if any. The key is the
--- declaration's own start; a by-name fallback would hand a same-named local in another scope this
--- declaration's annotation, and the declared-type diagnostic would then name the wrong binding.
---@param ctx lye.check.Context
---@param declaration integer
---@return string?
localAnnotationAt = function(ctx, declaration)
	if declaration == 0 or not ctx.tree then return nil end
	local file = ctx.ws.files[ctx.file]
	if not file or not file.skeleton then return nil end
	local row = ctx.tree.declarations[declaration]
	if not row then return nil end
	return annotationByStart(ctx, file.skeleton)[row.start]
end

---@param ctx lye.check.Context
---@param file lye.sig.File
---@return table<integer, integer>
local function indexByStart(ctx, file)
	local skeleton = file.skeleton
	-- The skeleton table is patched in place by an incremental edit, so its identity alone does
	-- not say the starts still match: `revision` moves on every build and every patch.
	local revision = skeleton.revision or 0
	if ctx.functionSkeleton == skeleton and ctx.functionRevision == revision and ctx.functionStarts ~= nil then
		return ctx.functionStarts
	end
	local cached = {}
	local functions = skeleton.functions
	for index = 1, #functions do cached[functions[index].start] = index end
	ctx.functionSkeleton, ctx.functionRevision, ctx.functionStarts = skeleton, revision, cached
	return cached
end

--- The type a parameter declaration holds: the signature of the function that declares it. A
--- separately checked body cannot find a captured parameter among the skeleton's module-local
--- columns, which list the module-level locals only, so it resolves the declaration through its
--- owning function instead.
---@param ctx lye.check.Context
---@param declaration integer
---@return integer
parameterDeclType = function(ctx, declaration)
	local tree = ctx.tree
	if not tree or declaration == 0 then return 0 end
	local row = tree.declarations[declaration]
	local fnNode = row and row.functionNode or 0
	if fnNode == 0 then return 0 end
	local file = ctx.ws.files[ctx.file]
	if not file then return 0 end
	local fnIndex = indexByStart(ctx, file)[tree:start(fnNode)] or 0
	if fnIndex == 0 then return 0 end
	local count = tree:parameterCount(fnNode)
	local signature = sig.signatureOf(ctx.ws, ctx.file, fnIndex)
	local params = signature ~= 0 and ctx.store:vecCount(1, signature) or 0
	for index = 1, count do
		if tree:parameterIdAt(fnNode, index) == declaration then
			if index <= params then return ctx.store:vecAt(1, signature, index) end
			return 0
		end
	end
	return 0
end

--- Map an `OP_CLOSURE` instruction to its skeleton function index. `closureStart` is the
--- function node's start byte; the fallback recomputes it from `c` for older bodies.
---@param ctx lye.check.Context
---@param instruction integer
---@return integer
local function skeletonIndexOf(ctx, instruction)
	local ir = ctx.ir
	local start = ir.closureStart and ir.closureStart[instruction] or 0
	if start == 0 then
		local node = ir.c[instruction]
		if node == 0 or not ctx.tree then return 0 end
		start = ctx.tree:start(node)
	end
	local file = ctx.ws.files[ctx.file]
	return indexByStart(ctx, file)[start] or 0
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferClosure(ctx, instruction)
	local ir = ctx.ir
	local childFn = skeletonIndexOf(ctx, instruction)
	local id = childFn ~= 0 and sig.signatureOf(ctx.ws, ctx.file, childFn) or ctx.store:anyType()
	local dst = ir.dst[instruction]
	-- A closure written where a callable is declared takes the declared type: its generic
	-- names, constraints and operation results are the contract the call reads.
	if dst ~= 0 then
		local declared = ctx.declared[dst]
		if declared ~= 0 and ctx.store:kindOf(declared) == KIND.fn then id = declared end
	end
	setResult(ctx, instruction, id)
	if dst ~= 0 then
		ctx.nameSlot[dst] = ir.slots[dst].name
		ctx.initialized[dst] = 1
		ctx.implicit[dst] = 0
		ctx.fnSlot[dst] = childFn
	end
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferReturn(ctx, instruction)
	local ir = ctx.ir
	local store = ctx.store
	local node = ir.node[instruction]
	if node ~= 0 and node == ir.fnNode then ctx.implicitReturn = true end
	local start, length = calls.listOf(ctx, ir.a[instruction])
	if node == 0 or (length == 0 and instruction == ir.instrCount and node == ir.fnNode) then
		if node ~= 0 and ctx.hasReturn and ctx.retMax > 0 then
			local held = ctx.retTypes[1]
			ctx.retTypes[1] = held == nil and store:nilType() or store:union2(held, store:nilType())
			if ctx.retMax == 0 then ctx.retMax = 1 end
		end
		return
	end
	local values = ctx.scratchTypes
	local retSlots = ctx.retSlots
	local count = 0
	-- The last expression of a return list may be a call: Lua forwards every result the callee
	-- gives, so the list's length is the expressions before it plus the callee's own return
	-- count from its signature. A variadic or unresolved callee can give any number, and then
	-- the arity check has nothing to fail.
	local lastMultiOffset, lastMultiSlot
	for offset = 0, length - 1 do
		local entry = ir.operands[start + offset]
		local explicit = ctx.scratchExplicit
		if entry == ops.ENTRY_VARARG then
			count = count + 1
			values[count] = ctx.varargType
			retSlots[count] = 0
			explicit[count] = 0
			ctx.retVariadic = true
		elseif entry >= ops.ENTRY_MULTI then
			local slot = entry - ops.ENTRY_MULTI
			lastMultiOffset, lastMultiSlot = offset, slot
			-- The call instruction may have asked for fewer results than the callee returns
			-- (`return f()` reads them all, `local a = f()` one). Only the requested slots were
			-- written; the rest are in the call's result vector, and forwarding them from the
			-- slots would read an unrelated local's stale type.
			local requested = ctx.multiCount[slot]
			local vector = assert(ctx.callVector)[slot]
			local many = requested
			if vector ~= nil and #vector > many then many = #vector end
			if many == 0 then many = 1 end
			for index = 0, many - 1 do
				count = count + 1
				-- A forwarded result past the requested slots lives only in the call's
				-- vector: no IR register was allocated for it. Recording a slot there
				-- reads one past the column capacity when the result is checked.
				retSlots[count] = (vector == nil or index < requested) and (slot + index) or 0
				if vector ~= nil and index >= requested and index < #vector then
					values[count] = vector[index + 1]
					explicit[count] = 0
				else
					values[count] = ctx.cur[slot + index]
					explicit[count] = ctx.explicitUnknown[slot + index]
				end
			end
			ctx.retVariadic = true
		else
			count = count + 1
			retSlots[count] = entry
			values[count] = ctx.cur[entry]
			explicit[count] = ctx.explicitUnknown[entry]
		end
	end
	if ir.c[instruction] ~= 0 then ctx.retVariadic = true end
	-- A function literal returned where the declaration names a callable takes that callable's
	-- parameters and returns. The body can then answer a union of message classes without the
	-- literal's widened discriminant being the function value checked at the return.
	local signature = ctx.signature
	if signature ~= 0 then
		local declaredCount = store:vecCount(2, signature)
		local returnNode = ir.node[instruction]
		local tree = ctx.tree
		for index = 1, math.min(count, declaredCount) do
			local slot = retSlots[index]
			local wanted = store:vecAt(2, signature, index)
			local closure = slot ~= 0 and ctx.closureLiteral[slot] or 0
			if closure ~= 0 then
				local contextual = calls.contextualInline(ctx, closure, wanted)
				if contextual ~= 0 then values[index] = contextual end
			elseif slot ~= 0 and wanted ~= 0 and tree ~= nil and returnNode ~= 0
				and tree:kind(returnNode) == ast.KIND.returnStmt and index <= tree:childCount(returnNode) then
				local valueNode = tree:childAt(returnNode, index)
				if tree:kind(valueNode) == ast.KIND.table then
					local contextualTable = calls.contextualizeTable(ctx, slot, valueNode, wanted)
					if contextualTable ~= 0 then values[index] = contextualTable end
				end
			end
		end
	end
	local arityCount = count
	local arityUnknown = false
	if lastMultiOffset ~= nil and lastMultiOffset == length - 1 then
		local callInstruction = instruction - 1
		if callInstruction >= 1 and ir.op[callInstruction] == ops.OP_CALL
			and ir.dst[callInstruction] == lastMultiSlot then
			local callee = ctx.callCallee[callInstruction]
			local calleeSig = callee ~= 0 and store:callSignatureOf(callee) or 0
			if calleeSig == 0 or store:hasFlag(calleeSig, FLAG.SPREAD) then
				arityUnknown = true
			else
				local calleeReturns = store:vecCount(2, calleeSig)
				local vector = assert(ctx.callVector)[lastMultiSlot]
				if vector ~= nil and #vector > calleeReturns then calleeReturns = #vector end
				arityCount = lastMultiOffset + calleeReturns
			end
		else
			arityUnknown = true
		end
	end
	for offset = 0, length - 1 do
		local entry = ir.operands[start + offset]
		if entry >= ops.ENTRY_MULTI then
			local slot = entry - ops.ENTRY_MULTI
			local many = ctx.multiCount[slot]
			if many <= 0 then many = 1 end
			for index = 0, many - 1 do
				if ctx.localObject[slot + index] ~= 0 then markEscaped(ctx, slot + index) end
			end
		elseif entry ~= ops.ENTRY_VARARG and ctx.localObject[entry] ~= 0 then
			markEscaped(ctx, entry)
		end
	end
	ctx.hasReturn = true
	for index = 1, count do
		local one = values[index]
		if one == 0 then one = store:anyType() end
		local held = ctx.retTypes[index]
		if held == nil then
			ctx.retTypes[index] = one
		else
			ctx.retTypes[index] = store:union2(held, one)
		end
	end
	if count > ctx.retMax then ctx.retMax = count end
	local record = ctx.fn ~= 0 and (ctx.ws.files[ctx.file]).skeleton.functions[ctx.fn] or nil
	local annotationReturns = record ~= nil and columns.annotationReturnCount(record) or 0
	-- The context's promise stands in for a written `---@return`.
	local isGiven = ctx.signatureGiven == 1 and annotationReturns == 0 and ctx.signature ~= 0
	if annotationReturns > 0 or isGiven then
		local declaredSig = ctx.signature
		local declaredCount = store:vecCount(2, declaredSig)
		local declaredFirst = declaredCount > 0 and store:vecAt(2, declaredSig, 1) or store:nilType()
		local required = 0
		-- `---@return T...` gives any number of values, including none, so a definition with
		-- no `return` does not miss it.
		if not store:hasFlag(declaredSig, FLAG.SPREAD) then
			for index = 1, declaredCount do
				if isRequiredType(store, store:vecAt(2, declaredSig, index)) then required = index end
			end
		end
		-- A lone `return nil` is an early exit, not a partial tuple: the trailing declared
		-- positions belong to the successful path. The first position is still checked below
		-- against the declared first return, so `---@return number` still reports nil there.
		local earlyNil = count == 1 and arityCount == 1 and not arityUnknown
			and store:kindOf(values[1]) == KIND["nil"]
		if arityUnknown then
			-- The forwarded call can supply any number of results.
		elseif arityCount == 0 and required > 0 then
			-- `---@return never` with no return statement is how a raising stub is written. An
			-- unresolved annotation has already reported the unknown type; its `error` row is not
			-- a second cause.
			local firstKind = store:kindOf(declaredFirst)
			if firstKind ~= KIND.never and firstKind ~= KIND.error and firstKind ~= KIND.unknown then
				diag.emit(ctx, CODE["missing-return"], ir.node[instruction], 3, declaredFirst, 0)
			end
		elseif arityCount > 0 and arityCount < required and not earlyNil then
			local parts = {}
			for index = 1, declaredCount do
				parts[index] = store:display(store:vecAt(2, declaredSig, index))
			end
			local label = diag.pushString(ctx, table.concat(parts, ", "))
			diag.emit(ctx, CODE["missing-return"], ir.node[instruction], 8, label, arityCount)
		end
		for index = 1, math.min(count, declaredCount) do
			local wanted = store:vecAt(2, declaredSig, index)
			local assigned = values[index]
			-- A trailing position no `return` supplied is nil; an optional declaration accepts
			-- it, a required one does not.
			if assigned == 0 then assigned = store:nilType() end
			-- A generic variable in a body is not evidence against an annotation: it stands for
			-- whatever the caller binds, and the declaration is checked at the call instead.
			local settledUnknown = ctx.scratchExplicit[index] ~= 0
				and store:kindOf(assigned) == KIND.unknown
				and store:kindOf(wanted) ~= KIND.unknown
				and not store:hasFlag(assigned, FLAG.TRUTHY) and not store:hasFlag(assigned, FLAG.NONNIL)
			local assignedKind = store:kindOf(assigned)
			local wantedKind = store:kindOf(wanted)
			-- A class return is checked field by field: an object literal can be structurally
			-- close but carry a field the class declares otherwise. A field the table's code
			-- writes only on some path is optional in the shape; the class's promise is about
			-- the value the field holds where it is there.
			local promised = assigned
			if wantedKind == KIND.class and assignedKind == KIND.object
				and store:hasFlag(assigned, FLAG.INFERRED) then
				local fields, changed = {}, false
				for fieldIndex = 1, store:fieldCount(assigned) do
					local fieldName = store:fieldNameAt(assigned, fieldIndex)
					local fieldType = store:fieldTypeAt(assigned, fieldIndex)
					local present = store:nonNil(fieldType) or fieldType
					if present ~= fieldType then changed = true end
					fields[fieldName] = present
				end
				if changed then
					promised = store:object(fields, store:indexOf(assigned), FLAG.INFERRED)
				end
			end
			local classShapeBad = wantedKind == KIND.class and assignedKind == KIND.object
				and not shapeFieldsFit(ctx, wanted, promised, 0)
			-- A constructor returned where a class is declared is reported at the literal, so a
			-- missing or mistyped field is what the writer sees.
			local literal = literalShapeAt(ctx, retSlots[index] or 0)
			local valueNode = ir.node[instruction]
			local reason = nil
			if literal ~= 0 then
				local tree = ctx.tree
				if tree ~= nil and valueNode ~= 0 and tree:kind(valueNode) == ast.KIND.returnStmt
					and index <= tree:childCount(valueNode) then
					valueNode = tree:childAt(valueNode, index)
				end
				if isConstructor(ctx, valueNode)
					and (store:hasExcess(literal, wanted) or not store:isAssignable(literal, wanted)) then
					reason = store:explainAssignability(literal, wanted, true)
				end
				calls.checkFiniteRecordLiteral(ctx, wanted, literal, valueNode)
			end
			-- A generic return is a promise about the caller's binding, not a value the body has
			-- to reproduce: the declaration is checked at the call. `return nil` for `---@return U`
			-- is not evidence that the annotation is wrong.
			local bad = assignedKind ~= KIND.generic and wantedKind ~= KIND.generic
				and (settledUnknown or classShapeBad or not store:isAssignable(promised, wanted))
				and not calls.tupleFits(ctx, retSlots[index] or 0, wanted)
				and not (ctx.store:containsNil(assigned) and ctx.store:containsNil(wanted))
			-- A callback may hand back more than its caller reads.
			local excess = not isGiven and reason ~= nil and reason.kind == types.REASON.excess
			if bad or excess then
				-- A function field is an annotated result, not a numbered return of a local function.
				local member = ctx.signatureGiven == 1 or (record ~= nil and (record.className ~= nil
					or (record.name ~= nil and record.name:find("[.:]") ~= nil)))
				local label = diag.pushString(ctx, member and "return value" or ("return value " .. index))
				if reason ~= nil then
					diag.emitReason(ctx, CODE.type, valueNode, 1, reason, label, wanted, assigned)
				else
					diag.emit(ctx, CODE.type, ir.node[instruction], 1, label, wanted, assigned)
				end
			end
		end
	end
end

local transferGlobal, transferSetGlobal = transferGlobals.build(setResult, nameOf)

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferGetField(ctx, instruction)
	local ir = ctx.ir
	local store = ctx.store
	local baseSlot = ir.a[instruction]
	local base = ctx.cur[baseSlot]
	if base == 0 then base = store:anyType() end
	local node = ir.node[instruction]
	local baseNode = diag.valueNode(ctx, baseSlot, node)
	local safe = inSafeChain(ctx, node)
	base = constraintBase(store, base)
	if store:kindOf(base) == KIND.error then
		setResult(ctx, instruction, base)
		return
	end
	if stringFieldOnNumericIndex(ctx, base, nameOf(ctx, ir.b[instruction]), baseNode) then
		setResult(ctx, instruction, store:errorType())
		return
	end
	local pseudo = ir.c[instruction]
	if pseudo ~= 0 and ctx.cur[pseudo] ~= 0 then
		setResult(ctx, instruction, ctx.cur[pseudo])
		-- The read is still this field path: a `:` call on the temporary walks
		-- the field-ref chain keyed on the path to find the narrowed method field.
		ctx.nameOwner[ir.dst[instruction]] = baseSlot
		ctx.nameField[ir.dst[instruction]] = ir.b[instruction]
		ctx.localOrigin[ir.dst[instruction]] = pseudo
		return
	end
	if ctx.store:containsNil(base) then
		if not safe then
			diag.emit(ctx, CODE["nil-read"], baseNode, store:kindOf(base) == KIND["nil"] and 1 or 0, diag.nodeText(ctx, baseNode))
		end
		base = store:nonNil(base) or store:anyType()
	end
	if store:kindOf(base) == KIND.any then
		calls.noteAnyUse(ctx, base, baseNode)
		setResult(ctx, instruction, anyLike(store, base))
		return
	end
	if store:kindOf(base) == KIND.unknown then
		local origin = ctx.localOrigin[baseSlot]
		local fromParam = origin ~= 0 and ir.slots[origin].flags & ops.SLOT_PARAM ~= 0
		local fromAnnotation = origin ~= 0 and ctx.declared[origin] ~= 0
		-- Only a written `unknown` is a settled source. A function without a return annotation
		-- makes its caller's value unknown by inference, and indexing that inference gap is not
		-- the writer's promise; an annotated parameter stays quiet for the same reason.
		local explicit = ctx.explicitUnknown[baseSlot] ~= 0
			or (origin ~= 0 and ctx.explicitUnknown[origin] ~= 0)
		if explicit and not fromParam and not fromAnnotation then
			diag.emit(ctx, CODE.unknown, baseNode, 0)
		end
		-- A read off an unknown value is the absorbing `error` type: the cause is reported once
		-- where it happened, and uses of the value must not cascade. Hover display maps `error`
		-- to `unknown` (see engine.display), so the answer a writer sees is still `unknown`.
		setResult(ctx, instruction, store:errorType())
		return
	end
	local baseKind = store:kindOf(base)
	if baseKind == KIND.string or baseKind == KIND.stringLiteral then
		local found = stringLibraryField(ctx, nameOf(ctx, ir.b[instruction]))
		if found ~= 0 then
			if safe then found = optionalChainValue(store, found) end
			setResult(ctx, instruction, found)
		else
			diag.emit(ctx, CODE["missing-field"], node, 0, ir.b[instruction], base)
			setResult(ctx, instruction, store:errorType())
		end
		return
	end
	if baseKind == KIND.number or baseKind == KIND.integer or baseKind == KIND.numberLiteral
		or baseKind == KIND.fn then
		diag.emit(ctx, CODE.index, baseNode, 0, base)
		setResult(ctx, instruction, store:errorType())
		return
	end
	if baseKind == KIND.boolean or baseKind == KIND.booleanLiteral then
		diag.emit(ctx, CODE.index, baseNode, 0, base)
		setResult(ctx, instruction, store:errorType())
		return
	end
	local baseIdentity = objectIdentity(ctx, baseSlot)
	local written = recordedFieldValue(ctx, baseIdentity, ir.b[instruction])
	local fieldType
	if store:kindOf(base) == KIND.class then
		-- A class field is its declaration. A definite write in this body only proves the field
		-- is not nil, and a field no declaration names is the value that write stored.
		local declaredField = fieldOfType(ctx, base, nameOf(ctx, ir.b[instruction]))
		if written ~= 0 then
			fieldType = declaredField ~= 0 and (store:nonNil(declaredField) or declaredField)
				or written
		else
			fieldType = fieldRead(ctx, base, ir.b[instruction], node, false, sealedObject(ctx, baseSlot))
		end
	elseif written ~= 0 then
		fieldType = written
	else
		fieldType = fieldRead(ctx, base, ir.b[instruction], node,
			ctx.localObject[baseSlot] == 0, sealedObject(ctx, baseSlot))
	end
	-- A field of an inferred shape is a mutable location: the constructor's single literal is
	-- the family it belongs to when read. A union of literals is the field's tag set and stays.
	if store:kindOf(base) == KIND.object and store:hasFlag(base, FLAG.INFERRED)
		and store:kindOf(fieldType) ~= KIND.union then
		fieldType = store:widenLiterals(fieldType)
	end
	-- A named read through a map or index signature may name a missing key; a field the
	-- class/shape declares, a finite key set, or a write in this body proves it is there.
	if written == 0 and indexOps.fieldReadMayBeMissing(ctx, base, nameOf(ctx, ir.b[instruction]) or "", fieldType) then
		fieldType = store:combine(fieldType, store:nilType())
	end
	if safe then fieldType = optionalChainValue(store, fieldType) end
	if pseudo ~= 0 and ctx.cur[pseudo] == 0 then ctx.cur[pseudo] = fieldType end
	setResult(ctx, instruction, fieldType)
	ctx.nameOwner[ir.dst[instruction]] = baseSlot
	ctx.nameField[ir.dst[instruction]] = ir.b[instruction]
	if pseudo ~= 0 then
		ctx.localOrigin[ir.dst[instruction]] = pseudo
	else
		ctx.localOrigin[ir.dst[instruction]] = ir.dst[instruction]
	end
end

--- The type a table the program built takes when `value` is written at `key`: a list keeps its
--- element family and takes the written value, an empty shape becomes the map its first computed
--- write names, and a shape with named fields becomes the map over those fields and the write.
--- A local table and a captured one evolve the same way, so both branches call this.
---@param ctx lye.check.Context
---@param base integer
---@param key integer
---@param keyKind integer
---@param numericKey boolean
---@param value integer
---@return integer evolved 0 when this rule does not cover the written shape
local function indexedWriteType(ctx, base, key, keyKind, numericKey, value)
	local store = ctx.store
	local written = store:widenLiterals(value)
	local baseKind = store:kindOf(base)
	if baseKind == KIND.union then
		local count = store:vecCount(1, base)
		local arrayMember, hasOther = 0, false
		for index = 1, count do
			local member = store:vecAt(1, base, index)
			local memberKind = store:kindOf(member)
			local empty = (memberKind == KIND.object or memberKind == KIND.table)
				and store:fieldCount(member) == 0 and store:indexOf(member) == nil
			if not empty then
				if memberKind == KIND.array and arrayMember == 0 then
					arrayMember = member
				else
					hasOther = true
				end
			end
		end
		if arrayMember ~= 0 and not hasOther then
			base = arrayMember
			baseKind = KIND.array
		end
	end
	-- A nil value removes the entry rather than joining the elements: an optional value written
	-- at a numeric position can only add its non-nil half to an array.
	if numericKey and written ~= 0 and store:containsNil(written) then
		written = store:nonNil(written) or 0
		if written == 0 then return base end
	end
	if baseKind == KIND.array then
		if not numericKey then return 0 end
		local element = store:aOf(base)
		-- A value the element type already accepts leaves the list's type alone: appending a
		-- compatible record must not turn the list into an array of a union, which a later
		-- branch join would keep as a union of array types.
		if store:isAssignable(written, element) then return base end
		return store:array(store:combine(element, written))
	end
	if baseKind == KIND.table then
		-- A bare `table` has no shape to keep: the first computed write is the map (or the list,
		-- for a numeric key) it holds.
		if numericKey then return store:array(written) end
		return withIndex(ctx, base, keyKind ~= 0 and key or store:anyType(), written)
	end
	if baseKind ~= KIND.object then return 0 end
	if store:fieldCount(base) == 0 then
		if numericKey then return store:array(written) end
		return withIndex(ctx, base, keyKind ~= 0 and key or store:anyType(), written)
	end
	-- A computed write on a table with named fields turns those fields into a map: the key type
	-- is joined over the field names and the written key, the value type over every field value
	-- and the written one.
	local count = store:fieldCount(base)
	local names, values = {}, {}
	for index = 1, count do
		names[index] = store:stringLiteral(store:fieldNameAt(base, index))
		values[index] = store:fieldTypeAt(base, index)
	end
	local fieldValues = store:widenLiterals(store:union(values, #(values)))
	local combined = store:combine(fieldValues, written)
	local keyType
	if numericKey and combined == fieldValues then
		-- A numeric write whose value the fields already promise leaves a map keyed by the field
		-- names themselves: `{ x: number }` + `t[1] = 2` is `table<"x", number>`.
		keyType = store:union(names, #(names))
	elseif numericKey then
		keyType = store:combine(store:stringType(), store:numberType())
	else
		keyType = store:combine(store:stringType(), key ~= 0 and key or store:anyType())
	end
	if keyType == 0 then keyType = store:anyType() end
	return store:object({}, { key = "string", keyType = keyType, type = combined }, FLAG.INFERRED)
end

--- The shape a `for key, value in pairs(source)` copy loop writes into an empty table. An object
--- shape is already structural and can be reused; a class is only a declared target when its
--- declaration is an annotation, never for a synthesized shape.
---@param ctx lye.check.Context
---@param sourceType integer
---@return integer
local function copiedShape(ctx, sourceType)
	local store = ctx.store
	local base = indexOps.unwrapAlias(store, sourceType)
	local kind = store:kindOf(base)
	if kind == KIND.object then
		if store:fieldCount(base) == 0 then return 0 end
		return base
	end
	if kind ~= KIND.class then return 0 end
	local sourceFile, classIndex = sigFields.sourceOf(ctx.ws, base, store)
	if sourceFile == 0 then return 0 end
	local record = ctx.ws.files[sourceFile]
	local class = record ~= nil and record.skeleton ~= nil and record.skeleton.classes[classIndex] or nil
	if class == nil or (class.declaredBy ~= "annotation" and class.annotatedLocal == nil) then return 0 end
	return base
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferSetIndex(ctx, instruction)
	local ir = ctx.ir
	local store = ctx.store
	local base = ctx.cur[ir.a[instruction]]
	if base == 0 then base = store:anyType() end
	base = constraintBase(store, base)
	local node = ir.node[instruction]
	local baseNode = diag.valueNode(ctx, ir.a[instruction], node)
	if store:kindOf(base) == KIND.error then return end
	if store:kindOf(base) == KIND.any then
		calls.noteAnyUse(ctx, base, baseNode)
		return
	end
	if store:kindOf(base) == KIND.unknown then
		diag.emit(ctx, CODE.unknown, baseNode, 0)
		return
	end
	if indexOps.ffiVoidPointer(store, base) then
		diag.emit(ctx, CODE.index, baseNode, 3, base)
		return
	end
	-- The lowering marked this write when it emitted an OP_INVALIDATE list for its path. That
	-- list is consumed right after this instruction; a non-nil value fills the matching index
	-- pseudo-slot, so the same `t[k]` read is known present.
	if ir.instrFlags[instruction] & ops.INSTR_INDEX_WRITE ~= 0 then
		ctx.pendingIndex = 1
		ctx.pendingFieldValue = ctx.cur[ir.c[instruction]] or 0
	end
	local keySlot = ir.b[instruction]
	local key = ctx.cur[keySlot]
	local flow = ctx.pairFlow
	local keyRole = flow ~= nil and flow[keySlot] or 0
	local valueRole = flow ~= nil and flow[ir.c[instruction]] or 0
	local pairSource = 0
	if keyRole > 0 and valueRole > 0 and keyRole % 4 == 1 and valueRole % 4 == 2 then
		local keySource = math.floor(keyRole / 4)
		if keySource == math.floor(valueRole / 4) and keySource ~= 0 then pairSource = keySource end
	end
	if pairSource ~= 0 then
		local root = ctx.localOrigin[ir.a[instruction]]
		if root == 0 then root = ir.a[instruction] end
		local rootType = ctx.cur[root]
		local rootKind = rootType ~= 0 and store:kindOf(rootType) or KIND.object
		local empty = rootType == 0 or rootType == pairSource or rootKind == KIND.table
			or (rootKind == KIND.object and store:fieldCount(rootType) == 0
				and store:indexOf(rootType) == nil)
		local rootSlot = ir.slots[root]
		local rootLocal = rootSlot ~= nil and rootSlot.decl ~= 0
			and rootSlot.flags & ops.SLOT_FIELDREF == 0
		if empty and (ctx.localObject[root] ~= 0 or rootLocal) then
			local copy = copiedShape(ctx, pairSource)
			if copy ~= 0 then
				ctx.cur[root] = copy
				ctx.cur[ir.a[instruction]] = copy
				ctx.localObject[root] = 1
				ctx.localOrigin[root] = root
				ctx.localObject[ir.a[instruction]] = 1
				ctx.localOrigin[ir.a[instruction]] = root
				return
			end
		end
	end
	if ctx.localObject[ir.c[instruction]] ~= 0 then markEscaped(ctx, ir.c[instruction]) end
	indexOps.ffiBounds(ctx, base, key, keySlot, baseNode)
	if stringKeyOnNumericIndex(ctx, base, key, baseNode) then return end
	if key ~= 0 and store:kindOf(key) == KIND.stringLiteral then
		local text = store:textOf(key) or ""
		checkConstFieldWrite(ctx, base, 0, text, node)
		local value = ctx.cur[ir.c[instruction]]
		if value ~= 0 then
			local wanted = store:fieldOf(base, text)
			if not wanted then
				local signature = store:indexOf(base)
				if signature then wanted = signature.type end
			end
			if wanted then
				if not store:isAssignable(value, wanted) then
					diag.emit(ctx, CODE.type, node, 4, diag.pushString(ctx, text), wanted, value)
				end
			else
				-- A restarted body pass can see the base through a fresh GETLOCAL temporary whose
				-- local marker is not set yet, while the origin still names the local table. Use
				-- that origin when it is a real slot; a field reference or other pseudo-slot is not
				-- the table itself and must not be evolved.
				local root = ctx.localOrigin[ir.a[instruction]]
				if root == 0 then root = ir.a[instruction] end
				local rootRecord = root ~= 0 and ir.slots[root] or nil
				local rootLocal = rootRecord ~= nil and rootRecord.decl ~= 0
					and rootRecord.flags & ops.SLOT_FIELDREF == 0
				local baseKind = store:kindOf(base)
				local tableLike = baseKind == KIND.object or baseKind == KIND.array
					or baseKind == KIND.table
				if closedShape(store, base) and hasWrittenType(ctx, ir.a[instruction]) then
					diag.emit(ctx, CODE["missing-field"], node, 0, diag.pushString(ctx, text), base)
					return
				end
				-- A restarted pass can lose the temporary's marker; the root local slot is still
				-- the table's identity when it is a real declaration, never a field-ref pseudo-slot.
				if (ctx.localObject[ir.a[instruction]] == 0 and not rootLocal) or not tableLike then
					if store:kindOf(base) == KIND.class then
						local sourceFile, classIndex = sigFields.sourceOf(ctx.ws, base, ctx.store)
						local classRecord = sourceFile ~= 0
							and (ctx.ws.files[sourceFile] --[[@as lye.sig.File]]).skeleton.classes[classIndex]
						-- A class table declared above a local inside a function accepts the table's
						-- own syntactic writes (`Device.__index = Device`); the module-local case
						-- records the same writes through its file table record.
						local classOpen = classRecord ~= nil
							and classRecord.declaredBy == "annotation"
							and (classRecord.annotatedLocal ~= nil or classRecord.annotatedStart ~= nil)
						if not classOpen then
							diag.emit(ctx, CODE["missing-field"], node, 0, diag.pushString(ctx, text), base)
						end
					end
					return
				end
				local rootType = ctx.cur[root]
				if rootType == 0 then rootType = base end
				-- A declared local's type is its contract: a write does not widen it into a map or
				-- another shape. The write may still be checked by the declaration's index below.
				if ctx.declared[root] == 0 then
					local evolved
					if store:kindOf(rootType) == KIND.array then
						evolved = withIndex(ctx, rootType, store:stringLiteral(text),
							store:combine(store:aOf(rootType), store:widenLiterals(value)))
					else
						evolved = withFieldName(ctx, rootType, text, store:widenLiterals(value),
							ctx.arrayCount[root])
					end
					ctx.cur[root] = evolved
					ctx.cur[ir.a[instruction]] = evolved
				end
			end
		end
		return
	end
	local value = ctx.cur[ir.c[instruction]]
	local baseKind = store:kindOf(base)
	local key = ctx.cur[keySlot]
	local keyKind = key ~= 0 and store:kindOf(key) or 0
	local numericKey = keyKind == KIND.number or keyKind == KIND.integer
		or keyKind == KIND.numberLiteral
	-- Popping a list (`t[#t] = nil`, `t[1] = nil`) leaves its element type alone: nil is the
	-- absence of a value, not another element kind the list holds. A nil write to an empty or
	-- unshaped table likewise adds nothing; it must not turn `{}` into `nil[]`.
	if value ~= 0 and store:kindOf(value) == KIND["nil"] then
		if baseKind == KIND.array or (numericKey and (baseKind == KIND.table
			or baseKind == KIND.object or baseKind == KIND.class)) then return end
	end
	if value ~= 0 and ctx.localObject[ir.a[instruction]] ~= 0 and store:indexOf(base) == nil then
		local root = ctx.localOrigin[ir.a[instruction]]
		if root == 0 then root = ir.a[instruction] end
		-- A declaration keeps its type through writes. Evolving a declared array here to the
		-- union of its old and written elements made a branch or loop merge two array types into
		-- one union, so a later read of an element reported `any`.
		if ctx.declared[root] == 0 then
			local evolved = indexedWriteType(ctx, base, key, keyKind, numericKey, value)
			if evolved ~= 0 then
				ctx.cur[root] = evolved
				ctx.cur[ir.a[instruction]] = evolved
				return
			end
		end
	end
	-- A write through a captured local (`cache[k] = v` in a closure that captures `cache`)
	-- evolves the capture: the base temporary is a copy of the upvalue (GETUPVALUE), so the
	-- write is recorded on `upCur` and this instruction's `upWrite` names the upvalue whose
	-- write union the declaring body reads.
	local up = ctx.localUp[ir.a[instruction]]
	if value ~= 0 and up ~= 0 and ctx.localObject[ir.a[instruction]] == 0
		and store:indexOf(base) == nil then
		local evolved = indexedWriteType(ctx, base, key, keyKind, numericKey, value)
		if evolved ~= 0 then
			ctx.upCur[up] = evolved
			ctx.cur[ir.a[instruction]] = evolved
			ctx.upWrite[instruction] = up
			ctx.typeOf[instruction] = evolved
			return
		end
	end
	local index = store:indexOf(base)
	if index then
		-- An inferred table's index row records the keys its literal writes happened to use; a
		-- later wider key or value widens that inference, it does not contradict a promise.
		local inferredIndex = store:hasFlag(base, FLAG.INFERRED)
		local wantedKey = store:indexKeyTypeOf(base, index)
		if key ~= 0 and wantedKey and not inferredIndex and not isOpenType(store, wantedKey) then
			local keyKind = store:kindOf(key)
			if keyKind ~= KIND.generic and keyKind ~= KIND.extern and keyKind ~= KIND.infer
				and keyKind ~= KIND.any and keyKind ~= KIND.unknown
				and not store:isAssignable(key, wantedKey) then
				diag.emit(ctx, CODE.type, node, 6, 0, wantedKey, key)
			end
		end
		-- A literal written into an element is stored as its base value, the same rule an inferred
		-- list follows; `1` into an `ffi.int` position is the number the C type accepts. A nil
		-- write removes the key (`t[k] = nil`), so it never contradicts the element type.
		local written = value
		if written ~= 0 and not keepsLiteral(store, index.type, 0) then
			written = store:widenLiterals(written)
		end
		-- Widening is a normalization, not a stricter promise: a literal the target union names
		-- (`false` in `Face | false`) fits even though its base type (`boolean`) would not.
		local literalFits = value ~= 0 and store:isAssignable(value, index.type)
		if written ~= 0 and not inferredIndex and not isOpenType(store, index.type)
			and not store:containsNil(value)
			and not literalFits
			and not store:isAssignable(written, index.type)
			and not calls.tupleFits(ctx, ir.c[instruction], index.type) then
			diag.emit(ctx, CODE.type, node, 7, 0, index.type, value)
		end
			if value ~= 0 and index.total and wantedKey and wantedKey ~= 0
				and indexOps.opaqueAliasType(store, wantedKey) and store:containsNil(value)
				and key ~= 0 then
				local keyKind = store:kindOf(key)
				local valueKind = store:kindOf(value)
				if keyKind ~= KIND.any and keyKind ~= KIND.unknown and keyKind ~= KIND.generic
					and keyKind ~= KIND.infer and keyKind ~= KIND.extern
					and valueKind ~= KIND.any and valueKind ~= KIND.unknown
					and store:isAssignable(key, wantedKey) then
					diag.emit(ctx, CODE["total-write"], node, 0)
				end
			end
			return
		end
	local baseKind = store:kindOf(base)
	if baseKind ~= KIND.number and baseKind ~= KIND.integer and baseKind ~= KIND.numberLiteral
		and baseKind ~= KIND.fn and baseKind ~= KIND.string and baseKind ~= KIND.stringLiteral
		and baseKind ~= KIND.boolean and baseKind ~= KIND.booleanLiteral then
		return
	end
	diag.emit(ctx, CODE.index, baseNode, 1, base)
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
--- A class table answers `__index` with itself (or its base), and its factory methods build
--- instances of that table. When a method call returns a fresh table, the receiver's class
--- fields are the instance's inherited fields; merge them so a field the constructor writes on
--- `self` is readable on the returned instance.
--- Whether a call only reads its arguments: a builtin that cannot write a table a guard
--- narrowed, or a function reached through the pure `math`/`string` modules. A namespaced call is
--- recognized by the module it was read from, not by its last segment, so a user function named
--- `min` is still an unknown call. A callback-taking `string.*` cannot take the caller's table
--- either: its arguments are text.
---@param ctx lye.check.Context
---@param instruction integer
---@return boolean
local function pureCallee(ctx, instruction)
	local slot = ctx.callSlot and ctx.callSlot[instruction] or 0
	if slot == 0 then slot = ctx.ir.a[instruction] end
	local nameId = ctx.nameSlot[slot] or 0
	if nameId ~= 0 then
		local name = ctx.ir.text[nameId]
		if name ~= nil and PURE_CALLS[name] then return true end
	end
	local owner = ctx.nameOwner[slot] or 0
	local field = ctx.nameField[slot] or 0
	if owner ~= 0 and field ~= 0 then
		local base = ctx.cur[owner]
		local modules = ctx.ws.prelude and ctx.ws.prelude.modules
		if base ~= 0 and modules ~= nil
			and (base == modules.math or base == modules.string) then
			return true
		end
		-- A body checked in a per-file store interns the prelude's modules in that store, so the
		-- shared store's id does not compare. The global the field was read from names the
		-- module then; a local of the same name carries no global name id.
		local nameId = ctx.nameSlot[owner] or 0
		local name = nameId ~= 0 and ctx.ir.text[nameId] or nil
		if (name == "math" or name == "string") and base ~= 0 then
			local baseKind = ctx.store:kindOf(base)
			if baseKind ~= KIND.fn and baseKind ~= KIND.any and baseKind ~= KIND.unknown then
				return true
			end
		end
	end
	return false
end

--- Whether a nested function actually writes the captured declaration. A read-only capture now
--- carries its declaration initializer as its first summary value for a separately checked child;
--- the parent's call flow must not mistake that initializer for a write a closure performed.
---@param ctx lye.check.Context
---@param declStart integer
---@return boolean
local function captureWrittenByClosure(ctx, declStart)
	local fileRecord = ctx.ws.files[ctx.file]
	local captures = fileRecord and fileRecord.skeleton and fileRecord.skeleton.captures
	if captures == nil or declStart == 0 then return false end
	for index = 1, #captures do
		local capture = captures[index] --[[@as lye.skeleton.Capture]]
		if capture.declStart == declStart then
			for writeIndex = 1, #capture.owners do
				if capture.owners[writeIndex] ~= ctx.fn then return true end
			end
			return false
		end
	end
	return false
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferCall(ctx, instruction)
	local id = calls.typeCall(ctx, instruction)
	local pure = pureCallee(ctx, instruction)
	-- The call may run a closure that writes one of this body's captured locals. The skeleton
	-- records those writes, so the local becomes their union once the call returns; a read after
	-- the call is not a definite nil. A pure builtin (assert included) cannot run one of this
	-- body's closures, so the assertion narrowing it just applied survives the call.
	local captured = not pure and ctx.capturedSlots or nil
	if captured ~= nil then
		for index = 1, #captured do
			local entry = captured[index]
			-- The closures' writes are the file's, not this run's flow: one answer per run.
			local held = entry.held
			if held < 0 then
				held = captureWrittenByClosure(ctx, entry.start)
					and sig.captureOf(ctx.ws, ctx.file, entry.start) or 0
				entry.held = held
			end
			if held ~= 0 then
				-- The closure wrote the local; a read after the call is that write, not the nil
				-- the declaration left. A write that can itself be nil keeps its optional part.
				held = ctx.store:nonNil(held) or held
				local current = ctx.cur[entry.slot]
				if current == 0 or ctx.store:kindOf(current) == KIND["nil"] then
					ctx.cur[entry.slot] = held
				else
					ctx.cur[entry.slot] = ctx.store:combine(current, held)
				end
			end
		end
	end
	local count = ctx.ir.c[instruction] >> ops.CALL_COUNT_SHIFT
	if count <= 0 then count = 1 end
	ctx.multiCount[ctx.ir.dst[instruction]] = count
	-- A table passed to a call escapes this body: the callee may write a field a guard narrowed,
	-- so the facts about that table's fields end at the call. A capture's facts are keyed
	-- separately (an accepted unsoundness: a call does not end them); this is the caller's own
	-- table. A pure builtin, or a parameter the declaration marks `noescape`, cannot write it.
	if not pure then
		local start, length = calls.listOf(ctx, ctx.ir.b[instruction])
		---@type { root: integer, index: integer }[]
		local roots = {}
		local count = 0
		for offset = 0, length - 1 do
			local entry = ctx.ir.operands[start + offset]
			local slot = entry >= ops.ENTRY_MULTI and entry - ops.ENTRY_MULTI
				or (entry ~= ops.ENTRY_VARARG and entry or 0)
			if slot ~= 0 then
				local root = identityOf(ctx, slot)
				if root ~= 0 and ctx.fieldRefStart[root] ~= 0 then
					count = count + 1
					roots[count] = { root = root, index = offset + 1 }
				end
			end
		end
		if count > 0 then
			-- The callee's written signature names the parameters that promise not to keep the
			-- value (`---@param noescape`): those arguments keep their facts. The flag is read
			-- from the declaration when one is reachable, and from the callable type otherwise.
			local calleeSlot = ctx.callSlot and ctx.callSlot[instruction] or ctx.ir.a[instruction]
			local calleeType = calleeSlot ~= 0 and ctx.cur[calleeSlot] or 0
			if calleeType ~= 0 and ctx.store:kindOf(calleeType) ~= KIND.fn then calleeType = 0 end
			local paramCount = calleeType ~= 0 and ctx.store:vecCount(1, calleeType) or 0
			local sourceFile, sourceFn = diag.calleeSource(ctx, instruction)
			if sourceFn == nil then
				-- A callee reached through a capture names its declaration through the upvalue
				-- index the capture analysis recorded.
				local up = calleeSlot ~= 0 and ctx.localUp[calleeSlot] or 0
				if up ~= 0 and ctx.upFn[up] ~= 0 then sourceFile, sourceFn = ctx.file, ctx.upFn[up] end
			end
			local record
			if sourceFile ~= nil and sourceFn ~= nil and ctx.ws.files[sourceFile] ~= nil then
				local source = ctx.ws.files[sourceFile].skeleton
				record = source ~= nil and source.functions[sourceFn] or nil
			end
			local writtenParams = record ~= nil and columns.paramCount(record) or 0
			for index = 1, count do
				local entry = roots[index] --[[@as { root: integer, index: integer }]]
				local noescape = record ~= nil and entry.index >= 1 and entry.index <= writtenParams
					and columns.paramNoescape(record, entry.index)
				if not noescape and paramCount > 0 and entry.index <= paramCount then
					local param = ctx.store:vecAt(1, calleeType, entry.index)
					noescape = param ~= 0 and ctx.store:hasFlag(param, types.FLAG.NOESCAPE)
				end
				if not noescape then invalidateBase(ctx, entry.root) end
			end
		end
	end
	ctx.typeOf[instruction] = id
end

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function transferNoop(ctx, instruction) end

---@type table<integer, fun(ctx: lye.check.Context, instruction: integer): nil>
local TRANSFER = {}

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
TRANSFER[ops.OP_GETLOCAL] = function(ctx, instruction)
	local ir = ctx.ir
		local readSlot = ir.a[instruction]
		local id = ctx.cur[readSlot]
		local readRecord = ir.slots[readSlot]
		if id ~= 0 and readRecord ~= nil and readRecord.decl ~= 0
			and readRecord.flags & ops.SLOT_CAPTURED ~= 0
			and ctx.store:kindOf(id) == KIND.any
			and ctx.explicitUnknown[readSlot] == 0 and ctx.tree ~= nil then
			-- A call may have run the closure that writes this capture; the flow slot is then the
			-- unconstrained `any` the invalidation left. The summary of the closure's writes is the
			-- value the name can hold, so read that instead.
			local row = ctx.tree.declarations[readRecord.decl]
			if row ~= nil then
				local summary = sig.captureOf(ctx.ws, ctx.file, row.start)
				if summary ~= 0 then id = summary end
			end
		end
		if id == 0 then
			-- A captured local has no flow here once a call may have run its closure: its type is
			-- the summary of what the closure wrote, joined with the declaration's nil.
			local record = ir.slots[readSlot]
			if record ~= nil and record.decl ~= 0 and ctx.tree ~= nil then
				local row = ctx.tree.declarations[record.decl]
				if row ~= nil then
					id = sig.captureOf(ctx.ws, ctx.file, row.start) or 0
				end
			end
			if id == 0 then id = ctx.store:anyType() end
		end
		if ctx.bindCount[readSlot] == 1 then
			local binding = ctx.bindSingle[readSlot]
			ctx.bindingReads[binding] = ctx.bindingReads[binding] + 1
		else
			local binding = readBinding(ctx, readSlot, instruction)
			if binding ~= 0 then ctx.bindingReads[binding] = ctx.bindingReads[binding] + 1 end
		end
		ctx.typeOf[instruction] = id
		ctx.slotEntry[instruction] = id
		local dst = ir.dst[instruction]
		if dst ~= 0 then
			clearPairRole(ctx, dst)
			copyPairRole(ctx, ir.a[instruction], dst)
			ctx.cur[dst] = id
			ctx.resultNode[dst] = ir.node[instruction]
			ctx.producer[dst] = instruction
			ctx.localObject[dst] = ctx.localObject[ir.a[instruction]]
			local origin = ctx.localOrigin[ir.a[instruction]]
			if origin == 0 then
				local record = ir.slots[ir.a[instruction]]
				if record and (record.decl ~= 0 or record.flags & ops.SLOT_FIELDREF ~= 0) then
					origin = ir.a[instruction]
				end
			end
			ctx.localOrigin[dst] = origin
			ctx.optionalSlot[dst] = ctx.optionalSlot[ir.a[instruction]]
			ctx.isTypeCall[dst] = ctx.isTypeCall[ir.a[instruction]]
			ctx.nameSlot[dst] = ctx.nameSlot[readSlot]
			ctx.nameOwner[dst] = ctx.nameOwner[readSlot]
			ctx.nameField[dst] = ctx.nameField[readSlot]
			ctx.initialized[dst] = ctx.initialized[readSlot]
			ctx.implicit[dst] = ctx.implicit[readSlot]
			ctx.explicitUnknown[dst] = ctx.explicitUnknown[readSlot]
			ctx.localUp[dst] = ctx.localUp[readSlot]
			ctx.fnSlot[dst] = ctx.fnSlot[readSlot]
			copyCorrelation(ctx, readSlot, dst, true)
		end
		return
	end
---@param ctx lye.check.Context
---@param instruction integer
---@return nil
TRANSFER[ops.OP_CONST] = function(ctx, instruction)
	local ir = ctx.ir
		local value = facts.constant(ctx, ir.a[instruction])
		setResult(ctx, instruction, value)
		if ctx.store:kindOf(value) == KIND["nil"] and ir.node[instruction] == 0 then
			ctx.implicit[ir.dst[instruction]] = 1
		end
		return
	end
---@param ctx lye.check.Context
---@param instruction integer
---@return nil
TRANSFER[ops.OP_SETLOCAL] = function(ctx, instruction)
	local ir = ctx.ir
		transferSetLocal(ctx, instruction)
		-- The stored value (widened by the declaration or the binding's writes) is what a
		-- sibling fit compares against: the call register's value is only the pre-store answer.
		local group = ctx.corrGroup and ctx.corrGroup[ir.a[instruction]]
		if group ~= nil then
			local position = group.position[ir.a[instruction]]
			if position ~= nil then
				group.base[position] = ctx.cur[ir.a[instruction]]
			end
		end
		return
	end
TRANSFER[ops.OP_GETFIELD] = transferGetField
TRANSFER[ops.OP_CALL] = transferCall
TRANSFER[ops.OP_CALLM] = transferCall
---@param ctx lye.check.Context
---@param instruction integer
---@return nil
TRANSFER[ops.OP_MOVE] = function(ctx, instruction)
	local ir = ctx.ir
		local id = ctx.cur[ir.a[instruction]]
		if id == 0 then id = ctx.store:anyType() end
		-- The value move that seeds an `and`/`or` join is not a copy of its left operand: the
		-- other arm writes the same slot, and the joined value is neither operand alone. The
		-- lowerer marks it (`INSTR_JOINSEED`); copying the left's result correlation here made
		-- the join slot a member of a multi-result call group, and narrowing a sibling then
		-- overwrote the joined value (`x or false` became `nil` instead of `false`).
		local joined = bit.band(ir.instrFlags[instruction], ops.INSTR_JOINSEED) ~= 0
		local dst = ir.dst[instruction]
		setResult(ctx, instruction, id)
		-- A generic-for header moves each fresh iterator result into its loop variable. The
		-- variable's old value is gone, so field paths narrowed from the previous iteration
		-- cannot survive into this one (nor can a write recorded against the old value).
		if ctx.fieldRefStart[dst] ~= 0 or ir.slots[dst].decl ~= 0 then rebindLocal(ctx, dst) end
		copyPairRole(ctx, ir.a[instruction], ir.dst[instruction])
		ctx.localObject[ir.dst[instruction]] = ctx.localObject[ir.a[instruction]]
		ctx.localOrigin[ir.dst[instruction]] = ctx.localOrigin[ir.a[instruction]]
		ctx.optionalSlot[ir.dst[instruction]] = ctx.optionalSlot[ir.a[instruction]]
		ctx.isTypeCall[ir.dst[instruction]] = ctx.isTypeCall[ir.a[instruction]]
		ctx.nameSlot[ir.dst[instruction]] = ctx.nameSlot[ir.a[instruction]]
		ctx.nameOwner[ir.dst[instruction]] = ctx.nameOwner[ir.a[instruction]]
		ctx.nameField[ir.dst[instruction]] = ctx.nameField[ir.a[instruction]]
		ctx.initialized[ir.dst[instruction]] = ctx.initialized[ir.a[instruction]]
		ctx.implicit[ir.dst[instruction]] = ctx.implicit[ir.a[instruction]]
		ctx.explicitUnknown[ir.dst[instruction]] = ctx.explicitUnknown[ir.a[instruction]]
		ctx.localUp[ir.dst[instruction]] = ctx.localUp[ir.a[instruction]]
		ctx.fnSlot[ir.dst[instruction]] = ctx.fnSlot[ir.a[instruction]]
		if not joined then copyCorrelation(ctx, ir.a[instruction], ir.dst[instruction], true) end
		return
	end
TRANSFER[ops.OP_SETFIELD] = transferSetField
TRANSFER[ops.OP_ARITH] = transferArith
TRANSFER[ops.OP_COMPARE] = transferCompare
TRANSFER[ops.OP_GETGLOBAL] = transferGlobal
TRANSFER[ops.OP_SETGLOBAL] = transferSetGlobal
TRANSFER[ops.OP_BRANCH] = transferNoop
TRANSFER[ops.OP_JUMP] = transferNoop
---@param ctx lye.check.Context
---@param instruction integer
---@return nil
TRANSFER[ops.OP_GETUPVALUE] = function(ctx, instruction)
	local ir = ctx.ir
		local up = ir.a[instruction]
		local id = ctx.upCur[up]
		if id == 0 then id = ctx.upTypes[up] end
		if id == 0 then id = ctx.store:anyType() end
		ctx.typeOf[instruction] = id
		ctx.slotEntry[instruction] = id
		local dst = ir.dst[instruction]
		if dst ~= 0 then
			clearPairRole(ctx, dst)
			ctx.cur[dst] = id
			ctx.resultNode[dst] = ir.node[instruction]
			ctx.producer[dst] = instruction
			local decl = ir.decl[instruction]
			-- The declaration row carries a tree id; the name columns carry global ids.
			local declaration = ctx.tree and decl ~= 0 and ctx.tree.declarations[decl] or nil
			ctx.nameSlot[dst] = declaration ~= nil
				and require("lye-lower.names").id((ctx.tree --[[@as lye.Tree]]).strings[declaration.name] or "") or 0
			ctx.nameOwner[dst] = 0
			ctx.nameField[dst] = 0
			ctx.initialized[dst] = 1
			ctx.implicit[dst] = 0
			ctx.localObject[dst] = 0
			ctx.localOrigin[dst] = 0
			ctx.metatable[dst] = 0
			ctx.isTypeCall[dst] = 0
			ctx.optionalSlot[dst] = 0
			ctx.localUp[dst] = up
			ctx.fnSlot[dst] = (ctx.selfDeclStart ~= 0
				and ir.upvalues[up].declStart == ctx.selfDeclStart) and ctx.fn or 0
		end
		return
	end
---@param ctx lye.check.Context
---@param instruction integer
---@return nil
TRANSFER[ops.OP_SETUPVALUE] = function(ctx, instruction)
	local ir = ctx.ir
		local up = ir.a[instruction]
		local declared = ctx.upAnnot[up]
		local value = ctx.cur[ir.b[instruction]]
		if declared ~= 0 and value ~= 0 and not ctx.store:isAssignable(value, declared) then
			-- `decl` is a tree declaration row index, not an id into the lowerer's text table.
			-- Resolve the row's name first, or the message reads whichever string the interning
			-- order happened to put at that index.
			local label = 0
			local record = ir.upvalues[up]
			if ctx.tree ~= nil and record.decl ~= 0 then
				local row = ctx.tree.declarations[record.decl]
				if row ~= nil then
					label = require("lye-lower.names").id((ctx.tree --[[@as lye.Tree]]).strings[row.name] or "")
				end
			end
			diag.emit(ctx, CODE.type, ir.node[instruction], 1, label, declared, value)
		end
		if value ~= 0 then ctx.upCur[up] = value end
		return
	end
---@param ctx lye.check.Context
---@param instruction integer
---@return nil
TRANSFER[ops.OP_SELF] = function(ctx, instruction)
	local ir = ctx.ir
		local base = ctx.cur[ir.a[instruction]]
		if base == 0 then base = ctx.store:anyType() end
		local receiver = base
		local node = ir.node[instruction]
		local baseNode = diag.valueNode(ctx, ir.a[instruction], node)
		if ctx.store:kindOf(base) == KIND.error then
			setResult(ctx, instruction, base)
			return
		end
		if ctx.store:containsNil(base) then
			local baseKind = ctx.store:kindOf(base)
			if not inSafeChain(ctx, node)
				and (baseKind ~= KIND["nil"] or ctx.initialized[ir.a[instruction]] ~= 0) then
				diag.emit(ctx, CODE["nil-read"], baseNode, 0, diag.nodeText(ctx, baseNode))
			end
			base = ctx.store:nonNil(base) or ctx.store:anyType()
		end
		if ir.c[instruction] ~= 0 then ctx.cur[ir.c[instruction]] = base end
		local baseKind = ctx.store:kindOf(base)
		local id
		if baseKind == KIND.string or baseKind == KIND.stringLiteral then
			id = stringLibraryField(ctx, nameOf(ctx, ir.b[instruction]))
			if id == 0 then
				diag.emit(ctx, CODE["missing-field"], node, 0, ir.b[instruction], base)
				id = ctx.store:errorType()
			end
		elseif baseKind == KIND.number or baseKind == KIND.integer
			or baseKind == KIND.numberLiteral or baseKind == KIND.fn then
			diag.emit(ctx, CODE.index, baseNode, 0, base)
			id = ctx.store:errorType()
		elseif baseKind == KIND.boolean or baseKind == KIND.booleanLiteral then
			diag.emit(ctx, CODE.index, baseNode, 0, base)
			id = ctx.store:errorType()
		else
			local name = nameOf(ctx, ir.b[instruction])
			-- `if p.build then p:build()` narrows the field path, but a `:` call reads the
			-- method through OP_SELF, which is not the GETFIELD the condition's pseudo-slot
			-- names. Prefer the narrowed path, as the dot-call's GETFIELD already does.
			local narrowed = narrowedFieldValue(ctx, ir.a[instruction], ir.b[instruction])
			if narrowed ~= 0 then
				id = narrowed
			else
				id = fieldRead(ctx, base, ir.b[instruction], node,
					ctx.localObject[ir.a[instruction]] == 0,
					sealedObject(ctx, ir.a[instruction]))
			end
			-- A method call names the field it dispatches through. A class that declares fields
			-- closes its method set, so a method it does not declare is missing even though a
			-- plain field read of an unknown member stays open. A shape the document itself
			-- built is closed for a colon call for the same reason: there is no callable there,
			-- even though a plain field read of the same inferred shape stays open to later writes.
			if narrowed == 0 and id ~= 0 and baseKind == KIND.class
				and fieldOfType(ctx, base, name) == 0 then
				local sourceFile, classIndex = sigFields.sourceOf(ctx.ws, base, ctx.store)
				local classRecord = sourceFile ~= 0 and (ctx.ws.files[sourceFile] --[[@as lye.sig.File]]).skeleton.classes[classIndex]
				-- A class this file builds as a metatable (`A.__index = A`) has its whole method
				-- table in view here: a colon call it does not carry names no method.
				local builtHere = classRecord and classRecord.declaredBy == "setmetatable"
					and sourceFile == ctx.file and #sigFields.classFieldNames(ctx.ws, sourceFile, classIndex) > 0
				if classRecord and (#classRecord.fields > 0 or builtHere) then
					diag.emit(ctx, CODE["missing-field"], node, 0, ir.b[instruction], base)
					id = ctx.store:errorType()
				end
			elseif narrowed == 0 and id ~= 0 and baseKind == KIND.object
				and fieldOfType(ctx, base, name) == 0
				and ctx.store:fieldCount(base) > 0 and ctx.store:indexOf(base) == nil
				and ctx.store:hasFlag(base, FLAG.INFERRED)
				and sealedObject(ctx, ir.a[instruction]) then
				diag.emit(ctx, CODE["missing-field"], node, 0, ir.b[instruction], base)
				id = ctx.store:errorType()
			end
		end
		ctx.typeOf[instruction] = id
		local dst = ir.dst[instruction]
		if dst ~= 0 then
			ctx.cur[dst] = id
			ctx.resultNode[dst] = ir.node[instruction]
			ctx.producer[dst] = instruction
			ctx.nameOwner[dst] = ir.a[instruction]
			ctx.nameField[dst] = ir.b[instruction]
		end
		return
	end
---@param ctx lye.check.Context
---@param instruction integer
---@return nil
TRANSFER[ops.OP_VARARG] = function(ctx, instruction)
	local ir = ctx.ir
		-- `...` names as many positions as the writer asks for: `local a, b = ...` fills both
		-- from the one pack element type, not only the first.
		local count = ir.c[instruction]
		if ir.dst[instruction] ~= 0 and count ~= nil and count > 1 then
			calls.writeResults(ctx, ir.dst[instruction], count, ctx.varargType)
			ctx.multiCount[ir.dst[instruction]] = count
			ctx.typeOf[instruction] = ctx.varargType
		else
			setResult(ctx, instruction, ctx.varargType)
		end
		-- A strict vararg without an annotation is a settled `unknown`: using the value as if
		-- it had fields is the same finding as any other explicit unknown.
		local dst = ir.dst[instruction]
		if dst ~= 0 and ctx.store:kindOf(ctx.varargType) == KIND.unknown then
			local resultCount = count ~= nil and count > 0 and count or 1
			for index = 0, resultCount - 1 do
				if dst + index <= ctx.slotCount then ctx.explicitUnknown[dst + index] = 1 end
			end
		end
		return
	end
TRANSFER[ops.OP_RETURN] = transferReturn
---@param ctx lye.check.Context
---@param instruction integer
---@return nil
TRANSFER[ops.OP_NEWTABLE] = function(ctx, instruction)
	local ir = ctx.ir
		if ctx.emptyObject == 0 then
			ctx.emptyObject = ctx.store:object(EMPTY_FIELDS, nil, FLAG.INFERRED)
		end
		setResult(ctx, instruction, ctx.emptyObject)
		ctx.localObject[ir.dst[instruction]] = 1
		ctx.localOrigin[ir.dst[instruction]] = ir.dst[instruction]
		ctx.metatable[ir.dst[instruction]] = ir.c[instruction] & ops.TABLE_METATABLE
		ctx.arrayCount[ir.dst[instruction]] = 0
		ctx.tuplePosCount[ir.dst[instruction]] = 0
		ctx.tuplePosStart[ir.dst[instruction]] = 0
		return
	end
TRANSFER[ops.OP_TABLEELEM] = transferTableElem
TRANSFER[ops.OP_TABLENAME] = transferTableName
TRANSFER[ops.OP_TABLEKEY] = transferTableKey
TRANSFER[ops.OP_CLOSURE] = transferClosure
TRANSFER[ops.OP_UNARY] = transferUnary
TRANSFER[ops.OP_FORINIT] = transferForInit
TRANSFER[ops.OP_FORSTEP] = transferNoop
TRANSFER[ops.OP_GITER] = transferNoop
TRANSFER[ops.OP_LIST] = transferNoop

---@param ctx lye.check.Context
---@param instruction integer
---@return nil
TRANSFER[ops.OP_INVALIDATE] = function(ctx, instruction)
	local ir = ctx.ir
	-- A write and a call that receives a base by reference both emit the paths whose facts
	-- end; the write path below also clears the recorded value of a written field.
	local start, length = calls.listOf(ctx, ir.b[instruction])
	local pendingName = ctx.pendingFieldName
	local pendingRoot = ctx.pendingFieldRoot
	for offset = 0, length - 1 do
		local slot = ctx.ir.operands[start + offset]
		ctx.cur[slot] = 0
		for write = 1, ctx.fieldWriteBaseCap or 0 do
			if ctx.fieldWriteBase[write] == slot
				and not (pendingName ~= 0 and pendingRoot == slot
					and ctx.fieldWriteName[write] == pendingName) then
				ctx.fieldWriteName[write] = 0
			end
		end
	end
	local nameId = ctx.pendingFieldName
	local pendingValue = ctx.pendingFieldValue
	local present = pendingValue ~= 0 and ctx.store:kindOf(pendingValue) ~= KIND["nil"]
	if nameId ~= 0 and present then
		for offset = 0, length - 1 do
			local slot = ctx.ir.operands[start + offset]
			if ir.slots[slot].fieldName == nameId then
				ctx.cur[slot] = pendingValue
			end
		end
	end
	if ctx.pendingIndex ~= 0 and present then
		for offset = 0, length - 1 do
			local slot = ctx.ir.operands[start + offset]
			if ir.slots[slot].flags & ops.SLOT_INDEXREF ~= 0 then
				ctx.cur[slot] = pendingValue
			end
		end
	end
	ctx.pendingIndex = 0
	ctx.pendingFieldName = 0
	ctx.pendingFieldValue = 0
	ctx.pendingFieldRoot = 0
end

TRANSFER[ops.OP_GETINDEX] = transferIndex
TRANSFER[ops.OP_SETINDEX] = transferSetIndex

-- Every opcode the lowering defines has a handler; a missing one fails when this module loads.
---@type table<integer, string>
local opNames = ops.OP_NAMES
for op, name in pairs(opNames) do
	assert(TRANSFER[op] ~= nil, "missing transfer handler for OP_" .. name)
end


---@param ctx lye.check.Context
---@param block integer
---@return boolean
local function enter(ctx, block)
	local ir = ctx.ir
	if env.arrived[block] == 0 then return false end
	if block == ir.entry then return true end
	if ir.blocks[block].flags & ops.BLOCK_ENV ~= 0 then
		env.load(block)
	end
	return true
end

---@param ctx lye.check.Context
---@param block integer
---@param edge integer
---@param isFallthrough boolean
---@return boolean
local function pushEdge(ctx, block, edge, isFallthrough)
	local ir = ctx.ir
	local held = ir.edges[edge]
	local target = held.to
	local liveTop = ir.blocks[target].liveTop
	if isFallthrough then
		local reachable = held.factLen == 0
			or facts.applyRange(ctx, ctx.cur, held.factStart, held.factLen, held.kind, target)
		if reachable then
			reachable = branchTruthFallback(ctx, block, held.kind, ctx.cur)
		end
		if reachable then applyCorrRestore(ctx, block, target, ctx.cur) end
		if reachable then env.arrived[target] = 1 end
		return reachable
	end
	env.copyScratch(liveTop)
	local reachable = held.factLen == 0
		or facts.applyRange(ctx, env.scratch, held.factStart, held.factLen, held.kind, target)
	if not reachable then return false end
	reachable = branchTruthFallback(ctx, block, held.kind, env.scratch)
	if not reachable then return false end
	applyCorrRestore(ctx, block, target, env.scratch)
	local wasArrived = env.arrived[target]
	local isBack = held.kind == ops.EK_BACK
	local isHeader = ir.blocks[target].flags & ops.BLOCK_LOOP_HEADER ~= 0
	local changed = env.join(ctx, target)
	if isHeader then
		if wasArrived == 0 then
			env.diagMark[target] = ctx.res.diagCount
			env.retMark[target] = ctx.retMax
		end
		if isBack then
			if CHECK_PASSES and env.iter[target] >= LOOP_PASS_LIMIT then
				error("loop header " .. target .. " did not converge in " .. LOOP_PASS_LIMIT
					.. " passes")
			end
			env.iter[target] = env.iter[target] + 1
			if changed then
				ctx.restartBudget = ctx.restartBudget - 1
				if CHECK_PASSES and ctx.restartBudget < 0 then
					error("loop restart budget exhausted at header " .. target)
				end
				ctx.restart = target
			end
		end
	end
	return true
end

---@param ctx lye.check.Context
---@param block integer
---@return nil
local function leave(ctx, block)
	if ctx.dead then return end
	local ir = ctx.ir
	local held = ir.blocks[block]
	local fallthrough = 0
	for index = 0, held.succLen - 1 do
		local edge = ir.blockSucc[held.succStart + index]
		local target = ir.edges[edge].to
		if target == block + 1 and ir.blocks[target].flags & ops.BLOCK_ENV == 0 then
			fallthrough = edge
		else
			pushEdge(ctx, block, edge, false)
		end
	end
	if fallthrough ~= 0 then pushEdge(ctx, block, fallthrough, true) end
	-- The region a scoped row's edge dominates outlives one block: hand the restore to each
	-- single-predecessor successor (the region continues there), and let `applyCorrRestore` use
	-- it on any edge into a join. The list is moved, never copied.
	local restore = ctx.corrRestore[block]
	if restore ~= nil then
		ctx.corrRestore[block] = nil
		for index = 0, held.succLen - 1 do
			local target = ir.edges[ir.blockSucc[held.succStart + index]].to
			if ir.blocks[target].predLen == 1 then
				local existing = ctx.corrRestore[target]
				if existing == nil then
					ctx.corrRestore[target] = restore
				elseif existing ~= restore then
					for pair = 1, #restore, 2 do
						existing[#existing + 1] = restore[pair]
						existing[#existing + 1] = restore[pair + 1]
					end
				end
			end
		end
	end
end

--- Record the capture slots a CLOSURE instruction creates the child with. `cur` is the closure
--- point: what `slotTypeAt` answers when it re-executes the body and stops here. A zero is not
--- written: `slotTypeAt` keeps the last non-zero it saw across loop iterations.
---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function recordClosure(ctx, instruction)
	run.recordPositivePaths(ctx, instruction)
	local row = ctx.snapshotRow[instruction]
	if row == 0 then
		row = ctx.snapshotRows + 1
		ctx.snapshotRows = row
		ctx.snapshotRow[instruction] = row
	end
	local base = (row - 1) * ctx.snapshotColumns
	local values, cur = ctx.snapshotValues, ctx.cur
	local slotOf, first, last = ctx.snapshotSlot, ctx.snapshotFirst, ctx.snapshotLast
	for column = 1, ctx.snapshotColumns do
		local slot = slotOf[column]
		local held = cur[slot]
		if held ~= 0 and first[slot] ~= 0 and instruction >= first[slot]
			and instruction <= last[slot] then
			values[base + column] = held
		end
	end
end

--- Record the capture slots at a call whose argument or callee is a function literal.
--- A noescape parameter's body reads the flow at the call, not the closure point: argument
--- evaluation between the `OP_CLOSURE` and the `OP_CALL` can change a captured local, and only
--- the call-point row sees that. The mapping lets `capture.upvalueTypes` find the row later.
---@param ctx lye.check.Context
---@param instruction integer
---@return nil
local function recordCallClosures(ctx, instruction)
	local ir = ctx.ir
	-- Nothing can read either map when the body captures no slot and has no upvalues.
	if ctx.snapshotRow == nil and ir.upvalueCount == 0 then return end
	local map = ctx.res.captureCall
	local found = false
	local calleeClosure = ctx.closureLiteral[ir.a[instruction]]
	if calleeClosure ~= 0 then
		if map == nil then map = {}; ctx.res.captureCall = map end
		map[calleeClosure] = instruction
		found = true
	end
	local start, length = calls.listOf(ctx, ir.b[instruction])
	for offset = 0, length - 1 do
		local entry = ir.operands[start + offset]
		local slot = entry >= ops.ENTRY_MULTI and entry - ops.ENTRY_MULTI
			or (entry ~= ops.ENTRY_VARARG and entry or 0)
		local closure = slot ~= 0 and ctx.closureOfSlot[slot] or 0
		if closure ~= 0 then
			if map == nil then map = {}; ctx.res.captureCall = map end
			map[closure] = instruction
			found = true
		end
	end
	if found then
		-- A noescape callback inside this body may capture one of the body's own upvalues
		-- (a guard narrowing that upvalue is the flow the callback reads). The call-point row
		-- keeps those types by declaration identity for the separately checked child.
		if ir.upvalueCount > 0 then
			local upvalues = ctx.res.captureUpvalues
			if upvalues == nil then upvalues = {}; ctx.res.captureUpvalues = upvalues end
			local held = {}
			for up = 1, ir.upvalueCount do
				local value = ctx.upCur[up]
				if value ~= 0 then
					local record = ir.upvalues[up]
					held[#held + 1] = { decl = record.decl, declStart = record.declStart, type = value }
				end
			end
			upvalues[instruction] = held
		end
		if ctx.snapshotRow ~= nil then recordClosure(ctx, instruction) end
	end
end

---@param ctx lye.check.Context
---@param req lye.check.Request
local function execute(ctx, req)
	resetBody(ctx)
	-- Inline literal results belong to this execution of this body: a reused context must not
	-- answer a later body from the children of an earlier one.
	if ctx.depth == 0 then calls.resetInlineMemo(ctx) end
	ctx.inlineChildAt = nil
	local globals = ctx.globalTypes
	if globals == nil then
		globals = {}
		ctx.globalTypes = globals
	else
		for name in pairs(globals) do globals[name] = nil end
	end
	local ir = req.ir
	local store = req.store
	ctx.req = req
	ctx.ws = req.ws
	ctx.file = req.file
	ctx.fn = req.fn
	ctx.ir = ir
	ctx.partialStopped = false
	local targetInstr = ctx.targetInstr or 0
	ctx.targetInstr = targetInstr
	ctx.partial = targetInstr ~= 0
	local stopBlock, targetBlock = 0, 0
	if ctx.partial then stopBlock, targetBlock = stopBlockFor(ir, targetInstr) end
	ctx.stopBlock = stopBlock
	-- With no edge from after the target back to it, the exact prefix ends at the target
	-- instruction, not at the end of its block: a straight-line chunk can answer a top-of-file
	-- hover without checking the statements below it.
	ctx.stopInstr = stopBlock ~= 0 and stopBlock == targetBlock and targetInstr or 0
	ctx.store = store
	ctx.stats = run.stats
	ctx.tree = req.tree
	ctx.options = req.options or {}
	ctx.slotCount = ir.slotCount
	ctx.blockCount = ir.blockCount
	ctx.instrCount = ir.instrCount
	ctx.emptyObject = 0
	ctx.res = result.new(req, ir.instrCount, ir.instrCount + 8)
	-- Emission is idempotent per body: a replayed instruction (a loop slice re-entered after a
	-- restart, or two paths reaching the same header) must not publish the same finding twice.
	-- The set is indexed by the row it accepted and cleared per body; a restart removes exactly
	-- the rows it truncated.
	local seenNeed = 64
	while seenNeed < ir.instrCount * 8 + 64 do seenNeed = seenNeed * 2 end
	if (ctx.diagSeenCap or 0) < seenNeed then
		ctx.diagSeen = ffi.new("uint32_t[?]", seenNeed)
		ctx.diagSeenCap = seenNeed
	else
		local diagCap = ctx.diagSeenCap
		if diagCap ~= nil then ffi.fill(ctx.diagSeen, diagCap * 4) end
	end
	if (ctx.diagSeenSlotCap or 0) < seenNeed then
		local slotCap = 64
		while slotCap < seenNeed do slotCap = slotCap * 2 end
		ctx.diagSeenSlot = ffi.new("uint32_t[?]", slotCap)
		ctx.diagSeenSlotCap = slotCap
	end
	ctx.upvalueOverride = req.upvalueTypes
	ctx.positivePaths = req.positivePaths
	ctx.checkChild = run.checkChild
	ctx.fieldOfName = fieldOfType
	ctx.childFnOf = skeletonIndexOf
	ctx.ensureAliases = ensureAliases
	diag.buildSeverity(ctx)
	if ctx.fn ~= 0 then
		checkWrittenParams(ctx, ((ctx.ws.files[ctx.file]).skeleton.functions[ctx.fn]) --[[@as lye.skeleton.Function]])
	end
	ctx.pendingIndex = 0
	ctx.indexBounds = nil
	ctx.lengthBases = nil
	ctx.typeOf = ctx.res.typeOf
	ctx.slotEntry = ctx.res.slotEntry
	ctx.upWrite = ctx.res.upWrite
	env.begin(ir)
	ctx.cur = env.cur
	local slotCount, instrCount, blockCount = ir.slotCount, ir.instrCount, ir.blockCount
	sizeColumns(ctx, "slot", slotCount)
	env.setOrigin(ctx.localOrigin)
	ctx.envEpoch = env.currentEpoch()
	sizeColumns(ctx, "instruction", instrCount)
	sizeColumns(ctx, "cast", 32)
	sizeColumns(ctx, "argument", instrCount + 8)
	sizeColumns(ctx, "upvalue", ir.upvalueCount)
	sizeColumns(ctx, "binding", ir.bindingCount)
	sizeColumns(ctx, "multi", slotCount + instrCount)
	sizeColumns(ctx, "tuplePool", instrCount + 8)
	ffi.fill(ctx.declared, (slotCount + 1) * 4)
	ffi.fill(ctx.readCount, (slotCount + 1) * 4)
	ffi.fill(ctx.localObject, slotCount + 1)
	ffi.fill(ctx.localOrigin, (slotCount + 1) * 4)
	ffi.fill(ctx.metatable, slotCount + 1)
	ffi.fill(ctx.isTypeCall, slotCount + 1)
	ffi.fill(ctx.optionalSlot, slotCount + 1)
	ffi.fill(ctx.nameSlot, (slotCount + 1) * 4)
	ffi.fill(ctx.nameOwner, (slotCount + 1) * 4)
	ffi.fill(ctx.nameField, (slotCount + 1) * 4)
	ffi.fill(ctx.initialized, slotCount + 1)
	ffi.fill(ctx.implicit, slotCount + 1)
	ffi.fill(ctx.explicitUnknown, slotCount + 1)
	ffi.fill(ctx.callSlot, (instrCount + 1) * 4)
	ffi.fill(ctx.resultNode, (slotCount + 1) * 4)
	ffi.fill(ctx.producer, (slotCount + 1) * 4)
	-- A captured slot is reachable from a closure from the start of the body: fill the column
	-- before marking those slots, or the fill after the loop clears the marks.
	ffi.fill(ctx.escaped, slotCount + 1)
	local capturedSlots = nil
	local oneSlotCount = 0
	local oneSlots = ctx.oneSlots
	for slot = 1, slotCount do
		-- Unconditional: a reused context keeps the previous body's name in this slot, and that
		-- id names a different text (or none) once the IR uses process-global name ids.
		ctx.nameSlot[slot] = ir.slots[slot].name
		local slotRecord = ir.slots[slot]
		if slotRecord.flags & ops.SLOT_INDEXREF ~= 0 and slotRecord.fieldName == indexOps.ONE_INDEX_TAG then
			oneSlotCount = oneSlotCount + 1
			oneSlots[oneSlotCount] = slot
		end
		if ir.slots[slot].flags & ops.SLOT_CAPTURED ~= 0 then
			ctx.escaped[slot] = 1
			local record = ir.slots[slot]
			local declaration = ctx.tree and record.decl ~= 0
				and ctx.tree.declarations[record.decl] or nil
			if declaration ~= nil then
				if capturedSlots == nil then capturedSlots = {} end
				capturedSlots[#capturedSlots + 1] = { slot = slot, start = declaration.start, held = -1 }
			end
		end
	end
	ctx.capturedSlots = capturedSlots
	ctx.oneSlotCount = oneSlotCount
	ffi.fill(ctx.arrayCount, (slotCount + 1) * 4)
	ffi.fill(ctx.tuplePosStart, (slotCount + 1) * 4)
	ffi.fill(ctx.tuplePosCount, (slotCount + 1) * 4)
	ffi.fill(ctx.literalShape, (slotCount + 1) * 4)
	ffi.fill(ctx.fieldRefStart, (slotCount + 1) * 4)
	ffi.fill(ctx.fieldRefNext, (slotCount + 1) * 4)
	ctx.upFieldHead = 0
	ffi.fill(ctx.closureOfSlot, (slotCount + 1) * 4)
	ffi.fill(ctx.closureLiteral, (slotCount + 1) * 4)
	ffi.fill(ctx.bindingFirst, (slotCount + 1) * 4)
	ffi.fill(ctx.bindStart, (slotCount + 1) * 4)
	ffi.fill(ctx.bindNext, (ir.bindingCount + 1) * 4)
	ffi.fill(ctx.bindingReads, (ir.bindingCount + 1) * 4)
	ffi.fill(ctx.bindSingle, (slotCount + 1) * 4)
	ffi.fill(ctx.bindCount, slotCount + 1)
	ffi.fill(ctx.bindWrites, (ir.bindingCount + 1) * 4)
	-- A reused register belongs to several bindings with different declarations. `ctx.declared`
	-- is one value per register and a later binding may be checked first (a loop body is visited
	-- again after the statements that follow it), so each binding keeps its own declared type.
	-- -1 means "not resolved here": a parameter or loop control falls back to the slot column.
	ffi.fill(ctx.bindingDeclared, (ir.bindingCount + 1) * 4, -1)
	ffi.fill(ctx.typeOf, (instrCount + 1) * 4)
	ffi.fill(ctx.upWrite, (instrCount + 1) * 4)
	ffi.fill(ctx.callCallee, (instrCount + 1) * 4)
	ffi.fill(ctx.multiCount, (slotCount + instrCount + 1) * 4)
	ffi.fill(ctx.localUp, (slotCount + 1) * 4)
	ffi.fill(ctx.fnSlot, (slotCount + 1) * 4)
	if not ctx.parent then
		ffi.fill(ctx.upTypes, (ir.upvalueCount + 1) * 4)
		ffi.fill(ctx.upAnnot, (ir.upvalueCount + 1) * 4)
		ffi.fill(ctx.upCur, (ir.upvalueCount + 1) * 4)
		ffi.fill(ctx.upFn, (ir.upvalueCount + 1) * 4)
	end
	-- A separately checked body resolves each capture from the skeleton: a declaration's own
	-- annotation wins, otherwise the union of its writes (decision 8).
	if ir.upvalueCount > 0 then
		local fileRecord = ctx.ws.files[ctx.file]
		local skeletonTable = fileRecord.skeleton
		local localCount = columns.fileLocalCount(skeletonTable)
		for up = 1, ir.upvalueCount do
			local override = ctx.upvalueOverride and ctx.upvalueOverride[up] or 0
			if override ~= 0 then ctx.upTypes[up] = override end
			if ctx.upTypes[up] == 0 then
				local upDeclaration = ir.upvalues[up].decl
				local declStart = ir.upvalues[up].declStart
				local localIndex = 0
				for index = 1, localCount do
					if declStart ~= 0 and columns.fileLocalStart(skeletonTable, index) == declStart then
						localIndex = index
						break
					end
				end
				local id = 0
				if localIndex == 0 then
					id = sig.functionLocalCaptureOf(ctx.ws, ctx.file, declStart,
						upDeclaration, ctx.tree)
				end
				local annotation
				if localIndex ~= 0 then
					-- The declaration names the module-local binding the upvalue captured; its
					-- function literal is the body a forwarded call can report rows for.
					ctx.upFn[up] = columns.fileLocalFunction(skeletonTable, localIndex) or 0
					annotation = columns.fileLocalAnnotation(skeletonTable, localIndex)
					if ctx.upAnnot[up] == 0 and annotation and annotation ~= "" then
						local start = columns.fileLocalStart(skeletonTable, localIndex)
						ctx.upAnnot[up] = annotationType(ctx, annotation, ctx.fn,
							start, start)
					end
				end
				if id ~= 0 then
					-- A function-local capture already resolved from its declaring summary.
				elseif annotation and annotation ~= "" then
					id = sig.localOf(ctx.ws, ctx.file, localIndex)
				else
					id = sig.captureOf(ctx.ws, ctx.file, declStart)
					if id == 0 and localIndex ~= 0 then
						id = sig.localOf(ctx.ws, ctx.file, localIndex)
					end
				end
				if id == 0 then
					-- A `local function f` captures itself under its declaration start; the
					-- function record's written signature is the upvalue's type.
					local declaredFn = 0
					local source = ctx.tree and ctx.tree.source or ""
					for fnIndex = 1, #skeletonTable.functions do
						local record = skeletonTable.functions[fnIndex]
						local nameStart = record.name ~= nil
							and source:find(record.name, record.start, true) or nil
						if nameStart ~= nil and nameStart <= (record.bodyStart or nameStart)
							and nameStart == declStart then
							declaredFn = fnIndex
							break
						end
					end
					if declaredFn ~= 0 then
						id = sig.signatureOf(ctx.ws, ctx.file, declaredFn)
						if id ~= 0 then ctx.upFn[up] = declaredFn end
					end
				end
				if id == 0 then
					-- Parameters are not module locals; a captured one is typed by the signature of
					-- the function that declares it (decision 1: annotations only).
					id = parameterDeclType(ctx, ir.upvalues[up].decl)
				end
				ctx.upTypes[up] = id ~= 0 and id or store:anyType()
			end
			-- An inline cast written on the declaration's initializer is part of what the name
			-- holds, whatever the signature layer inferred for the capture.
			local upCast = upvalueInlineCast(ctx, ir.upvalues[up].declStart)
			if upCast ~= 0 then
				local current = ctx.upTypes[up]
				ctx.upTypes[up] = store:castTo(current ~= 0 and current or store:anyType(), "", upCast)
			end
			if ctx.upCur[up] == 0 then ctx.upCur[up] = ctx.upTypes[up] end
		end
	end
	-- Parameters and varargs, once per body.
	local signature = 0
	local params = 0
	local fnStart = 0
	ctx.signature = 0
	ctx.signatureGiven = 0
	if ctx.signatureOverride and ctx.signatureOverride ~= 0 then
		-- A callable handed to C answers the header's signature, and one written where a callable is
		-- expected answers that callable's: the returns are checked against it even though the Lua
		-- closure writes no `---@return`. Its parameters are the signature's too (a `size_t`
		-- arrives as `ffi.size_t`, not an implicit any).
		signature = ctx.signatureOverride
		ctx.signatureGiven = 1
	elseif ctx.fn ~= 0 then
		signature = sig.signatureOf(ctx.ws, ctx.file, ctx.fn)
	end
	ctx.signature = signature
	params = signature ~= 0 and store:vecCount(1, signature) or 0
	for index = 1, params do
		local id = store:vecAt(1, signature, index)
		local override = ctx.paramOverride
		if override and index <= (ctx.paramOverrideCount or 0)
			and override[index] ~= 0 and calls.isImplicitAny(ctx, id) then
			id = override[index]
		end
		ctx.cur[index] = id
	end
	if ctx.fn ~= 0 then
		local skeletonTable = (ctx.ws.files[ctx.file]).skeleton
		local record = skeletonTable.functions[ctx.fn] --[[@as lye.skeleton.Function]]
		if record then fnStart = record.start end
		-- A written `@param self T` is the receiver's contract, but the value in the slot is
		-- still the actual receiver: `---@return Self` promises it. When T is the implicit Self
		-- constraint (the declaring class), type the receiver as Self in the body so returning
		-- `self` is the Self the declaration promises instead of its base constraint.
		if record ~= nil and record.isMethod and params > 0 then
			local selfType = signatureSelfGeneric(store, signature)
			if selfType ~= 0 then
				local receiver = store:vecAt(1, signature, 1)
				if receiver ~= selfType and store:kindOf(receiver) ~= KIND.generic then
					local constraints = store:constraintsOf(signature)
					local constraint = constraints and constraints.Self or 0
					if constraint ~= 0
						and store:isAssignable(receiver, constraint)
						and store:isAssignable(constraint, receiver) then
						ctx.cur[1] = selfType
					end
				end
			end
		end
		-- `---@type fun(...)` above the function declares its parameters; the body's written
		-- list is positional after the callable's receiver, when the declaration names one.
		local writtenType = record ~= nil and columns.annotationTypeText(record) or nil
		if (writtenType == nil or writtenType == "") and record ~= nil then
			-- A `---@type fun(...)` above `local function f` annotates the local, not the function
			-- record; the declaration is still the callable the body's parameters come from.
			for localIndex = 1, columns.fileLocalCount(skeletonTable) do
				local annotation = columns.fileLocalAnnotation(skeletonTable, localIndex)
				if annotation and columns.fileLocalFunction(skeletonTable, localIndex) == ctx.fn then
					writtenType = annotation
					break
				end
			end
		end
		if writtenType and writtenType ~= "" then
			local declared = annotationType(ctx, writtenType, 0,
				record.start, record.start)
			if declared ~= nil and declared ~= 0 and store:kindOf(declared) == KIND.fn then
				local declaredCount = store:vecCount(1, declared)
				local writtenCount = columns.paramCount(record)
				-- The declared callable's first parameter is its receiver when it is a method
				-- (`fun(self: T, ...)`); a body written with `:` or with an explicit first `self`
				-- already writes that receiver. The shift is the declaration's receiver, never a
				-- guess from the parameter counts.
				local bodyHasReceiver = record.isMethod
					or (writtenCount > 0 and columns.paramName(record, 1) == "self")
				local shift = store:hasFlag(declared, FLAG.METHOD) and not bodyHasReceiver and 1 or 0
				-- Only the parameters the callable names are typed: the rest are implicit any, and
				-- reading past the declared vector would hand them the next column's type.
				for index = 1, math.min(writtenCount, declaredCount - shift) do
					local held = store:vecAt(1, declared, index + shift)
					if held ~= 0 then ctx.cur[index] = held end
				end
			end
		end
		-- A local function that names itself reads its own value as an upvalue; its declaration
		-- start is how a recursive call is told from a call to some other closure.
		ctx.selfDeclStart = 0
		if record ~= nil and record.name ~= nil then
			for index = 1, columns.fileLocalCount(skeletonTable) do
				if columns.fileLocalName(skeletonTable, index) == record.name then
					ctx.selfDeclStart = columns.fileLocalStart(skeletonTable, index)
					break
				end
			end
		end
		-- An implicit receiver is a class value, never nil, even if its signature row was
		-- materialized as optional before the class binding settled.
		if record and record.isMethod and ctx.cur[1] ~= 0 and store:containsNil(ctx.cur[1]) then
			ctx.cur[1] = store:nonNil(ctx.cur[1]) or ctx.cur[1]
		end
		-- An implicit receiver is a class value, never nil, even if its signature row was
		-- materialized as optional before the class binding settled.
		if record and record.isMethod and ctx.cur[1] ~= 0 and store:containsNil(ctx.cur[1]) then
			ctx.cur[1] = store:nonNil(ctx.cur[1]) or ctx.cur[1]
		end
		ctx.varargType = store:anyType()
		if record and record.isVararg then
			local varargTypeText = columns.annotationVararg(record)
			if varargTypeText and varargTypeText ~= "" then
				ctx.varargType = annotationType(ctx, varargTypeText, ctx.fn,
					record.start, record.start)
			else
				local held = signature ~= 0 and store:hasFlag(signature, FLAG.VARIADIC)
					and store:variadicOf(signature) or 0
				local implicit = held == 0 or store:hasFlag(held, FLAG.IMPLICIT)
				if held ~= 0 and not (implicit and ctx.options and ctx.options.strict == true) then
					ctx.varargType = held
				elseif ctx.options and ctx.options.strict == true then
					ctx.varargType = store:unknownType()
				else
					ctx.varargType = store:implicitAny()
				end
			end
		end
		if record and record.className then
			-- The receiver is resolved like a method's `self`: a local or table of this file is
			-- that value, and only a dotted/global owner takes the workspace class name.
			ctx.classId = sigFields.receiverOf(ctx.ws, ctx.file, record)
		else
			ctx.classId = 0
		end
		checkUntypedParams(ctx, record, params)
	else
		ctx.varargType = store:anyType()
		ctx.classId = 0
	end
	-- Declared types and field pseudo-slot lists.
	for slot = 1, slotCount do
		local record = ir.slots[slot]
		local written
		if record.annot ~= 0 then
			local raw = ir.text[record.annot] or ""
			written = raw:match("^%-%-%-@type%s+(.+)$") or raw:match("^%-%-%-@param%s+%S+%s+(.+)$") or raw
			if record.flags & ops.SLOT_PARAM ~= 0 and signature ~= 0 and slot <= params then
				ctx.declared[slot] = store:vecAt(1, signature, slot)
			else
				local annotStart, annotStop = fnStart ~= 0 and fnStart or nil,
					fnStart ~= 0 and fnStart or nil
				if annotStart == nil then
					local recordFile = ctx.ws.files[ctx.file]
					local sourceText = recordFile and recordFile.text or ""
					local beforeStop = record.start
					if beforeStop == nil or beforeStop <= #written then beforeStop = #sourceText + 1 end
					local at = nil
					local from = 1
					while true do
						local found = sourceText:find(written, from, true)
						if not found or found >= beforeStop then break end
						at, from = found, found + 1
					end
					if at ~= nil then annotStart, annotStop = at - 1, at + #written - 2 end
				end
				ctx.declared[slot] = annotationType(ctx, written,
					ctx.fn ~= 0 and ctx.fn or 0, annotStart, annotStop)
			end
		elseif record.decl ~= 0 then
			local fileRecord = ctx.ws.files[ctx.file]
			local skeletonTable = fileRecord.skeleton
			local localIndex = fileRecord.localByName and fileRecord.localByName[ir.text[record.name] or ""]
			if localIndex and localIndex <= columns.fileLocalCount(skeletonTable) then
				written = columns.fileLocalAnnotation(skeletonTable, localIndex)
				if written then
					local start = columns.fileLocalStart(skeletonTable, localIndex)
					local stop = start
					local sourceText = ctx.ws.files[ctx.file] and ctx.ws.files[ctx.file].text or ""
					local at = nil
					local from = 1
					while true do
						local found = sourceText:find(written, from, true)
						if not found or found >= start then break end
						at, from = found, found + 1
					end
					if at ~= nil then start, stop = at - 1, at + #written - 2 end
					ctx.declared[slot] = annotationType(ctx, written,
						ctx.fn ~= 0 and ctx.fn or 0, start, stop)
				end
			end
		end
		-- A parameter is the root of its own object: reads through temp copies must key the same
		-- field refs, or a write through one alias leaves a guard on another stale.
		if slot <= params and ctx.localOrigin[slot] == 0 then ctx.localOrigin[slot] = slot end
		-- An annotation that resolved to the kernel's unknown is an explicit source; the checker
		-- reports only these reaching a typed place, not an inference gap's unknown.
		if ctx.declared[slot] ~= 0 and store:kindOf(ctx.declared[slot]) == KIND.unknown then
			ctx.explicitUnknown[slot] = 1
		end
		if ctx.declared[slot] ~= 0 and ctx.store:containsNil(ctx.declared[slot]) then
			ctx.optionalSlot[slot] = 1
		end
		if record.flags & ops.SLOT_FIELDREF ~= 0 then
			local base = record.fieldBase
			-- An upvalue path is keyed by the capture ordinal, which is not a body slot; it is
			-- read directly through its pseudo-slot, and any call may write the object it names.
			if base ~= 0 and record.flags & ops.SLOT_FIELDUP == 0 then
				ctx.fieldRefNext[slot] = ctx.fieldRefStart[base]
				ctx.fieldRefStart[base] = slot
			elseif base ~= 0 then
				ctx.fieldRefNext[slot] = ctx.upFieldHead
				ctx.upFieldHead = slot
			end
		end
	end
	for binding = 1, ir.bindingCount do
		local held = ir.bindings[binding]
		local slot = held.slot
		if slot ~= 0 then
			if ctx.bindingFirst[slot] == 0 then ctx.bindingFirst[slot] = held.first end
			if ctx.bindCount[slot] == 0 then
				ctx.bindSingle[slot] = binding
				ctx.bindCount[slot] = 1
			else
				ctx.bindCount[slot] = 2
			end
			ctx.bindNext[binding] = ctx.bindStart[slot]
			ctx.bindStart[slot] = binding
		end
	end
	for instruction = 1, ir.instrCount do
		if ir.op[instruction] == ops.OP_SETLOCAL then
			local slot = ir.a[instruction]
			if slot ~= 0 and slot <= slotCount and ctx.bindCount[slot] ~= 0 then
				if ctx.bindCount[slot] == 1 then
					local held = ir.bindings[ctx.bindSingle[slot]]
					if instruction >= held.first and instruction <= held.last then
						ctx.bindWrites[ctx.bindSingle[slot]] = ctx.bindWrites[ctx.bindSingle[slot]] + 1
					end
				else
					local binding = ctx.bindStart[slot]
					while binding ~= 0 do
						local held = ir.bindings[binding]
						if instruction >= held.first and instruction <= held.last then
							ctx.bindWrites[binding] = ctx.bindWrites[binding] + 1
							break
						end
						binding = ctx.bindNext[binding]
					end
				end
			end
		end
	end
	local closureCount = 0
	for instruction = 1, instrCount do
		if ir.op[instruction] == ops.OP_CLOSURE then
			closureCount = closureCount + 1
			local flags = ir.b[instruction]
			ctx.closureLiteral[ir.dst[instruction]] = instruction
			if flags & ops.CLOSURE_CALL_ARG ~= 0 then
				ctx.closureOfSlot[ir.dst[instruction]] = instruction
			end
		end
	end
	-- Calls whose argument or callee is a literal also get a capture row: a noescape callback
	-- reads the flow at the call, which argument evaluation after the closure can change.
	local callClosureCount = 0
	for instruction = 1, instrCount do
		local op = ir.op[instruction]
		if op == ops.OP_CALL or op == ops.OP_CALLM then
			local found = ctx.closureLiteral[ir.a[instruction]] ~= 0
			if not found then
				local start, length = calls.listOf(ctx, ir.b[instruction])
				for offset = 0, length - 1 do
					local entry = ir.operands[start + offset]
					local slot = entry >= ops.ENTRY_MULTI and entry - ops.ENTRY_MULTI
						or (entry ~= ops.ENTRY_VARARG and entry or 0)
					if slot ~= 0 and ctx.closureOfSlot[slot] ~= 0 then found = true; break end
				end
			end
			if found then callClosureCount = callClosureCount + 1 end
		end
	end
	-- Capture snapshots. A slot a nested function captures is recorded at every CLOSURE
	-- instruction while this body runs, so a child body checked on its own reads the types
	-- instead of re-executing this body once per upvalue (`run.slotTypeAt`). Only slots whose
	-- value can cross a closure are recorded; a body with none allocates nothing.
	ctx.snapshotRow, ctx.snapshotColumn, ctx.snapshotSlot = nil, nil, nil
	ctx.snapshotFirst, ctx.snapshotLast, ctx.snapshotValues = nil, nil, nil
	ctx.snapshotColumns, ctx.snapshotRows = 0, 0
	local capturedCount = 0
	for slot = 1, slotCount do
		if ir.slots[slot].flags & ops.SLOT_CAPTURED ~= 0 then
			capturedCount = capturedCount + 1
		end
	end
	if capturedCount > 0 and closureCount > 0 then
		local column = ffi.new("int32_t[?]", slotCount + 1)
		local slotOf = ffi.new("int32_t[?]", capturedCount + 1)
		local first = ffi.new("int32_t[?]", slotCount + 1)
		local last = ffi.new("int32_t[?]", slotCount + 1)
		local at = 0
		for slot = 1, slotCount do
			if ir.slots[slot].flags & ops.SLOT_CAPTURED ~= 0 then
				at = at + 1
				column[slot] = at
				slotOf[at] = slot
				-- A captured slot is not reused, so one binding covers the whole closure point.
				-- When it is not, the consumer falls back to `slotTypeAt` rather than guess.
				if ctx.bindCount[slot] == 1 then
					local held = ir.bindings[ctx.bindSingle[slot]]
					first[slot] = held.first
					last[slot] = held.last
				end
			end
		end
		local res = ctx.res
		res.captureRow = ffi.new("int32_t[?]", instrCount + 2)
		res.captureColumn, res.captureSlot = column, slotOf
		res.captureFirst, res.captureLast = first, last
		local captureRows = closureCount + callClosureCount
		res.captureValues = ffi.new("uint32_t[?]", captureRows * capturedCount + 1)
		res.captureColumns = capturedCount
		res.captureValueCount = captureRows * capturedCount
		ctx.snapshotRow, ctx.snapshotColumn, ctx.snapshotSlot = res.captureRow, column, slotOf
		ctx.snapshotFirst, ctx.snapshotLast, ctx.snapshotValues = first, last, res.captureValues
		ctx.snapshotColumns = capturedCount
	end
	-- Casts: named `---@cast` narrows its binding at the annotation offset; inline `@as`
	-- replaces the expression instruction's result type.
	if ctx.tree then
		-- A named cast is keyed by source offset, not instruction id, so entries from a previous
		-- body (or an earlier query run over the same context) would keep firing.
		ctx.castCount = 0
		local casts = castsFor(ctx)
		local castMax = #casts
		sizeColumns(ctx, "cast", castMax)
		local inline = {}
		for index = 1, #casts do
			local cast = casts[index]
			if cast.type and cast.type ~= 0 then
				if cast.name then
					local target = cast.declaration or 0
					local slot = 0
					if target ~= 0 then
						for candidate = 1, slotCount do
							if ir.slots[candidate].decl == target then
								slot = candidate
								break
							end
						end
					end
					local up = 0
					if slot == 0 and target ~= 0 then
						for candidate = 1, ir.upvalueCount do
							if ir.upvalues[candidate].decl == target then
								up = candidate
								break
							end
						end
					end
					if slot ~= 0 or up ~= 0 then
						-- Instructions are grouped by block, not source order, so a named cast is not
						-- pinned to one instruction here: it applies at the first instruction whose
						-- source starts after the directive. Pinning by the walk order made a cast
						-- in a later branch attach after the read that needed it.
						local count = ctx.castCount + 1
						ctx.castCount = count
						ctx.castInstr[count] = 0
						ctx.castStart[count] = cast.offset or 0
						ctx.castSlot[count] = slot
						ctx.castUp[count] = up
						ctx.castType[count] = cast.type
						ctx.castMarker[count] = cast.marker
							and require("lye-lower.names").id(cast.marker) or 0
					end
				elseif cast.exprStart then
					inline[cast.exprStart] = cast
				end
			end
		end
		if next(inline) then
			-- A call's callee setup and the call itself share one node (`SELF` then `CALL`), and
			-- the expression's value is the last instruction emitted for it. Reading forward
			-- applied the cast to the `SELF` function, turning a method call into a call of the
			-- class table. The reverse walk pins the cast to the instruction that produced the
			-- value, keeping the call itself typed by its signature.
			for candidate = instrCount, 1, -1 do
				local node = ir.node[candidate]
				if node ~= 0 then
					local cast = inline[ctx.tree:start(node)]
					if cast and ctx.tree:stop(node) == cast.exprStop then
						local op = ir.op[candidate]
						local dst = ir.dst[candidate]
						-- A constructor's field writes and a call's assertion check carry the same node
						-- as the value they build, but produce no result register themselves. A cast on
						-- the expression belongs to the constructor's register (after its last field) or
						-- to the call result, so skip checks that produce no value until an instruction
						-- that can carry the cast is found.
						local carrier = dst ~= 0
							or op == ops.OP_SETLOCAL or op == ops.OP_RETURN
							or op == ops.OP_SETFIELD or op == ops.OP_SETINDEX
							or op == ops.OP_TABLENAME or op == ops.OP_TABLEKEY or op == ops.OP_TABLEELEM
						if carrier then
							local count = ctx.castCount + 1
							ctx.castCount = count
							ctx.castInstr[count] = candidate
							ctx.castSlot[count] = 0
							ctx.castUp[count] = 0
							ctx.castType[count] = cast.type
							ctx.castMarker[count] = 0
							inline[ctx.tree:start(node)] = nil
						end
					end
				end
			end
		end
	end
	local checkpointPlan
	if ctx.depth == 0 and instrCount >= 2048 and req.checkpoints == true then
		ctx.checkpointSetup = checkpoint.captureSetup(ctx)
		checkpointPlan = checkpoint.plan(ir)
		if #checkpointPlan > 0 then
			ctx.res.checkpoints = {}
			ctx.checkpointPlan = checkpointPlan
			ctx.checkpointNext = 1
		else
			checkpointPlan = nil
		end
	end
	local resumeBlock = 0
	if ctx.depth == 0 and req.resume ~= nil
		and checkpoint.reserve(ctx, req.resume.checkpoint)
		and checkpoint.verify(ctx, req.resume.checkpoint) then
		resumeBlock = checkpoint.restore(ctx, req.resume)
		if resumeBlock ~= 0 then
			ctx.resumed = true
			calls.resetInlineMemo(ctx)
		end
	end
	env.arrived[ir.entry] = 1
	-- Scope-exit snapshots: the type each binding's slot holds after its last in-scope
	-- instruction. A hover past the declaration's scope reads this value, never the reused slot.
	---@type table<integer, integer[]>?
	local bindingEnd = nil
	if ir.bindingCount > 0 then
		bindingEnd = {}
		for binding = 1, ir.bindingCount do
			local held = ir.bindings[binding]
			local last = held.last
			if last > 0 and last <= instrCount then
				local list = bindingEnd[last] --[[@as integer[] ]]
				if list == nil then list = {}; bindingEnd[last] = list end
				list[#list + 1] = binding
			end
		end
	end
	local b = resumeBlock ~= 0 and resumeBlock or 1
	while b <= blockCount do
		-- A resumed run executes its suffix; a checkpoint taken there belongs to the new
		-- lowering, so record those too, or a second edit near the same place cannot resume.
		if ctx.checkpointPlan ~= nil then
			local nextBlock = ctx.checkpointPlan[ctx.checkpointNext]
			if nextBlock ~= nil and b > nextBlock then
				ctx.checkpointNext = ctx.checkpointNext + 1
				nextBlock = ctx.checkpointPlan[ctx.checkpointNext]
			end
			if nextBlock == b and env.arrived[b] ~= 0 then
				assert(env.depth == 1 and env.saveDepth == 0, "checkpoint recorded inside a saved environment")
				assert(ctx.depth == 0, "checkpoint recorded in a nested context")
				assert(ctx.slotCount == env.slotCount and ctx.blockCount == env.blockCount
					and env.envWords == (ctx.ir and ctx.ir.liveSlotCount or 0),
					string.format("counts disagree b=%d ctx.slot=%d env.slot=%d ctx.block=%d env.block=%d ctx.words=%d env.words=%d saveDepth=%d depth=%d",
						b, ctx.slotCount, env.slotCount, ctx.blockCount, env.blockCount, ctx.ir and ctx.ir.liveSlotCount or -1, env.envWords, env.saveDepth, ctx.depth))
				ctx.res.checkpoints[#ctx.res.checkpoints + 1] = checkpoint.record(ctx, b)
				ctx.checkpointNext = ctx.checkpointNext + 1
			end
		end
		if not enter(ctx, b) then
			b = b + 1
		else
			ctx.currentBlock = b
			local first = ir.blocks[b].first
			local last = ir.blocks[b].last
			ctx.dead = false
			ctx.deadReport = false
			ctx.deadHandled = false
			local instruction = first
			local snapshotRow = ctx.snapshotRow
			while instruction <= last do
				local inlineCast = 0
				if ctx.castCount ~= 0 then
					-- A named cast waits for the first instruction whose node starts after the
					-- directive. Most bodies have no casts, so the walk is skipped entirely.
					local castNode = ir.node[instruction]
					local castNodeStart = castNode ~= 0 and ctx.tree and ctx.tree:start(castNode) or -1
					if castNodeStart >= 0 then
						for castIndex = 1, ctx.castCount do
							if ctx.castInstr[castIndex] == 0
								and castNodeStart >= ctx.castStart[castIndex] then
								local heldSlot = ctx.castSlot[castIndex]
								local heldUp = ctx.castUp[castIndex]
								local marker = ctx.castMarker[castIndex]
								local markerText = ""
								if marker ~= 0 then
									markerText = ctx.ir.text[marker] or ""
								end
								if heldUp ~= 0 then
									local current = ctx.upCur[heldUp]
									if current == 0 then current = ctx.upTypes[heldUp] end
									if current ~= 0 then
										ctx.upCur[heldUp] = ctx.store:castTo(current, markerText,
											ctx.castType[castIndex])
										ctx.castInstr[castIndex] = -1
									end
								elseif ctx.cur[heldSlot] ~= 0 then
									leaveCorrelation(ctx, heldSlot)
									ctx.cur[heldSlot] = ctx.store:castTo(ctx.cur[heldSlot],
										markerText, ctx.castType[castIndex])
									ctx.castInstr[castIndex] = -1
								end
							end
						end
					end
				end
				for castIndex = 1, ctx.castCount do
					if ctx.castInstr[castIndex] == instruction then
						local targetSlot = ctx.castSlot[castIndex]
						local targetUp = ctx.castUp[castIndex]
						if targetSlot ~= 0 or targetUp ~= 0 then
							local marker = ctx.castMarker[castIndex]
							local markerText = ""
							if marker ~= 0 then
								markerText = ctx.ir.text[marker] or ""
							end
							if targetUp ~= 0 then
								local current = ctx.upCur[targetUp]
								if current == 0 then current = ctx.upTypes[targetUp] end
								if current ~= 0 then
									ctx.upCur[targetUp] = ctx.store:castTo(current, markerText,
										ctx.castType[castIndex])
								end
							else
								local current = ctx.cur[targetSlot]
								if current ~= 0 then
									leaveCorrelation(ctx, targetSlot)
									ctx.cur[targetSlot] = ctx.store:castTo(current, markerText,
										ctx.castType[castIndex])
								end
							end
						else
							inlineCast = castIndex
						end
					end
				end
				local captureSlot = ctx.captureSlot or 0
				local captureActive = captureSlot ~= 0
				if captureActive and ctx.bindCount[captureSlot] ~= 0 then
					captureActive = false
					if ctx.bindCount[captureSlot] == 1 then
						local held = ir.bindings[ctx.bindSingle[captureSlot]]
						if instruction >= held.first and instruction <= held.last then
							captureActive = true
						end
					else
						local binding = ctx.bindStart[captureSlot]
						while binding ~= 0 do
							local held = ir.bindings[binding]
							if instruction >= held.first and instruction <= held.last then
								captureActive = true
								break
							end
							binding = ctx.bindNext[binding]
						end
					end
				end
				local capturing = ctx.captureAt == instruction and (captureActive or ctx.captureAny)
				if capturing and not ctx.captureAfter and ctx.cur[captureSlot] ~= 0 then
					ctx.captured = ctx.cur[captureSlot]
				end
				if snapshotRow ~= nil and ir.op[instruction] == ops.OP_CLOSURE then
					recordClosure(ctx, instruction)
				end
				local op = ir.op[instruction]
				-- A store's cast belongs to the value it writes: `x.f = v --[[@as T]]` must store
				-- the cast type, and the declared-type check inside the store sees it. Applying it
				-- after the store would be a no-op (SETFIELD has no result) or too late.
				local castedStore = false
				if inlineCast ~= 0 then
					local valueSlot = 0
					if op == ops.OP_SETFIELD or op == ops.OP_SETINDEX then
						valueSlot = ir.c[instruction]
					elseif op == ops.OP_SETLOCAL then
						valueSlot = ir.b[instruction]
					elseif op == ops.OP_RETURN then
						-- The return check compares the value against `---@return` inside the
						-- transfer, so the cast must reach the first returned register first.
						local start, length = calls.listOf(ctx, ir.a[instruction])
						local entry = length > 0 and ir.operands[start] or 0
						if entry ~= 0 and entry < ops.ENTRY_VARARG then valueSlot = entry end
					end
					if valueSlot ~= 0 and ctx.cur[valueSlot] ~= 0 then
						ctx.cur[valueSlot] = ctx.store:castTo(ctx.cur[valueSlot], "",
							ctx.castType[inlineCast])
						castedStore = true
					end
				end
				-- A callback can capture one of this body's own upvalues, whose guarded type lives
				-- on `upCur`; the call row is needed even when no body slot is captured.
				if (snapshotRow ~= nil or ir.upvalueCount > 0)
					and (op == ops.OP_CALL or op == ops.OP_CALLM) then
					recordCallClosures(ctx, instruction)
				end
				local handler = TRANSFER[op]
				if handler ~= nil then handler(ctx, instruction) end
				if capturing and ctx.captureAfter and ctx.cur[captureSlot] ~= 0 then
					ctx.captured = ctx.cur[captureSlot]
				end
				if inlineCast ~= 0 and not castedStore then
					local op = ir.op[instruction]
					local target = ir.dst[instruction]
					if target == 0 and (op == ops.OP_SETLOCAL or op == ops.OP_TABLENAME
						or op == ops.OP_TABLEKEY or op == ops.OP_TABLEELEM) then
						target = ir.a[instruction]
					end
					local marker = ctx.castMarker[inlineCast]
					local markerText = ""
					if marker ~= 0 then
						markerText = ctx.ir.text[marker] or ""
					end
					if target == 0 and ir.op[instruction] == ops.OP_RETURN then
						-- `return f() --[[@as T]]` casts the returned value, not a local slot.
						local held = ctx.retTypes[1]
						if held ~= nil and held ~= 0 then
							ctx.retTypes[1] = ctx.store:castTo(held, markerText,
								ctx.castType[inlineCast])
						end
					elseif target ~= 0 then
						ctx.cur[target] = ctx.store:castTo(ctx.cur[target], markerText,
							ctx.castType[inlineCast])
						-- A call in last position hands its results on through the call vector,
						-- which a reader prefers to the slot: the cast is of the first result.
						local vector = ctx.callVector[target]
						if vector ~= nil and vector[1] ~= nil then vector[1] = ctx.cur[target] end
						ctx.typeOf[instruction] = ctx.cur[target]
					end
				end
				if bindingEnd ~= nil then
					local exits = bindingEnd[instruction] --[[@as integer[] ]]
					if exits ~= nil then
						for exitIndex = 1, #exits do
							local exitBinding = exits[exitIndex]
							local exitSlot = ir.bindings[exitBinding].slot
							local exitValue = exitSlot ~= 0 and ctx.cur[exitSlot] or 0
							if exitValue ~= 0 then
								ctx.res.bindExit[exitBinding] = exitValue
								ctx.res.bindExitCount = ctx.res.bindExitCount + 1
								if exitBinding > ctx.res.bindExitMax then
									ctx.res.bindExitMax = exitBinding
								end
							end
						end
					end
				end
				if ctx.dead then
					-- The statement the dead code starts with, not the first temporary the dead
					-- statement loads: the node with the earliest source start in the block.
					local chosen, chosenStart, chosenAt = 0, math.huge, 0
					for next = instruction + 1, last do
						local node = ir.node[next]
						if node ~= 0 and node ~= ir.fnNode and ctx.tree then
							local start = ctx.tree:start(node)
							if start < chosenStart then
								chosen, chosenStart, chosenAt = node, start, next
							end
						end
					end
					-- A block that ends in the branch's own jump has no statement of its own past
					-- the never call; the continuation's other predecessor makes it reachable.
					if chosen ~= 0 and ir.op[chosenAt] ~= ops.OP_JUMP and ctx.deadReport then
						diag.emit(ctx, CODE["dead-code"], chosen, 0, ctx.deadName)
						ctx.deadHandled = true
					end
					break
				end
				if ctx.partial and ctx.stopInstr ~= 0 and instruction >= ctx.stopInstr then
					ctx.partialStopped = true
					break
				end
				instruction = instruction + 1
			end
			leave(ctx, b)
			if ctx.dead and ctx.deadReport and not ctx.deadHandled and b + 1 <= blockCount
				and env.arrived[b + 1] == 0 and ir.blocks[b + 1].predLen == 0
				and ir.blocks[b].predLen == 0 then
				local next = ir.blocks[b + 1].first
				local stop = ir.blocks[b + 1].last
				while next <= stop and ir.node[next] == 0 do next = next + 1 end
				-- Only a statement textually after the never-returning call is dead because of
				-- it; blocks of a closure body can be laid out next without following the call,
				-- and the body's own function node is not a statement.
				if next <= stop and ir.node[next] ~= ir.fnNode
					and (ctx.deadStart == 0 or ctx.tree == nil
						or ctx.tree:start(ir.node[next]) > ctx.deadStart) then
					diag.emit(ctx, CODE["dead-code"], ir.node[next], 0, ctx.deadName)
				end
			end
			if ctx.restart ~= 0 then
				local header = ctx.restart
				ctx.restart = 0
				restart(ctx, header)
				b = header
			else
				if ctx.partial and ctx.stopBlock ~= 0 and b >= ctx.stopBlock then
					ctx.partialStopped = true
					break
				end
				b = b + 1
			end
		end
	end
	if ctx.partialStopped then
		-- A target in a block no edge reached answers `never` without filling the whole body.
		local targetBlock = 0
		local low, high = 1, blockCount
		while low <= high do
			local middle = math.floor((low + high) / 2)
			local held = ir.blocks[middle]
			if held.last < ctx.targetInstr then low = middle + 1
			elseif held.first > ctx.targetInstr then high = middle - 1
			else targetBlock = middle; break end
		end
		if targetBlock ~= 0 and env.arrived[targetBlock] == 0 then
			ctx.typeOf[ctx.targetInstr] = store:neverType()
		end
		ctx.res.partial = true
		ctx.res.partialLimit = ctx.stopBlock
		ctx.res.partialLimitInstr = ctx.stopInstr ~= 0 and ctx.stopInstr or nil
		ctx.res.partialTarget = ctx.targetInstr
		return ctx.res
	end
	-- An instruction in a block no edge reached never runs: its result is `never`, so a slot
	-- query inside a branch a guard emptied answers the dead branch rather than a write union.
	local neverType = store:neverType()
	for block = 1, blockCount do
		-- An empty block has `first == 0`: it holds no instruction to mark.
		if env.arrived[block] == 0 and ir.blocks[block].first ~= 0 then
			local first = ir.blocks[block].first
			local last = ir.blocks[block].last
			for at = first, last do
				ctx.typeOf[at] = neverType
			end
		end
	end
	-- Inferred returns.
	ctx.retPrev = ctx.retMax
	ctx.res.returnCount = ctx.retVariadic and -1 or ctx.retMax
	ctx.res.implicitReturn = ctx.implicitReturn
	for index = 1, ctx.retMax do ctx.res.returnTypes[index] = ctx.retTypes[index] end
	-- Unused locals, skipping declarations in code that was never reached.
	for binding = 1, ctx.fn == 0 and ir.bindingCount or 0 do
		local held = ir.bindings[binding]
		local slot = held.slot
		local name = ir.text[held.name] or ""
		local literalInit = held.first > 1 and ir.op[held.first - 1] == ops.OP_CONST
		if slot ~= 0 and ctx.bindingReads[binding] == 0 and name ~= "" and name:sub(1, 1) ~= "_"
			and not name:match("^[A-Z_][A-Z0-9_]*$") and literalInit
			and held.flags & (ops.SLOT_PARAM | ops.SLOT_CAPTURED | ops.SLOT_LOOP) == 0
			and ir.slots[slot].flags & (ops.SLOT_CAPTURED | ops.SLOT_LOOP) == 0 then
			local reached = true
			for block = 1, blockCount do
				if held.first >= ir.blocks[block].first and held.first <= ir.blocks[block].last then
					reached = env.arrived[block] ~= 0
					break
				end
			end
			if reached then
				diag.emit(ctx, CODE["unused-local"], held.node, 0, held.name)
			end
		end
	end
	-- Missing return at the implicit exit.
	local record = ctx.fn ~= 0 and (ctx.ws.files[ctx.file]).skeleton.functions[ctx.fn] or nil
	local annotationReturns = record ~= nil and columns.annotationReturnCount(record) or 0
	local requiresValue = false
	-- `---@return T...` can give no values; a body ending without `return` does not miss it.
	if (annotationReturns > 0 or ctx.signatureGiven == 1) and ctx.signature ~= 0
		and not store:hasFlag(ctx.signature, FLAG.SPREAD) then
		for index = 1, store:vecCount(2, ctx.signature) do
			if isRequiredType(store, store:vecAt(2, ctx.signature, index)) then
				requiresValue = true
				break
			end
		end
	end
	-- A body the skeleton proved cannot fall through only leaves by raising; an annotation on
	-- it does not make the implicit exit a path that owes a value.
	if requiresValue and (record == nil or record.fallsOffEnd ~= false) then
		-- Only a fall-off return that actually ran counts. A block entered on an earlier path
		-- may carry the implicit return after a never-returning call killed this path: scanning
		-- reached blocks would report a missing return for code the call never falls out of.
		local implicit = ctx.implicitReturn
		if implicit and not ctx.dead then
			local signature = ctx.signature
			local declaredCount = store:vecCount(2, signature)
			local declaredFirst = declaredCount > 0 and store:vecAt(2, signature, 1)
				or store:nilType()
			local firstKind = store:kindOf(declaredFirst)
			if firstKind ~= KIND.never and firstKind ~= KIND.error and firstKind ~= KIND.unknown then
				diag.emit(ctx, CODE["missing-return"], ir.fnNode, ctx.hasReturn and 1 or 0,
					declaredFirst)
			end
		end
	end
	local reached = ffi.new("uint8_t[?]", ir.blockCount + 1)
	ffi.copy(reached, env.arrived, ir.blockCount + 1)
	ctx.res.blockReached = reached
	return ctx.res
end

--- Lower and check one inline literal body in the parent's frame.
---@param parent lye.check.Context
---@param closureInstr integer
---@param childFn integer
---@param childSig integer
---@param overrideParams integer[]|ffi.array<ffi.uint32_t>?
---@return lye.check.Result
--- The current type of a parent upvalue a child captures directly. A top-level callback can
--- capture a guarded upvalue through its enclosing function; that flow lives on the parent's
--- upvalue column, not on a body slot, so the slot lookup cannot answer it.
---@param parent lye.check.Context
---@param childIr lye.lower.Body
---@param up integer
---@return integer
local function noescapeUpvalue(parent, childIr, up)
	local declared = childIr.upvalues[up].decl
	local declStart = childIr.upvalues[up].declStart
	for index = 1, parent.ir.upvalueCount do
		local record = parent.ir.upvalues[index]
		if record.decl == declared or (declStart ~= 0 and record.declStart == declStart) then
			local value = parent.upCur[index]
			if value ~= 0 then return value end
		end
	end
	return 0
end

---@param parent lye.check.Context
---@param closureInstr integer
---@param childFn integer
---@param overrideParams integer[]?
---@param signatureOverride integer?
---@param noescape boolean?
---@return lye.check.Result
function run.checkChild(parent, closureInstr, childFn, overrideParams, signatureOverride, noescape)
	-- The provider's count: a Lua table knows its length, the inline closure scratch is an FFI
	-- column whose filled count the parent records.
	local overrideCount = recordContext(parent, childFn, overrideParams, signatureOverride, true)
	local tree = parent.tree
	local file = parent.ws.files[parent.file]
	local record = file and file.skeleton.functions[childFn]
	if not tree or not record then
		return result.new({ ws = parent.ws, file = parent.file, fn = childFn,
			ir = parent.ir, store = parent.store, options = parent.options }, 0, 8)
	end
	local node = parent.ir.c[closureInstr]
	local childIr = lower.body(tree, node)
	local child = contextAt(parent.depth + 1)
	-- The upvalue snapshot below writes the child's columns before `execute` runs; give it the
	-- body it is being sized for so the upvalue columns are checked against that body.
	child.ir = childIr
	child.parent = parent
	child.closureInstr = closureInstr
	child.paramOverride = overrideParams
	child.signatureOverride = signatureOverride
	-- A Lua table knows its written positions; the closure scratch is an FFI column, so its
	-- provider records how many entries it filled.
	child.paramOverrideCount = overrideCount
	child.openParams = parent.res.openParams ~= nil and parent.res.openParams[childFn] or nil
	child.upvalueOverride = nil
	sizeColumns(child, "upvalue", childIr.upvalueCount)
	-- Upvalue snapshot before the environment is replaced.
	for up = 1, childIr.upvalueCount do
		local declared = childIr.upvalues[up].decl
		local found = 0
		for slot = 1, parent.ir.slotCount do
			if parent.ir.slots[slot].decl == declared then found = slot; break end
		end
		if found ~= 0 then
			child.upAnnot[up] = parent.declared[found]
			local written = false
			for instruction = closureInstr + 1, parent.ir.instrCount do
				if parent.ir.op[instruction] == ops.OP_SETLOCAL
					and parent.ir.a[instruction] == found then
					written = true
					break
				end
			end
			local captured = 0
			if noescape and parent.cur[found] ~= 0 then
				-- A noescape callback reads the live environment at the call, so a write after
				-- the closure cannot stale it. This is the flow the call itself sees.
				captured = parent.cur[found]
			elseif not written and parent.cur[found] ~= 0 then
				-- The narrowed snapshot is kept when no write follows the closure (the TypeScript
				-- rule): a guard in the parent reaches a closure nothing can write after.
				captured = parent.cur[found]
			elseif parent.declared[found] ~= 0 then
				captured = parent.declared[found]
			else
				local declStart = childIr.upvalues[up].declStart
				local captureWrites = 0
				for captureIndex = 1, #file.skeleton.captures do
					local capture = file.skeleton.captures[captureIndex]
					if capture.declStart == declStart then
						captureWrites = #capture.writes
						break
					end
				end
				if captureWrites > 0 then
					captured = sig.captureOf(parent.ws, parent.file, declStart)
				end
			end
			if captured ~= 0 then
				child.upTypes[up] = captured
			else
				child.upTypes[up] = written and 0 or parent.cur[found]
			end
		else
			child.upAnnot[up] = 0
			local captured = noescape and noescapeUpvalue(parent, childIr, up) or 0
			child.upTypes[up] = captured ~= 0 and captured
				or sig.captureOf(parent.ws, parent.file, childIr.upvalues[up].declStart)
		end
	end
	for up = 1, childIr.upvalueCount do
		child.upCur[up] = child.upTypes[up] or 0
	end
	-- The shared environment (cur, scratch, pool, its counts) is about to be replaced by the
	-- child's `execute`; snapshot the parent's here so `restoreEnv` puts it back after. Without
	-- the save the child's sizing and buffers stay live for the parent's next edge.
	saveEnv(parent)
	local req = {
		ws = parent.ws, file = parent.file, fn = childFn, ir = childIr,
		store = parent.store, options = parent.options, tree = tree,
	}
	child.captureAt = 0
	child.captured = nil
	child.silent = parent.silent
	child.definitionQuiet = parent.definitionQuiet
	local ok, value = pcall(execute, child, req)
	restoreEnv(parent)
	parent.cur = env.cur
	parent.envEpoch = env.currentEpoch()
	if not ok then error(value, 0) end
	local children = parent.res.children --[[@as lye.check.Result[] ]]
	children[#children + 1] = value
	return value
end

--- Give a reused top-level context the parameters a request checks its body with. A literal's
--- contextual parameters (a callback's header types) live on the request; a context the pool
--- hands back still holds the previous body's.
---@param ctx lye.check.Context
---@param req lye.check.Request
---@return nil
local function applyRequestParams(ctx, req)
	ctx.parent = nil
	ctx.paramOverride = req.paramOverride
	ctx.paramOverrideCount = req.paramOverride ~= nil and #req.paramOverride or 0
	ctx.openParams = req.openParams
	ctx.signatureOverride = req.signatureOverride
end

---@param req lye.check.Request
---@return lye.check.Result
function run.body(req)
	if req.ws and req.file then sig.prepareBody(req.ws, req.file) end
	local ctx = contextAt(0)
	ctx.captureAt = 0
	ctx.captured = nil
	ctx.targetInstr = 0
	applyRequestParams(ctx, req)
	ctx.captureAt = 0
	ctx.captured = nil
	-- A definition file describes a library; its bodies are stubs, not code to check.
	-- A definition file's bodies are stubs: body-level findings (nil reads, missing returns,
	-- dead code) say nothing about a library. Pays that call arguments are still checked, and
	-- v2 kept that check, so only `type` survives the definition quiet here.
	ctx.definitionQuiet = req.tree ~= nil and req.tree.definition == true
	ctx.silent = false
	local result = execute(ctx, req)
	return result
end

--- The narrowed type of a captured slot at a CLOSURE instruction, recorded by the parent's own
--- check. The second result says whether the snapshot could answer: a slot whose binding does
--- not cover the instruction, or a body checked before snapshots existed, has none.
---@param res lye.check.Result
---@param slot integer
---@param instruction integer
---@return integer value
---@return boolean recorded
function run.captureAt(res, slot, instruction)
	local rowMap, columns = res.captureRow, res.captureColumn
	if rowMap == nil or columns == nil then return 0, false end
	local row = rowMap[instruction]
	if row == 0 then return 0, false end
	local column = columns[slot]
	if column == 0 then return 0, false end
	local firstAt, lastAt, values = res.captureFirst, res.captureLast, res.captureValues
	if firstAt == nil or lastAt == nil or values == nil then return 0, false end
	local first = firstAt[slot]
	if first == 0 or instruction < first or instruction > lastAt[slot] then
		return 0, false
	end
	return values[(row - 1) * res.captureColumns + column], true
end

---@param res lye.check.Result
---@param slot integer
---@param instruction integer
---@return integer
function run.slotTypeAt(res, slot, instruction)
	local req = res.req
	local ir = res.ir
	if ir == nil or req == nil then return 0 end
	local captureAt = instruction
	local ended = 0
	local before = 0
	for binding = 1, ir.bindingCount do
		local held = ir.bindings[binding]
		if held.slot == slot then
			if instruction >= held.first and instruction <= held.last then
				captureAt = instruction
				ended = 0
				before = 0
				break
			elseif held.last < instruction and held.last > ended then
				ended = held.last
			elseif held.first > instruction and (before == 0 or held.first < before) then
				before = held.first
			end
		end
	end
	-- Past the binding's last instruction the slot holds what that instruction left in it, not
	-- the state before it (the last instruction may be the binding's final write).
	if ended ~= 0 then captureAt = ended
	elseif before ~= 0 then captureAt = before end
	local ctx = queryContext()
	-- A replay must see the parameters the check saw, or a callback's locals read as `any`.
	applyRequestParams(ctx, req)
	ctx.captureAt = captureAt
	ctx.captureSlot = slot
	ctx.captured = nil
	ctx.captureAny = false
	ctx.captureAfter = ended ~= 0
	ctx.targetInstr = captureAt
	ctx.silent = true
	local ok, value = pcall(execute, ctx, req)
	ctx.silent = false
	ctx.captureAt = 0
	ctx.captureAfter = false
	ctx.targetInstr = 0
	if not ok then return 0 end
	local _ = value
	return ctx.captured or 0
end

--- The slot's environment immediately before an instruction, without requiring the slot's
--- binding to cover it. A marker after a branch sits before the continuation instruction; the
--- register may be rewritten by that instruction, so the answer is the state before its transfer.
---@param res lye.check.Result
---@param slot integer
---@param instruction integer
---@return integer
function run.slotTypeAtBefore(res, slot, instruction)
	local req = res.req
	local ir = res.ir
	if ir == nil or req == nil then return 0 end
	local captureAt = instruction
	if captureAt < 1 then captureAt = 1 elseif captureAt > ir.instrCount then captureAt = ir.instrCount end
	local ctx = queryContext()
	applyRequestParams(ctx, req)
	ctx.captureAt = captureAt
	ctx.captureSlot = slot
	ctx.captured = nil
	ctx.captureAny = true
	ctx.targetInstr = captureAt
	ctx.silent = true
	local ok, value = pcall(execute, ctx, req)
	ctx.silent = false
	ctx.captureAt = 0
	ctx.captureAny = false
	ctx.targetInstr = 0
	if not ok then return 0 end
	local _ = value
	return ctx.captured or 0
end



return run
