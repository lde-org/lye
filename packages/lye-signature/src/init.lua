--[[
	Public API of the signature layer. Every function is module-level; no closure is created on a
	query path.
]]

---@class lye.sig.ClassSourceMap
---@field [integer] integer[]?
---@field __built integer?

---@class lye.sig.ImportWriteRef
---@field file lye.FileId
---@field owner integer
---@field expr integer

---@class lye.sig.RequireClosure
---@field revision integer
---@field fileCount integer
---@field frontier integer[]
---@field visited table<integer, boolean>
---@field ordered integer[]
---@field levelCount integer
---@field done boolean

---@class lye.sig.WorkspaceCdefIndex
---@field index lye.sig.CdefIndex
---@field revision integer
---@field fileCount integer
---@field list integer[]

---@class lye.sig.FfiClosure
---@field revision integer
---@field fileCount integer
---@field list integer[]

---@class lye.sig.PackedEntry
---@field mtime number
---@field size integer
---@field contentHash number
---@field at integer
---@field len integer
---@field exportAt integer
---@field exportLen integer
---@field exportEmpty integer?
---@field classes string[]
---@field aliases string[]

---@class lye.sig.PackedWorkspace
---@field bytes string?
---@field pointer ffi.ptr<ffi.uint8_t>
---@field length integer
---@field keep unknown
---@field entries table<string, lye.sig.PackedEntry>
---@field typeNames table<string, string[]>

---@class lye.sig.CacheDep
---@field name string
---@field path string
---@field contentHash number
---@field exportKey string

---@class lye.sig.LocalSummaryCache
---@field revision integer
---@field [integer] integer

---@class lye.sig.ProvisionalSummaryCache
---@field revision integer
---@field unit unknown
---@field [integer] integer

---@class lye.sig.RelaxedType
---@field kind string
---@field size integer|nil
---@field align integer|nil
---@field unsigned boolean|nil
---@field fp boolean|nil
---@field union boolean|nil
---@field fields table<string, lye.sig.RelaxedType>|nil
---@field name string|nil
---@field target lye.sig.RelaxedType|nil
---@field elem lye.sig.RelaxedType|nil
---@field length integer|nil
---@field vla boolean|nil
---@field ref boolean|nil

---@class lye.sig.CdefIndexEntry
---@field blocks string
---@field list string[]?
---@field offsets integer[]?

---@class lye.sig.CdefAggregateName
---@field count integer
---@field type lye.sig.RelaxedType|nil

---@class lye.sig.CdefAggregateConstant
---@field count integer
---@field value integer
---@field unsigned boolean

---@class lye.sig.CdefAggregateSource
---@field path string
---@field block integer
---@field info { kind: string, union: boolean, complete: boolean, size: integer?, align: integer, vla: boolean }

---@class lye.sig.CdefAggregateTag
---@field sources lye.sig.CdefAggregateSource[]

---@class lye.sig.CdefAggregate
---@field names table<string, lye.sig.CdefAggregateName>
---@field constants table<string, lye.sig.CdefAggregateConstant>
---@field tags table<string, lye.sig.CdefAggregateTag>

---@class lye.sig.CdefReport
---@field block integer
---@field start integer
---@field stop integer
---@field message string

---@class lye.sig.CdefIndex
---@field byPath table<string, lye.sig.CdefIndexEntry>
---@field aggregate lye.sig.CdefAggregate?
---@field dirty boolean
---@field scanned boolean
---@field namesDirty boolean?

---@class lye.sig.CachePayload
---@field bytes string
---@field deps lye.sig.CacheDep[]
---@field typeOffset integer
---@field typeLength integer
---@field indexOffset integer
---@field indexLength integer
---@field installing boolean?

---@class lye.sig.ValidatedEntry
---@field hash number
---@field valid boolean

---@class lye.sig.Workspace
---@field classPrints table<integer, string>? what each class binding said when last built
---@field config lye.resolve.Config
---@field cacheDir string?
---@field store lye.types.Store
---@field revision integer
---@field frozen integer|nil revision at which the body phase closed its lazy inputs
---@field files { [lye.FileId]!: lye.sig.File }
---@field returnRowsByFunction table<integer, table<integer, integer[][]|false>>?
---@field fileCount integer
---@field fileByPath table<string, lye.FileId>
---@field typeIndex table<string, integer[]>
---@field typeNameIndex table<string, string[]>
---@field typeNameIndexScanned boolean
---@field ffiParsed table<integer, boolean>
---@field ffiNamespaces table<integer, lye.cdef.Namespace[]>
---@field ffiDeclared table<integer, table<string, unknown>>
---@field ffiReports table<integer, lye.sig.CdefReport[]>
---@field ffiReported table<integer, number>
---@field ffiFindingSet table<integer, string[]>
---@field cdefIndex lye.sig.CdefIndex?
---@field ffiLoaded table<integer, integer>
---@field ffiMetatype table<string, integer>
---@field classExtraFields table<integer, table<string, integer>>
---@field unitValues table<integer, integer>? a dynamic cycle unit's provisional member answers
---@field unitTentative table<integer, boolean>? rows computed from those answers this round
---@field lintTextCache table<integer, table<string, lye.sig.Lint[]>>?
---@field genericDefaultsCache table<integer, table<integer, { signatureHash: number, defaults: (table<string, integer>|false) }>>?
---@field prelude lye.sig.Prelude
---@field diagnostics lye.sig.Diagnostic[][]
---@field memo table<integer, table<integer, table<number, lye.sig.Entry>>>
---@field held integer[]
---@field classSource table<integer, integer>
---@field classSourceIds integer[]
---@field classSourceValues integer[]
---@field removedPaths table<string, lye.FileId>
---@field inputEpoch integer monotonically bumps when any signature input is stamped
---@field inputEpochs table<integer, integer> per-input-kind epoch counters
---@field classSetInputs table<integer, integer> per-name class-set input epoch counters
---@field classSetCache table<integer, { resolve: integer, typeName: integer, classSet: integer, set: { file: integer, class: integer, path: string }[] }>? class-set answers keyed by interned class name id
---@field fieldMemo {slots: ffi.array<lye_sig_field_memo_slot>, capacity: integer, mask: integer, count: integer}?
---@field classTableLookup boolean?
---@field instance integer
---@field instanceSuffix string
---@field persistedNamespace string
---@field classNamespace string
---@field declIds integer[]
---@field errorCycle integer
---@field errorUnknown integer
---@field errorCapped integer
---@field implicitAny integer
---@field softWork integer?
---@field strata lye.sig.StrataBuild?
---@field activeGenericApplications table<number, boolean>? applications being substituted
---@field holders lye.types.Holder[]
---@field heldHolder lye.types.Holder?
---@field ["private"] boolean?
---@field protectedRows table<integer, { rows: integer[][], scoped: integer[] }>?
---@field statusRows table<integer, { rows: integer[][], scoped: integer[] }>?
---@field returnRowTypes table<integer, integer[][]>?
---@field classDeclCache table<integer, table<string, integer>>?
---@field recorded { kind: integer, file: integer, subKey: number, key: string|number }[]?
---@field recordSeen table<integer, boolean>?
---@field diagVersion integer?
---@field diagVersionByFile table<integer, number>?
---@field ffiDisabled boolean?
---@field importProviders table<string, table<string, table<string, string[]>>>?
---@field classProviders table<string, table<string, string[]>>?
---@field importWrites table<string, table<string, table<string, lye.sig.ImportWriteRef[]>>>
---@field requireClosures table<integer, lye.sig.RequireClosure>?
---@field providerLoadDepth integer
---@field packed lye.sig.PackedWorkspace?
---@field statOf table<string, fs.Stat>?
---@field recomputePackedExports boolean?
---@field deferPackedAliases boolean?
---@field deferredAliasFiles integer[]?
---@field packedSkeletonOnly boolean?
---@field unpersisted integer[]?
---@field unpersistedSet table<integer, boolean>?
---@field validatedEntries table<string, lye.sig.ValidatedEntry>?
---@field checkCallMethods table<integer, { revision: integer, method: integer, signature: integer }>?
---@field strataGraph lye.sig.StrataGraph?
---@field strataOrder integer[]?
---@field strataOrderCount integer?
---@field localSummaryCache lye.sig.LocalSummaryCache?
---@field provisionalSummaryCache lye.sig.ProvisionalSummaryCache?
---@field classSources lye.sig.ClassSourceMap?
---@field classQueryKeys table<integer, { [1]: integer, [2]: number, [3]: integer?, [4]: integer? }|false>?
---@field deferredImports boolean?
---@field deferredRecomputeDepth integer?
---@field ffiClosures table<integer, lye.sig.FfiClosure>?
---@field ffiWorkspaceCdefs lye.sig.WorkspaceCdefIndex?
---@field memoRows lye.sig.MemoRows?
---@field classLearned table<integer, number>?
---@field edgeIndex lye.sig.StrataFileIndex?
---@field returnRowsByFunction table<integer, table<integer, integer[][]|false>>?

---@class lye.sig.ExportFacts
---@field kind string
---@field localName string?
---@field localIndex integer
---@field requireName string?
---@field tableIndex integer
---@field tableName string?
---@field fields string[]
---@field writes string[]

---@class lye.sig.File
---@field index lye.FileId
---@field path string
---@field canonicalPath string the key import writes are indexed by
---@field pathName integer
---@field tier lye.resolve.Tier
---@field text string? present for a document an editor or a check holds; a loaded file keeps only extracted facts
---@field cdefBlocks string[]? raw `ffi.cdef` blocks, in skeleton.cdefs order
---@field blankBodies table<integer, boolean>? functions whose body range holds only whitespace
---@field pendingPacked lye.sig.PackedEntry? entry of a packed file whose skeleton is not materialized yet
---@field packedPlaceholder boolean? true while `pendingPacked` is the only source of declarations
---@field store lye.types.Store
---@field contentHash number
---@field skeleton lye.skeleton.Skeleton
---@field typeNames string[] the type names it declares, for the name-to-file index
---@field declHash number
---@field moduleHash number
---@field learnHash number input hash of the candidate field writes `Q_LEARNED` reads
---@field fnHash number[]
---@field declChangedAt integer
---@field moduleChangedAt integer
---@field fnChangedAt integer[]
---@field fnByName table<string, integer>
---@field localByName table<string, integer>
---@field tableByName table<string, integer>
---@field classByName table<string, integer>
---@field classId integer[]
---@field aliasId integer[]
---@field declaredAliases table<string, integer>
---@field bodyPrepared boolean?
---@field removed boolean?
---@field typeEnumNames table<string, boolean>?
---@field classBlocks table<string, { uri: string, start: integer, stop: integer, lines: string }|false>?
---@field cachePayload lye.sig.CachePayload?
---@field cacheValidated boolean?
---@field cdefStamp integer?
---@field exportFacts lye.sig.ExportFacts?
---@field exportPathIndex table<string, integer>?
---@field exportPaths string[]?
---@field fnByOwnerGlobal table<string, integer>?
---@field importEntries { target: string, path: string, field: string, entry: lye.sig.ImportWriteRef }[]?
---@field learnedHash number?
---@field loadingPacked boolean?
---@field methodsByClassName table<string, table<string, integer>>?
---@field methodsByOwnerLocal table<integer, table<string, integer>>?
---@field methodsByOwnerGlobal table<string, table<string, integer>>?
---@field methodsByTable table<integer, table<string, integer>>?
---@field fnByStart table<integer, integer>?
---@field startToLocal table<integer, integer>?
---@field classLearned table<integer, number>?
---@field edgeIndex lye.sig.StrataFileIndex?

---@class lye.sig.Diagnostic
---@field code string
---@field file integer
---@field start integer
---@field stop integer
---@field message string
---@field kind integer
---@field subKey number
---@field severity integer?
---@field lint boolean?
---@field notes unknown

local signatureState = require("lye-signature.state")
local types = require("lye-types")
local columns = require("lye-skeleton.columns")
local annotate = require("lye-signature.annotate")
local compact = require("lye-signature.compact")
local context = require("lye-signature.context")
local declare = require("lye-signature.declare")
local ffiModule = require("lye-signature.ffi")
local fields = require("lye-signature.fields")
local lint = require("lye-signature.lint")
local module = require("lye-signature.module")
local pattern = require("lye-signature.pattern")
local persist = require("lye-signature.persist")
local prelude = require("lye-signature.prelude")
local query = require("lye-signature.query")
local selfTypes = require("lye-signature.self_type")
local soft = require("lye-signature.soft")
local strata = require("lye-signature.strata")
local workspace = require("lye-signature.workspace")
local written = require("lye-signature.written")

---@class lye.sig.InitApi
local sig = {}

--- Bind one class and its parents. Module level and explicit: `prepareBody` runs per body and a
--- closure here is an UCLO abort on the check path.
---@param ws lye.sig.Workspace
---@param fields { sourceOf: fun(ws: lye.sig.Workspace, id: integer, store: lye.types.Store): integer?, integer?, classFieldsFor: fun(ws: lye.sig.Workspace, file: integer, classIndex: integer): integer }
---@param store lye.types.Store
---@param seen table<integer, boolean>
---@param id integer
---@param depth integer
---@return nil
local function bindClassTree(ws, fields, store, seen, id, depth)
	if type(id) ~= "number" or id == 0 or depth > 8 or seen[id] then return end
	seen[id] = true
	local sourceFile, classIndex = fields.sourceOf(ws, id, store)
	if sourceFile ~= 0 then fields.classFieldsFor(ws, sourceFile --[[@as integer]], classIndex --[[@as integer]]) end
	local def = store:classDef(id)
	if def then
		for index = 1, #def.parentIds do
			bindClassTree(ws, fields, store, seen, def.parentIds[index] , depth + 1)
		end
	end
end

--- Bind every class and alias declaration of a file before a body reads them. A declaration row
--- exists from `declare`, but its body and parents are materialized lazily by the annotation
--- query; a body check reads the kernel directly, so it has to ask for the binding first.
---@param ws lye.sig.Workspace
---@param file integer
---@return nil
function sig.prepareBody(ws, file)
	local record = ws.files[file]
	if not record or record.bodyPrepared then return end
	local store = ws.store
	local seen = {}
	query.get(ws, query.Q_DECLS, file, 0)
	local skeleton = record.skeleton
	-- A record restored from the cache can hold the declaration query without having run the
	-- class declaration pass, so the id array is absent or short: 0 means "no class to bind" and
	-- `bindClass` returns on it, which is the same state a file with no classes is in.
	local classIds = record.classId
	for index = 1, #skeleton.classes do
		bindClassTree(ws, fields, store, seen, classIds[index] --[[@as integer]], 0)
	end
	for index = 1, #skeleton.aliases do
		query.get(ws, query.Q_ALIAS, file, index)
	end
	record.bodyPrepared = true
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@return integer
function sig.signatureOf(ws, file, fn)
	return query.get(ws, query.Q_SIG, file, fn)
end

---@type table<integer, table<integer, table<integer, boolean>>>
local tailActive = {}

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param position integer
---@return integer
local function returnOf(ws, file, fn, position)
	local record = (ws.files[file] --[[@as lye.sig.File]]).skeleton.functions[fn]
	local fromSignature = record ~= nil and columns.annotationReturnCount(record) > 0
	if not fromSignature and record ~= nil and record.className and record.name then
		local methodName = record.name:match("[.:]([^.:]+)$") or record.name
		local inherited = annotate.resolveInheritedCallable(
			ws, file, record, methodName, record.start, record.stop)
		if inherited ~= 0 then
			local count = ws.store:vecCount(2, inherited)
			if count > 0 and not (count == 1
				and ws.store:kindOf(ws.store:vecAt(2, inherited, 1)) == types.KIND.void) then
				fromSignature = true
			end
		end
	end
	if fromSignature then
		local signature = query.get(ws, query.Q_SIG, file, fn)
		local count = ws.store:vecCount(2, signature)
		if position > count then
			if ws.store:hasFlag(signature, types.FLAG.SPREAD) then return ws.store:anyType() end
			return ws.store:nilType()
		end
		return ws.store:vecAt(2, signature, position)
	end
	local entry = query.entry(ws, query.Q_RETURNS, file, fn)
	local value = query.get(ws, query.Q_RETURNS, file, fn)
	local count = query.entryExtraTotal(ws, entry)
	if count == 0 then return ws.store:nilType() end
	if position == 1 then return value ~= 0 and value or ws.store:nilType() end
	if count > 0 then
		if position > count then return ws.store:nilType() end
		local held = query.entryExtraHeld(ws, entry, position - 1)
		return held and ws.held[held] or ws.store:nilType()
	end
	-- Variadic tail: positions past the fixed part are the callee's later returns.
	local fixed = query.entryFixedCount(ws, entry)
	if position <= fixed then
		if position == 1 then return value ~= 0 and value or ws.store:nilType() end
		local held = query.entryExtraHeld(ws, entry, position - 1)
		return held and ws.held[held] or ws.store:nilType()
	end
	local tailFile, tailFn = query.entryTail(ws, entry)
	if tailFn ~= 0 then
		local tailPosition = position - fixed + 1
		-- A tail call contributes the callee's later returns. A triple already in progress is
		-- the cycle itself, whose least fixed point contributes nothing; if every branch is
		-- cyclic the union is `never`.
		local byFile = tailActive[tailFile]
		if byFile == nil then byFile = {}; tailActive[tailFile] = byFile end
		local byFn = byFile[tailFn]
		if byFn == nil then byFn = {}; byFile[tailFn] = byFn end
		if byFn[tailPosition] then return ws.store:neverType() end
		byFn[tailPosition] = true
		local ok, result = query.protect(returnOf, ws, tailFile, tailFn, tailPosition)
		byFn[tailPosition] = nil
		if not ok then error(result, 0) end
		return result
	end
	-- A tail this layer cannot name (a `select` or another forwarded value list) still answers
	-- position by position from the same expressions `soft.returnRows` reads.
	return soft.returnAtPosition(ws, file, fn, position)
end

--- The per-path result rows for one function body. The source is named directly, never by a
--- signature id: a signature id is interned by shape and several functions share it.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@return integer[][]?
function sig.returnRowsFor(ws, file, fn)
	ws.returnRowsByFunction = ws.returnRowsByFunction or {}
	local byFile = ws.returnRowsByFunction[file]
	if byFile == nil then byFile = {}; ws.returnRowsByFunction[file] = byFile end
	local held = byFile[fn]
	if held ~= nil then return held or nil end
	-- A row computed while a cycle unit's rounds run may depend on a provisional value. It is
	-- returned to the caller but not kept: the next round, or the reader after the unit commits,
	-- must derive it from committed values.
	local provisional = query.provisional(ws)
	-- Mark the computation in progress; a tail cycle then sees no rows instead of recursing.
	byFile[fn] = false
	local record = ws.files[file] and (ws.files[file] --[[@as lye.sig.File]]).skeleton and (ws.files[file] --[[@as lye.sig.File]]).skeleton.functions[fn]
	if not record then
		byFile[fn] = false
		return nil
	end
	local annotationReturns = columns.annotationReturnCount(record)
	-- An unannotated function's body rows are its actual answers: v2 correlates them too
	-- (`local at, to = pair()` narrows `to` from `if at`). A declaration's rows are filtered
	-- against it below.
	local rows = soft.returnRows(ws, file, fn)
	-- A declared row is the contract. A body row joins it only when every position is sound
	-- against that contract: a missing required value or an incompatible one discards the row.
	-- A missing optional position is nil, not the declaration's value, or sibling correlation
	-- would hand a caller a value the body did not return.
	if rows ~= nil and annotationReturns > 0 then
		local store = ws.store
		local kept = {}
		for rowIndex = 1, #rows do
			local row = rows[rowIndex]
			local sound = true
			for position = 1, annotationReturns do
				local declared = returnOf(ws, file, fn, position)
				local value = row[position]
				if value == nil or value == 0 then
					if declared == 0 or not store:containsNil(declared) then
						sound = false
						break
					end
					row[position] = store:nilType()
				else
					local valueKind = store:kindOf(value)
					if valueKind == types.KIND.any or valueKind == types.KIND.unknown then
						row[position] = declared
					elseif declared == 0 or not store:isAssignable(value, declared) then
						sound = false
						break
					end
				end
			end
			if sound then kept[#kept + 1] = row end
		end
		rows = #kept > 0 and kept or nil
	end
	if provisional then
		byFile[fn] = nil
	else
		byFile[fn] = rows or false
	end
	return rows
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param position integer
---@return integer
function sig.returnOf(ws, file, fn, position)
	return returnOf(ws, file, fn, position)
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@return integer
function sig.returnCount(ws, file, fn)
	local record = (ws.files[file] --[[@as lye.sig.File]]).skeleton.functions[fn]
	if record then
		local count = columns.annotationReturnCount(record)
		if count > 0 then
			if columns.annotationReturn(record, count):match("^%s*%.%.%.") then return -1 end
			return count
		end
	end
	local entry = query.entry(ws, query.Q_RETURNS, file, fn)
	query.get(ws, query.Q_RETURNS, file, fn)
	return query.entryExtraTotal(ws, entry)
end

---@param ws lye.sig.Workspace
---@param file integer
---@return integer
function sig.exportOf(ws, file)
	persist.materializeExport(ws, file)
	return module.exportOf(ws, file)
end



--- The workspace-wide class/alias name index. `setFile` patches it from each skeleton and the
--- packed cache seeds its persisted names. This read runs the lazy root scan first when it has
--- not happened; after that the table itself is exact.
---@param ws lye.sig.Workspace
---@return table<string, string[]>
function sig.buildNameIndex(ws)
	-- The static graph is built lazily by the first strata query after an input revision, so a
	-- file build never rebuilds the whole workspace's graph.
	sig.ensureTypeNames(ws)
	return ws.typeNameIndex
end

--- A batch consumer that registered every declaration it needs itself (the prelude snapshot)
--- marks the index complete, so no root walk scans an unrelated directory.
---@param ws lye.sig.Workspace
---@return nil
function sig.markTypeNamesScanned(ws)
	ws.typeNameIndexScanned = true
end

--- The eager type-name scan walks every root, so it waits for the first question that reads
--- the index. Opening a document only patches its own names into the index; a hover, a
--- definition or a diagnostics pass is what needs the rest.
---@param ws lye.sig.Workspace
---@return nil
function sig.ensureTypeNames(ws)
	if ws.typeNameIndexScanned or ws.private then return end
	fields.discoverTypeNames(ws)
end

--- The declaring file and class index of a class row, or 0,0.
---@param ws lye.sig.Workspace
---@param class integer
---@return integer file
---@return integer classIndex
function sig.classSourceOf(ws, class)
	return fields.sourceOf(ws, class, ws.store)
end

--- The casts a file writes: `---@cast name +T` and inline `--[[@as T]]`, with their type text
--- parsed into kernel ids. A checker applies them through `store:castTo`.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer? only casts owned by this function (0 for the chunk); nil for all
---@param atOffset integer? only inline casts whose expression span contains this offset
---@return { name: string?, offset: integer?, spec: string?, marker: string?, type: integer?, exprStart: integer?, exprStop: integer?, typeText: string? }[]
function sig.castsOf(ws, file, fn, atOffset)
	local record = ws.files[file]
	if not record or record.removed then return {} end
	local skeleton = record.skeleton
	local fileRecord = record
	---@param offset integer
	---@return integer
	local function castOwner(offset)
		local owner, ownerStart, ownerStop = 0, -1, math.huge
		for index = 1, #skeleton.functions do
			local held = skeleton.functions[index]
			if held.start <= offset and offset <= held.stop
				and (held.start > ownerStart or (held.start == ownerStart and held.stop < ownerStop)) then
				owner, ownerStart, ownerStop = index, held.start, held.stop
			end
		end
		return owner
	end
	---@param cast lye.skeleton.InlineCast
---@return boolean
local function includeInline(cast)
		local from, stop = cast.exprStart, cast.exprStop
		if atOffset ~= nil then
			return from ~= nil and stop ~= nil and from <= atOffset and atOffset <= stop
		end
		return fn == nil or castOwner(from or 0) == fn
	end
	---@param offset integer
---@return integer
local function enclosingFunction(offset)
		local functions = skeleton.functions
		local found, foundStart = 0, -1
		for index = 1, #functions do
			local held = functions[index]
			if held.start <= offset and offset <= held.stop and held.start > foundStart then
				found, foundStart = index, held.start
			end
		end
		return found
	end
	-- A cast written in a body may name that body's generics (and, in a method, its class's):
	-- `---@cast x T` inside `---@generic T` is a cast to the variable, not an unknown name.
	---@param text string
---@param start integer
---@param stop integer
---@param offset integer
---@return integer?
local function parseCast(text, start, stop, offset)
		local fn = enclosingFunction(offset)
		if fn == 0 then return context.parseFileText(ws, file, text, start, stop) end
		local parents = {}
		local parent = (skeleton.functions[fn] --[[@as lye.skeleton.Function]]).parent
		while parent and parent ~= 0 do
			parents[#parents + 1] = parent
			parent = skeleton.functions[parent] and skeleton.functions[parent].parent or 0
		end
		local frames = 0
		for index = #parents, 1, -1 do
local ancestor = skeleton.functions[parents[index]] --[[@as lye.skeleton.Function]]
				context.pushFrame(ws, file)
			frames = frames + 1
			if ancestor.className then
				local classIndex = fileRecord.classByName[ancestor.className]
					or fileRecord.classByName[ancestor.className:match("([^%.]+)$") or ""]
				local class = classIndex and skeleton.classes[classIndex] --[[@as lye.skeleton.Class?]]
				for genericIndex = 1, class and #(class --[[@as lye.skeleton.Class]]).generics or 0 do
					local generic = (class --[[@as lye.skeleton.Class]]).generics[genericIndex] --[[@as lye.skeleton.Generic]]
					context.addGeneric(ws.store:nameId(generic.name),
						ws.store:genericParam(generic.name, nil, generic.pack))
				end
				if class then
					local classType = fileRecord.classId and fileRecord.classId[classIndex] or 0
					if classType == 0 then classType = selfTypes.receiverClass(ws, file, ancestor) end
					selfTypes.addScope(ws, classType)
				end
			end
			for genericIndex = 1, columns.annotationGenericCount(ancestor) do
				local name, constraintText, _, pack = columns.annotationGeneric(ancestor --[[@as lye.skeleton.Function]], genericIndex)
				local constraint = 0
				if constraintText then constraint = context.parse(constraintText, ancestor.start, ancestor.stop) or 0 end
				context.addGeneric(ws.store:nameId(name),
					ws.store:genericParam(name, constraint ~= 0 and constraint or nil, pack))
			end
		end
		local held = skeleton.functions[fn] --[[@as lye.skeleton.Function]]
		context.pushFrame(ws, file)
		frames = frames + 1
		if held.className then
			local classIndex = fileRecord.classByName[held.className]
				or fileRecord.classByName[held.className:match("([^%.]+)$") or ""]
			local class = classIndex and skeleton.classes[classIndex] --[[@as lye.skeleton.Class?]]
			for genericIndex = 1, class and #(class --[[@as lye.skeleton.Class]]).generics or 0 do
				local generic = class.generics[genericIndex] --[[@as lye.skeleton.Generic]]
				context.addGeneric(ws.store:nameId(generic.name),
					ws.store:genericParam(generic.name, nil, generic.pack))
			end
			if class then
				local classType = fileRecord.classId and fileRecord.classId[classIndex] or 0
				if classType == 0 then classType = selfTypes.receiverClass(ws, file, held) end
				selfTypes.addScope(ws, classType)
			end
		end
		for genericIndex = 1, columns.annotationGenericCount(held) do
			local name, constraintText, _, pack = columns.annotationGeneric(held, genericIndex)
			local constraint = 0
			if constraintText then constraint = context.parse(constraintText, held.start, held.stop) or 0 end
			context.addGeneric(ws.store:nameId(name),
				ws.store:genericParam(name, constraint ~= 0 and constraint or nil, pack))
		end
		local id = context.parse(text, start, stop)
		for _ = 1, frames do context.popFrame() end
		return id
	end
	local out = {}
	for _, cast in ipairs(skeleton.casts or {}) do
		if atOffset == nil and (fn == nil or castOwner(cast.offset or 0) == fn) then
			local marker, typeText = cast.spec:match("^%s*([%+%-])%s*(.*)$")
			if not marker then typeText = (cast.spec:gsub("^%s+", "")) end
			local start, stop = cast.offset, cast.offset
			if typeText and typeText ~= "" then
				local sourceText = record.text or ""
				local found = sourceText:find(typeText, cast.offset + 1, true)
				if found ~= nil then start, stop = found - 1, found + #typeText - 2 end
			end
			local id = typeText and typeText ~= ""
				and parseCast(typeText, start, stop, cast.offset) or nil
			out[#out + 1] = { name = cast.name, offset = cast.offset, spec = cast.spec,
				marker = marker, type = id, typeText = typeText }
		end
	end
	for _, cast in ipairs(skeleton.inlineCasts or {}) do
		if includeInline(cast) then
			local id = parseCast(cast.typeText, cast.exprStart, cast.exprStop, cast.exprStart)
			out[#out + 1] = { exprStart = cast.exprStart, exprStop = cast.exprStop,
				type = id, typeText = cast.typeText }
		end
	end
	return out
end

---@param ws lye.sig.Workspace
---@param file integer
---@param localIndex integer
---@return integer
function sig.localOf(ws, file, localIndex)
	return query.get(ws, query.Q_LOCAL, file, localIndex)
end

--- The declared type of a workspace global: the prelude's when it has one, otherwise a global
--- some owned skeleton writes. Inferred global values are not stored by the skeleton, so such a
--- global is `any`; a missing name returns 0.
---@param ws lye.sig.Workspace
---@param name string
---@return integer
function sig.globalOf(ws, name)
	-- The answer scans every owned skeleton; record the workspace-wide global index as an input.
	query.get(ws, query.I_GLOBALS, 0, 0)
	local globals = ws.prelude.globals
	if globals ~= 0 then
		local found = ws.store:fieldOf(globals, name)
		if found then return found end
	end
	for index = 1, ws.fileCount do
		local file = ws.files[index]
		if file and not file.removed and file.tier == "owned" then
			local list = file.skeleton.globals
			for position = 1, #list do
				if (list[position] ).name == name then return ws.store:anyType() end
			end
		end
	end
	return 0
end

--- The union of the shallow types of every write to a captured declaration (decision 8).
---@param ws lye.sig.Workspace
---@param file integer
---@param declStart integer
---@return integer
function sig.captureOf(ws, file, declStart)
	local record = ws.files[file]
	if not record or record.removed then return 0 end
	local skeleton = record.skeleton
	-- A module local seen through a closure still takes the union of the enclosing writes too.
	for index = 1, columns.fileLocalCount(skeleton) do
		if columns.fileLocalStart(skeleton, index) == declStart then
			local id = query.get(ws, query.Q_LOCAL, file, index)
			if id ~= 0 then return ws.store:widenLiterals(id) end
		end
	end
	for index = 1, #skeleton.captures do
		local capture = skeleton.captures[index]
		if capture.declStart == declStart then
			local members, count, cycles = {}, 0, {}
			local cycleCount = 0
			local bareAny = 0
			for writeIndex = 1, #capture.writes do
				local owner = capture.owners[writeIndex] or 0
				local writeRoot = capture.writes[writeIndex]
				local typeId = writeRoot and writeRoot ~= 0 and soft.eval(ws, file, owner, writeRoot) or 0
				if typeId ~= 0 then
					local kind = ws.store:kindOf(typeId)
					if kind == types.KIND.error then
						-- A write reading the name it writes is a cycle, not a value: it does not
						-- poison the concrete writes the name also has.
						cycleCount = cycleCount + 1
						cycles[cycleCount] = typeId
					elseif kind == types.KIND.any then
						bareAny = typeId
					else
						count = count + 1
						members[count] = typeId
					end
				end
			end
			if count == 0 then
				if cycleCount > 0 then return assert(cycles[1]) end
				if bareAny ~= 0 then return bareAny end
				return ws.store:anyType()
			end
			return ws.store:widenLiterals(ws.store:union(members, #(members)))
		end
	end
	return 0
end

--- The type of a function-local declaration a nested closure captures, read from the declaring
--- function's local summary. A separately checked child body has no parent flow snapshot, so it
--- needs the annotation or table summary the declaration was written with rather than the raw
--- initializer the capture record carries. The declaration's enclosing function and initializer
--- identify the summary slot, so a shadowed same-named local is not chosen. Returns 0 when the
--- declaration is not a function-local capture or its summary has no type.
---@param ws lye.sig.Workspace
---@param file integer
---@param declStart integer
---@param declaration integer
---@param tree lye.Tree?
---@return integer
function sig.functionLocalCaptureOf(ws, file, declStart, declaration, tree)
	local record = ws.files[file]
	if not record or record.removed or tree == nil or declaration == 0 then return 0 end
	local rows = tree.declarations
	local row = rows ~= nil and rows[declaration] or nil
	local functionNode = row ~= nil and row.functionNode or 0
	if functionNode == 0 then return 0 end
	local skeleton = record.skeleton
	local parentStart = tree:start(functionNode)
	local parentFn = 0
	for index = 1, #skeleton.functions do
		if skeleton.functions[index].start == parentStart then parentFn = index; break end
	end
	if parentFn == 0 then return 0 end
	local capturedName, initExpr
	for index = 1, #(skeleton.captures or {}) do
		local capture = skeleton.captures[index]
		if capture.declStart == declStart then
			capturedName = capture.name
			initExpr = capture.writes and capture.writes[1] or nil
			break
		end
	end
	if capturedName == nil then return 0 end
	local parent = skeleton.functions[parentFn] --[[@as lye.skeleton.Function]]
	local candidate = 0
	for index = 1, columns.localCount(parent) do
		if columns.localName(parent, index) == capturedName then
			local held = columns.localInit(parent, index) or 0
			if initExpr ~= nil and held == initExpr then candidate = index; break end
			if candidate == 0 then candidate = index end
		end
	end
	if candidate == 0 then return 0 end
	return soft.localSummaryType(ws, file, parentFn, candidate)
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param name string
---@return integer
function sig.functionOperatorOf(ws, file, fn, name)
	local record = ws.files[file] and ws.files[file].skeleton.functions[fn]
	if not record then return 0 end
	local operatorCount = columns.annotationOperatorCount(record)
	for index = 1, operatorCount do
		local op, _, typeText = columns.annotationOperator(record, index)
		if op == name then
			return sig.typeOfText(ws, file, typeText, fn, record.start, record.stop)
		end
	end
	return 0
end

--- Whether a field name is one of the `ffi` calls the dialect types.
---@param name string
---@return boolean
function sig.ffiCallName(name)
	return ffiModule.callNames[name] == true
end

---@param ws lye.sig.Workspace
---@param file integer
---@param class integer
---@param name string
---@return integer
function sig.classOperatorOf(ws, file, class, name)
	local record = ws.files[file]
	if not record then return 0 end
	local classIndex = class
	local ownerFile = file
	local sourceFile, sourceClass = fields.sourceOf(ws, class, ws.store)
	if sourceFile ~= 0 then ownerFile, classIndex = sourceFile, sourceClass end
	local source = ws.files[ownerFile]
	if not source then return 0 end
	local classRecord = source.skeleton.classes[classIndex]
	if not classRecord then return 0 end
	local operators = classRecord.operators or {}
	for index = 1, #operators do
		if operators[index].op == name then
			return sig.typeOfText(ws, ownerFile, operators[index].typeText, 0,
				classRecord.start, classRecord.stop)
		end
	end
	-- A method is a field of the class table too: `Dog.woof` and `cue.C.m` are values an editor
	-- and a checker resolve through the same class binding.
	local method = fields.fieldOf(ws, ownerFile, classIndex, name)
	return method ~= 0 and method or 0
end

--- The function signature a class's `---@operator call` declares, or 0 when it has none. The
--- operand list and result are the parts the skeleton stored, read as one `fun(...)` type in the
--- class's own declaration context. A non-call operator's answer is its result type instead
--- (`classOperatorOf`).
---@param ws lye.sig.Workspace
---@param file integer
---@param class integer
---@return integer
function sig.classCallSignatureOf(ws, file, class)
	local classIndex = class
	local ownerFile = file
	local sourceFile, sourceClass = fields.sourceOf(ws, class, ws.store)
	if sourceFile ~= 0 then ownerFile, classIndex = sourceFile, sourceClass end
	local source = ws.files[ownerFile]
	if not source then return 0 end
	local classRecord = source.skeleton.classes[classIndex]
	if not classRecord then return 0 end
	local operators = classRecord.operators or {}
	for index = 1, #operators do
		local operator = operators[index]
		if operator.op == "call" then
			local params = operator.paramText or ""
			local result = operator.typeText or ""
			if result == "" then result = "unknown" end
			local text = "fun(" .. params .. "): " .. result
			return sig.typeOfText(ws, ownerFile, text, 0, classRecord.start, classRecord.stop)
		end
	end
	return 0
end

--- The first operand a class's `---@operator` declares, or 0 when it declares none. The operand
--- is what the other side of the expression is checked against.
---@param ws lye.sig.Workspace
---@param file integer
---@param class integer
---@param name string
---@return integer
function sig.classOperatorParamOf(ws, file, class, name)
	local classIndex = class
	local ownerFile = file
	local sourceFile, sourceClass = fields.sourceOf(ws, class, ws.store)
	if sourceFile ~= 0 then ownerFile, classIndex = sourceFile, sourceClass end
	local source = ws.files[ownerFile]
	if not source then return 0 end
	local classRecord = source.skeleton.classes[classIndex]
	if not classRecord then return 0 end
	local operators = classRecord.operators or {}
	for index = 1, #operators do
		local operator = operators[index]
		if operator.op == name then
			local text = operator.paramText or ""
			local first = text:match("^%s*([^,]+)")
			if not first then return 0 end
			return sig.typeOfText(ws, ownerFile, first, 0, classRecord.start, classRecord.stop)
		end
	end
	return 0
end

--- Function or class operator result by owner index/id.
---@param ws lye.sig.Workspace
---@param file integer
---@param owner integer
---@param name string
---@return integer
function sig.operatorOf(ws, file, owner, name)
	local record = ws.files[file]
	if record and owner >= 1 and owner <= #record.skeleton.functions then
		return sig.functionOperatorOf(ws, file, owner, name)
	end
	return sig.classOperatorOf(ws, file, owner, name)
end

---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@return integer
local function pushFunctionGenerics(ws, file, fn)
	local skeleton = (ws.files[file] --[[@as lye.sig.File]]).skeleton
	local parents = {}
	local parent = skeleton.functions[fn] and skeleton.functions[fn].parent or 0
	while parent and parent ~= 0 do
		parents[#parents + 1] = parent
		parent = skeleton.functions[parent] and skeleton.functions[parent].parent or 0
	end
	-- A method's body may name the generics of the class that declares it: `---@class Box<T>` with
	-- `---@return T` on a member is a promise about the instance's argument, so `T` is in scope
	-- inside the body too. Enclosing functions' classes are pushed with those functions.
	local fileRecord = ws.files[file] --[[@as lye.sig.File]]
	for index = #parents, 1, -1 do
		local ancestor = skeleton.functions[parents[index]] --[[@as lye.skeleton.Function]]
		context.pushFrame(ws, file)
		if ancestor.className then
		local classIndex = fileRecord.classByName[ancestor.className]
			or fileRecord.classByName[ancestor.className:match("([^%.]+)$") or ""]
		local class = classIndex and skeleton.classes[classIndex]
		if class then
			for genericIndex = 1, #class.generics do
				local generic = class.generics[genericIndex]
				context.addGeneric(ws.store:nameId(generic.name),
					ws.store:genericParam(generic.name, nil, generic.pack))
			end
			local classType = fileRecord.classId and classIndex and fileRecord.classId[classIndex] or 0
			if classType == 0 then classType = selfTypes.receiverClass(ws, file, ancestor) end
			selfTypes.addScope(ws, classType)
		end
		end
		local ancestorGenericCount = columns.annotationGenericCount(ancestor --[[@as lye.skeleton.Function]])
		for genericIndex = 1, ancestorGenericCount do
			local name, constraintText, _, pack = columns.annotationGeneric(ancestor --[[@as lye.skeleton.Function]], genericIndex)
			local constraint = 0
			if constraintText then constraint = context.parse(constraintText, ancestor.start, ancestor.stop) or 0 end
			context.addGeneric(ws.store:nameId(name),
				ws.store:genericParam(name, constraint ~= 0 and constraint or nil, pack))
		end
	end
	context.pushFrame(ws, file)
	local record = skeleton.functions[fn]
	if record then
		if record.className then
			local classIndex = fileRecord.classByName[record.className]
				or fileRecord.classByName[record.className:match("([^%.]+)$") or ""]
			local class = classIndex and skeleton.classes[classIndex] --[[@as lye.skeleton.Class?]]
			for genericIndex = 1, class and #(class --[[@as lye.skeleton.Class]]).generics or 0 do
				local generic = class.generics[genericIndex] --[[@as lye.skeleton.Generic]]
				context.addGeneric(ws.store:nameId(generic.name),
					ws.store:genericParam(generic.name, nil, generic.pack))
			end
			if class then
				local classType = fileRecord.classId and fileRecord.classId[classIndex] or 0
				if classType == 0 then classType = selfTypes.receiverClass(ws, file, record) end
				selfTypes.addScope(ws, classType)
			end
		end
		local writtenGenericCount = columns.annotationGenericCount(record)
		for index = 1, writtenGenericCount do
			local name, constraintText, _, pack = columns.annotationGeneric(record, index)
			local constraint = 0
			if constraintText then constraint = context.parse(constraintText, record.start, record.stop) or 0 end
			context.addGeneric(ws.store:nameId(name),
				ws.store:genericParam(name, constraint ~= 0 and constraint or nil, pack))
		end
	end
	return #parents
end



---@param ws lye.sig.Workspace
---@param file integer
---@param text string
---@param fn integer?
---@param start integer?
---@param stop integer?
---@return integer
function sig.typeOfText(ws, file, text, fn, start, stop)
	if not fn or fn == 0 then
		return (context.parseFileText(ws, file, text, start, stop) or ws.held[ws.errorUnknown]) --[[@as integer]]
	end
	local parents = pushFunctionGenerics(ws, file, fn) --[[@as integer]]
	local id = context.parse(text, start, stop) or ws.held[ws.errorUnknown]
	context.popFrame()
	for _ = 1, parents do context.popFrame() end
	return id --[[@as integer]]
end

--- Parse type text in a function's generic frame, reporting no finding, and answer nil when the
--- text is not a well-formed type. An inline cast uses this: a broken cast falls back to the
--- inner expression, and the body check reports the text at its own span.
---@param ws lye.sig.Workspace
---@param file integer
---@param text string
---@param fn integer
---@return integer? id
--- The declared default types of a function's generic parameters, parsed in its own generic
--- scope and cached until the function's signature hash changes. Nil when no generic has one.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@return table<string, integer>?
function sig.genericDefaults(ws, file, fn)
	local record = ws.files[file] and ws.files[file].skeleton
		and ws.files[file].skeleton.functions[fn] or nil
	if record == nil then return nil end
	local key = record.sigHash or 0
	local caches = ws.genericDefaultsCache
	if caches == nil then caches = {}; ws.genericDefaultsCache = caches end
	local byFile = caches[file]
	if byFile == nil then byFile = {}; caches[file] = byFile end
	local held = byFile[fn]
	if held ~= nil and held.signatureHash == key then
		return held.defaults or nil
	end
	local defaults, any = {}, false
	local count = columns.annotationGenericCount(record)
	if count > 0 then
		local parents = pushFunctionGenerics(ws, file, fn)
		for index = 1, count do
			local name, _, defaultText = columns.annotationGeneric(record, index)
			if name and defaultText and defaultText ~= "" then
				local id = context.parseQuiet(defaultText, record.start, record.stop)
				if id and id ~= 0 then
					defaults[name] = id
					any = true
				end
			end
		end
		context.popFrame()
		for _ = 1, parents do context.popFrame() end
	end
	byFile[fn] = { signatureHash = key, defaults = any and defaults or false }
	return any and defaults or nil
end

---@param ws lye.sig.Workspace
---@param file integer
---@param text string
---@param fn integer?
---@return integer?
function sig.parseTypeTextQuiet(ws, file, text, fn)
	if not fn or fn == 0 then
		-- Module-level text has no function frame of its own, but `parse` reads the current one:
		-- without pushing the file's, `parseQuiet` saw no store and answered nil. Every inline
		-- cast written at module level then fell back to its inner value, which is how a
		-- dependency's `local x = raw --[[@as T]]` became `any`.
		context.pushFrame(ws, file)
		local id = context.parseQuiet(text)
		context.popFrame()
		return id
	end
	local parents = pushFunctionGenerics(ws, file, fn)
	local id = context.parseQuiet(text)
	context.popFrame()
	for _ = 1, parents do context.popFrame() end
	return id
end

--- A function's yielded/returned value at `position` (the soft return list).
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param position integer?
---@return integer
function sig.yieldsOf(ws, file, fn, position)
	return sig.returnOf(ws, file, fn, position or 1)
end

--- Whether a class field is definitely present, and its type when it is.
---@param ws lye.sig.Workspace
---@param file integer
---@param class integer
---@param name string
---@return integer
function sig.classFieldPredicate(ws, file, class, name)
	local map = sig.classFieldsOf(ws, file, class)
	return map[name] or 0
end

--- The definite (non-optional) fields of a class type, keyed by name.
---@param ws lye.sig.Workspace
---@param file integer
---@param class integer
---@return table<string, integer>
function sig.classFieldsOf(ws, file, class)
	persist.materialize(ws, file)
	local binding = fields.bindForId(ws, class, ws.store)
	local fields = {}
	for index = 1, ws.store:fieldCount(binding) do
		local name = ws.store:fieldNameAt(binding, index)
		local id = ws.store:fieldTypeAt(binding, index)
		if not ws.store:isAssignable(ws.store:nilType(), id) then fields[name] = id end
	end
	return fields
end

--- Close the declarations this slice's files name before the body phase, then freeze the
--- workspace revision. Only the class-declaring files the slice's written annotations directly
--- name are loaded; a body query then hits verified memos, and any missed lazy loader clears
--- `frozen` on its input stamp, so correctness never depends on the preload being complete.
---@param ws lye.sig.Workspace
---@param files integer[]? file indexes this process will check; nil means every registered file
---@return nil
function sig.closeForBodies(ws, files)
	if ws.frozen ~= nil then return end
	sig.ensureTypeNames(ws)
	if files == nil then
		files = {}
		for index = 1, ws.fileCount do files[#files + 1] = index end
	end
	---@type string[]
	local referenced = {}
	---@type table<string, boolean>
	local queued = {}
	---@param path string?
---@return nil
local function queuePath(path)
		if path == nil or queued[path] or ws.removedPaths[path] ~= nil then return end
		queued[path] = true
		referenced[#referenced + 1] = path
	end
	---@param text string
---@return nil
local function scanTypeText(text)
		for name in text:gmatch("[%a_][%w_%.:%-]*") do
			local list = ws.typeNameIndex[name]
			if list ~= nil then
				for at = 1, #list do queuePath(list[at]) end
			end
		end
	end
	---@param built lye.skeleton.Skeleton?
---@return nil
local function scanSkeleton(built)
		if built == nil then return end
		local columns = built.columns
		if type(columns) == "table" then
			for _, column in pairs(columns) do
				if type(column) == "string" then
					scanTypeText(column)
				elseif type(column) == "table" then
					for at = 1, #column do
						local text = column[at]
						if type(text) == "string" then scanTypeText(text) end
					end
				end
			end
		end
		---@param list unknown
---@param depth integer
---@return nil
local function scanTypes(list, depth)
			if type(list) ~= "table" or depth > 4 then return end
			for key, value in pairs(list) do
				if type(value) == "string" then
					if type(key) == "number" or key == "type" or key == "typeText"
						or key == "constraintText" or key == "defaultText" or key == "paramText" then
						scanTypeText(value)
					end
				elseif type(value) == "table"
					and (type(key) == "number" or key == "fields" or key == "parents"
						or key == "generics" or key == "operators" or key == "writeTypes") then
					scanTypes(value, depth + 1)
				end
			end
		end
		scanTypes(built.classes, 0)
		for _, alias in ipairs(built.aliases or {}) do
			if type(alias.typeText) == "string" then scanTypeText(alias.typeText) end
		end
		for _, cast in ipairs(built.casts or {}) do
			if type(cast.spec) == "string" then scanTypeText(cast.spec) end
		end
		for _, cast in ipairs(built.inlineCasts or {}) do
			if type(cast.typeText) == "string" then scanTypeText(cast.typeText) end
		end
	end
	for index = 1, #files do
		local fileIndex = files[index]
		local record = ws.files[fileIndex]
		if record ~= nil and not record.removed then
			if record.skeleton == nil then persist.materialize(ws, fileIndex) end
			query.get(ws, query.Q_DECLS, fileIndex, 0)
			scanSkeleton(record.skeleton)
		end
	end
	table.sort(referenced)
	for index = 1, #referenced do
		local path = referenced[index]
		local fileIndex = ws.fileByPath[path]
		if fileIndex == nil then
			local loaded = persist.ensureFile(ws, path)
			fileIndex = loaded and loaded.index or nil
		end
		local record = fileIndex ~= nil and ws.files[fileIndex] or nil
		if record ~= nil and fileIndex ~= nil and not record.removed then
			if record.skeleton == nil then persist.materialize(ws, fileIndex) end
			query.get(ws, query.Q_DECLS, fileIndex, 0)
		end
	end
	ws.frozen = ws.revision
end

--- Rewrite holders before `types.compact`, then drop dead entries from the global store.
---@param ws lye.sig.Workspace
---@return nil
function sig.compactHeld(ws)
	ws.localSummaryCache = nil
	ws.provisionalSummaryCache = nil
	query.compactHeld(ws)
end

--- Unbind every declaration this workspace owns, so the field, parent and alias rows it bound
--- stop being roots and compaction can collect them. A dropped workspace must not be queried
--- again: its class and alias declarations are nameless until they are re-declared.
---@param ws lye.sig.Workspace
---@return nil
function sig.releaseDecls(ws)
	ws.localSummaryCache = nil
	ws.provisionalSummaryCache = nil
	-- A class row may survive this workspace (another live file still names it), so its unresolved
	-- field slots must stop calling back into a workspace whose store is being dropped.
	ws.store:clearLazyFields(ws)
	-- An alias row may survive this workspace too; its body is no longer this workspace's answer.
	annotate.releaseDecls(ws)
	local declIds = ws.declIds
	for index = 1, #declIds do ws.store:releaseDecl(declIds[index]) end
	ws.declIds = {}
end

--- Drop any per-file local stores at the end of a request. Files fall back to the workspace's
--- global store for later queries.
---@param ws lye.sig.Workspace
---@return nil
function sig.dropStores(ws)
	for index = 1, #ws.files do
		local file = ws.files[index]
		if file and file.store and file.store ~= ws.store then
			file.store:drop()
			file.store = ws.store
		end
	end
	sig.releaseDecls(ws)
end

-- Every module is loaded above; downward requires already point at lower layers. Register the
-- modules so a module that reaches upward (or calls the facade) uses the injected state instead
-- of closing a require cycle.
signatureState.register("init", sig)
signatureState.register("annotate", annotate)
signatureState.register("compact", compact)
signatureState.register("context", context)
signatureState.register("declare", declare)
signatureState.register("ffi", ffiModule)
signatureState.register("fields", fields)
signatureState.register("lint", lint)
signatureState.register("module", module)
signatureState.register("pattern", pattern)
signatureState.register("persist", persist)
signatureState.register("prelude", prelude)
signatureState.register("query", query)
signatureState.register("self_type", selfTypes)
signatureState.register("soft", soft)
signatureState.register("strata", strata)
signatureState.register("workspace", workspace)
signatureState.register("written", written)

return sig
