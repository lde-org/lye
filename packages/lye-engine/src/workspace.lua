--[[
	The query layer: open documents, apply edits, and answer the small facade the editor reads.

	A workspace owns one signature kernel (lye-resolve + lye-skeleton + lye-signature), one parse
	and one set of lowered and checked bodies per open document. An edit resumes the parse, patches
	the skeleton, refreshes the signature kernel, re-lowers and re-checks the bodies whose hashes
	moved, and publishes the diagnostics. The facade answers over that state.
]]

local ffi = require("ffi")
local parser = require("lye-parser")
local ast = require("lye-parser.ast")
local doc = require("lye-doc")
local skeleton = require("lye-skeleton")
local columns = require("lye-skeleton.columns")
local sig = require("lye-signature")
local query = require("lye-signature.query")
local sigCompact = require("lye-signature.compact")
local sigWorkspace = require("lye-signature.workspace")
local sigPersist = require("lye-signature.persist")
local sigFields = require("lye-signature.fields")
local sigLint = require("lye-signature.lint")
local sigSoft = require("lye-signature.soft")
local sigPrelude = require("lye-signature.prelude")
local sigFfi = require("lye-signature.ffi")
local sigModule = require("lye-signature.module")
local resolve = require("lye-resolve")
local Uri = require("lye-resolve.uri")
local env = require("env")
local types = require("lye-types")
local typesAccess = require("lye-types.access")
local lower = require("lye-lower")
local lowerResume = require("lye-lower.resume")
local ops = require("lye-lower.ops")
local docPlatform = require("lye-doc.platform")
local checkBody = require("lye-check.body")
local checkRun = require("lye-check.run")
local checkResult = require("lye-check.result")
local checkCalls = require("lye-check.calls")
local capture = require("lye-check.capture")
local typeOfAt, slotEntryAt = checkResult.typeOfAt, checkResult.slotEntryAt
local diag = require("lye-check.diag")
local orderOps = require("lye-engine.order")
local diagnostics = require("lye-engine.diagnostics")
local mergeDiagnostics, signatureDiagnostics = diagnostics.merge, diagnostics.signature
local preludeBytes = require("lye-prelude")
---@class lye.engine.FacadeHooks
---@field install fun(result: lye.engine.Result): lye.engine.Result
---@field invalidate fun(result: lye.engine.Result): nil
---@field forget fun(result: lye.engine.Result, ...: string): nil
---@type lye.engine.FacadeHooks?
local facadeHooks = nil
---@type (fun(workspace: lye.engine.Workspace): nil)?
local forgetHook = nil

-- The kernel's explicit check option: a test or guard-page run turns it on; a bench never pays.
local TEST_SETUP = package.loaded["lye-lexer.testing.setup"] --[[@as { checkIds: boolean? }?]]
local CHECK_STATE = TEST_SETUP ~= nil and TEST_SETUP.checkIds == true

local KIND = ast.KIND

---@class lye.engine.Profile
---@field lower number[]
---@field capture number[]
---@field checkRun number[]
---@field record number[]
---@field nodeTypes number[]
---@field parse number[]
---@field annotations number[]
---@field skeleton number[]
---@field setFile number[]
---@field publish number[]
---@field dirty number[]
---@field check number[]
---@field diagnostics number[]
---@field sigDiag number[]

---@class lye.engine.Options
---@field root string? absolute workspace root
---@field prelude string|lye.engine.Prelude? signature prelude bytes
---@field cacheDir string?
---@field ffi boolean?
---@field strict boolean?
---@field severities table<string, integer>?
---@field target { os: string, arch: string }?
---@field uri string? default document URI
---@field workspace string[]? other sources visible to the document
---@field modules (fun(name: string): string?)?
---@field isDefinition boolean?
---@field deferContextClosure boolean?
---@field deferClosures boolean?
---@field ["private"] boolean?
---@field plugins (string|{ name: string })[]?

---@class lye.engine.DocumentOptions
---@field root string?
---@field uri string?
---@field target { os: string, arch: string }?
---@field strict boolean?
---@field severities table<string, integer>?
---@field cacheDir string?
---@field enginePrelude string?
---@field engineModules (fun(name: string): string?)?
---@field engineFFI boolean?
---@field engineEdit { start: integer, delete: integer, text: string }?
---@field incremental boolean?
---@field from integer?
---@field deferChecks boolean?
---@field isDefinition boolean?
---@field reuse boolean?
---@field rebase boolean?
---@field counters table<string, number>?

---@class lye.engine.Diagnostic
---@field code string
---@field codeId integer? numeric id of `code`, used only to deduplicate
---@field message string
---@field severity integer
---@field start integer
---@field stop integer
---@field data table<string, unknown>? structured values an editor action reads, preserved by the LSP
---@field notes { kind: string, text: string }[]?

---@class lye.engine.Variable
---@field initializer integer?
---@field evolvedType integer?
---@field id integer
---@field declaration lye.Declaration
---@field name string
---@field qualifier string?
---@field start integer
---@field stop integer
---@field references integer[]
---@field assignments { at: integer, start: integer?, type: integer? }[]
---@field declared boolean
---@field declaredType integer?
---@field node integer
---@field fnIndex integer?
---@field paramIndex integer?
---@field localIndex integer?
---@field scope lye.engine.Scope

---@class lye.engine.Scope
---@field id integer
---@field start integer
---@field stop integer
---@field depth integer
---@field parent lye.engine.Scope?
---@field variables table<string, lye.engine.Variable[]>
---@field children lye.engine.Scope[]?

--- One signature read a check made, and the structural key it answered with.
---@class lye.engine.Dependency
---@field kind integer
---@field file integer
---@field subKey number
---@field key string|number?
---@field version number? the revision the answer last changed at, when its key can stand still

---@class lye.engine.Touch
---@field start integer
---@field stop integer
---@field instruction integer
---@field op integer
---@field a integer
---@field blockStop integer?
---@field synthetic boolean?

---@class lye.engine.BodyCheck
---@field fn integer
---@field node integer the function node in the tree this body was checked against
---@field tree lye.Tree the tree whose instruction layout the result's columns have
---@field functionId string? the skeleton function's stable id, nil for the chunk
---@field instrCount integer how many instructions the result's columns hold
---@field stale boolean? the function no longer exists unchanged in the current tree
---@field start integer
---@field stop integer
---@field bodyHash number
---@field sigHash number the function's skeleton signature hash this check was produced for
---@field signatureEpoch number
---@field dependencies lye.engine.Dependency[]
---@field touches lye.engine.Touch[][] per binding, sorted by source start
---@field result lye.check.Result
---@field nodeTypes ffi.array<ffi.int32_t> int32 type per subtree node, offset by nodeFirst
---@field nodeFirst integer
---@field nodeTypeCount integer
---@field holders lye.types.Holder[]? type columns compaction rewrites in place
---@field ir lye.lower.Body? the lowering this check was produced from
---@field checkpoints table<unknown, unknown>[]? resumable states recorded during the check
---@field compaction integer? global store compaction generation
---@field upInputs integer[]? capture-input vector the check was produced for
---@field upInputCount integer? words in `upInputs`
---@field localWrites integer[]? the body's SETLOCAL instructions, in order, for `closureWrites`
---@field diagnostics lye.engine.Diagnostic[]?
---@field capturesUnverified boolean?
---@field paramOverride integer[]?
---@field signatureOverride integer[]?
---@field editLog { start: integer, stop: integer, delta: integer }[]?
---@field globalReads { name: string, start: integer }[]?
---@field instructionBlock table<integer, integer>?
---@field instructionStarts ffi.array<ffi.uint32_t>?
---@field instructionOrder ffi.array<ffi.uint32_t>?
---@field instructionTree lye.Tree?
---@field instructionNode integer?
---@field declarationSlotMap table<integer, integer>?
---@field declarationKeys ffi.array<ffi.uint32_t>?
---@field declarationSlots ffi.array<ffi.uint32_t>?
---@field declarationBindings ffi.array<ffi.uint32_t>?
---@field declarationOrder ffi.array<ffi.uint32_t>?
---@field declarationCount integer?
---@field nodeKeys ffi.array<ffi.uint32_t>?
---@field nodeSlots ffi.array<ffi.uint32_t>?
---@field nodeBindings ffi.array<ffi.uint32_t>?
---@field nodeOrder ffi.array<ffi.uint32_t>?
---@field nodeCount integer?
---@field bindingSlotKeys ffi.array<ffi.uint32_t>?
---@field bindingSlotIndexes ffi.array<ffi.uint32_t>?
---@field bindingSlotFirst ffi.array<ffi.uint32_t>?
---@field bindingSlotLast ffi.array<ffi.uint32_t>?
---@field bindingSlotOrder ffi.array<ffi.uint32_t>?
---@field bindingSlotCount integer?
---@field upvalueDeclKeys ffi.array<ffi.uint32_t>?
---@field upvalueDeclValues ffi.array<ffi.uint32_t>?
---@field upvalueDeclOrder ffi.array<ffi.uint32_t>?
---@field upvalueDeclCount integer?
---@field upvalueStartKeys ffi.array<ffi.uint32_t>?
---@field upvalueStartValues ffi.array<ffi.uint32_t>?
---@field upvalueStartOrder ffi.array<ffi.uint32_t>?
---@field upvalueStartCount integer?
---@field upvalueTouchUp ffi.array<ffi.uint32_t>?
---@field upvalueTouchStart ffi.array<ffi.uint32_t>?
---@field upvalueTouchStop ffi.array<ffi.uint32_t>?
---@field upvalueTouchInstruction ffi.array<ffi.uint32_t>?
---@field upvalueTouchOrder ffi.array<ffi.uint32_t>?
---@field upvalueTouchCount integer?
---@field upvalueWriteByDecl table<integer, integer>?
---@field upvalueWriteByStart table<integer, integer>?
---@field upvalueScratch integer[]?
---@field slotFirstTypes ffi.array<ffi.int32_t>?
---@field upDecls { decl: integer, declStart: integer, name: string? }[]?
---@field closureAt table<integer, integer>?
---@field closureWrites table<integer, table<integer, boolean>>?
---@field captureElsewhere table<integer, boolean>?
---@field nodeTypesStale boolean?

---@class lye.engine.File
---@field uri string
---@field ws lye.engine.Workspace
---@field path string
---@field text string
---@field tree lye.Tree the folded tree the checker and soft evaluation read
---@field resumeTree lye.Tree the unfolded parse the incremental parser resumes from
---@field tokens lye.lexer.Tokens?
---@field platformInactive lye.platform.Inactive[]? ranges this target cannot run
---@field annotations lye.doc.File
---@field skeleton lye.skeleton.Skeleton
---@field sigFile lye.sig.File
---@field lintDiagnostics lye.sig.Diagnostic[]
---@field store lye.types.Store
---@field variables lye.engine.Variable[]? built on first facade read
---@field byStart table<integer, lye.engine.Variable>? built on first facade read
---@field scopes lye.engine.Scope[]? built on first facade read
---@field declarationNode table<integer, integer>
---@field functionIndexByNode table<integer, integer>
---@field functionIndexById table<string, integer>
---@field localByStart table<integer, integer>
---@field functionNodeByIndex integer[]
---@field checks table<integer, lye.engine.BodyCheck>
---@field chunkCheck lye.engine.BodyCheck?
---@field diagnostics lye.engine.Diagnostic[]
---@field metadataDirty boolean
---@field metadataBuilt boolean
---@field result lye.engine.Result
---@field annotationTypesText table<integer, string>?
---@field byId table<integer, lye.engine.Variable>?
---@field captureByStart table<integer, lye.skeleton.Capture>?
---@field checkPending boolean?
---@field bodiesReleased boolean?
---@field contentHash number?
---@field isDefinition boolean?
---@field lastEdit { start: integer, stop: integer, delta: integer }?
---@field pendingChunk lye.engine.BodyCheck|boolean?
---@field pendingDirty table<integer, boolean>?
---@field pendingList integer[]?
---@field pendingPos integer?
---@field platformNames table<string, boolean>?
---@field previousChecks table<integer, unknown>?
---@field removed boolean?
---@field scopeOrder integer[]?
---@field sigDiagFrom integer?
---@field sigDiagShift integer?
---@field sigDiagSource lye.sig.File?
---@field sigDiagTextHash number?
---@field sigDiagVersion number?
---@field sigDiagnostics lye.engine.Diagnostic[]?

---@class lye.engine.Result
---@field parser lye.Tree
---@field tokens lye.lexer.Tokens
---@field byStart table<integer, lye.engine.Variable>?
---@field variables lye.engine.Variable[]?
---@field scopes lye.engine.Scope[]?
---@field callTypes table<integer, integer>?
---@field signatures table<string, lye.engine.Signature>?
---@field diagnostics lye.engine.Diagnostic[]
---@field inferCtx unknown?
---@field facadeParts table<string, boolean>?
---@field callTypes table<integer, integer>?
---@field methods table<integer, unknown>?
---@field module integer?
---@field file lye.engine.File?
---@field workspace lye.engine.Workspace?
---@field ws lye.engine.Workspace
---@field byId table<integer, lye.engine.Variable>?
---@field doc lye.doc.File?
---@field source string?
---@field declarationNames table<string, boolean>?
---@field foreignNames table<string, boolean>?
---@field requiredModules table<string, boolean>?
---@field requires table<integer, unknown>?
---@field declared table<integer, unknown>?
---@field items table<integer, unknown>?
---@field stored table<integer, unknown>?
---@field arenaRows integer?
---@field returnTypes integer[]?
---@field isDefinition boolean?
---@field captureUpvalues table<integer, { decl: integer, declStart: integer, type: integer }[]>?
---@field captureValues ffi.array<ffi.uint32_t>?
---@field captureValueCount integer?
---@field overrideParams table<integer, integer[]>?
---@field overrideSignature table<integer, integer[]>?
---@field bindExit table<integer, integer>?
---@field bindExitMax integer?
---@field slotEntry ffi.array<ffi.int32_t>?
---@field upWrite ffi.array<ffi.uint32_t>?
---@field typeOf ffi.array<ffi.int32_t>?
---@field blockReached ffi.array<ffi.uint8_t>?
---@field instrCount integer?
---@field ir lye.lower.Body?
---@field req table<string, unknown>?
---@field text table<integer, string>?
---@field strings string[]?
---@field store lye.types.Store?
---@field checkpoints table<unknown, unknown>[]?

---@class lye.engine.Workspace
---@field opts lye.engine.Options
---@field ["private"] boolean?
---@field config lye.resolve.Config
---@field sig lye.sig.Workspace
---@field files table<string, lye.engine.File>
---@field fileOrder lye.engine.File[]
---@field lastEpoch number
---@field diagnosticsByUri table<string, lye.engine.Diagnostic[]>
---@field checkOptions lye.check.Options
---@field profile lye.engine.Profile? phase timings for tools, nil in the editor
---@field checking integer? nesting depth of body checks in progress
---@field checkingFns table<integer, integer>? how many checks per function body are in progress
---@field retained table<string, { dependencies: lye.engine.Dependency[] }> what each closed file's checks read
---@field checkPass integer? the last check-pass id handed out
---@field checkCursor integer? the next file/unit index `checkStep` walks
---@field activePass table<integer, integer>? pass id of each function body being checked
---@field blockedChecks table<integer, table<integer, lye.engine.BodyCheck>>? blocked child checks, by pass
---@field blockedBuilds integer? blocked child checks built, for the retention test/tooling
---@field blockedReused integer? blocked child checks answered from the pass scratch
local Workspace = {}
Workspace.__index = Workspace

local workspace = {}

---@param hooks lye.engine.FacadeHooks
---@return nil
function workspace.setFacade(hooks)
	facadeHooks = hooks
end

---@param hook (fun(workspace: lye.engine.Workspace): nil)?
---@return nil
function workspace.setForget(hook)
	forgetHook = hook
end

-- Long sessions open and close many documents. Signature workspaces hold global ids in their
-- query memo; compaction rewrites every live holder, so every live signature workspace must be
-- registered here before `types.compact` runs.
---@type table<lye.engine.Workspace, boolean>
local liveWorkspaces = setmetatable({}, { __mode = "k" })
local openStores = 0
local pendingCompactions = 0
local COMPACT_EVERY = tonumber(os.getenv("LYE_COMPACT_EVERY") or "") or 64

-- Recorded body dependencies name global name ids too (a module name, a field key, a class id).
-- They live on the body records, outside the signature memo, so compaction brackets them itself:
-- the text is captured before `types.compact` renumbers the table and the key rebuilt after it.
-- Parallel arrays keep the capture allocation-free.
---@type lye.engine.Dependency[]
local depEntry = {}
---@type (lye.sig.Workspace?)[]
local depSignature = {}
---@type integer[]
local depKind = {}
---@type integer[]
local depIndex = {}
---@type (string|false)[]
local depText = {}
local depCount = 0

---@param body (lye.engine.BodyCheck|{ dependencies: lye.engine.Dependency[] })?
---@param signatureWorkspace lye.sig.Workspace
---@return nil
local function captureBodyDependencies(body, signatureWorkspace)
	local dependencies = body and body.dependencies
	if dependencies == nil then return end
	for index = 1, #dependencies do
		local held = dependencies[index]
		if sigCompact.isBodyNameKind(held.kind, held.file) then
			depCount = depCount + 1
			depEntry[depCount] = held
			depSignature[depCount] = signatureWorkspace
			depKind[depCount] = held.kind
			local text, part = sigCompact.bodyNameOf(signatureWorkspace, held.kind, held.file,
				held.subKey)
			depIndex[depCount] = part or 0
			-- A name with no text left cannot be rebuilt; the dependency records that by having
			-- no key, and `dependenciesChanged` recomputes the body instead of validating it.
			depText[depCount] = text or false
		end
	end
end

---@param workspace lye.engine.Workspace
---@return nil
local function captureWorkspaceDependencies(workspace)
	local signatureWorkspace = workspace.sig
	local files = workspace.files
	if signatureWorkspace == nil or files == nil then return end
	for _, file in pairs(files) do
		captureBodyDependencies(file.chunkCheck, signatureWorkspace)
		local checks = file.checks
		if checks ~= nil then
			for _, body in pairs(checks) do captureBodyDependencies(body, signatureWorkspace) end
		end
	end
	local retained = workspace.retained
	if retained ~= nil then
		for _, held in pairs(retained) do captureBodyDependencies(held, signatureWorkspace) end
	end
end

---@return nil
local function rewriteBodyDependencies()
	for index = 1, depCount do
		local held = assert(depEntry[index])
		local text = assert(depText[index])
		local signature = assert(depSignature[index])
		local kind = assert(depKind[index])
		local part = assert(depIndex[index])
		if not text then
			held.subKey = 0
			held.key = nil
		else
			held.subKey = sigCompact.bodyKeyOf(signature, kind, part, text)
		end
		depEntry[index], depSignature[index], depText[index] = nil, nil, nil
	end
	depCount = 0
end

--- Renumber the global store when no local store is live. Every engine signature workspace is
--- asked to rewrite its memo first; the kernel then rewrites the registered holder ids.
---@return nil
local function invalidateFacade()
	for signatureWorkspace in pairs(liveWorkspaces) do
		local files = signatureWorkspace.files
		if files ~= nil then
			for _, file in pairs(files) do
				file.metadataDirty = true
				file.metadataBuilt = false
				file.variables = nil
				file.byStart = nil
				file.byId = nil
				file.scopes = nil
				local result = file.result
				if result ~= nil and facadeHooks ~= nil then facadeHooks.invalidate(result) end
			end
		end
	end
end

--- Drop the resumable body snapshots a live document kept. Their columns are raw type ids from
--- before the renumber, so no snapshot can be restored into the compacted store.
---@param file lye.engine.File
---@return nil
local function dropCheckpoints(file)
	if file.chunkCheck ~= nil then file.chunkCheck.checkpoints = nil end
	for _, body in pairs(file.checks) do body.checkpoints = nil end
	local stash = file.previousChecks
	if stash ~= nil then
		for _, held in pairs(stash) do
			if held.body ~= nil then held.body.checkpoints = nil end
		end
	end
end

--- Renumber the global store now. Compaction runs only between requests; a kernel error is a
--- bug in the engine, so it propagates instead of leaving the old rows live forever.
--- This is the one compaction entry point: it renumbers every holder, drops the state that
--- cannot be remapped, and resets the per-depth pools that carried old ids.
---@return nil
local compactionGeneration = 0
local function compactNow()
	-- Three passes: the signature memo keys and the recorded body dependency keys carry global
	-- name ids, and `types.compact` renumbers those names. Snapshot the keys before the renumber
	-- and rebuild them after it, or a later query reads the old id as a different name (or none).
	for signatureWorkspace in pairs(liveWorkspaces) do
		local ws = signatureWorkspace.sig
		if ws ~= nil then
			sig.compactHeld(ws)
			sigCompact.beginNames(ws)
		end
		captureWorkspaceDependencies(signatureWorkspace)
	end
	compactionGeneration = compactionGeneration + 1
	-- The checker, lowerer and soft evaluator reuse contexts and columns across documents. Those
	-- arrays hold type ids that cannot be remapped, so they must not outlive the renumber. No
	-- check is live: compaction runs between requests.
	checkBody.resetAll()
	lower.resetState()
	sigSoft.release()
	for signatureWorkspace in pairs(liveWorkspaces) do
		local files = signatureWorkspace.files
		if files ~= nil then
			for _, file in pairs(files) do dropCheckpoints(file) end
		end
	end
	local rowMap, declMap = types.compact()
	rewriteBodyDependencies()
	for signatureWorkspace in pairs(liveWorkspaces) do
		if signatureWorkspace.sig ~= nil then
			sigCompact.finishNames(signatureWorkspace.sig, rowMap, declMap)
		end
	end
	sigPrelude.refreshAll()
	pendingCompactions = 0
	invalidateFacade()
end

---@return boolean
local function compactStore()
	if pendingCompactions < COMPACT_EVERY then return false end
	compactNow()
	return true
end

---@param options lye.engine.Options
---@return lye.check.Options
local function checkOptions(options)
	local target = options.target or { os = "Linux", arch = "x64" }
	---@type lye.check.Options
	local built = {
		strict = options.strict == true,
		severities = options.severities or {},
		platform = {
			os = types.global:stringLiteral(target.os or "Linux"),
			arch = types.global:stringLiteral(target.arch or "x64"),
		},
		-- The editor checks a literal when a hover or diagnostic needs its body. The direct
		-- corpus checker keeps the eager child because its result is the published answer.
		deferContextClosure = options.deferContextClosure ~= false,
		deferClosures = options.deferClosures ~= false,
	}
	return built
end

---@param options lye.engine.Options
---@return number
local function epoch(options)
	local value = options.strict and 1 or 0
	local target = options.target or { os = "Linux", arch = "x64" }
	value = (value * 33 + #(target.os or "Linux")) % 2 ^ 52
	value = (value * 33 + #(target.arch or "x64")) % 2 ^ 52
	return value
end

---@class lye.engine.Constructor
local constructor = {}

---@param opts lye.engine.Options?
---@return lye.engine.Workspace
function workspace.new(opts)
	opts = opts or {}
	-- The working directory is the OS's spelling, and a relative root is read from it; lye's own
	-- spelling is the one `Uri.toPath` writes.
	local cwd = Uri.toPath(env.cwd() or "/")
	local root = Uri.toPath(opts.root or cwd)
	if not Uri.isAbsolute(root) then root = (cwd == "/" and "" or cwd) .. "/" .. root end
	local config = resolve.config(root)
	config.modules = opts.modules
	config.platformTarget = opts.target or { os = "Linux", arch = "x64" }
	local prelude = preludeBytes
	local preludeOption = opts.prelude
	if preludeOption ~= nil then
		if type(preludeOption) == "table" then
			prelude = preludeOption.bytes
		else
			prelude = preludeOption
		end
	end
	local self = setmetatable({
		opts = opts,
		-- A one-shot analysis has no project to discover: its root is a private scratch
		-- directory, and walking it would only read the process' own temporary files.
		private = opts.private == true,
		config = config,
		sig = sigWorkspace.new(config, prelude, opts.cacheDir),
		files = {},
		fileOrder = {},
		lastEpoch = epoch(opts),
		diagnosticsByUri = {},
		checkOptions = checkOptions(opts),
		retained = {},
	}, Workspace)
	-- The name scan is guarded on the signature workspace, which is what `ensureTypeNames` reads.
	self.sig.private = self.private
	liveWorkspaces[self] = true
	local ffiPlugin = true
	if opts.plugins ~= nil then
		ffiPlugin = false
		for index = 1, #opts.plugins do
			local entry = opts.plugins[index]
			local name = type(entry) == "table" and entry.name or entry
			if name == "ffi" then ffiPlugin = true end
		end
	end
	self.sig.ffiDisabled = opts.ffi == false or not ffiPlugin
	if opts.workspace then
		for index = 1, #opts.workspace do
			-- The signature layer keys files by canonical absolute path; a workspace source needs
			-- one under the workspace root, not an opaque URI.
			self:open(root .. "/.lye-engine-workspace-" .. index .. ".d.lua", opts.workspace[index])
		end
	end
	return self
end

--- Type names an annotation mentions. The name index answers which file declares one, including
--- a class reached through a package's linked `target/`; the file is loaded as a dependency
--- signature, so the analysis never needs a synthetic declaration or a v2 view.
---@param file lye.engine.File
---@param names table<string, boolean>
---@return nil
local function annotationTypeNames(file, names)
	---@type lye.doc.Annotation[]
	local list = (file.annotations and file.annotations.annotations) or {}
	for index = 1, #list do
		local annotation = list[index]
		for _, text in ipairs({ assert(annotation).type, assert(annotation).typeText }) do
			if type(text) == "string" then
				for name in text:gmatch("[%a_][%w_%.]*") do names[name] = true end
			end
		end
		local values = assert(annotation).values
		if type(values) == "table" then
			for valueIndex = 1, #values do
				local text = values[valueIndex]
				if type(text) == "string" then
					for name in text:gmatch("[%a_][%w_%.]*") do names[name] = true end
				end
			end
		end
	end
end

--- Resolve the names an annotation mentions through the workspace name index, loading the
--- declaring file as a dependency (soft) signature file when it is not already open. A lookup
--- that misses is left to the checker's unknown-type diagnostic.
---@param self lye.engine.Workspace
---@param file lye.engine.File
---@param only string?
---@return nil
local function loadAnnotationTypes(self, file, only)
	local names = {}
	if only ~= nil then
		names[only] = true
	else
		annotationTypeNames(file, names)
	end
	if next(names) == nil then return end
	local index = sig.buildNameIndex(self.sig)
	local ws = self.sig
	-- A name this file declares itself, or the language declares, needs no dependency file: the
	-- index may know other files that happen to spell the same name, and loading them would read
	-- unrelated sources for no answer this document asks for.
	local declared = {}
	for _, class in ipairs(file.skeleton.classes) do
		if class.declaredBy == "annotation" or class.annotatedLocal ~= nil then declared[class.name] = true end
	end
	for _, alias in ipairs(file.skeleton.aliases or {}) do declared[alias.name] = true end
	for name in pairs(names) do
		local paths = index[name]
		if paths and not declared[name] and ws.prelude.decls[name] == nil then
			for pathIndex = 1, #paths do
				local path = paths[pathIndex]
				if path ~= file.path and ws.fileByPath[path] == nil then
					local loaded = sigPersist.ensureFile(ws, path)
					if loaded and (loaded.classByName[name] ~= nil
						or (loaded.declaredAliases and loaded.declaredAliases[name] ~= nil)) then
						break
					end
				end
			end
		end
	end
end

--- Resolve the document's annotation type names through the workspace name index, loading the
--- declaring file's skeleton (not checking its bodies) when the index has not seen it yet. A
--- definition query must not need a body check: the declaring file is a signature input.
---@param self lye.engine.Workspace
---@param file lye.engine.File?
---@param name string?
function Workspace:ensureAnnotationTypes(file, name)
	if file == nil then return end
	if name ~= nil then
		-- A class/alias lookup asks for one name; loading every annotation type in the file
		-- would parse the whole require closure before the answer. Keep the per-name loads.
		loadAnnotationTypes(self, file, name)
		return
	end
	if file.annotationTypesText == file.text then return end
	file.annotationTypesText = file.text
	loadAnnotationTypes(self, file)
end

---@param self lye.engine.Workspace
---@param uri string
---@param text string
---@return lye.engine.File
local function buildFile(self, uri, text)
	local path = Uri.toPath(uri)
	-- A `.d.lua` file writes its types inline, where a caller reads them; the parser only knows
	-- that from the flag or from a `---@meta` marker, and the name is what the editor opened.
	local definition = path ~= nil and path:match("%.d%.lua$") ~= nil
	if not definition and self.opts and self.opts.isDefinition == true then definition = true end
	local tree = parser.new(text, nil, definition):parse()
	local annotations = doc.parse(text, tree.tokens)
	if not definition and annotations.isDefinition == true then definition = true end
	-- One build path for the editor and the corpus tool: the skeleton is built from a folded
	-- copy, while the retained parse stays unfolded for the next resumed parse.
	local built, checkTree = skeleton.buildFile(text, tree, annotations,
		self.opts and self.opts.target, definition)
	local platformNames = docPlatform.derivedNames(checkTree,
		self.opts and self.opts.target)
	local tier = "owned"
	local record = sigWorkspace.setFile(self.sig, path, text, built, tier)
	local lintEntries = sigLint.check(self.sig, record.index, text, annotations, tree,
		definition)
	local file = {
		uri = uri, path = path, text = text, isDefinition = definition,
		tree = checkTree, resumeTree = tree, tokens = tree.tokens,
		platformInactive = checkTree --[[@as { platformPlan: { ranges: lye.platform.Inactive[] }? }]].platformPlan
			and checkTree --[[@as { platformPlan: { ranges: lye.platform.Inactive[] }? }]].platformPlan.ranges,
		annotations = annotations, skeleton = built, sigFile = record,
		lintDiagnostics = lintEntries,
		store = types.newStore(), variables = nil, byStart = nil, byId = nil, scopes = nil,
		declarationNode = {}, functionIndexByNode = {}, localByStart = {},
		platformNames = platformNames,
		functionNodeByIndex = {},
		checks = {}, chunkCheck = nil, diagnostics = {}, metadataDirty = true,
		metadataBuilt = false,
	} --[[@as lye.engine.File]]
	record.store = file.store
	openStores = openStores + 1
	if os.getenv("LZ_KEEP_LOAD") then loadAnnotationTypes(self, file) end
	return file
end

---@param file lye.engine.File
---@return nil
local function buildFunctionNodes(file)
	local tree = file.tree
	local fileFunctions = {}
	local indexById = {}
	-- Node ids are per text too. A function node of the old tree is not a function of the new
	-- one, and a stale index makes a retained body answer as another body.
	local indexByNode = {}
	local functionCount = tree:kindCount(KIND["function"])
	-- The tree node for a function is the one with the record's exact start and stop. A start
	-- alone is not an identity (a resumed tree can put two function nodes at one byte), so the
	-- lookup holds both offsets and never guesses a nearest stop.
	---@type table<integer, integer|table<integer, integer>>
	local byStart = {}
	for index = 1, functionCount do
		local node = tree:kindAt(KIND["function"], index)
		local start = tree:start(node)
		local stop = tree:stop(node)
		local held = byStart[start]
		if held == nil then
			byStart[start] = node
		elseif type(held) == "number" then
			local spans = {}
			spans[tree:stop(held)] = held
			spans[stop] = node
			byStart[start] = spans
		else
			held[stop] = node
		end
	end
	for index = 1, #file.skeleton.functions do
		local record = file.skeleton.functions[index]
		local held = byStart[record.start]
		local node = 0
		if held ~= nil then
			if type(held) == "number" then
				if tree:stop(held) == record.stop then node = held end
			else
				node = held[record.stop] or 0
			end
		end
		assert(node ~= 0, string.format(
			"workspace: function record %d (%s) has no node with start %d and stop %d",
			index, tostring(record.name or record.id), record.start, record.stop))
		fileFunctions[index] = node
		indexById[record.id] = index
		indexByNode[node] = index
	end
	file.functionNodeByIndex = fileFunctions
	file.functionIndexByNode = indexByNode
	-- The map a retained check uses to find the body it describes after a patch. Rebuilt with
	-- every skeleton install; the old table is dropped so an id whose body left cannot answer.
	file.functionIndexById = indexById
	-- The writers of each captured name, keyed by the declaration's start: the write union must
	-- check every one of them, not only the bodies that happened to run first.
	local captures = file.skeleton.captures
	local captureByStart = nil
	for index = 1, captures ~= nil and #captures or 0 do
		local capture = captures[index]
		if assert(capture).declStart ~= nil and capture.declStart ~= 0 then
			if captureByStart == nil then captureByStart = {} end
			captureByStart[capture.declStart] = capture
		end
	end
	file.captureByStart = captureByStart
end

local buildNodes, buildVariables, finishMetadata, ensureVariables, prepareQuery
---@type fun(file: lye.engine.File, workspace: lye.engine.Workspace, fn: integer): integer[]?, boolean
local contextualParams

---@param file lye.engine.File
---@return nil
buildNodes = function(file)
	local tree = file.tree
	local nodeCount = tree:nodeCount()
	-- The map is per text, not per file: an edit renumbers declarations, and an id that named a
	-- `localName` in the old tree may name a loop variable in the new one. Keeping the old entry
	-- makes that variable answer from an unrelated node.
	local byDeclaration = {}
	for id = 1, nodeCount do
		local kind = tree:kind(id)
		if kind == KIND.localName or kind == KIND.const then
			local count = tree:declarationCountAt(id)
			for at = 1, count do
				local declaration = tree:declarationIdAt(id, at)
				byDeclaration[declaration] = id
			end
		end
	end
	file.declarationNode = byDeclaration
	buildFunctionNodes(file)
end

---@param file lye.engine.File
---@return nil
local function buildScopes(file)
	local tree = file.tree
	local count = tree:scopeCount()
	local scopes = {
		{ id = 0, start = 1, stop = #file.text, depth = 0, parent = nil, variables = {} },
	}
	for id = 1, count do
		---@type lye.engine.Scope
		local scope = {
			id = id, start = tree:scopeStartAt(id), stop = tree:scopeStopAt(id),
			depth = tree.scopes[id].depth, parent = nil,
			variables = {},
		}
		scopes[id + 1] = scope
	end
	local root = scopes[1]
	table.sort(scopes, orderOps.scopeOrder)
	local stack = { root }
	local top = 1
	for index = 1, #scopes do
		local scope = scopes[index]
		if scope ~= root then
			while top > 0 and stack[top].stop < scope.start do top = top - 1 end
			scope.parent = top > 0 and stack[top] or root
			top = top + 1
			stack[top] = scope
		end
	end
	file.scopes = scopes
	local order = {}
	for index = 1, #scopes do order[index] = scopes[index].id end
	file.scopeOrder = order
end

---@param file lye.engine.File
---@param offset integer
---@return lye.engine.Scope?
local function scopeAt(file, offset)
	local scopes = assert(file.scopes)
	local low, high = 1, #scopes
	local found = 0
	while low <= high do
		local middle = math.floor((low + high) / 2)
		local scope = assert(scopes[middle])
		if scope.start <= offset then found = middle; low = middle + 1 else high = middle - 1 end
	end
	local scope = found > 0 and scopes[found] or nil
	while scope ~= nil and scope.stop < offset do scope = scope.parent end
	return scope
end

--- The parser's scope id holding an offset. Scope rows are emitted in start order.
---@param tree lye.Tree
---@param offset integer
---@return integer
local function scopeIdAt(tree, offset)
	local low, high, found = 1, tree:scopeCount(), 0
	while low <= high do
		local middle = math.floor((low + high) / 2)
		if tree:scopeStartAt(middle) <= offset then found = middle; low = middle + 1
		else high = middle - 1 end
	end
	while found > 0 and tree:scopeStopAt(found) < offset do found = found - 1 end
	return found
end

--- The enclosing parser scope of a scope id.
---@param tree lye.Tree
---@param id integer
---@return integer
local function parentScopeId(tree, id)
	local start = tree:scopeStartAt(id)
	for index = id - 1, 1, -1 do
		if tree:scopeStopAt(index) >= start then return index end
	end
	return 0
end

--- The declaration node for a parser declaration, found by the start-ordered localName rows.
---@param tree lye.Tree
---@param declaration integer
---@param start integer
---@return integer
local function declarationNodeAt(tree, declaration, start)
	local kind = KIND.localName
	local low, high, found = 1, tree:kindCount(kind), 0
	while low <= high do
		local middle = math.floor((low + high) / 2)
		local node = tree:kindAt(kind, middle)
		if tree:start(node) <= start then found = node; low = middle + 1
		else high = middle - 1 end
	end
	while found ~= 0 do
		for index = 1, tree:declarationCountAt(found) do
			if tree:declarationIdAt(found, index) == declaration then return found end
		end
		-- A local statement can start before the declaration's own name; try the node before it
		-- only when this one does not name the declaration.
		low, high, found = 1, tree:kindCount(kind), 0
		break
	end
	return 0
end

--- Locate an annotation's text before a byte in the file.
---@param file lye.engine.File
---@param text string
---@param before integer?
---@return integer?
---@return integer?
local function annotationSpan(file, text, before)
	local sourceText = file.text
	if not sourceText then return nil, nil end
	if before == nil or before <= 0 then before = #sourceText + 1 end
	local at = nil
	local from = 1
	while true do
		local found = sourceText:find(text, from, true)
		if not found or found >= before then break end
		at, from = found, found + 1
	end
	if at == nil then return nil, nil end
	return at - 1, at + #text - 2
end

--- Fill the lazy variable fields a type query reads.
---@param file lye.engine.File
---@param variable lye.engine.Variable
---@return nil
local function finishVariable(file, variable)
	local tree = file.tree
	local row = tree.declarations[variable.id]
	local declaration = variable.declaration
	if declaration:isFunction() then
		local value = declaration:valueIndex()
		if value ~= nil then
			local fn = file.functionIndexByNode[value]
			if fn ~= nil then variable.fnIndex = fn end
		end
	end
	local owner = row.functionNode
	if owner ~= 0 then
		for at = 1, tree:parameterCount(owner) do
			if tree:parameterIdAt(owner, at) == variable.id then
				variable.paramIndex = at
				local fn = file.functionIndexByNode[owner]
				if fn ~= nil then variable.fnIndex = fn end
				break
			end
		end
	end
	local skeletonTable = file.skeleton
	local low, high, found = 1, columns.fileLocalCount(skeletonTable), 0
	while low <= high do
		local middle = math.floor((low + high) / 2)
		local start = columns.fileLocalStart(skeletonTable, middle)
		if start == variable.start then found = middle; break end
		if start < variable.start then low = middle + 1 else high = middle - 1 end
	end
	if found ~= 0 then
		variable.localIndex = found
		local annotation = columns.fileLocalAnnotation(skeletonTable, found)
		if annotation ~= nil then
			local annotStart, annotStop = annotationSpan(file, annotation, variable.start)
			variable.annotation, variable.annotStart, variable.annotStop = annotation, annotStart, annotStop
		end
		variable.declared = true
	end
	if variable.paramIndex ~= nil then variable.declared = true end
end

--- Whole-file metadata is built only when a read asks for the lists a single query does not need.
--- A miss means the variable's start is not a declaration of its file: that is an engine bug, not
--- a value to answer nil for.
---@param variable lye.engine.Variable
---@param key string
---@return unknown
local function lazyVariableField(variable, key)
	local file = rawget(variable, "_file")
	if file == nil then return nil end
	---@cast file lye.engine.File
	ensureVariables(file)
	local byStart = file.byStart
	if byStart == nil then return nil end
	local start = rawget(variable, "start")
	---@cast start integer
	local held = byStart[start]
	assert(held ~= nil, "variable metadata missing for `" .. tostring(variable.name) .. "`")
	return held[key]
end

--- Resolve one variable's written annotation the first time a caller reads `declaredType`.
--- The annotation and its span were captured by `finishVariable`/`finishMetadata`; the signature
--- layer is not consulted while metadata is being built.
---@param variable lye.engine.Variable
---@return integer?
local function lazyDeclaredType(variable)
	if rawget(variable, "_declaredResolved") then return rawget(variable, "declaredType") end
	local file = rawget(variable, "_file")
	local annotation = rawget(variable, "annotation")
	if file == nil or annotation == nil then
		rawset(variable, "_declaredResolved", true)
		return nil
	end
	---@cast file lye.engine.File
	local fnIndex = rawget(variable, "fnIndex") --[[@as integer?]] or 0
	local annotStart = rawget(variable, "annotStart") --[[@as integer?]]
	local annotStop = rawget(variable, "annotStop") --[[@as integer?]]
	local held = sig.typeOfText(file.ws.sig, file.sigFile.index, annotation,
		fnIndex, annotStart, annotStop)
	if held ~= 0 then rawset(variable, "declaredType", held) end
	rawset(variable, "_declaredResolved", true)
	return rawget(variable, "declaredType")
end

local LAZY_VARIABLE_META = {
	---@param variable lye.engine.Variable
	---@param key string
	---@return unknown
	__index = function(variable, key)
		if key == "declaredType" then return lazyDeclaredType(variable) end
		if key ~= "references" and key ~= "assignments" and key ~= "scope" then return nil end
		return lazyVariableField(variable, key)
	end,
}

--- Build one variable for a declaration without retaining it. The external list is built lazily
--- only when a facade read needs the whole file.
---@param file lye.engine.File
---@param declaration integer
---@return lye.engine.Variable
local function variableFor(file, declaration)
	local tree = file.tree
	local row = tree.declarations[declaration]
	local id = tree:declaration(declaration)
	local variable = {
		id = declaration, declaration = id, name = tree:string(row.name) or "",
		qualifier = id:qualifier(), start = row.start, stop = row.stop,
		declared = false, declaredType = nil,
		node = declarationNodeAt(tree, declaration, row.start),
		fnIndex = nil, paramIndex = nil, localIndex = nil, scope = nil,
	} --[[@as lye.engine.Variable]]
	rawset(variable, "_file", file)
	setmetatable(variable, LAZY_VARIABLE_META)
	finishVariable(file, variable)
	return variable
end

--- Build the full scope/variable metadata on demand. Memory tools and open documents do not
--- retain it; a lookup answer uses a single variable instead.
---@param file lye.engine.File
---@return nil
ensureVariables = function(file)
	if file.metadataBuilt then return end
	file.metadataBuilt = true
	file.variables, file.byStart, file.byId, file.scopes = {}, {}, {}, {}
	file.localByStart = {}
	buildNodes(file)
	buildVariables(file)
	finishMetadata(file)
end

---@param file lye.engine.File
---@return nil
local function addReferences(file)
	local tree = file.tree
	local binding = tree.binding
	local byStart = assert(file.byStart)
	local prefixCount = tree:kindCount(KIND.prefix)
	for index = 1, prefixCount do
		local node = tree:kindAt(KIND.prefix, index)
			local declaration = binding[node]
			if declaration ~= 0 then
				local variable = byStart[tree.declarations[declaration].start]
			if variable ~= nil then
				local list = variable.references
				list[#list + 1] = tree:start(node)
			end
		end
	end
end

---@param file lye.engine.File
---@return nil
buildVariables = function(file)
	local tree = file.tree
	local declarations = tree.declarations
	local count = tree:declarationCount()
	buildScopes(file)
	local scopes = assert(file.scopes)
	local variables = assert(file.variables)
	local byStart = assert(file.byStart)
	for id = 1, count do
		local row = declarations[id]
		local scope = scopeAt(file, row.start)
		if scope == nil and #scopes > 0 then scope = scopes[1] end
		local name = tree:string(row.name) or ""
		local variable = {
			id = id, declaration = tree:declaration(id), name = name,
			qualifier = tree:declaration(id):qualifier(), start = row.start, stop = row.stop,
			references = {}, assignments = {}, declared = false,
			declaredType = nil, node = file.declarationNode[id] or 0,
			fnIndex = nil, paramIndex = nil, localIndex = nil, scope = scope,
		} --[[@as lye.engine.Variable]]
		if scope ~= nil then
			local list = scope.variables[name]
			if list == nil then list = {}; scope.variables[name] = list end
			list[#list + 1] = variable
		end
		variables[#variables + 1] = variable
		byStart[row.start] = variable
		file.byId[id] = variable
	end
	table.sort(variables, orderOps.variableOrder)
	addReferences(file)
	for index = 1, #variables do
		local variable = variables[index]
		table.sort(variable.references, orderOps.numberOrder)
	end
end

---@param file lye.engine.File
---@param fn integer
---@return integer
local function functionNode(file, fn)
	if fn == 0 then return 0 end
	return file.functionNodeByIndex[fn] or 0
end


---@param res lye.check.Result
---@param out lye.engine.Diagnostic[]
---@param seen table<string, boolean>
---@return nil
local function appendCheckDiagnostics(res, out, seen)
	for index = 1, res.diagCount do
		local severity = res.dSeverity[index]
		if severity ~= 0 then
			---@type integer
			local start = res.dStart[index]
			---@type integer
			local stop = res.dStop[index]
			local codeId = res.dCode[index]
			local code = diag.NAME[codeId] or "unknown"
			local message = diag.message(res, index)
			---@type string
			local key = code == "unsafe-any"
				and (string.format("%s\0%d\0%s", code, start, message))
				or (code .. "\0" .. start .. "\0" .. stop .. "\0" .. message)
			if not seen[key] then
				seen[key] = true
				out[#out + 1] = {
					code = code, codeId = codeId, message = message,
					severity = severity, start = start, stop = stop,
					notes = diag.notes(res, index), data = diag.data(res, index),
				}
			end
		end
	end
	for index = 1, #(res.children or {}) do
		appendCheckDiagnostics(assert(assert(res.children)[index]), out, seen)
	end
end

---@param body lye.engine.BodyCheck?
---@return nil
local function releaseBody(body)
	if body == nil or body.holders == nil then return end
	for index = 1, #body.holders do types.unregisterHolder(body.holders[index]) end
	body.holders = nil
end

--- Drop every resumable body snapshot an edit left behind. A snapshot whose function disappeared
--- in the edit can never be popped by `ensureFunction`, so leaving it in `file.previousChecks`
--- would retain its columns and registered holders for the life of the open file.
---@param file lye.engine.File
---@return nil
local function dropPreviousChecks(file)
	local stash = file.previousChecks
	if stash == nil then return end
	file.previousChecks = nil
	for _, held in pairs(stash) do
		local record = held --[[@as { body: lye.engine.BodyCheck? }?]]
		if record ~= nil then releaseBody(record.body) end
	end
end

--- Release a live document's checked body columns without dropping its parse, skeleton,
--- annotations or signature record. A later full diagnostics pass, or a query for one body,
--- rebuilds what it needs; queries for another file keep working from its signature record.
---@param self lye.engine.Workspace
---@param uri string
---@return boolean released
function Workspace:releaseBodies(uri)
	local file = self.files[uri]
	if file == nil or file.checkPending then return false end
	local released = false
	if file.chunkCheck ~= nil then
		releaseBody(file.chunkCheck)
		file.chunkCheck = nil
		released = true
	end
	for index = 1, #file.skeleton.functions do
		local held = file.checks[index]
		if held ~= nil then
			releaseBody(held)
			file.checks[index] = nil
			released = true
		end
	end
	if released then file.checks = {} end
	if file.previousChecks ~= nil then
		dropPreviousChecks(file)
		released = true
	end
	if released then
		file.metadataDirty = true
		file.metadataBuilt = false
		file.variables = nil
		file.byStart = nil
		file.byId = nil
		file.scopes = nil
		if facadeHooks ~= nil then
			facadeHooks.forget(file.result, "byId", "byStart", "variables", "scopes", "callTypes", "signatures")
		end
		file.bodiesReleased = true
	end
	return released
end

--- The current skeleton index of the function with a stable id, or 0 when it is gone.
---@param file lye.engine.File
---@param id string?
---@return integer
local function functionIndexById(file, id)
	if id == nil then return 0 end
	return file.functionIndexById[id] or 0
end

---@type fun(file: lye.engine.File, workspace: lye.engine.Workspace, fn: integer): lye.engine.BodyCheck?
local ensureFunction
---@type fun(file: lye.engine.File, workspace: lye.engine.Workspace): lye.engine.BodyCheck?
local ensureChunk

--- Whether a check result still describes the body the current skeleton carries: same stable
--- function id and same bodyHash. This is the retained-result key; node ids and function slots
--- are not part of it.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@return boolean
local function bodyIsCurrent(file, body)
	local index = functionIndexById(file, body.functionId)
	if index == 0 then return false end
	return assert(file.skeleton.functions[index]).bodyHash == body.bodyHash
end

--- Re-lower a body's IR when a query needs it. Check results keep the per-instruction columns;
--- the IR itself is process state that can be rebuilt from the tree and function node.
---
--- A result's columns hold the instruction layout of the tree it was checked against. Retained
--- bodies are repointed at the current tree by `retainBody`; a body that outlived its tree (a
--- stashed check) is lowered against that tree and marked stale for a later re-check.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@return lye.lower.Body
local function bodyIR(file, body)
	local ir = body.result.ir
	-- A check record keeps the exact IR its columns were built from. A query may read it as long as
	-- it lowered the same tree that is current: re-lowering a 7k-instruction body for one capture
	-- row is the whole cost of the check.
	if ir == nil and body.ir ~= nil and body.tree == file.tree then
		ir = body.ir
		-- The queries read the result's IR, and this is the very IR its columns were built from.
		-- `retainBody` clears it when it repoints the body at a new tree.
		body.result.ir = ir
	end
	if ir == nil then
		local tree = body.tree or file.tree
		local node = body.node or 0
		-- The retained result is valid for the current tree only when its identity key still
		-- names the same body. A moved function is found by id, not by its old slot or node.
		local index = functionIndexById(file, body.functionId)
		local record = index ~= 0 and file.skeleton.functions[index] or nil
		local mapped = 0
		if record ~= nil and record.bodyHash == body.bodyHash then
			mapped = functionNode(file, index)
			if mapped ~= 0 then node, tree = mapped, file.tree end
		else
			body.stale = true
		end
		body.node, body.tree = node, tree
		ir = lower.body(tree, node)
		assert(ir.instrCount == body.result.instrCount, string.format(
			"bodyIR: fn %s (%s) checked %d, re-lowered %d (node %d, index %d)",
			tostring(body.fn), tostring(body.functionId), body.result.instrCount,
			ir.instrCount, node, index))
		body.result.ir = ir
	end
	if body.result.req == nil then
		-- A replay answers a hover from this request, so it carries the contextual parameters
		-- the body was checked with: a callback literal's locals are the header's types.
		local signatureOverride = body.signatureOverride
		body.result.req = {
			ws = assert(file.ws).sig, file = file.sigFile.index, fn = body.fn,
			ir = ir, store = file.store, options = assert(file.ws).checkOptions,
			tree = body.tree or file.tree, paramOverride = body.paramOverride,
			signatureOverride = signatureOverride ~= nil and signatureOverride[1] or nil,
		}
	end
	return ir
end

---@param result lye.check.Result
---@return table<integer, integer>
local function buildNodeTypes(result)
	local ir = result.ir
	local first = assert(ir).nodeFirst
	local count = assert(ir).nodeCount
	local column = ffi.new("int32_t[?]", (count > 0 and count or 1) + 1)
	local instrCount = result.instrCount
	for instruction = 1, instrCount do
		local node = ir.node[instruction]
		local held = typeOfAt(result, instruction)
		if node ~= nil and node ~= 0 and held ~= nil and held ~= 0 then
			local index = node - first
			if index >= 0 and index < count then column[index + 1] = held end
		end
	end
	return column, first, count
end

--- Register the type columns a later compaction must rewrite in place.
---@param body lye.engine.BodyCheck
---@param result lye.check.Result
---@return nil
local function holdBody(body, result)
	local holders = {}
	holders[#holders + 1] = types.registerHolder(result.typeOf, result.instrCount)
	if result.slotEntry ~= nil and result.slotEntry ~= result.typeOf then
		holders[#holders + 1] = types.registerHolder(result.slotEntry, result.instrCount)
	end
	if body.nodeTypes ~= nil and body.nodeTypeCount > 0 then
		holders[#holders + 1] = types.registerHolder(body.nodeTypes, body.nodeTypeCount)
	end
	-- The capture snapshots hold type ids a later child check reads; compaction must renumber
	-- them like the per-instruction columns.
	if result.captureValues ~= nil and result.captureValueCount > 0 then
		holders[#holders + 1] = types.registerHolder(result.captureValues,
			result.captureValueCount)
	end
	-- Scope-exit snapshots answer a hover past a declaration's scope; their values are type ids.
	-- The table is sparse, so the holder length is the highest binding index written.
	if result.bindExitMax > 0 then
		holders[#holders + 1] = types.registerHolder(result.bindExit, result.bindExitMax)
	end
	-- Retention compares these with the parent's current answers (`captureInputsSame`,
	-- `contextualParams`); unrenumbered, every comparison after a compaction fails and the
	-- enclosing body's children are all checked again.
	if body.upInputs ~= nil then
		holders[#holders + 1] = types.registerHolder(body.upInputs, #body.upInputs)
	end
	if body.paramOverride ~= nil then
		holders[#holders + 1] = types.registerHolder(body.paramOverride, #body.paramOverride)
	end
	local overrides = result.overrideParams
	if overrides ~= nil then
		for _, list in pairs(overrides) do
			holders[#holders + 1] = types.registerHolder(list, #list)
		end
	end
	local signatures = result.overrideSignature
	if signatures ~= nil then
		for _, held in pairs(signatures) do
			holders[#holders + 1] = types.registerHolder(held, 1)
		end
	end
	if body.signatureOverride ~= nil then
		holders[#holders + 1] = types.registerHolder(body.signatureOverride, 1)
	end
	body.holders = holders
end

--- Drop the subtree type column's holder (if one was registered) so a rebuilt column can take
--- its place without leaving the old array registered in the global store.
---@param body lye.engine.BodyCheck
---@return nil
local function releaseNodeTypes(body)
	local holders = body.holders
	if holders ~= nil and body.nodeTypes ~= nil then
		for index = #holders, 1, -1 do
			if holders[index].ids == body.nodeTypes then
				types.unregisterHolder(holders[index])
				table.remove(holders, index)
			end
		end
	end
	body.nodeTypes, body.nodeFirst, body.nodeTypeCount = nil, 0, 0
end

--- Rebuild a retained body's subtree type column against the current tree. An edit renumbers
--- nodes, and the column is indexed by node id; the instruction columns it is made from still
--- belong to the same instruction sequence because a retained body's text did not change.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@return nil
local function refreshNodeTypes(file, body)
	releaseNodeTypes(body)
	local result = body.result
	bodyIR(file, body)
	body.nodeTypes, body.nodeFirst, body.nodeTypeCount = buildNodeTypes(result)
	body.nodeTypesStale = nil
	if body.nodeTypes ~= nil and body.nodeTypeCount > 0 then
		body.holders = body.holders or {}
		body.holders[#body.holders + 1] = types.registerHolder(body.nodeTypes, body.nodeTypeCount)
	end
end

--- Keep a body's check result across an edit. Its text is unchanged, so its instruction columns
--- are still the layout of the body; what moved is its place in the file (and the node ids the
--- tree gave it). Every stored position shifts by the body's own start delta, which is the edit's
--- delta for text outside the body, and the caches keyed by nodes, declaration ids or offsets are
--- dropped so the next query rebuilds them against the current tree.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@param index integer
---@param editStart integer
---@param editStop integer
---@param delta integer
---@return nil
---@type fun(file: lye.engine.File, workspace: lye.engine.Workspace, fn: integer, body: lye.engine.BodyCheck, strict: boolean): boolean
local captureInputsSame
local ensureCapturedBody

--- Append one edit to a body's log. A retained body keeps its IR across later edits, so the
--- positions it carries must be shifted through every one of them, not only the last. More than
--- 16 pending edits drop the checkpoints: comparing through that many is not cheaper than a check.
---@param body lye.engine.BodyCheck
---@param editStart integer
---@param editStop integer
---@param delta integer
---@return { start: integer, stop: integer, delta: integer }[]?
local function pushEdit(body, editStart, editStop, delta)
	local log = body.editLog
	if log == nil then log = {}; body.editLog = log end
	log[#log + 1] = { start = editStart, stop = editStop, delta = delta }
	if #log > 16 then body.checkpoints = nil; body.editLog = nil; return nil end
	return log
end

--- Drop every column a check computed from the tree it was checked on: the lowered IR, the
--- request, and the node-, instruction- and declaration-keyed indexes. A retained check is valid
--- for the new text only once a query rebuilds these against the current tree.
---@param body lye.engine.BodyCheck
---@return nil
local function resetQueryCaches(body)
	local result = body.result
	result.ir, result.req = nil, nil
	body.nodeTypesStale = true
	body.touches = nil
	body.closureAt = nil
	body.closureWrites = nil
	body.localWrites = nil
	body.captureElsewhere = nil
	body.instructionBlock = nil
	body.instructionStarts, body.instructionOrder = nil, nil
	body.instructionTree, body.instructionNode = nil, nil
	body.declarationSlotMap = nil
	body.declarationKeys, body.declarationSlots, body.declarationBindings = nil, nil, nil
	body.declarationOrder, body.declarationCount = nil, 0
	body.nodeKeys, body.nodeSlots, body.nodeBindings = nil, nil, nil
	body.nodeOrder, body.nodeCount = nil, 0
	body.slotFirstTypes = nil
	body.bindingSlotKeys, body.bindingSlotIndexes = nil, nil
	body.bindingSlotFirst, body.bindingSlotLast = nil, nil
	body.bindingSlotOrder, body.bindingSlotCount = nil, 0
	body.upvalueDeclKeys, body.upvalueDeclValues, body.upvalueDeclOrder = nil, nil, nil
	body.upvalueDeclCount = 0
	body.upvalueStartKeys, body.upvalueStartValues, body.upvalueStartOrder = nil, nil, nil
	body.upvalueStartCount = 0
	body.upvalueTouchOrder, body.upvalueTouchCount = nil, 0
	body.upvalueWriteByDecl, body.upvalueWriteByStart = nil, nil
	body.upvalueScratch = nil
	body.stale = nil
end

--- A retained chunk describes the current text: the edit stayed inside a child body, which the
--- chunk lowers as an opaque closure. Point it at the current tree and rebuild its columns, or a
--- node id read after the edit indexes the old tree's numbering.
---@param file lye.engine.File
---@return nil
local function retainChunk(file)
	local body = file.chunkCheck
	if body == nil then return end
	body.tree, body.node = file.tree, 0
	resetQueryCaches(body)
end

--- The prefix node starting at `start`, or 0. Prefix kind ids are interned in source order.
---@param tree lye.Tree
---@param start integer
---@return integer
local function prefixNodeAt(tree, start)
	local count = tree:kindCount(KIND.prefix)
	local low, high = 1, count
	while low <= high do
		local middle = math.floor((low + high) / 2)
		if tree:start(tree:kindAt(KIND.prefix, middle)) < start then low = middle + 1
		else high = middle - 1 end
	end
	if low > count then return 0 end
	local node = tree:kindAt(KIND.prefix, low)
	if tree:start(node) == start then return node end
	return 0
end

--- A retained check is valid only when every name it read as a global still resolves to one. A
--- name that now binds to a local or upvalue is a different read: the closure's text did not
--- change, but the declaration it sees did.
---@param body lye.engine.BodyCheck
---@param tree lye.Tree
---@param editStop integer? the last position the pending edit changed
---@param delta integer? the edit's length change
---@return boolean
local function freeNamesSame(body, tree, editStop, delta)
	local reads = body.globalReads
	if reads == nil then return true end
	for index = 1, #reads do
		local read = reads[index]
		-- A read after the change moved with it; one before it did not. The body's own start is
		-- not the map: an edit inside a child shifts only the reads after the child.
		local start = read.start
		if editStop ~= nil and start > editStop then start = start + (delta or 0) end
		local node = prefixNodeAt(tree, start)
		if node == 0 then return false end
		if tree:string(tree:columnAt(node, ast.COLUMN.a)) ~= read.name then return false end
		if tree.binding[node] ~= 0 then return false end
	end
	return true
end

---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@param index integer
---@param editStart integer
---@param editStop integer
---@param delta integer
local function retainBody(file, body, index, editStart, editStop, delta)
	-- A finding whose span contains the change no longer describes text it was computed from.
	-- Keeping it would publish a position that is neither the old nor the new answer; the body is
	-- rechecked instead (the caller treats `false` as dirty).
	local diagnostics = body.diagnostics
	if diagnostics == nil then return false end
	for at = 1, #diagnostics do
		local held = diagnostics[at]
		if held.start ~= nil and held.stop ~= nil
			and held.start <= editStop and held.stop >= editStart then
			return false
		end
	end
	if body.checkpoints ~= nil then pushEdit(body, editStart, editStop, delta) end
	local record = file.skeleton.functions[index]
	if record == nil then return false end
	-- The body may have moved to another skeleton slot; the instruction columns and query
	-- caches name the function by index, so the identity moves with it.
	body.fn = index
	if body.result.req ~= nil then body.result.req.fn = index end
	-- The body's text is token-identical to the record's, so `functionNode` names the same body in
	-- the current tree. Repoint the check at it: a retained body that kept the tree it was checked
	-- against kept that whole tree alive for the session, and every edit made another one. The
	-- lowered IR belongs to the old tree and is re-lowered from the new node when first read.
	local node = functionNode(file, index)
	if node == 0 then return false end
	body.tree, body.node, body.ir = file.tree, node, nil
	body.start, body.stop = record.start, record.stop
	-- A body can start before the edit (a signature or annotation change is outside its body
	-- span) while its findings lie after it. Each stored position moves by the edit delta only
	-- when it is after the change; an entry overlapping the change cannot be represented and
	-- makes the body stale, so the next query re-checks it.
	for at = 1, #diagnostics do
		local held = diagnostics[at]
		if held.start ~= nil and held.start > editStop then
			held.start = held.start + delta
			held.stop = held.stop + delta
		end
	end
	-- The capture-input comparison shifts a stored declaration position by the next edit's delta,
	-- so the positions it keeps must describe the current text.
	if body.upDecls ~= nil and delta ~= 0 then
		for up = 1, #body.upDecls do
			local held = body.upDecls[up]
			if held.declStart ~= 0 and held.declStart > editStop then
				held.declStart = held.declStart + delta
			end
		end
	end
	if body.globalReads ~= nil and delta ~= 0 then
		for read = 1, #body.globalReads do
			local held = body.globalReads[read]
			if held.start ~= 0 and held.start > editStop then
				held.start = held.start + delta
			end
		end
	end
	-- The lowered IR cached on the result belongs to the previous tree, and the query caches
	-- name its nodes. Clearing the declaration key is what makes `prepareQuery` rebuild them.
	resetQueryCaches(body)
	return true
end

--- Index a checked body's slot reads and writes for O(log n) source-offset lookups. Built lazily:
--- most bodies are never queried.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@return nil
local function buildBodyIndex(file, body)
	local ir = bodyIR(file, body)
	local tree = file.tree
	local bindings = ir.bindings
	---@type table<integer, integer[]>
	local bySlot = {}
	for binding = 1, ir.bindingCount do
		local holder = bindings[binding].slot
		if holder ~= 0 then
			local list = bySlot[holder]
			if list == nil then list = {}; bySlot[holder] = list end
			assert(list)[#assert(list) + 1] = binding
		end
	end
	for slot = 1, ir.slotCount do
		local list = bySlot[slot]
		if list ~= nil then orderOps.sortBindings(list, bindings) end
	end
	local blockStop = {}
	for order = 1, ir.blockCount do
		local block = ir.rpo[order]
		local held = ir.blocks[block]
		local stop = 0
		-- An empty block has `first == 0` and owns no instruction.
		for instruction = held.first, held.first ~= 0 and held.last or -1 do
			local node = ir.node[instruction]
			if node ~= 0 then
				local at = tree:stop(node)
				if at > stop then stop = at end
			end
		end
		blockStop[block] = stop
	end
	---@type lye.engine.Touch[][]
	local touches = {}
	for order = 1, ir.blockCount do
		local block = ir.rpo[order]
		local held = ir.blocks[block]
		for instruction = held.first, held.first ~= 0 and held.last or -1 do
			local node = ir.node[instruction]
			if node ~= 0 then
				local op = ir.op[instruction]
				if op == ops.OP_GETLOCAL or op == ops.OP_SETLOCAL then
					local slot = ir.a[instruction]
					local candidates = bySlot[slot]
					local owner = 0
					if candidates ~= nil then
						local low, high = 1, #candidates
						while low <= high do
							local middle = math.floor((low + high) / 2)
							if bindings[candidates[middle]].first <= instruction then
								owner = candidates[middle]
								low = middle + 1
							else high = middle - 1 end
						end
						if owner ~= 0 and instruction > bindings[owner].last then owner = 0 end
					end
					if owner ~= 0 then
						local list = touches[owner]
						if list == nil then list = {}; touches[owner] = list end
						list[#list + 1] = {
							start = tree:start(node), instruction = instruction,
							op = op, a = slot, stop = tree:stop(node),
							blockStop = blockStop[block],
						}
					end
				end
			end
		end
	end
	-- An observation after a loop sees the environment at the loop's exit block, which may hold
	-- no read of the observed name. A synthetic touch marks that point for every live binding.
	-- `loop.exit` is the post-join block (its predecessor is the loop header), never the header's
	-- first iteration. A slot that was never initialized before the loop is absent from the saved
	-- entry environment, so `slotTypeAt` answers 0 for it; the checker owns saving that slot.
	for loopIndex = 1, ir.loopCount do
		local loop = ir.loops[loopIndex]
		local exitInstruction = ir.blocks[loop.exit].first
		local start = tree:stop(loop.node)
		for binding = 1, ir.bindingCount do
			local held = bindings[binding]
			if held.first <= exitInstruction and held.last >= exitInstruction then
				local list = touches[binding]
				if list == nil then list = {}; touches[binding] = list end
				local exitNode = ir.node[exitInstruction]
				assert(list)[#assert(list) + 1] = {
					start = start, instruction = exitInstruction, synthetic = true,
					op = ir.op[exitInstruction], a = ir.a[exitInstruction],
					stop = exitNode ~= 0 and tree:stop(exitNode) or tree:stop(loop.node),
					blockStop = blockStop[loop.exit],
				}
			end
		end
	end
	for binding = 1, ir.bindingCount do
		local list = touches[binding]
		if list ~= nil then table.sort(list, orderOps.compareTouch) end
	end
	body.touches = touches
end

---@param res lye.check.Result
---@return lye.engine.Diagnostic[]
local function bodyDiagnostics(res)
	local out, seen = {}, {}
	appendCheckDiagnostics(res, out, seen)
	return out
end

--- The chunk types child bodies inline only to seed their contextual parameters, and a parent's
--- check may inline a closure the same way. A finding inside a child's body belongs to that
--- child's own check, which the dirty logic rechecks; left on the parent, it goes stale when the
--- child changes while the parent is retained. Definition files have no child checks, so their
--- chunk findings stay.
---@param file lye.engine.File
---@param fn integer 0 for the chunk, else the function index
---@param diagnostics lye.engine.Diagnostic[]
---@return lye.engine.Diagnostic[]
local function ownDiagnostics(file, fn, diagnostics)
	if file.isDefinition or #diagnostics == 0 then return diagnostics end
	local functions = file.skeleton.functions
	if #functions == 0 then return diagnostics end
	local kept = {}
	for index = 1, #diagnostics do
		local held = diagnostics[index]
		local inside = false
		if held.start ~= nil then
			for child = 1, #functions do
				local record = functions[child]
				if assert(record).bodyStart ~= nil and held.start >= record.bodyStart
					and held.start <= assert(record).bodyStop then
					local ancestor = assert(record).parent or 0
					while ancestor ~= 0 and ancestor ~= fn do
						ancestor = functions[ancestor] and (functions[ancestor].parent or 0) or 0
					end
					if ancestor == fn or (fn == 0 and child ~= 0) then
						inside = true
						break
					end
				end
			end
		end
		if not inside then kept[#kept + 1] = held end
	end
	return kept
end

--- A body edit can only change signatures in its own file; prelude and dependency keys are stable
--- until a non-body edit, which rechecks the whole file.
--- Precompute each binding's write union after the check result has released its IR/request
--- pointers; a hover must only read these columns, never intern a union.

--- A check pass owns the blocked child records it builds. They are answered while the parent
--- check runs and must not outlive it: registering their columns as global holders would pin
--- them forever because no file slot ever owns them, and keeping them after the pass would
--- answer a later query from inputs the parent has since recorded. The pass table is also the
--- cache that stops a second query for the same blocked literal within one pass re-checking it.
---@param workspace lye.engine.Workspace
---@param fn integer
---@return integer pass
---@return integer? previous
local function beginCheckPass(workspace, fn)
	local pass = (workspace.checkPass or 0) + 1
	workspace.checkPass = pass
	local active = workspace.activePass
	if active == nil then active = {}; workspace.activePass = active end
	local previous = active[fn]
	active[fn] = pass
	local blocked = workspace.blockedChecks
	if blocked == nil then blocked = {}; workspace.blockedChecks = blocked end
	blocked[pass] = {}
	return pass, previous
end

---@param workspace lye.engine.Workspace
---@param fn integer
---@param pass integer
---@param previous integer?
---@return nil
local function endCheckPass(workspace, fn, pass, previous)
	local blocked = workspace.blockedChecks
	local held = blocked ~= nil and blocked[pass] or nil
	if held ~= nil then
		-- The records were only answers to queries inside this pass. Their columns were rooted
		-- while it ran (so a compaction in the same pass could not renumber them out from under
		-- the check), and they stop being roots the moment the pass ends.
		for _, body in pairs(held) do releaseBody(body) end
		blocked[pass] = nil
	end
	local active = workspace.activePass
	if active ~= nil then active[fn] = previous end
end

---@param file lye.engine.File
---@param workspace lye.engine.Workspace
---@return lye.engine.BodyCheck?
ensureChunk = function(file, workspace)
	file.pendingChunk = false
	local body = file.chunkCheck
	if body ~= nil and body.signatureEpoch == workspace.lastEpoch then return body end
	releaseBody(body)
	local ir = lower.body(file.tree, 0)
	local previousChecking = workspace.checking
	local activeFns = workspace.checkingFns
	if activeFns == nil then activeFns = {}; workspace.checkingFns = activeFns end
	local previousActive = activeFns[0]
	local owner, pass, previousPass
	local ok, result = pcall(function()
		query.beginRecord(workspace.sig)
		owner = query.beginOwner(workspace.sig, query.Q_FILE_DIAGS, file.sigFile.index,
			query.CHUNK_OWNER)
		workspace.checking = (previousChecking or 0) + 1
		activeFns[0] = (previousActive or 0) + 1
		pass, previousPass = beginCheckPass(workspace, 0)
		return checkRun.body({
			ws = workspace.sig, file = file.sigFile.index, fn = 0, ir = ir,
			store = file.store, options = workspace.checkOptions, tree = file.tree,
		})
	end)
	-- A check may throw (a kernel assertion, a malformed tree): restore the owner stack, pass
	-- and counters before the error escapes, or every later query sees a live pass.
	if pass ~= nil then endCheckPass(workspace, 0, pass, previousPass) end
	workspace.checking = previousChecking
	activeFns[0] = previousActive
	if not ok then
		if owner ~= nil then pcall(query.endOwner, owner) end
		pcall(query.endRecord, workspace.sig)
		error(result, 0)
	end
	query.endOwner(owner)
	local dependencies = query.endRecord(workspace.sig)
	body = {
		fn = 0, node = 0, tree = file.tree, functionId = nil, instrCount = ir.instrCount,
		start = 1, stop = #file.text, bodyHash = 1, sigHash = 0,
		signatureEpoch = workspace.lastEpoch, dependencies = dependencies, result = result,
		nodeTypes = nil, nodeFirst = 0, nodeTypeCount = 0,
		diagnostics = ownDiagnostics(file, 0, bodyDiagnostics(result)),
	} --[[@as lye.engine.BodyCheck]]
	body.nodeTypes, body.nodeFirst, body.nodeTypeCount = buildNodeTypes(result)
	holdBody(body, result)
	-- The edit's own body answers the next hover; build its columns while the IR is live.

	result.ir = nil
	result.req = nil
	result.text = nil
	result.children = nil
	result.returnTypes = nil
	result.strings = nil
	result.store = nil --[[@as lye.types.Store]]
	-- A query inside this check can reach `ensureChunk` again while `file.chunkCheck` is still
	-- nil (the outer body is not installed until now). Release the scratch record that query
	-- built before the authoritative one replaces it, or its holders would stay registered.
	local reentrant = file.chunkCheck
	if reentrant ~= nil and reentrant ~= body then releaseBody(reentrant) end
	file.chunkCheck = body
	return body
end

---@type fun(file: lye.engine.File, workspace: lye.engine.Workspace, fn: integer, childIr: lye.lower.Body): integer[]?
local captureUpvalues
---@type fun(file: lye.engine.File, workspace: lye.engine.Workspace, fn: integer, childIr: lye.lower.Body): table<integer, boolean>?
local capturePositivePaths

---@param left integer[]?
---@param right integer[]?
---@return boolean
local function sameParams(left, right)
	if left == nil or right == nil then return left == right end
	if #left ~= #right then return false end
	for index = 1, #left do
		if left[index] ~= right[index] then return false end
	end
	return true
end

--- The contextual parameter types an enclosing context handed a function literal (a call argument,
--- a typed local/field, or a declared return callable), recorded by the enclosing body's check.
--- The enclosing body is checked in full when it is not current. Nil when no context recorded one.
---@param file lye.engine.File
---@param workspace lye.engine.Workspace
---@param fn integer
---@return integer[]?
---@return boolean blocked true when a check in progress owned the answer and none was recorded yet
---@return integer? open a bit for each parameter whose type the call learned from its arguments
contextualParams = function(file, workspace, fn)
	local record = file.skeleton.functions[fn]
	if record == nil then return nil, false end
	-- A check in progress records this literal's contextual types through `checkChild`; asking
	-- its enclosing body again would re-enter the body being checked. The recorded snapshot is
	-- the answer; without one, the caller must not keep this check as the authoritative one.
	local parentFn = record.parent or 0
	local active = workspace.checkingFns
	local parentActive = active ~= nil and (parentFn ~= 0 and active[parentFn] or active[0])
	if parentActive then
		local parentBody = parentFn ~= 0 and file.checks[parentFn] or file.chunkCheck
		local map = parentBody and parentBody.result and parentBody.result.overrideParams
		local list = map and map[fn]
		if list == nil then return nil, true end
		local copy = {}
		for index = 1, #list do copy[index] = list[index] end
		local open = parentBody.result.openParams
		return copy, false, open and open[fn]
	end
	local parentBody
	if parentFn == 0 then
		parentBody = file.chunkCheck
		if parentBody == nil then parentBody = ensureChunk(file, workspace) end
	else
		parentBody = file.checks[parentFn]
		if parentBody == nil then parentBody = ensureFunction(file, workspace, parentFn) end
	end
	local map = parentBody and parentBody.result and parentBody.result.overrideParams
	local list = map and map[fn]
	if list == nil then return nil, false end
	local copy = {}
	for index = 1, #list do copy[index] = list[index] end
	local open = parentBody.result.openParams
	return copy, false, open and open[fn]
end

--- The callable signature an inline function literal is checked against (a `ffi.cast` callback),
--- recorded by the enclosing body's check. Nil when the literal is not a cast callback.
---@param file lye.engine.File
---@param workspace lye.engine.Workspace
---@param fn integer
---@return integer?
---@return boolean blocked true when a check in progress owned the answer and none was recorded yet
contextualSignature = function(file, workspace, fn)
	local record = file.skeleton.functions[fn]
	if record == nil then return nil, false end
	local parentFn = record.parent or 0
	local active = workspace.checkingFns
	local parentActive = active ~= nil and (parentFn ~= 0 and active[parentFn] or active[0])
	if parentActive then
		local parentBody = parentFn ~= 0 and file.checks[parentFn] or file.chunkCheck
		local map = parentBody and parentBody.result and parentBody.result.overrideSignature
		local held = map and map[fn]
		if held == nil then return nil, true end
		return held[1], false
	end
	local parentBody
	if parentFn == 0 then
		parentBody = file.chunkCheck
		if parentBody == nil then parentBody = ensureChunk(file, workspace) end
	else
		parentBody = file.checks[parentFn]
		if parentBody == nil then parentBody = ensureFunction(file, workspace, parentFn) end
	end
	local map = parentBody and parentBody.result and parentBody.result.overrideSignature
	local held = map and map[fn]
	return held and assert(held[1]) or nil, false
end

ensureFunction = function(file, workspace, fn)
	local pending = file.pendingDirty
	if pending ~= nil then pending[fn] = nil end
	local record = file.skeleton.functions[fn]
	if not record then return nil end
	local override, overrideBlocked, openParams = contextualParams(file, workspace, fn)
	local signatureOverride = contextualSignature(file, workspace, fn)
	local parentPass
	local blockedScratch
	if overrideBlocked then
		local parentFn = record.parent or 0
		local active = workspace.activePass
		parentPass = active ~= nil and active[parentFn] or nil
		local blocked = workspace.blockedChecks
		blockedScratch = parentPass ~= nil and blocked ~= nil and blocked[parentPass] or nil
		local cached = blockedScratch ~= nil and blockedScratch[fn] or nil
		-- The tree, epoch and function identity cannot move inside one check pass. The record was
		-- built by this very pass with the same (absent) contextual inputs, so a second query can
		-- read it instead of paying another full body check.
		if cached ~= nil and cached.bodyHash == record.bodyHash
			and cached.sigHash == (record.sigHash or 0)
			and cached.signatureEpoch == workspace.lastEpoch
			and (cached.signatureOverride and cached.signatureOverride[1] or nil) == signatureOverride then
			workspace.blockedReused = (workspace.blockedReused or 0) + 1
			return cached
		end
	end
	local held = file.checks[fn]
	if held ~= nil and held.capturesUnverified then
		held = ensureCapturedBody(file, fn)
	end
	local previous, previousStart, previousDelta, previousLog
	if held == nil and file.previousChecks ~= nil then
		local stash = file.previousChecks[fn]
		file.previousChecks[fn] = nil
		if stash ~= nil then
			previous, previousStart, previousDelta, previousLog =
				stash.body, stash.start, stash.delta, stash.log
		end
	end
	if held ~= nil and held.bodyHash == record.bodyHash
		and held.sigHash == (record.sigHash or 0)
		and held.signatureEpoch == workspace.lastEpoch
		and (overrideBlocked or sameParams(held.paramOverride, override))
		and (held.signatureOverride and held.signatureOverride[1] or nil) == signatureOverride
		and captureInputsSame(file, workspace, fn, held, not not held.capturesUnverified) then
		return held
	end
	releaseBody(held)
	local node = functionNode(file, fn)
	if node == 0 then return held end
	local profile = workspace.profile
	local mark = profile and os.clock() or 0
	local ir = lower.body(file.tree, node)
	local resumeRequest
	if previous ~= nil and previous.ir ~= nil and previous.checkpoints ~= nil
		and previous.compaction == compactionGeneration
		and previous.sigHash == (record.sigHash or 0)
		and previousStart ~= nil then
		local limit, nodeDelta, declDelta, bodyDelta =
			lowerResume.prefix(previous.ir, ir, previousStart, previousDelta or 0, previousLog)
		local rawNodeDelta, rawDeclDelta, rawBodyDelta = nodeDelta, declDelta, bodyDelta
		if limit ~= nil then
			for index = #previous.checkpoints, 1, -1 do
				local candidate = previous.checkpoints[index]
				if candidate.block <= ir.blockCount
					and ir.blocks[candidate.block].first <= limit then
					resumeRequest = { checkpoint = candidate,
						nodeDelta = nodeDelta, declDelta = declDelta,
						bodyDelta = bodyDelta, log = previousLog,
						rawNodeDelta = rawNodeDelta, rawDeclDelta = rawDeclDelta,
						rawBodyDelta = rawBodyDelta }
					break
				end
			end
		end
	end
	if profile then profile.lower[#profile.lower + 1] = (os.clock() - mark) * 1e6; mark = os.clock() end
	-- The free names this check reads or writes as globals, with the node that spells each. A
	-- later edit can make one of them a local or an upvalue without changing the body's text;
	-- the retention key must see that.
	---@type { name: string, start: integer }[]?
	local globalReads
	---@type table<integer, boolean>?
	local globalSeen
	for instruction = 1, ir.instrCount do
		local op = ir.op[instruction]
		if op == ops.OP_GETGLOBAL or op == ops.OP_SETGLOBAL then
			-- The operand is the name's string id and the node is the tree node that spells it;
			-- the lowered body carries the text, the tree carries the position.
			local nameId = ir.a[instruction]
			local nameNode = ir.node[instruction]
			local name = nameId ~= 0 and ir.text[nameId] or nil
			if name ~= nil and nameNode ~= 0 then
				-- One node spells one (name, start); the same prefix reached twice is one read.
				if globalSeen == nil then globalSeen = {} end
				if globalSeen[nameNode] == nil then
					globalSeen[nameNode] = true
					globalReads = globalReads or {}
					globalReads[#globalReads + 1] = { name = name, start = file.tree:start(nameNode) }
				end
			end
		end
	end
	local upvalueTypes = captureUpvalues(file, workspace, fn, ir)
	local positivePaths = capturePositivePaths(file, workspace, fn, ir)
	-- What this check was told each upvalue holds. A later edit may retain it without lowering:
	-- the comparison reads the declaration identity and position, and the parent's own snapshot at
	-- the closure, both cached once per parent.
	local upDecls, upInputs
	if ir.upvalueCount > 0 then
		upDecls, upInputs = {}, {}
		for up = 1, ir.upvalueCount do
			local held = ir.upvalues[up]
			local declaration = file.tree.declarations[held.decl] --[[@as { name: integer }?]]
			upDecls[up] = { decl = held.decl, declStart = held.declStart,
				name = declaration ~= nil and file.tree:string(declaration.name) or nil }
			upInputs[up] = upvalueTypes ~= nil and (upvalueTypes[up] or 0) or 0
		end
	end
	if profile and profile.capture then profile.capture[#profile.capture + 1] = (os.clock() - mark) * 1e6; mark = os.clock() end
	local previousChecking = workspace.checking
	local activeFns = workspace.checkingFns
	if activeFns == nil then activeFns = {}; workspace.checkingFns = activeFns end
	local previousActive = activeFns[fn]
	local owner, pass, previousPass
	local ok, result = pcall(function()
		query.beginRecord(workspace.sig)
		owner = query.beginOwner(workspace.sig, query.Q_FILE_DIAGS, file.sigFile.index, fn)
		workspace.checking = (previousChecking or 0) + 1
		activeFns[fn] = (previousActive or 0) + 1
		pass, previousPass = beginCheckPass(workspace, fn)
		return checkRun.body({
			ws = workspace.sig, file = file.sigFile.index, fn = fn, ir = ir,
			store = file.store, options = workspace.checkOptions, tree = file.tree,
			upvalueTypes = upvalueTypes, positivePaths = positivePaths, paramOverride = override,
			openParams = openParams, signatureOverride = signatureOverride, resume = resumeRequest,
			checkpoints = true,
		})
	end)
	if pass ~= nil then endCheckPass(workspace, fn, pass, previousPass) end
	workspace.checking = previousChecking
	activeFns[fn] = previousActive
	if not ok then
		if owner ~= nil then pcall(query.endOwner, owner) end
		pcall(query.endRecord, workspace.sig)
		error(result, 0)
	end
	query.endOwner(owner)
	if profile then profile.checkRun[#profile.checkRun + 1] = (os.clock() - mark) * 1e6; mark = os.clock() end
	local dependencies = query.endRecord(workspace.sig)
	if profile and profile.record then profile.record[#profile.record + 1] = (os.clock() - mark) * 1e6; mark = os.clock() end
	local checkRecord = {
		fn = fn, node = node, tree = file.tree, functionId = record.id, instrCount = ir.instrCount,
		start = record.start, stop = record.stop,
		bodyHash = record.bodyHash, sigHash = record.sigHash or 0,
		signatureEpoch = workspace.lastEpoch, dependencies = dependencies,
		result = result, nodeFirst = 0, nodeTypeCount = 0, paramOverride = override,
		signatureOverride = signatureOverride ~= nil and { signatureOverride } or nil,
		diagnostics = ownDiagnostics(file, fn, bodyDiagnostics(result)),
		ir = ir, compaction = compactionGeneration,
		checkpoints = result.checkpoints,
		upDecls = upDecls, upInputs = upInputs, globalReads = globalReads,
	} --[[@as lye.engine.BodyCheck]]
	checkRecord.nodeTypes, checkRecord.nodeFirst, checkRecord.nodeTypeCount = buildNodeTypes(result)
	if profile and profile.nodeTypes then profile.nodeTypes[#profile.nodeTypes + 1] = (os.clock() - mark) * 1e6; mark = os.clock() end
	if overrideBlocked then
		-- Answer the query, but this is not the authoritative check: the enclosing body is still
		-- running and has not recorded the contextual inputs yet. It lives only in the pass that
		-- asked for it; `endCheckPass` unregisters these holders, so no file slot has to own it.
		workspace.blockedBuilds = (workspace.blockedBuilds or 0) + 1
		if blockedScratch ~= nil then
			holdBody(checkRecord, result)
			local replaced = blockedScratch[fn]
			if replaced ~= nil and replaced ~= checkRecord then releaseBody(replaced) end
			blockedScratch[fn] = checkRecord
		end
		-- A blocked answer outside a pass has no owner to release its columns. Leaving it
		-- unregistered is the safe answer: nothing outside this request may keep it.
	else
		holdBody(checkRecord, result)
		local reentrant = file.checks[fn]
		if reentrant ~= nil and reentrant ~= checkRecord then releaseBody(reentrant) end
		file.checks[fn] = checkRecord
	end
	result.ir = nil
	result.req = nil
	result.text = nil
	result.children = nil
	result.returnTypes = nil
	result.strings = nil
	result.store = nil --[[@as lye.types.Store]]
	return checkRecord
end

--- A nested body kept across an edit whose enclosing function was rechecked is only as current
--- as the capture types its parent produced. Validate them before a reader trusts its columns:
--- when they are still the ones the check holds, the body is current; otherwise release it and
--- check it again (which also validates its own marked ancestors).
---@param file lye.engine.File
---@param index integer
---@return lye.engine.BodyCheck?
ensureCapturedBody = function(file, index)
	local body = file.checks[index]
	if body == nil or not body.capturesUnverified then return body end
	local workspace = file.ws
	local record = file.skeleton.functions[index]
	if workspace == nil or record == nil then return body end
	local parent = record.parent or 0
	if parent ~= 0 then ensureFunction(file, workspace, parent) end
	local held = file.checks[index]
	if held ~= nil and held.bodyHash == record.bodyHash
		and held.sigHash == (record.sigHash or 0)
		and captureInputsSame(file, workspace, index, held, true) then
		held.capturesUnverified = nil
		return held
	end
	releaseBody(held)
	file.checks[index] = nil
	return ensureFunction(file, workspace, index)
end

--- The narrowed type a nested body's upvalue holds at the closure that creates it. The
--- enclosing body is checked first, its IR holds the `OP_CLOSURE`, and `slotTypeAt` answers the
--- captured slot there. A write after the closure means the snapshot cannot hold (TypeScript's
--- rule), so the skeleton/annotation seeding is left alone for that upvalue.
--- The block each instruction belongs to, cached on the body.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@return table<integer, integer>
local function instructionBlocks(file, body)
	if body.instructionBlock then return body.instructionBlock end
	local ir = bodyIR(file, body)
	local map = {}
	for block = 1, ir.blockCount do
		local held = ir.blocks[block]
		-- An empty block has `first == 0` and owns no instruction.
		if held.first ~= 0 then
			for at = held.first, held.last do map[at] = block end
		end
	end
	body.instructionBlock = map
	return map
end

--- The slots written by instructions that can reach the closure at `instruction`:
--- - a write before it in the same block is already in the snapshot;
--- - a write after it matters only when the block is in a loop (it runs again next iteration);
--- - a write in a block that can reach the closure's block always matters, which includes
---   writes later in the body when a back edge reaches the closure.
--- Re-check a retained body whose check no longer describes the current skeleton before a query
--- reads its columns. `bodyIR` keeps a stale body's checked layout valid for its own tree, but a
--- question about the current text needs the current answer, not the one from the text it was
--- checked on.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck?
---@return lye.engine.BodyCheck?
local function refreshBody(file, body)
	if body == nil then return body end
	local index = functionIndexById(file, body.functionId)
	if index == 0 then return body end
	local workspace = file.ws
	if workspace ~= nil and workspace.checking ~= nil and workspace.checking > 0 then return body end
	if body.capturesUnverified then
		body = ensureCapturedBody(file, index)
		if body == nil then return nil end
		index = functionIndexById(file, body.functionId)
		if index == 0 then return body end
	end
	if bodyIsCurrent(file, body) and not body.stale then return body end
	if workspace == nil then return body end
	ensureFunction(file, workspace, index)
	local fresh = file.checks[index] or body
	if fresh ~= body then
		local mapped = functionNode(file, index)
		if mapped ~= 0 then fresh.node, fresh.tree = mapped, file.tree end
	end
	return fresh
end



---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@param instruction integer
---@param ir lye.lower.Body
---@return table<integer, boolean>
local function closureWrites(file, body, instruction, ir)
	local cached = body.closureWrites
	if not cached then
		cached = {}
		body.closureWrites = cached
	end
	local held = cached[instruction]
	if held then return held end
	-- Every closure of a body asks; the body's local writes are found once, not per closure.
	local localWrites = body.localWrites
	if localWrites == nil then
		localWrites = {}
		for at = 1, ir.instrCount do
			if ir.op[at] == ops.OP_SETLOCAL then localWrites[#localWrites + 1] = at end
		end
		body.localWrites = localWrites
	end
	local writes = capture.closureWrites(ir, instruction, instructionBlocks(file, body), localWrites)
	cached[instruction] = writes
	return writes
end

--- The slot each declaration owns in this body, built once per body.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@return table<integer, integer>
local function declarationSlots(file, body)
	if body.declarationSlotMap then return body.declarationSlotMap end
	local ir = bodyIR(file, body)
	local map = {}
	for slot = 1, ir.slotCount do
		local declaration = ir.slots[slot].decl
		if declaration ~= 0 and not map[declaration] then map[declaration] = slot end
	end
	body.declarationSlotMap = map
	return map
end

--- The instruction that creates the function starting at `start`, built once per body.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@param start integer
---@return integer
local function closureInstruction(file, body, start)
	if not body.closureAt then
		local ir = bodyIR(file, body)
		local map = {}
		for at = 1, ir.instrCount do
			if ir.op[at] == ops.OP_CLOSURE then
				local closureStart = ir.closureStart and ir.closureStart[at] or 0
				if closureStart ~= 0 and not map[closureStart] then map[closureStart] = at end
			end
		end
		body.closureAt = map
	end
	return body.closureAt[start] or 0
end

--- Declarations another closure in this body writes: their narrowing cannot be snapshotted.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@param fn integer
---@return table<integer, boolean>
local function capturesElsewhere(file, body, fn)
	if body.captureElsewhere then return body.captureElsewhere end
	local map = {}
	local captures = file.skeleton.captures
	for index = 1, #captures do
		local capture = captures[index]
		for writeIndex = 1, #assert(capture).owners do
			if assert(capture).owners[writeIndex] ~= fn then
				map[assert(capture).declStart] = true
				break
			end
		end
	end
	body.captureElsewhere = map
	return map
end

--- The instruction whose capture row answers a child: the call for a noescape callback, the
--- closure for a retained one. A noescape callback runs before the callee returns, so the
--- flow it reads is the call instruction's; argument evaluation between the two is included.
---@param parentBody lye.engine.BodyCheck
---@param instruction integer
---@return integer
---@return boolean
local function captureInstruction(parentBody, instruction)
	local res = parentBody.result
	if res.noescapeClosures ~= nil and res.noescapeClosures[instruction] == true then
		return res.captureCall ~= nil and (res.captureCall[instruction] or instruction) or instruction,
			true
	end
	return instruction, false
end

--- The captured types a parent body recorded at the closure that creates this child.
---@param file lye.engine.File
---@param parentFn integer
---@param parentBody lye.engine.BodyCheck
---@param childIr lye.lower.Body
---@param childStart integer
---@return integer[]?
local function capturedTypesAt(file, parentFn, parentBody, childIr, childStart)
	local parentIr = bodyIR(file, parentBody)
	local instruction = closureInstruction(file, parentBody, childStart)
	if instruction == 0 then return nil end
	local at, noescape = captureInstruction(parentBody, instruction)
	local invalid = noescape and nil or closureWrites(file, parentBody, instruction, parentIr)
	local slots = declarationSlots(file, parentBody)
	local elsewhere = noescape and nil or capturesElsewhere(file, parentBody, parentFn)
	local types = parentBody.upvalueScratch
	if not types then
		types = {}
		parentBody.upvalueScratch = types
	end
	local found = false
	for up = 1, childIr.upvalueCount do
		types[up] = nil
		local slot = slots[childIr.upvalues[up].decl] or 0
		if slot ~= 0 and (noescape or (not invalid[slot]
			and not elsewhere[childIr.upvalues[up].declStart])) then
			-- The parent's own check recorded the closure-point (or call-point) types; there is
			-- no fallback. A missing row is a CLOSURE the parent never executed (dead code, where
			-- `slotTypeAt` also answered 0); anything else is a recording bug.
			local id, recorded = checkRun.captureAt(parentBody.result, slot, at)
			if not recorded then id = 0 end
			if id ~= 0 then
				types[up] = id
				found = true
			end
		elseif noescape then
			local held = parentBody.result.captureUpvalues
				and parentBody.result.captureUpvalues[at] or nil
			if held ~= nil then
				local declared = childIr.upvalues[up].decl
				local declStart = childIr.upvalues[up].declStart
				for index = 1, #held do
					local one = held[index]
					if one.decl == declared
						or (declStart ~= 0 and one.declStart == declStart) then
						if one.type ~= 0 then
							types[up] = one.type
							found = true
						end
						break
					end
				end
			end
		end
	end
	if not found then return nil end
	return types
end

--- The narrowed type a nested body's upvalue holds at the closure that creates it. The
--- enclosing body is checked first, its IR holds the `OP_CLOSURE`, and its result carries the
--- captured slot types recorded at that closure (`checkRun.captureAt`). A write that can reach the
--- closure (including a later write in a loop) means the snapshot cannot hold (TypeScript's
--- rule); so does a write from another closure.
---@param file lye.engine.File
---@param workspace lye.engine.Workspace
---@param fn integer
---@param childIr lye.lower.Body
---@return integer[]?
captureUpvalues = function(file, workspace, fn, childIr)
	local record = file.skeleton.functions[fn]
	local parentFn = record and record.parent or 0
	if childIr.upvalueCount == 0 then return nil end
	local parentBody
	if parentFn == 0 then
		parentBody = file.chunkCheck or ensureChunk(file, workspace)
	else
		parentBody = ensureFunction(file, workspace, parentFn)
	end
	if parentBody == nil then return nil end
	if parentFn == 0 then
		-- A top-level function's captures come from its signature unless the chunk invokes the
		-- literal immediately; only then is the call-point flow the right answer.
		local parentIr = bodyIR(file, parentBody)
		local instruction = closureInstruction(file, parentBody, assert(record).start)
		local _, noescape = captureInstruction(parentBody, instruction)
		if not noescape then return nil end
	end
	return capturedTypesAt(file, parentFn, parentBody, childIr, assert(record).start)
end

--- The positive-length paths a parent body had at the closure that creates this child, so an
--- array index inside a closure gets the same proof the enclosing body had.
---@param file lye.engine.File
---@param workspace lye.engine.Workspace
---@param fn integer
---@param childIr lye.lower.Body
---@return table<integer, boolean>?
capturePositivePaths = function(file, workspace, fn, childIr)
	if childIr.upvalueCount == 0 then return nil end
	local record = file.skeleton.functions[fn]
	if record == nil then return nil end
	local parentFn = record.parent or 0
	local parentBody
	if parentFn == 0 then
		parentBody = file.chunkCheck or ensureChunk(file, workspace)
	else
		parentBody = file.checks[parentFn] or ensureFunction(file, workspace, parentFn)
	end
	if parentBody == nil or parentBody.result.positivePaths == nil then return nil end
	return capture.positivePaths(parentBody.result, bodyIR(file, parentBody), childIr, parentFn,
		record.start)
end

--- Whether a retained body's check was given the same capture inputs it would be given now. The
--- parent's snapshot at the closure and the declaration identities are read from the retained
--- parent check; only when the edit precedes a stored declaration position does that position
--- move. A disagreement (or a parent that is not current) re-checks the child.
---@param file lye.engine.File
---@param workspace lye.engine.Workspace
---@param fn integer
---@param body lye.engine.BodyCheck
---@return boolean
captureInputsSame = function(file, workspace, fn, body, strict)
	local record = file.skeleton.functions[fn]
	if record == nil or not freeNamesSame(body, file.tree) then return false end
	local decls = body.upDecls
	if decls == nil then return true end
	local parentFn = record.parent or 0
	local parentBody = parentFn ~= 0 and file.checks[parentFn] or file.chunkCheck
	if parentBody == nil then return false end
	if parentBody.tree ~= nil and parentBody.tree ~= file.tree then
		-- The parent's check describes an older tree, so its columns cannot name the current
		-- declaration positions. Retained parents are repointed by `retainBody`; one that still
		-- points elsewhere cannot prove the child, so the child is checked again.
		return false
	end
	local parentIr = bodyIR(file, parentBody)
	local instruction = closureInstruction(file, parentBody, record.start)
	if instruction == 0 then return false end
	local at, noescape = captureInstruction(parentBody, instruction)
	-- The chunk is not a parent for retention of ordinary children: their captures remain the
	-- signature's inputs, as before. A noescape callback's call-point row is its input.
	if parentFn == 0 and not noescape then return true end
	local invalid = noescape and nil or closureWrites(file, parentBody, instruction, parentIr)
	local slots = declarationSlots(file, parentBody)
	local elsewhere = capturesElsewhere(file, parentBody, parentFn)
	local inputs = body.upInputs
	for up = 1, #decls do
		local held = decls[up]
		-- `retainBody` shifted the stored position through every edit this body survived, and the
		-- parent check is on the current tree: the position is used exactly once, as it stands.
		local declStart = held.declStart
		local slot = slots[held.decl] or 0
		if slot == 0 and strict and parentBody.tree ~= nil then
			-- A marked body must be proved current. The declaration row names the tree the check
			-- was made against; an edit can renumber rows across trees. The start is the shared
			-- identity, and the name guards against another declaration landing on that offset.
			for at = 1, parentIr.slotCount do
				local declaration = parentIr.slots[at].decl
				local row = declaration ~= 0 and parentBody.tree.declarations[declaration] or nil
				if row ~= nil and row.start == declStart
					and (held.name == nil or parentBody.tree:string(row.name) == held.name) then
					slot = at
					break
				end
			end
		end
		if slot == 0 and strict then
			-- A parent whose current check does not name the declaration cannot prove the child
			-- current; check the body again rather than keep an unproved capture.
			return false
		end
		local current = 0
		if slot ~= 0 and (noescape or (not invalid[slot] and not elsewhere[declStart])) then
			local id, recorded = checkRun.captureAt(parentBody.result, slot, at)
			if recorded and id ~= 0 then current = id end
		elseif noescape then
			local held = parentBody.result.captureUpvalues
				and parentBody.result.captureUpvalues[at] or nil
			if held ~= nil then
				for index = 1, #held do
					local one = held[index]
					if one.decl == decls[up].decl
						or (decls[up].declStart ~= 0 and one.declStart == decls[up].declStart) then
						current = one.type
						break
					end
				end
			end
		end
		if current ~= (inputs and inputs[up] or 0) then return false end
	end
	return true
end
--- Whether a node's value is the join of control-flow paths. A short-circuit or ternary
--- expression has no single instruction of its own; the instruction mapped to its node carries
--- one operand, so a declaration's write column is the only honest answer for it.
---@param tree lye.Tree
---@param node integer
---@return boolean
local function controlFlowValue(tree, node)
	if node == 0 then return false end
	local kind = tree:kind(node)
	if kind == ast.KIND.ternary then return true end
	if kind == ast.KIND.binary then
		local op = tree:op(node)
		return op == "and" or op == "or" or op == "&&" or op == "||" or op == "??"
	end
	return false
end

---@param body lye.engine.BodyCheck?
---@param node integer
---@return integer
local function typeAtNode(body, node)
	if body == nil or node == 0 then return 0 end
	local index = node - body.nodeFirst
	if index < 0 or index >= body.nodeTypeCount then return 0 end
	return body.nodeTypes[index + 1]
end

--- The first order position whose key is >= the wanted key, or 0 when there is none.
---@param order ffi.array<ffi.uint32_t>
---@param keys ffi.array<ffi.uint32_t>
---@param count integer
---@param key integer
---@return integer
local function lowerBound(order, keys, count, key)
	local low, high, found = 1, count, 0
	while low <= high do
		local middle = math.floor((low + high) / 2)
		if keys[order[middle]] >= key then found = middle; high = middle - 1
		else low = middle + 1 end
	end
	return found
end

--- The slot and binding a declaration id owns in this body's cache. Zero when it has none.
---@param body lye.engine.BodyCheck
---@param declaration integer
---@return integer
---@return integer
local function cachedDeclaration(body, declaration)
	local count = body.declarationCount
	if count == 0 then return 0, 0 end
	local order, keys = body.declarationOrder, body.declarationKeys
	local position = lowerBound(assert(order), assert(keys), assert(count), declaration)
	if position == 0 then return 0, 0 end
	local fallback = 0
	while position <= count do
		local entry = assert(order)[position]
		if assert(keys)[entry] ~= declaration then break end
		if assert(body.declarationBindings)[entry] ~= 0 then
			return assert(body.declarationSlots)[entry], assert(body.declarationBindings)[entry]
		end
		if fallback == 0 then fallback = entry end
		position = position + 1
	end
	if fallback ~= 0 then return assert(body.declarationSlots)[fallback], body.declarationBindings[fallback] end
	return 0, 0
end

--- The slot and binding whose node matches. Zero when none does.
---@param body lye.engine.BodyCheck
---@param node integer
---@return integer
---@return integer
local function cachedNode(body, node)
	local count = body.nodeCount
	if count == 0 then return 0, 0 end
	local order, keys = body.nodeOrder, body.nodeKeys
	local position = lowerBound(assert(order), assert(keys), assert(count), node)
	if position == 0 then return 0, 0 end
	local entry = assert(order)[position]
	if assert(keys)[entry] ~= node then return 0, 0 end
	return assert(body.nodeSlots)[entry], assert(body.nodeBindings)[entry]
end

---@param body lye.engine.BodyCheck
---@param declaration integer
---@return integer
local function cachedUpvalueByDecl(body, declaration)
	local count = body.upvalueDeclCount
	if count == 0 then return 0 end
	local position = lowerBound(assert(body.upvalueDeclOrder), assert(body.upvalueDeclKeys), assert(count), declaration)
	if position == 0 then return 0 end
	local entry = assert(body.upvalueDeclOrder)[position]
	if assert(body.upvalueDeclKeys)[entry] ~= declaration then return 0 end
	return assert(body.upvalueDeclValues)[entry]
end

---@param body lye.engine.BodyCheck
---@param start integer
---@return integer
local function cachedUpvalueByStart(body, start)
	local count = body.upvalueStartCount
	if count == 0 then return 0 end
	local position = lowerBound(assert(body.upvalueStartOrder), assert(body.upvalueStartKeys), assert(count), start)
	if position == 0 then return 0 end
	local entry = assert(body.upvalueStartOrder)[position]
	if assert(body.upvalueStartKeys)[entry] ~= start then return 0 end
	return assert(body.upvalueStartValues)[entry]
end

--- The order positions [first, last] whose upvalue is `up`.
---@param body lye.engine.BodyCheck
---@param up integer
---@return integer
---@return integer
local function upvalueTouchRange(body, up)
	local count = body.upvalueTouchCount
	if count == 0 then return 0, 0 end
	local order, keys = body.upvalueTouchOrder, body.upvalueTouchUp
	local position = lowerBound(assert(order), assert(keys), assert(count), up)
	if position == 0 then return 0, 0 end
	local last = position
	while last <= count and assert(keys)[assert(order)[last]] == up do last = last + 1 end
	return position, last - 1
end

--- The binding of a slot live at an instruction; zero when none is.
---@param body lye.engine.BodyCheck
---@param slot integer
---@param instruction integer
---@return integer
local function cachedBindingForSlot(body, slot, instruction)
	local count = body.bindingSlotCount
	if count == 0 then return 0 end
	local order, keys = body.bindingSlotOrder, body.bindingSlotKeys
	local position = lowerBound(assert(order), assert(keys), assert(count), slot)
	if position == 0 then return 0 end
	local chosen = 0
	while position <= count do
		local entry = assert(order)[position]
		if assert(keys)[entry] ~= slot then break end
		local first = assert(body.bindingSlotFirst)[entry]
		if first > instruction then break end
		chosen = entry
		if instruction <= assert(body.bindingSlotLast)[entry] then return assert(body.bindingSlotIndexes)[entry] end
		position = position + 1
	end
	if chosen == 0 then return 0 end
	return assert(body.bindingSlotIndexes)[chosen]
end

--- The slot a declaration owns in this body, or 0 when the body does not hold it.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@param declaration integer
---@param node integer?
---@return integer
---@return lye.lower.binding?
---@return integer
local function slotOfDeclaration(file, body, declaration, node)
	-- The body's query caches are built on the first hover that needs them: keeping a cache for
	-- every checked body is a per-file memory cost most documents never use.
	if body.declarationKeys == nil then prepareQuery(file, body) end
	if body.declarationKeys ~= nil then
		local slot, bindingIndex = cachedDeclaration(body, declaration)
		if slot ~= 0 or bindingIndex ~= 0 then return slot, nil, bindingIndex end
		if node ~= nil and node ~= 0 then
			slot, bindingIndex = cachedNode(body, node)
			if slot ~= 0 or bindingIndex ~= 0 then return slot, nil, bindingIndex end
		end
	end
	local ir = bodyIR(file, body)
	local slots = ir.slots
	for slot = 1, ir.slotCount do
		if slots[slot].decl == declaration then
			for binding = 1, ir.bindingCount do
				local held = ir.bindings[binding]
				if held.decl == declaration then return held.slot, held, binding end
			end
			return slot, nil, 0
		end
	end
	for binding = 1, ir.bindingCount do
		local held = ir.bindings[binding]
		if held.decl == declaration then return held.slot, held, binding end
	end
	if node ~= nil and node ~= 0 then
		for binding = 1, ir.bindingCount do
			local held = ir.bindings[binding]
			if held.node == node then return held.slot, held, binding end
		end
	end
	return 0, nil, 0
end

--- The instruction the AST node owns in this body, or 0.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@param node integer
---@return integer
local function instructionOfNode(file, body, node)
	local ir = bodyIR(file, body)
	local index = node - ir.nodeFirst
	if index >= 0 and index < ir.nodeCount then
		local instruction = ir.instrOfNode[index]
		if instruction ~= 0 then return instruction end
	end
	for instruction = 1, ir.instrCount do
		if ir.node[instruction] == node then return instruction end
	end
	return 0
end

--- The last skeleton function whose span starts at or before an offset, or 0. Functions are in
--- source order and their spans nest, so the containing body is this one or an ancestor.
---@param file lye.engine.File
---@param offset integer
---@return integer
local function functionIndexAt(file, offset)
	local functions = file.skeleton.functions
	local low, high, found = 1, #functions, 0
	while low <= high do
		local middle = math.floor((low + high) / 2)
		if assert(functions[middle]).start <= offset then
			found = middle
			low = middle + 1
		else
			high = middle - 1
		end
	end
	return found
end

--- The innermost checked body whose span holds an offset. While the deferred pass still owes
--- bodies, the body the answer needs is checked on demand: the innermost function holding the
--- offset, or the module chunk for top-level text. A function's captures read its enclosing
--- body's columns, and `ensureFunction` checks that enclosing body on the same call when the
--- function has upvalues, so no body the answer does not read is checked.
---@param file lye.engine.File
---@param offset integer
---@return lye.engine.BodyCheck?
local function bodyAtOffset(file, offset)
	local functions = file.skeleton.functions
	if file.checkPending then
		local index = functionIndexAt(file, offset)
		while index ~= 0 do
			local record = functions[index]
			if assert(record).start <= offset and offset <= assert(record).stop then
				local body = ensureFunction(file, file.ws, index)
				if body ~= nil then return body end
				break
			end
			index = assert(record).parent or 0
		end
		if file.chunkCheck == nil then ensureChunk(file, file.ws) end
	end
	-- Climb from the last function starting at or before the offset: the containing bodies are
	-- exactly its ancestors.
	local index = functionIndexAt(file, offset)
	while index ~= 0 do
		local body = file.checks[index]
		if body ~= nil and body.start <= offset and offset <= body.stop then
			return refreshBody(file, body)
		end
		index = functions[index].parent or 0
	end
	return refreshBody(file, file.chunkCheck)
end

--- The body that answers a node: the innermost body holding the node's start offset.
---@param file lye.engine.File
---@param node integer node id (not a byte offset)
---@return lye.engine.BodyCheck?
local function checkAtNode(file, node)
	if node > file.tree.count then
		-- A node id past the tree is a byte offset or a stale id: reading the columns would be a
		-- wild FFI load, so fail at the mix-up instead of answering from unrelated memory.
		error(string.format("checkAtNode got node %d beyond tree count %d (a byte offset?)\n%s",
			node, file.tree.count, debug.traceback("", 2)), 2)
	end
	if node == 0 then return nil end
	return bodyAtOffset(file, file.tree:start(node))
end

--- The narrowed type a slot holds just before an instruction; the result type when the slot is
--- not a live local there.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@param slot integer
---@param instruction integer
---@return integer
local function narrowedType(file, body, slot, instruction)
	if instruction <= 0 or instruction > body.result.instrCount then return 0 end
	local ir = bodyIR(file, body)
	if instruction > ir.instrCount then return 0 end
	local op = ir.op[instruction]
	if op == ops.OP_GETLOCAL and ir.a[instruction] == slot then
		local read = slotEntryAt(body.result, instruction)
		if read ~= 0 then return read end
	end
	if slot > 0 then
		return checkRun.slotTypeAt(body.result, slot, instruction)
	end
	local read = slotEntryAt(body.result, instruction)
	if read ~= 0 then return read end
	return typeOfAt(body.result, instruction) or 0
end

--- The instructions of a body ordered by the source start of their node. Cached: a query
--- between statements must not rescan every instruction.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@return integer[]
local function instructionOrder(file, body)
	local order = body.instructionOrder
	-- The order depends on the tree and function node, not the lowered IR object. Keeping the IR
	-- just for identity retained every body's full lowering; the file already owns the tree.
	if order ~= nil and body.instructionTree == file.tree and body.instructionNode == body.node then
		return order
	end
	local ir = bodyIR(file, body)
	local tree = file.tree
	local starts = {}
	order = {}
	for instruction = 1, ir.instrCount do
		local node = ir.node[instruction]
		if node ~= nil and node ~= 0 then
			starts[instruction] = tree:start(node)
			order[#order + 1] = instruction
		end
	end
	body.instructionStarts = starts
	orderOps.sortInstructions(order, starts)
	body.instructionOrder = order
	body.instructionTree, body.instructionNode = file.tree, body.node
	return order
end

--- Build the per-result query caches while the checked body still owns its IR: flat FFI
--- columns keyed by declaration, node, upvalue and slot, each with a sorted order column, so a
--- hover answers from the body without lowering it. One allocation set per checked body version.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@return nil
prepareQuery = function(file, body)
	local ir = bodyIR(file, body)
	buildBodyIndex(file, body)
	instructionOrder(file, body)
	local tree = file.tree
	local slotCount = ir.slotCount
	local bindingCount = ir.bindingCount
	local instructionCount = ir.instrCount
	local capacity = bindingCount + slotCount + 8

	-- Declarations: a slot names one, and a binding names one; the binding entry wins a lookup
	-- because it carries the live range.
	local declKey = ffi.new("uint32_t[?]", capacity + 1)
	local declSlot = ffi.new("uint32_t[?]", capacity + 1)
	local declBinding = ffi.new("uint32_t[?]", capacity + 1)
	local decls = 0
	for slot = 1, slotCount do
		local declaration = ir.slots[slot].decl
		if declaration ~= 0 then
			decls = decls + 1
			declKey[decls], declSlot[decls], declBinding[decls] = declaration, slot, 0
		end
	end
	for binding = 1, bindingCount do
		local held = ir.bindings[binding]
		if held.decl ~= 0 then
			decls = decls + 1
			declKey[decls], declSlot[decls], declBinding[decls] = held.decl, held.slot, binding
		end
	end
	body.declarationKeys, body.declarationSlots, body.declarationBindings = declKey, declSlot, declBinding
	body.declarationOrder = orderOps.sortedOrder(declKey, nil, decls)
	body.declarationCount = decls

	-- Nodes: a parameter or synthesized declaration may be keyed by its node instead of its id.
	local nodeKey = ffi.new("uint32_t[?]", capacity + 1)
	local nodeSlot = ffi.new("uint32_t[?]", capacity + 1)
	local nodeBinding = ffi.new("uint32_t[?]", capacity + 1)
	local nodes = 0
	for binding = 1, bindingCount do
		local held = ir.bindings[binding]
		if held.node ~= 0 then
			nodes = nodes + 1
			nodeKey[nodes], nodeSlot[nodes], nodeBinding[nodes] = held.node, held.slot, binding
		end
	end
	body.nodeKeys, body.nodeSlots, body.nodeBindings = nodeKey, nodeSlot, nodeBinding
	body.nodeOrder = orderOps.sortedOrder(nodeKey, nil, nodes)
	body.nodeCount = nodes

	-- Upvalues by the declaration they capture, and by that declaration's start.
	local upCount = ir.upvalueCount
	local upDeclKey = ffi.new("uint32_t[?]", upCount + 1)
	local upDeclValue = ffi.new("uint32_t[?]", upCount + 1)
	local upStartKey = ffi.new("uint32_t[?]", upCount + 1)
	local upStartValue = ffi.new("uint32_t[?]", upCount + 1)
	local declEntries, startEntries = 0, 0
	for up = 1, upCount do
		local declaration = ir.upvalues[up].decl
		if declaration ~= 0 then
			declEntries = declEntries + 1
			upDeclKey[declEntries], upDeclValue[declEntries] = declaration, up
		end
		local declStart = ir.upvalues[up].declStart
		if declStart ~= 0 then
			startEntries = startEntries + 1
			upStartKey[startEntries], upStartValue[startEntries] = declStart, up
		end
	end
	body.upvalueDeclKeys, body.upvalueDeclValues = upDeclKey, upDeclValue
	body.upvalueDeclOrder = orderOps.sortedOrder(upDeclKey, nil, declEntries)
	body.upvalueDeclCount = declEntries
	body.upvalueStartKeys, body.upvalueStartValues = upStartKey, upStartValue
	body.upvalueStartOrder = orderOps.sortedOrder(upStartKey, nil, startEntries)
	body.upvalueStartCount = startEntries

	-- Captured reads and writes, ordered by upvalue and then source start.
	local upTouchUp = ffi.new("uint32_t[?]", instructionCount + 1)
	local upTouchStart = ffi.new("uint32_t[?]", instructionCount + 1)
	local upTouchStop = ffi.new("uint32_t[?]", instructionCount + 1)
	local upTouchInstr = ffi.new("uint32_t[?]", instructionCount + 1)
	local upTouches = 0
	for instruction = 1, instructionCount do
		local op = ir.op[instruction]
		if op == ops.OP_GETUPVALUE or op == ops.OP_SETUPVALUE then
			local node = ir.node[instruction]
			if node ~= 0 then
				upTouches = upTouches + 1
				upTouchUp[upTouches] = ir.a[instruction]
				upTouchStart[upTouches] = tree:start(node)
				upTouchStop[upTouches] = tree:stop(node)
				upTouchInstr[upTouches] = instruction
			end
		end
	end
	body.upvalueTouchUp, body.upvalueTouchStart, body.upvalueTouchStop, body.upvalueTouchInstruction =
		upTouchUp, upTouchStart, upTouchStop, upTouchInstr
	body.upvalueTouchOrder = orderOps.sortedOrder(upTouchUp, upTouchStart, upTouches)
	body.upvalueTouchCount = upTouches

	-- The first local column of each slot, for a declaration hover with no binding.
	local slotFirst = ffi.new("int32_t[?]", slotCount + 1)
	for instruction = 1, instructionCount do
		local op = ir.op[instruction]
		if op == ops.OP_GETLOCAL or op == ops.OP_SETLOCAL then
			local slot = ir.a[instruction]
			if slot ~= 0 and slotFirst[slot] == 0 then
				slotFirst[slot] = typeOfAt(body.result, instruction)
			end
		end
	end
	body.slotFirstTypes = slotFirst


	-- Bindings grouped by slot, ordered by the instruction the binding starts at.
	local bindSlot = ffi.new("uint32_t[?]", capacity + 1)
	local bindIndex = ffi.new("uint32_t[?]", capacity + 1)
	local bindFirst = ffi.new("uint32_t[?]", capacity + 1)
	local bindLast = ffi.new("uint32_t[?]", capacity + 1)
	local binds = 0
	for binding = 1, bindingCount do
		local held = ir.bindings[binding]
		if held.slot ~= 0 then
			binds = binds + 1
			bindSlot[binds], bindIndex[binds], bindFirst[binds], bindLast[binds] =
				held.slot, binding, held.first, held.last
		end
	end
	body.bindingSlotKeys, body.bindingSlotIndexes = bindSlot, bindIndex
	body.bindingSlotFirst, body.bindingSlotLast = bindFirst, bindLast
	body.bindingSlotOrder = orderOps.sortedOrder(bindSlot, bindFirst, binds)
	body.bindingSlotCount = binds
end

--- The first instruction whose node starts at or after an offset, or 0 when every instruction
--- starts before it.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@param offset integer
---@return integer
local function instructionAtOrAfter(file, body, offset)
	local order = instructionOrder(file, body)
	local starts = body.instructionStarts
	local low, high, found = 1, #order, 0
	while low <= high do
		local middle = math.floor((low + high) / 2)
		if assert(starts)[order[middle]] >= offset then found = middle; high = middle - 1
		else low = middle + 1 end
	end
	if found == 0 then
		-- A comment after the last instruction's start (inside an empty branch, say) has no
		-- following instruction. The innermost node whose span covers it names the branch.
		local tree, ir, order = file.tree, bodyIR(file, body), order
		local best, bestSpan = 0, math.huge
		for index = #order, 1, -1 do
			local instruction = order[index]
			local node = ir.node[instruction]
			if node ~= 0 then
				local start, stop = tree:start(node), tree:stop(node)
				if offset >= start and offset <= stop and stop - start < bestSpan then
					best, bestSpan = instruction, stop - start
				end
			end
		end
		return best
	end
	-- A comment at the tail of a branch has no instruction of its own. The first instruction at
	-- or after it may belong to the continuation block (a `JUMP` carries its `if` statement's
	-- start), which would answer with the joined state instead of the branch's entry. Prefer the
	-- nearest instruction whose node's source span contains the offset.
	local tree = file.tree
	local ir = bodyIR(file, body)
	local candidate = order[found]
	-- An instruction that starts exactly at the offset is the statement's own code. The scan
	-- below is for a comment or gap inside a branch, where the nearest instruction is the
	-- continuation and its joined state would answer instead of the branch's.
	if assert(starts)[candidate] == offset then return assert(candidate) end
	local scan = found - 1
	local scanned = 0
	while scan >= 1 and scanned < 64 do
		local instruction = assert(order[scan])
		local node = ir.node[instruction]
		if node ~= 0 then
			local start, stop = tree:start(node), tree:stop(node)
			if offset >= start and offset <= stop then return instruction end
		end
		scan = scan - 1
		scanned = scanned + 1
	end
	return assert(candidate)
end

--- The type a slot holds at a source offset: the checker's entry state for the first
--- instruction at or after it, or the state the slot's last binding ends in when the offset is
--- past the body. Zero when the body cannot answer for that slot.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@param slot integer
---@param offset integer
---@return integer
local function slotAtOffset(file, body, slot, offset)
	local ir = bodyIR(file, body)
	local instruction = instructionAtOrAfter(file, body, offset)
	if instruction == 0 or instruction > ir.instrCount then instruction = ir.instrCount end
	if instruction < 1 then return 0 end
	-- A name at the base of its own table write (`names[#names + 1] = name`) answers with the
	-- shape the write gives it: the hover is about the table being built, not the value it had
	-- before the statement. Operand reads still resolve to their own instructions.
	local op = ir.op[instruction]
	if op == ops.OP_SETINDEX and ir.a[instruction] == slot and instruction < ir.instrCount then
		instruction = instruction + 1
	end
	local held = checkRun.slotTypeAt(body.result, slot, instruction)
	return held or 0
end

--- The type a captured name holds at an offset inside the function that captures it. The
--- inner body's own read columns answer: asking the declaring body would re-run its checker for
--- a name the inner body already typed.
--- The value a captured name holds after one touch. A store itself sits before the state it
--- writes: a plain `SETUPVALUE` leaves its post-store state only in the operand slot, and an
--- index write (`cache[k] = v`) records the evolved type on its own instruction.
---@param body lye.engine.BodyCheck
---@param up integer
---@param instruction integer
---@return integer
local function upvalueTouchType(body, up, instruction)
	local ir = body.result.ir
	local upWrite = body.result.upWrite
	if upWrite ~= nil and upWrite[instruction] == up then
		local evolved = typeOfAt(body.result, instruction) or 0
		if evolved ~= 0 then return evolved end
	elseif ir ~= nil and ir.op[instruction] == ops.OP_SETUPVALUE and ir.a[instruction] == up then
		local written = checkRun.slotTypeAt(body.result, ir.b[instruction], instruction)
		if written ~= nil and written ~= 0 then return written end
	end
	local read = slotEntryAt(body.result, instruction)
	if read ~= 0 then return read end
	return typeOfAt(body.result, instruction) or 0
end

---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@param up integer
---@param offset integer
---@return integer
local function upvalueTypeAt(file, body, up, offset)
	local lo, hi = upvalueTouchRange(body, up)
	if lo == 0 then return 0 end
	local order = body.upvalueTouchOrder
	local starts = body.upvalueTouchStart
	local low, high, found = lo, hi, 0
	while low <= high do
		local middle = math.floor((low + high) / 2)
		if assert(starts)[assert(order)[middle]] <= offset then found = middle; low = middle + 1
		else high = middle - 1 end
	end
	local position = found ~= 0 and assert(order)[found] or 0
	if position ~= 0 and offset <= assert(body.upvalueTouchStop)[position] then
		return upvalueTouchType(body, up, assert(body.upvalueTouchInstruction)[position])
	end
	local forward = found ~= 0 and found + 1 or lo
	while forward <= hi do
		local entry = assert(order)[forward]
		if assert(starts)[entry] >= offset then
			return upvalueTouchType(body, up, assert(body.upvalueTouchInstruction)[entry])
		end
		forward = forward + 1
	end
	if position ~= 0 then
		local typed = upvalueTouchType(body, up, assert(body.upvalueTouchInstruction)[position])
		if typed ~= 0 then return typed end
	end
	return 0
end

local variableType

--- The union of the writes a binding sees. Used when the offset is past the binding's last
--- touch: a marker after a branch or loop sees every value the binding can hold, not whichever
--- arm or declaration happened to be written last.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@param slot integer
---@param touches lye.engine.Touch[]
---@param count integer
---@param offset integer
---@return integer
local function writeUnion(file, body, slot, touches, count, offset)
	local result = 0
	for index = 1, count do
		local touch = touches[index]
		if assert(touch).start > offset then break end
		local id = 0
		if assert(touch).synthetic then
			id = narrowedType(file, body, slot, touch.instruction)
		elseif assert(touch).op == ops.OP_SETLOCAL then
			id = typeOfAt(body.result, assert(touch).instruction) or 0
		end
		if id ~= 0 then result = result == 0 and id or file.store:union2(result, id) end
	end
	-- A single literal is a mutable location's value and widens; a union of literals is what
	-- several writes or a branch proved and keeps its members.
	if result ~= 0 and file.store:kindOf(result) ~= types.KIND.union then
		result = file.store:widenLiterals(result)
	end
	return result
end

--- Writes a captured name has in the bodies that capture it. The declaring body's touch list
--- only holds its own instructions, so an upvalue mutated through a closure needs these.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@return table<integer, integer>
---@return table<integer, integer>
local function bodyUpvalueWrites(file, body)
	if body.upvalueWriteByDecl ~= nil then return assert(body.upvalueWriteByDecl), assert(body.upvalueWriteByStart) end
	local byDecl, byStart = {}, {}
	local ir = body.result.ir or bodyIR(file, body)
	local upWrite = body.result.upWrite
	for up = 1, ir.upvalueCount do
		local held = ir.upvalues[up]
		local written = 0
		for instruction = 1, ir.instrCount do
			if upWrite[instruction] == up then
				-- An index write through the capture evolved it (`cache[k] = v`): the evolved type
				-- is what the name holds after the body. A body that only reads the capture is not
				-- a writer: its narrowed read is not a value the name can hold.
				local one = typeOfAt(body.result, instruction) or 0
				if one ~= 0 then written = written == 0 and one or file.store:union2(written, one) end
			end
		end
		local id = written
		if id ~= 0 then
			if held.decl ~= 0 then byDecl[held.decl] = id end
			if held.declStart ~= 0 then byStart[held.declStart] = id end
		end
	end
	body.upvalueWriteByDecl, body.upvalueWriteByStart = byDecl, byStart
	return byDecl, byStart
end

---@param file lye.engine.File
---@param variable lye.engine.Variable
---@param skip lye.engine.BodyCheck
---@return integer
local function upvalueWriteUnion(file, variable, skip)
	local result = 0
	-- The skeleton records every function that writes the captured name, including the one that
	-- declares it. Read only those bodies: a hover on a captured name must not refresh every
	-- function in the file.
	local capture = file.captureByStart ~= nil and file.captureByStart[variable.start] or nil
	---@param fn integer
	local function addBody(fn)
		local body = file.checks[fn]
		if body == nil then
			ensureFunction(file, file.ws, fn)
			body = file.checks[fn]
		end
		if body ~= nil and body ~= skip then
			body = refreshBody(file, body)
			if body ~= nil and body ~= skip then
				local byDecl, byStart = bodyUpvalueWrites(file, body)
				-- The declaration start is unique in the file; declaration indices collide across
				-- bodies, so the start must win for a captured name.
				local id = byStart[variable.start]
				if id == nil then id = byDecl[variable.id] end
				if id ~= nil then result = result == 0 and id or file.store:union2(result, id) end
			end
		end
	end
	if capture ~= nil then
		local seen = {}
		for at = 1, #capture.owners do
			local owner = capture.owners[at]
			if owner ~= 0 and not seen[owner] then
				seen[owner] = true
				addBody(owner)
			end
		end
	else
		-- A deferred change leaves holes in `file.checks`; the skeleton's function count is the
		-- stable length, and a missing body simply has no writes yet.
		for fn = 1, #file.skeleton.functions do addBody(fn) end
	end
	return result
end

--- The type of a method parameter from the field the method implements. A method body
--- `function x:call(y)` has no annotation of its own for `y`; the class its receiver is typed as
--- declares `---@field call fun(self: App, x: string): number`, and the parameter is that field's
--- parameter at the same position (both include `self`).
---@param file lye.engine.File
---@param variable lye.engine.Variable
---@return integer
local function methodParameterType(file, variable)
	if variable.fnIndex == nil or variable.paramIndex == nil then return 0 end
	local record = file.skeleton.functions[variable.fnIndex]
	if record == nil or not record.isMethod or record.className == nil or record.name == nil then
		return 0
	end
	local method = record.name:match("[.:]([^.:]+)$") or record.name
	if method == "" then return 0 end
	ensureVariables(file)
	local variables = assert(file.variables)
	local receiver
	for index = 1, #variables do
		local candidate = variables[index]
		if candidate.name == record.className and candidate.start <= record.start
			and (receiver == nil or candidate.start > receiver.start) then
			receiver = candidate
		end
	end
	local base = receiver ~= nil and variableType(file, receiver, record.start) or 0
	if receiver == nil or file.store:kindOf(base) ~= types.KIND.class then
		-- The skeleton names the receiver by the class it is when an annotation gave it one
		-- (`---@type App; local x = {}; function x:call(y)`), and there is no variable called
		-- `App`: the class is the receiver's type in that spelling.
		local declared = record.className ~= nil
			and sigFields.classOf(assert(file.ws).sig, file.sigFile.index, record.className) or 0
		if declared ~= 0 then base = declared end
	end
	if file.store:kindOf(base) ~= types.KIND.class then return 0 end
	-- A declared class keeps its fields in the file that declared it: resolve the class id to
	-- that (file, class row) before asking for the field.
	local sourceFile, classIndex = sigFields.sourceOf(file.ws.sig, base, file.store)
	local held = sourceFile ~= 0
		and sigFields.fieldOf(file.ws.sig, sourceFile, classIndex, method)
		or sigFields.fieldOf(file.ws.sig, file.sigFile.index, base, method)
	if held == nil or held == 0 or file.store:kindOf(held) ~= types.KIND.fn then return 0 end
	if variable.paramIndex > file.store:vecCount(1, held) then return 0 end
	return file.store:vecAt(1, held, variable.paramIndex) or 0
end

--- The parameter type a declaration above an inline literal promises it: `---@type fun(a: number)`
--- above `local f = function(a) ... end` is the callable the literal is written for.
---@param file lye.engine.File
---@param record lye.skeleton.Function
---@param paramIndex integer
---@return integer
local function literalParameterType(file, record, paramIndex)
	local id = record.id
	if type(id) ~= "string" then return 0 end
	local store = file.store
	local name = id:match("^local:(.+)$")
	if name ~= nil then
		local skeletonTable = file.skeleton
		for index = 1, columns.fileLocalCount(skeletonTable) do
			local annotation = columns.fileLocalAnnotation(skeletonTable, index)
			if annotation ~= nil and columns.fileLocalName(skeletonTable, index) == name
				and columns.fileLocalStart(skeletonTable, index) < record.start then
				local wanted = sig.typeOfText(file.ws.sig, file.sigFile.index, annotation, 0)
				if wanted ~= 0 and store:kindOf(wanted) == types.KIND.fn then
					if paramIndex <= store:vecCount(1, wanted) then
						return store:vecAt(1, wanted, paramIndex) or 0
					end
				end
			end
		end
		return 0
	end
	-- `x.call = function(y)` is written for the field the receiver declares.
	local ownerName, fieldName = id:match("^(.+)%.([^.]+)$")
	if ownerName == nil then return 0 end
	ensureVariables(file)
	local variables = assert(file.variables)
	local owner
	for index = 1, #variables do
		local candidate = variables[index]
		if candidate.name == ownerName and candidate.start <= record.start
			and (owner == nil or candidate.start > owner.start) then
			owner = candidate
		end
	end
	if owner == nil then return 0 end
	local baseType = variableType(file, owner, record.start)
	if baseType == 0 then return 0 end
	local sourceFile, classIndex = sigFields.sourceOf(assert(file.ws).sig, baseType, file.store)
	local wanted
	if sourceFile ~= 0 then
		wanted = sigFields.fieldOf(file.ws.sig, sourceFile, classIndex, fieldName)
	else
		wanted = file.store:fieldOf(baseType, fieldName) or 0
	end
	if wanted == 0 or store:kindOf(wanted) ~= types.KIND.fn then return 0 end
	-- The literal omits the receiver the field spells: `function(y)` for `fun(self: X, x: string)`.
	local count = store:vecCount(1, wanted)
	local shift = count == columns.paramCount(record) + 1 and 1 or 0
	if paramIndex + shift > count then return 0 end
	return store:vecAt(1, wanted, paramIndex + shift) or 0
end

--- The contextual type an inline literal's parameter was given at its call site. The checker
--- seeds a closure argument's parameters from the callable it is handed to (`s:gsub(p, function(c))`
--- types `c` as the pattern's capture); a hover on the parameter declaration reads that column,
--- not the literal's own unannotated `any`.
---@param file lye.engine.File
---@param variable lye.engine.Variable
---@return integer
local function checkedParameterType(file, variable)
	if variable.paramIndex == nil or variable.fnIndex == nil then return 0 end
	local body = variable.node ~= 0 and checkAtNode(file, variable.node) or nil
	if body == nil and variable.node == 0 then
		-- A parameter found by name (its declaration carries no node) is still seeded by the
		-- call site that passed the closure: read its own function body's first column.
		body = ensureCapturedBody(file, variable.fnIndex)
		if body == nil then
			local record = file.skeleton.functions[variable.fnIndex]
			if record ~= nil then body = bodyAtOffset(file, record.start) end
		end
	end
	if body == nil then return 0 end
	local slot = slotOfDeclaration(file, body, variable.id, variable.node)
	if slot == 0 then
		local ir = bodyIR(file, body)
		if variable.paramIndex > ir.slotCount then return 0 end
		slot = variable.paramIndex
	end
	if body.slotFirstTypes == nil then prepareQuery(file, body) end
	local first = body.slotFirstTypes ~= nil and body.slotFirstTypes[slot] or 0
	return first ~= 0 and first or 0
end

---@param file lye.engine.File
---@param initial integer
---@return integer
local function requireInitializerType(file, initial)
	if initial == nil or initial == 0 then return 0 end
	local tree = file.tree
	if tree:kind(initial) ~= ast.KIND.call or tree:calleeId(initial) ~= ast.STR.require
		or tree:argCount(initial) < 1 then return 0 end
	local argument = tree:argAt(initial, 1)
	if tree:kind(argument) ~= ast.KIND.string then return 0 end
	local moduleName = tree:value(argument)
	if type(moduleName) ~= "string" or moduleName == "" then return 0 end
	local skeleton = file.skeleton
	if skeleton == nil then return 0 end
	local globals = skeleton.globals
	if globals ~= nil then
		for index = 1, #globals do
			if globals[index].name == "require" then return 0 end
		end
	end
	for index = 1, columns.fileLocalCount(skeleton) do
		if columns.fileLocalName(skeleton, index) == "require" then return 0 end
	end
	local record = file.sigFile
	if record == nil or file.ws == nil or file.ws.sig == nil then return 0 end
	local held = sigModule.moduleType(file.ws.sig, record.index, moduleName)
	if held == nil or held == 0 then return 0 end
	return held
end

---@param file lye.engine.File
---@param variable lye.engine.Variable
---@param offset integer
---@return integer
variableType = function(file, variable, offset)
	-- A `local a, b = f()` names several declarations on one syntax node. The node's own
	-- checker type is the last result; each name reads its slot's first assigned column instead.
	if variable.node ~= 0 and offset <= file.tree:stop(variable.node)
		and file.tree:declarationCountAt(variable.node) > 1 then
		-- The query offset may sit exactly on a nested function literal's `end`, which is also
		-- the declaration's last token: `bodyAtOffset(offset)` would then pick the literal's
		-- body and answer the name from its slots. The declaration's body is the one its own
		-- start is in.
		local body = bodyAtOffset(file, variable.start)
		if body == nil then body = bodyAtOffset(file, offset) end
		if body ~= nil then
			local slot = slotOfDeclaration(file, body, variable.id, variable.node)
			local first = slot ~= 0 and assert(body.slotFirstTypes)[slot] or 0
			if first ~= 0 then return first end
		end
	end
	-- A `---@type fun(...)` above a function declaration is the promise for the name, not the
	-- literal's own body signature (which can differ, e.g. it may hand back fewer values). The
	-- declaration writes the value once; nobody reassigns it.
	if variable.declaredType ~= nil and variable.declaration ~= nil
		and variable.declaration:isFunction() and #variable.assignments == 0 then
		return variable.declaredType
	end
	local initial = variable.declaration and variable.declaration:valueIndex() or nil
	-- A chunk local initialized directly from `require` has its module's export type without
	-- checking the whole chunk: the query resolves the module exactly as the checker would, and
	-- a hover on the declaration does not need the other top-level statements checked.
	if initial ~= nil and initial ~= 0 and variable.declaredType == nil
		and not variable.declaration:isFunction()
		and variable.node ~= 0 and offset <= file.tree:stop(variable.node)
		and functionIndexAt(file, variable.start) == 0 then
		local held = requireInitializerType(file, initial)
		if held ~= 0 then return held end
	end
	-- An annotated local with no initializer and no later write holds its annotation at every
	-- offset. The body register still contains nil, but the name's declared type is its value.
	if initial == nil and variable.declaredType ~= nil and #variable.assignments == 0 then
		return variable.declaredType
	end
	if variable.node ~= 0 and file.tree:declarationCountAt(variable.node) > 1
		and offset > file.tree:stop(variable.node)
		and initial ~= nil and initial ~= 0 and file.tree:kind(initial) == ast.KIND.call then
		local body = bodyAtOffset(file, offset)
		if body ~= nil then
			local slot, binding, bindingIndex = slotOfDeclaration(file, body, variable.id, variable.node)
			-- The cached declaration lookup answers the slot and the binding index; the binding
			-- row itself is materialized here only when the slow path already handed it over.
			if binding == nil and bindingIndex ~= 0 then
				binding = bodyIR(file, body).bindings[bindingIndex]
			end
			if slot ~= 0 then
				-- The answer is the flow state of *this binding* at the query offset. A register
				-- the body reused for another declaration is only read while this binding still
				-- owns it; past its live range the declaration's own store column is the value.
				local ir = bodyIR(file, body)
				local at = instructionAtOrAfter(file, body, offset)
				if at == 0 or at > ir.instrCount then at = ir.instrCount end
				local owned = false
				if binding ~= nil and binding.first ~= 0 then
					local owner = bindingIndex ~= 0 and bindingIndex
						or cachedBindingForSlot(body, slot, binding.first)
					local live = at >= binding.first
						and (binding.last == 0 or at <= binding.last)
					owned = live and owner ~= 0 and cachedBindingForSlot(body, slot, at) == owner
				end
				if owned then
					-- The store itself sits before the state it writes; read one instruction after.
					local readAt = at
					if at <= binding.first then readAt = math.min(binding.first + 1, ir.instrCount) end
					local held = checkRun.slotTypeAt(body.result, slot, readAt) or 0
					if held ~= 0 then return held end
				end
				if binding ~= nil and binding.first ~= 0 and #variable.assignments == 0 then
					local written = slotEntryAt(body.result, binding.first) or 0
					if written == 0 then written = typeOfAt(body.result, binding.first) or 0 end
					if written ~= 0 then return written end
				end
				-- A name reassigned later keeps flow as the answer; clamp it to this binding's
				-- live range so the register's other declarations are never read.
				local live = offset
				local limit = 0
				if binding ~= nil and binding.last ~= 0 then
					local owner = bindingIndex ~= 0 and bindingIndex
						or cachedBindingForSlot(body, slot, binding.first)
					if owner ~= 0 and cachedBindingForSlot(body, slot, at) ~= owner then
						limit = variable.stop or 0
					end
				end
				if limit ~= 0 and live > limit then live = limit end
				local held = slotAtOffset(file, body, slot, live)
				if held ~= 0 then return held end
				local first = body.slotFirstTypes ~= nil and body.slotFirstTypes[slot] or 0
				if first ~= 0 then return first end
			end
		end
	end
	local declaration = variable.node ~= 0 and offset <= file.tree:stop(variable.node)
	-- A name with no write after its declaration holds the declaration's value at every later
	-- offset: reading the end-of-file slot for `local other = 1` is not a different location.
	-- No whole-file variable list is read on a hover: a declaration with no write after it is
	-- answered by its own write column below, not by scanning the file's assignments. A mutable
	-- local nobody assigns is not narrowed by its later reads either, but that only holds after
	-- its binding ends: inside the scope a guard may narrow it, and a read after the scope is
	-- already answered by the binding-exit snapshot. The initializer path is only the fallback
	-- for a register a later binding reused.
	local steady = false
	if #variable.assignments == 0 then
		local declBody = bodyAtOffset(file, variable.start)
		if declBody ~= nil then
			local slot, binding = slotOfDeclaration(file, declBody, variable.id, variable.node)
			if slot ~= 0 and binding ~= nil and binding.last ~= 0 then
				local lastNode = bodyIR(file, declBody).node[binding.last]
				local limit = variable.stop or 0
				if lastNode ~= nil and lastNode ~= 0 then
					local nodeStop = file.tree:stop(lastNode)
					if nodeStop > limit then limit = nodeStop end
				end
				steady = limit ~= 0 and offset > limit
			end
		end
	end
	local immutable = variable.declaration ~= nil and variable.declaration:isConst()
	if (declaration or immutable or steady) and variable.declaredType == nil
		and not variable.declaration:isFunction() then
		local value = variable.declaration:valueIndex()
		-- An immutable name still answers from the checker's later reads once the offset is past
		-- the initializer: the write column holds the literal shape a read widens.
		if value ~= nil and (declaration or steady or offset <= file.tree:stop(value)) then
			local checked = checkAtNode(file, variable.node)
			-- The declaration write is what the name holds: the initializer expression alone loses
			-- the shape a table constructor is given at the write (`table` vs `{ a: number }`).
			local held = checked and typeAtNode(checked, variable.node) or 0
			if held == 0 then held = checked and typeAtNode(checked, value) or 0 end
			if held ~= nil and held ~= 0 then
				-- The name side of the declaration reads as the location's widened type, the
				-- variable as the rest of the body sees it. A read inside the initializer keeps
				-- the literal the initializer wrote, which is the evolving type until a later
				-- write makes the location mutable.
				if offset < file.tree:start(value) then
					-- The name side of the declaration reads the location's widened type; the
					-- kernel widens an integral literal to `number` (`integer` is only ever an
					-- annotation's word).
					return file.store:widenLiterals(held)
				end
				return held
			end
		end
	end
	if declaration then
		-- A declaration the initializer branch could not answer (no initializer, a discarded
		-- `_`) reads its annotation when one is written; otherwise its own column, and no body
		-- query is needed at a declaration offset.
		if variable.declaredType ~= nil then return variable.declaredType end
		local checked = checkAtNode(file, variable.node)
		if checked ~= nil then
			local held = typeAtNode(checked, variable.node)
			if held ~= 0 then return held end
		end
		return types.ANY
	end
	-- A write in the body owns the location after it: the parameter's signature only answers
	-- before the first write, not over the narrowed flow a later read sees.
	local parameterWritten = false
	for index = 1, #variable.assignments do
		local record = variable.assignments[index]
		if record ~= nil and (record.start or 0) < offset then
			parameterWritten = true
			break
		end
	end
	-- A parameter's own declaration reads the parameter's annotation, not the first body read
	-- that happens to follow it.
	if variable.paramIndex ~= nil and variable.fnIndex ~= nil and offset <= variable.stop then
		local signature = sig.signatureOf(assert(file.ws).sig, file.sigFile.index, variable.fnIndex)
		local held = file.store:vecAt(1, signature, variable.paramIndex)
		if held ~= nil and held ~= 0 then
			local heldKind = file.store:kindOf(held)
			if heldKind ~= types.KIND.any and heldKind ~= types.KIND.unknown then return held end
		end
		if not parameterWritten then
			local inferred = methodParameterType(file, variable)
			if inferred ~= 0 then return inferred end
			local contextual = checkedParameterType(file, variable)
			if contextual ~= 0 then return contextual end
			if held ~= nil and held ~= 0 then return held end
		end
	end
	-- A parameter whose signature names nothing still reads what the callable it implements
	-- promises: a method written for a class field takes the field's parameters.
	if variable.paramIndex ~= nil and variable.fnIndex ~= nil then
		local signature = sig.signatureOf(file.ws.sig, file.sigFile.index, variable.fnIndex)
		local record = file.skeleton.functions[variable.fnIndex]
		-- A literal written for a table field omits the field signature's `self`; read the
		-- field's parameters with the literal's positional shift before the flat signature.
		local literal = record ~= nil and record.name ~= nil and not record.isMethod
			and record.name:find(".", 1, true) ~= nil and record.name:find(":", 1, true) == nil
			and literalParameterType(file, record, variable.paramIndex) or 0
		if literal ~= 0 then return literal end
		local held = file.store:vecAt(1, signature, variable.paramIndex)
		if held == nil or held == 0 or file.store:kindOf(held) == types.KIND.any then
			local inferred = methodParameterType(file, variable)
			if inferred == 0 then
				local record = file.skeleton.functions[variable.fnIndex]
				if record ~= nil then
					inferred = literalParameterType(file, record, assert(variable.paramIndex))
				end
			end
			local inferredKind = inferred ~= 0 and file.store:kindOf(inferred) or types.KIND.any
			if inferred ~= 0 and (not parameterWritten
					or (inferredKind ~= types.KIND.any and inferredKind ~= types.KIND.unknown)) then
				return inferred
			end
			local contextual = checkedParameterType(file, variable)
			local contextualKind = contextual ~= 0 and file.store:kindOf(contextual) or types.KIND.any
			if contextual ~= 0 and (not parameterWritten
					or (contextualKind ~= types.KIND.any and contextualKind ~= types.KIND.unknown)) then
				return contextual
			end
		end
	end
	local body = not declaration and bodyAtOffset(file, offset) or nil
	if body ~= nil then
		-- A name written only inside a closure has no touch in this body; its assignments in the
		-- metadata say to look at the capturing bodies' write unions.
		local metadata = nil
		if file.byStart == nil then ensureVariables(file) end
		metadata = file.byStart[variable.start]
		if body.declarationKeys == nil then prepareQuery(file, body) end
		-- A body that captures the name itself answers from its own flow at the offset. The
		-- closure write union is what the *declaring* body sees, where those writes are invisible;
		-- applying it here showed the writes of other functions instead of the value at the offset.
		local capturedHere = cachedUpvalueByDecl(body, variable.id) ~= 0
			or cachedUpvalueByStart(body, variable.start) ~= 0
		if not capturedHere and metadata ~= nil and #metadata.assignments > 0 then
			local nested = upvalueWriteUnion(file, variable, body)
			if nested ~= 0 then return nested end
		end
		-- A chunk-level name used inside a function is a capture, not a binding of this body:
		-- answer it from the capture index before the declaration lookup can lower this body.
		local entrySlot, entryBinding = 0, 0
		if body.declarationKeys ~= nil then
			entrySlot, entryBinding = cachedDeclaration(body, variable.id)
			if entrySlot == 0 and entryBinding == 0 and variable.node ~= 0 then
				entrySlot, entryBinding = cachedNode(body, variable.node)
			end
		end
		if entrySlot == 0 and entryBinding == 0 then
			local up = cachedUpvalueByDecl(body, variable.id)
			if up == 0 then up = cachedUpvalueByStart(body, variable.start) end
			if up ~= 0 then
				local captured = upvalueTypeAt(file, body, up, offset)
				if captured ~= 0 then return captured end
				local checked = checkAtNode(file, variable.node)
				if checked ~= nil then
					local held = typeAtNode(checked, variable.node)
					if held ~= 0 then return held end
				end
				if variable.declaredType ~= nil then return variable.declaredType end
				return types.ANY
			end
		end
		local slot, binding, bindingIndex = slotOfDeclaration(file, body, variable.id, variable.node)
		-- A local or parameter queried from outside its own body (the end of the file, a marker
		-- after the function) belongs to the innermost body holding its declaration, not to the
		-- chunk the offset falls in.
		if slot == 0 then
			local startBody = bodyAtOffset(file, variable.start)
			if startBody ~= nil and startBody ~= body then
				body = startBody
				slot, binding, bindingIndex = slotOfDeclaration(file, body, variable.id, variable.node)
			end
		end
		if body ~= nil and slot ~= 0 then
			-- A position after the declaration's scope reads the value the slot held at its last
			-- in-scope instruction. The slot may be reused by a later declaration, so its
			-- end-of-body contents are a different location.
			if variable.scope ~= nil and offset >= variable.scope.stop and bindingIndex ~= 0 then
				-- Past the end of the function holding the declaration the name is a location, not
				-- a flow value: answer every write it takes. A read after a nested block but still
				-- inside the body keeps the scope-exit snapshot. A slot the body reused for a later
				-- declaration is not this location, so its exit snapshot stays the answer.
				local outsideBody = body.stop ~= nil and body.stop ~= 0 and offset > body.stop
				local stillOwned = slot ~= 0 and body.result.instrCount > 0
					and cachedBindingForSlot(body, slot, body.result.instrCount) == bindingIndex
				if not outsideBody or not stillOwned then
					local exits = body.result.bindExit
					local held = exits ~= nil and exits[bindingIndex] or 0
					if held ~= nil and held ~= 0 then
						-- The snapshot is this body's flow; a capture's writes live in the bodies
						-- that capture it, and an indexed write there evolves the name past what
						-- this body saw. The write union is the location's value, so it answers
						-- first.
						local nested = upvalueWriteUnion(file, variable, body)
						if nested ~= 0 then return nested end
						return held
					end
				end
			end
			if variable.node == 0 and offset <= variable.stop then
				local first = body.slotFirstTypes ~= nil and body.slotFirstTypes[slot] or 0
				if first ~= nil and first ~= 0 then return first end
				-- A declaration hover with no first column (`_`) is not worth re-running the
				-- checker for; the name exists, nothing knows more about it.
				return types.ANY
			end
			if body.touches == nil then buildBodyIndex(file, body) end
			local touches = bindingIndex ~= 0 and body.touches[bindingIndex] or nil
			if touches == nil and slot ~= 0 and body.bindingSlotKeys ~= nil then
				-- A loop variable's slot may be named by the slot row while its binding is keyed by
				-- a synthesized declaration: choose the binding whose live range holds the offset.
				local at = instructionAtOrAfter(file, body, offset)
				if at == 0 then at = body.result.instrCount end
				bindingIndex = cachedBindingForSlot(body, slot, at)
				if bindingIndex ~= 0 then touches = body.touches[bindingIndex] end
			end
			local count = touches ~= nil and #touches or 0
			-- The last read or write starting at or before the offset answers only when the
			-- offset falls inside it. A hover on a call token or a marker between statements is
			-- not a read, and the stored column there still holds the narrowing from before the
			-- branch or write the offset is past.
			local low, high, found = 1, count, nil
			while low <= high do
				local middle = math.floor((low + high) / 2)
				if assert(assert(touches)[middle]).start <= offset then found = middle; low = middle + 1
				else high = middle - 1 end
			end
			local record = found ~= nil and assert(touches)[found] or nil
			if record ~= nil and offset <= record.stop
				and (record.blockStop == nil or offset <= record.blockStop) then
				local touch = record.instruction
				if record.synthetic then
					local after = narrowedType(file, body, slot, touch)
					if after ~= 0 then return after end
				end
				if record.op == ops.OP_GETLOCAL and record.a == slot then
					local read = slotEntryAt(body.result, touch)
					if read ~= 0 then return read end
				end
				-- The checker seeds an annotated local with no initializer as `any`; the
				-- annotation is the name's type until a later write replaces it.
				if record.op == ops.OP_SETLOCAL and found == 1 then
					if variable.declaredType ~= nil then return variable.declaredType end
					-- The name still holds its initializer at this offset; the slot column has
					-- already widened the literal for a later write.
					if found == 1 then
						local value = variable.declaration:valueIndex()
						local checked = checkAtNode(file, variable.node)
						if checked ~= nil and value ~= nil
							and not controlFlowValue(file.tree, value) then
							local held = typeAtNode(checked, value) or 0
							if held ~= 0 then return held end
						end
					end
				end
				local typed = typeOfAt(body.result, touch)
				if typed ~= 0 then return typed end
			end
			-- The offset is past the last touch and before the next one: a hover on a call token
			-- or a marker between statements sees what the next read sees. A write still ahead
			-- contributes nothing yet; the last completed touch answers for the offset.
			local forward = found ~= nil and found + 1 or 1
			local ahead = false
			while forward <= count do
				local nextRecord = assert(touches)[forward]
				if assert(nextRecord).start >= offset and not assert(nextRecord).synthetic then
					ahead = true
					if assert(nextRecord).op == ops.OP_GETLOCAL and assert(nextRecord).a == slot then
						local read = slotEntryAt(body.result, assert(nextRecord).instruction)
						if read ~= 0 then return read end
					end
					-- Nothing was written before the offset: the first write at or after it is
					-- the value the name starts with (a loop variable's iterator entry).
					if found == nil then
						-- An uninitialised local is nil until its first write; only a loop control
						-- variable takes the iterator write as its starting value.
						local ir = bodyIR(file, body)
						if variable.declaration:valueIndex() == nil and slot > 0
							and ir.slots[slot].flags & ops.SLOT_LOOP == 0 then
							return file.store:nilType()
						end
						local typed = typeOfAt(body.result, assert(nextRecord).instruction)
						if typed ~= 0 then return typed end
					end
					break
				end
				forward = forward + 1
			end
			if not ahead then
				-- No touch of this variable follows the offset. Inside the declaration's scope the
				-- answer is the flow just before the nearest instruction; past the scope it is the
				-- binding's exit snapshot. A later SETLOCAL keeps its own write column below.
				local exits = body.result.bindExit
				local exitValue = bindingIndex ~= 0 and exits ~= nil and exits[bindingIndex] or 0
				local at = instructionAtOrAfter(file, body, offset)
				local live = bindingIndex ~= 0 and bodyIR(file, body).bindings[bindingIndex] or nil
				local sameBlock = record ~= nil and record.blockStop ~= nil and offset <= record.blockStop
				local scopeStop = variable.scope ~= nil and variable.scope.stop or nil
				local atNode = at ~= 0 and bodyIR(file, body).node[at] or 0
				local atStart = atNode ~= 0 and file.tree:start(atNode) or 0
				local hasLaterWrite = false
				for index = 1, count do
					local touch = assert(touches)[index]
					if assert(touch).op == ops.OP_SETLOCAL and assert(touch).start > variable.start then
						hasLaterWrite = true
						break
					end
				end
				local held = 0
				if not hasLaterWrite then
					-- A query past the binding's last instruction cannot use the slot: a later
					-- sibling declaration may have reused it. Answer from the exit snapshot.
					if at == 0 or atStart <= 1 or live == nil or at > live.last
						or (scopeStop ~= nil and atStart > scopeStop) then
						-- Past the end of the declaration's scope: the scope-exit snapshot is the flow.
						held = exitValue or 0
					else
						-- Inside the scope: the flow just before the nearest instruction. Field writes
						-- evolve a table's type there, and a branch keeps its narrowed state.
						held = checkRun.slotTypeAtBefore(body.result, slot, at)
					end
				end
				if held ~= 0 then return held end
				if sameBlock and hasLaterWrite and count > 0 then
					-- The marker is past the last write's own block (the write was in an arm of a
					-- branch): the answer is the union of every write the name takes, not the last
					-- arm's value. A write in the marker's own block still answers from its column.
					local last = assert(touches)[count]
					if last ~= nil and last.blockStop ~= nil and offset > last.blockStop then
						local union = writeUnion(file, body, slot, touches, count, offset)
						if union ~= 0 then return union end
					end
				end
				if not sameBlock then
					-- An annotated name with no initializer and no write is its annotation at
					-- every point; the environment may hold a placeholder for the empty slot.
					if variable.declaredType ~= nil and variable.declaration:valueIndex() == nil
						and (record == nil or record.start == variable.start) then
						return variable.declaredType
					end
					-- The environment at the offset is the flow answer: a straight-line last write
					-- is what the name holds, and a branch join is already a union. The write union
					-- is the fallback for a captured name whose writes this body does not hold.
					local nested = upvalueWriteUnion(file, variable, body)
					if nested == 0 then
						-- Only when the slot still belongs to this declaration's binding at the
						-- offset: a re-used slot holds a different variable after a block ends.
						local at = instructionAtOrAfter(file, body, offset)
						if at == 0 then at = body.result.instrCount end
						if bindingIndex ~= 0 and cachedBindingForSlot(body, slot, at) == bindingIndex
							and (variable.scope == nil or variable.scope.stop == nil or offset <= variable.scope.stop) then
							local atOffset = slotAtOffset(file, body, slot, offset)
							if atOffset ~= 0 then return atOffset end
						end
					end
					if found == count then
						local union = writeUnion(file, body, slot, assert(touches), count, offset)
						if nested ~= 0 then union = union == 0 and nested or file.store:union2(union, nested) end
						if union ~= 0 then return union end
					end
				end
			end
			if found == 1 and variable.declaredType == nil
				and assert(assert(touches)[1]).op == ops.OP_SETLOCAL then
				local value = variable.declaration:valueIndex()
				local checked = checkAtNode(file, variable.node)
				local held = checked and value ~= nil and not controlFlowValue(file.tree, value)
					and typeAtNode(checked, value) or 0
				if held ~= 0 then return held end
			end
			local writeIndex = nil
			for index = 1, count do
				local touch = assert(touches)[index]
				if assert(touch).start <= offset and assert(touch).op == ops.OP_SETLOCAL then writeIndex = index end
			end
			if writeIndex ~= nil
				and (variable.node == 0 or file.tree:declarationCountAt(variable.node) <= 1) then
				local write = assert(touches)[writeIndex]
				if offset > assert(write).stop and write.blockStop ~= nil and offset <= write.blockStop then
					-- Before the first reassignment the name still holds its initializer: the
					-- checker's slot column widens a literal at the write, the name does not.
					if writeIndex == 1 and variable.declaredType == nil then
						local value = variable.declaration:valueIndex()
						-- An alias of a table is a view of a value its field writes evolve; the
						-- declaration's initializer type is only where the name started.
						if value ~= nil and file.tree:kind(value) == ast.KIND.prefix then
							-- An alias whose last touch is a plain read has no narrowed value past
							-- that read: the register may already hold a later temporary (a field
							-- write's right-hand side), so only the touch's own column is the
							-- alias. A synthetic touch covers a region and keeps the slot answer.
							local live = record == nil or record.synthetic or offset <= record.stop
							local atOffset = live and slotAtOffset(file, body, slot, offset) or 0
							if atOffset ~= 0 then return atOffset end
							if record ~= nil then
								local typed = typeOfAt(body.result, record.instruction) or 0
								if typed ~= 0 then return typed end
							end
						end
						local checked = checkAtNode(file, variable.node)
						local control = value ~= nil and controlFlowValue(file.tree, value)
						local held = checked and value ~= nil and not control
							and typeAtNode(checked, value) or 0
						if held == 0 and checked and not control then
							held = typeAtNode(checked, variable.node) or 0
						end
						if held ~= 0 and upvalueWriteUnion(file, variable, body) == 0 then return held end
					end
					-- A branch fact is a synthetic touch and the slot's flow state is what it
					-- changed. Past a plain write with no fact, the register may already hold a
					-- later temporary, so the write's own column is the value.
					if record ~= nil and record.synthetic then
						local atOffset = slotAtOffset(file, body, slot, offset)
						if atOffset ~= 0 then return atOffset end
					end
					local id = typeOfAt(body.result, assert(write).instruction) or 0
					if id ~= 0 and upvalueWriteUnion(file, variable, body) == 0 then return id end
				end
			end
			local lastType = count > 0 and (typeOfAt(body.result, assert(assert(touches)[count]).instruction) or 0) or 0
			if found ~= nil and found == count and (offset > assert(assert(touches)[count]).stop or lastType == 0) then
				local union = writeUnion(file, body, slot, touches, count, offset)
				local nested = upvalueWriteUnion(file, variable, body)
				if nested ~= 0 then union = union == 0 and nested or file.store:union2(union, nested) end
				if union ~= 0 then return union end
			end
			if record ~= nil then
				local touch = record.instruction
				if record.synthetic then
					local held = narrowedType(file, body, slot, touch)
					if held ~= 0 then return held end
				end
				if record.op == ops.OP_GETLOCAL and record.a == slot then
					local read = slotEntryAt(body.result, touch)
					if read ~= 0 then return read end
				end
				if record.op == ops.OP_SETLOCAL and record.start == variable.start
					and variable.declaredType ~= nil then
					return variable.declaredType
				end
				local typed = typeOfAt(body.result, touch)
				if typed ~= 0 then return typed end
			end
		end
	end
	if variable.paramIndex ~= nil and variable.fnIndex ~= nil then
		local signature = sig.signatureOf(file.ws.sig, file.sigFile.index, variable.fnIndex)
		local held = file.store:vecAt(1, signature, variable.paramIndex)
		if held == nil or held == 0 or file.store:kindOf(held) == types.KIND.any then
			local inferred = methodParameterType(file, variable)
			if inferred ~= 0 then return inferred end
		end
		return held or types.ANY
	end
	if variable.fnIndex ~= nil then
		return sig.signatureOf(file.ws.sig, file.sigFile.index, variable.fnIndex)
	end
	local checked = checkAtNode(file, variable.node)
	if checked ~= nil then
		local held = typeAtNode(checked, variable.node)
		if held ~= 0 then return held end
	end
	if variable.declaredType ~= nil then return variable.declaredType end
	if variable.qualifier == "global" then
		local global = sig.globalOf(file.ws.sig, variable.name)
		if global ~= 0 then return global end
	end
	return types.ANY
end

---@param file lye.engine.File
---@return nil
finishMetadata = function(file)
	local tree = file.tree
	local skeletonTable = file.skeleton
	local variables = assert(file.variables)
	local byStart = assert(file.byStart)
	for index = 1, columns.fileLocalCount(skeletonTable) do
		file.localByStart[columns.fileLocalStart(skeletonTable, index)] = index
	end
	for index = 1, #variables do
		local variable = variables[index]
		local declaration = variable.declaration
		if declaration:isFunction() then
			local value = declaration:valueIndex()
			if value ~= nil then
				local fn = file.functionIndexByNode[value]
				if fn ~= nil then variable.fnIndex = fn end
			end
		end
	end
	local functionCount = tree:kindCount(KIND["function"])
	for index = 1, functionCount do
		local node = tree:kindAt(KIND["function"], index)
		local count = tree:parameterCount(node)
		for at = 1, count do
			local declaration = tree:parameterIdAt(node, at)
			local variable = byStart[tree.declarations[declaration].start]
			if variable ~= nil then
				variable.paramIndex = at
				local fn = file.functionIndexByNode[node]
				if fn ~= nil then variable.fnIndex = fn end
			end
		end
	end
	-- The writes a name has, for features that show what it becomes: a plain `x = value` target
	-- binds to the declaration it writes, and the assignment's end is where the new value holds.
	local variableById = {}
	for index = 1, #variables do
		local variable = variables[index]
		if variable.id ~= nil then variableById[variable.id] = variable end
	end
	for index = 1, tree:kindCount(KIND.assignment) do
		local node = tree:kindAt(KIND.assignment, index)
		for targetIndex = 1, tree:targetCount(node) do
			local target = tree:targetAt(node, targetIndex)
			local binding = tree.binding[target]
			local variable = binding and binding > 0 and variableById[binding] or nil
			if variable ~= nil then
				variable.assignments[#variable.assignments + 1] = { at = tree:stop(node) }
			end
		end
	end
	for index = 1, #variables do
		local variable = variables[index]
		local localIndex = file.localByStart[variable.start]
		if localIndex ~= nil then
			variable.localIndex = localIndex
			local annotation = columns.fileLocalAnnotation(skeletonTable, localIndex)
			if annotation ~= nil then
				local annotStart, annotStop = annotationSpan(file, annotation, variable.start)
				-- Resolve the declared type on the first read: a hover that never looks at this
				-- local must not load and declare its annotation's dependency closure.
				variable.annotation, variable.annotStart, variable.annotStop = annotation, annotStart, annotStop
				rawset(variable, "_file", file)
				setmetatable(variable, LAZY_VARIABLE_META)
				variable.declared = true
			end
		end
		if variable.paramIndex ~= nil then variable.declared = true end
	end
	local module = 0
	local result = file.result
	-- Editors read the written source through this tree; the checker and soft evaluation read the
	-- folded copy. Both carry the same node ids and spans.
	local writtenTree = file.resumeTree or tree
	result.parser, result.tokens = writtenTree, writtenTree.tokens
	result.byStart, result.byId, result.variables = file.byStart, file.byId, file.variables
	result.diagnostics = file.diagnostics
	result.inferCtx, result.callTypes, result.methods = nil, {}, {}
	result.module, result.file, result.workspace = module, file, file.ws
end

---@param file lye.engine.File
---@param workspace lye.engine.Workspace
---@return nil
local function recomputeDiagnostics(file, workspace)
	local t0 = os.clock()
	local out = {}
	---@type table<integer, table<integer, table<string, boolean>>>
	local seen = {}
	if file.chunkCheck ~= nil then mergeDiagnostics(out, seen, assert(file.chunkCheck.diagnostics)) end
	for fn = 1, #file.skeleton.functions do
		local body = file.checks[fn]
		if body ~= nil and body.capturesUnverified
			and (workspace.checking == nil or workspace.checking == 0) then
			body = ensureCapturedBody(file, fn) or body
		end
		if body ~= nil then mergeDiagnostics(out, seen, assert(body.diagnostics)) end
	end
	local lintSeen = {}
	local normal = {}
	local signature = signatureDiagnostics(file, workspace)
	for index = 1, #signature do
		local entry = signature[index]
		if entry --[[@as { lint: boolean? }]].lint then
			local key = entry.code .. "\0" .. (entry.start or 0)
			if not lintSeen[key] then
				lintSeen[key] = true
				out[#out + 1] = entry
			end
		else
			normal[#normal + 1] = entry
		end
	end
	mergeDiagnostics(out, seen, normal)
	-- The item and the batch parse can report the same annotation name with different stops.
	-- It is one finding: keep the first span for a (message, start) pair.
	local seenUnknown = {}
	local deduped, dedupCount = {}, 0
	for index = 1, #out do
		local entry = out[index]
		local key
		if entry.code == "unknown-type" then
			key = (entry.message or "") .. "\0" .. tostring(entry.start or 0)
		end
		if key == nil or not seenUnknown[key] then
			if key ~= nil then seenUnknown[key] = true end
			dedupCount = dedupCount + 1
			deduped[dedupCount] = entry
		end
	end
	out = deduped
	-- One annotation name is one finding: a file-level row at offset 0 and the declaration row
	-- are the same unknown type, and which one exists depends on whether the body was retained.
	local nonzero = {}
	for index = 1, #out do
		local entry = out[index]
		if entry.code == "unknown-type" and (entry.start or 0) ~= 0 then
			nonzero[entry.message or ""] = true
		end
	end
	if next(nonzero) ~= nil then
		local kept, count = {}, 0
		for index = 1, #out do
			local entry = out[index]
			if not (entry.code == "unknown-type" and (entry.start or 0) == 0
				and nonzero[entry.message or ""]) then
				count = count + 1
				kept[count] = entry
			end
		end
		out = kept
	end
	-- The policy layer's default: a code that holds code to more than the type rules do is off
	-- unless the workspace names a severity for it (or asks for strict). Publication is where
	-- the engine decides visibility, so a consumer never sees a finding no policy enabled.
	if #out > 0 then
		local options = workspace.checkOptions or {}
		local severities = options.severities
		local strict = options.strict == true
		local kept, count = {}, 0
		for index = 1, #out do
			local entry = out[index]
			local code = entry.code
			local off = code == "no-any" or code == "plain-table" or code == "unsafe-any"
				or code == "opaque-cdata" or code == "untyped-param"
			local enabled = not off or strict
			if not enabled and severities ~= nil then
				local wanted = severities[code]
				enabled = wanted ~= nil and wanted ~= 0
			end
			if enabled then count = count + 1; kept[count] = entry end
		end
		out = kept
	end
	if workspace.profile then
		local profile = workspace.profile
		profile.sigDiag[#profile.sigDiag + 1] = (os.clock() - t0) * 1e6
	end
	table.sort(out, orderOps.diagnosticOrder)
	file.diagnostics = out
	workspace.diagnosticsByUri[file.uri] = out
	if file.result ~= nil then file.result.diagnostics = out end
end

--- Whether any signature query a body read now has a different answer.
---@param workspace lye.engine.Workspace
---@param dependencies lye.engine.Dependency[]
---@param cache table<integer, table<integer, table<number, string|number|false>>> & { versions: table<integer, table<integer, table<number, number|false>>>? }
---@return boolean
local function dependenciesChanged(workspace, dependencies, cache)
	local sig = workspace.sig
	local versions = cache.versions --[[@as table<integer, table<integer, table<number, number|false>>>?]]
	if versions == nil then versions = {}; cache.versions = versions end
	local versionsTable = assert(versions) --[[@as table<integer, table<integer, table<number, number|false>>>]]
	for index = 1, #dependencies do
		local held = dependencies[index]
		-- Compaction cleared the key: the name this dependency carried is gone, so there is
		-- nothing to validate and the body has to check again and record fresh dependencies.
		if held.key == nil then return true end
		-- Numeric memo keys only: a string identity per dependency would allocate once per edit
		-- for every recorded read.
		local byKind = cache[held.kind] --[[@as table<integer, table<number, string|number|false>>?]]
		if byKind == nil then byKind = {}; cache[held.kind] = byKind end
		local byKindTable = assert(byKind) --[[@as table<integer, table<number, string|number|false>>]]
		local byFile = byKindTable[held.file]
		if byFile == nil then byFile = {}; byKindTable[held.file] = byFile end
		local byFileTable = assert(byFile) --[[@as table<number, string|number|false>]]
		local key = byFileTable[held.subKey]
		if key == nil then
			if query.isInputKind(held.kind) then
				key = query.inputChangedAt(sig, held.kind, held.file, held.subKey)
			else
				query.get(sig, held.kind, held.file, held.subKey)
				local entry = query.find(sig, held.kind, held.file, held.subKey)
				key = entry and query.entryKey(sig, entry) or false
			end
			byFileTable[held.subKey] = key
		end
		if key == false or key ~= held.key then return true end
		if held.version ~= nil then
			-- A class definition edit keeps the type id (the key) and changes what the answer
			-- means: the class binding marks itself changed, and a check that read it has to run
			-- again. Compare the revision the answer last changed at.
			local versionByKind = versionsTable[held.kind]
			if versionByKind == nil then versionByKind = {}; versionsTable[held.kind] = versionByKind end
			local versionByKindTable = assert(versionByKind) --[[@as table<integer, table<number, number|false>>]]
			local versionByFile = versionByKindTable[held.file]
			if versionByFile == nil then versionByFile = {}; versionByKindTable[held.file] = versionByFile end
			local versionByFileTable = assert(versionByFile) --[[@as table<number, number|false>]]
			local version = versionByFileTable[held.subKey]
			if version == nil then
				local entry = query.find(sig, held.kind, held.file, held.subKey)
				version = entry and query.entryChangedAt(sig, entry) or false
				versionByFileTable[held.subKey] = version
			end
			if version == false or version ~= held.version then return true end
		end
	end
	return false
end

---@param file lye.engine.File
---@param workspace lye.engine.Workspace
---@param dirty table<integer, boolean>
---@param chunkDirty boolean
---@return nil
local function checkBodies(file, workspace, dirty, chunkDirty)
	-- A definition file has no bodies: its annotations are the declaration. Checking its stubs
	-- as code would hold `.d.lua` to a body it does not have.
	if file.isDefinition then
		-- The stubs are not code, but the calls written among the declarations are: v2 checked
		-- their arguments. The chunk is checked with the definition quiet, which keeps the call
		-- type findings and drops the body-level ones.
		file.checks = {}
		if chunkDirty then file.chunkCheck = nil end
		if chunkDirty or file.chunkCheck == nil then ensureChunk(file, workspace) end
			return
	end
	if chunkDirty then
		-- Dropping a body has to unregister its columns: a holder left behind keeps the old
		-- arrays registered, so every later compaction rewrites them and the memory never returns.
		releaseBody(file.chunkCheck)
		file.chunkCheck = nil
	end
	if chunkDirty or file.chunkCheck == nil then ensureChunk(file, workspace) end
	local keyCache = {}
	-- Only a body under a dirty function can have its capture inputs changed by this edit.
	-- Validating every retained body here made each edit recompute the whole file's dependencies.
	local nested = {}
	for fn = 1, #file.skeleton.functions do
		local parent = file.skeleton.functions[fn].parent or 0
		while parent ~= 0 do
			if dirty[parent] then nested[fn] = true; break end
			parent = file.skeleton.functions[parent].parent or 0
		end
	end
	for fn = 1, #file.skeleton.functions do
		local record = file.skeleton.functions[fn]
		local held = file.checks[fn]
		local stale = dirty[fn] or held == nil or held.bodyHash ~= record.bodyHash
			or held.sigHash ~= (record.sigHash or 0)
			or held.signatureEpoch ~= workspace.lastEpoch
		if not stale and (nested[fn] or held.capturesUnverified) then
			-- A retained body survives a change only when nothing it read moved and the capture
			-- types it was checked with are still the ones its parent produces: a literal edit in
			-- an enclosing body does not invalidate 55 nested bodies just because it is theirs.
			if not sameParams(held.paramOverride, contextualParams(file, workspace, fn))
				or (held.signatureOverride and held.signatureOverride[1] or nil)
					~= contextualSignature(file, workspace, fn)
				or dependenciesChanged(workspace, held.dependencies, keyCache)
				or not captureInputsSame(file, workspace, fn, held, held.capturesUnverified == true) then
				dirty[fn] = true
				stale = true
			else
				held.capturesUnverified = nil
			end
		end
		if stale then
			if dirty[fn] then
				releaseBody(file.checks[fn])
				file.checks[fn] = nil
			end
			ensureFunction(file, workspace, fn)
		end
	end
end

--- Write one dependency's signatures to the persisted cache, when the workspace keeps one.
--- One file per call: the idle loop calls this between messages.
---@return boolean didWork
function Workspace:persistStep()
	return sigPersist.persistStep(self.sig)
end

--- Finish the bodies a deferred change left unchecked, in one pass: a diagnostics request or an
--- idle tick needs the whole file, not the one body a question asked about.
---@param file lye.engine.File
---@param workspace lye.engine.Workspace
---@return nil
local function completePending(file, workspace)
	if not file.checkPending then return end
	local dirty = file.pendingDirty or {}
	local chunkDirty = file.pendingChunk == true
	file.pendingDirty, file.pendingChunk, file.checkPending = nil, false, nil
	checkBodies(file, workspace, dirty, chunkDirty)
	dropPreviousChecks(file)
	recomputeDiagnostics(file, workspace)
end

--- Finish a released file's body columns for a full pass. Missing bodies are all stale, and the
--- chunk pass runs too because its column set is rebuilt with the function bodies.
---@param file lye.engine.File
---@param workspace lye.engine.Workspace
---@return nil
local function completeReleased(file, workspace)
	if not file.bodiesReleased and not file.checkPending then return end
	file.bodiesReleased = nil
	local dirty = file.pendingDirty or {}
	file.pendingDirty, file.pendingChunk, file.checkPending = nil, false, nil
	checkBodies(file, workspace, dirty, true)
	dropPreviousChecks(file)
	recomputeDiagnostics(file, workspace)
end

--- Check one pending body, or finish one file whose last body was just checked. Answers the
--- completed file's uri, whether a body was checked, and leaves the rest pending: the caller
--- decides how many steps fit before the next message (the message loop drains requests between
--- bodies).
---@param self lye.engine.Workspace
---@return string? completedUri
---@return boolean didWork
---@return string? phase "chunk", "body" or "complete"
function Workspace:checkStep()
	local files = self.fileOrder
	local count = #files
	if count == 0 then return nil, false end
	local start = self.checkCursor or 1
	for offset = 0, count - 1 do
		local index = ((start + offset - 1) % count) + 1
		local file = files[index]
		if file ~= nil and file.checkPending and not file.bodiesReleased then
			self.checkCursor = index
			local wasChunk = file.pendingChunk == true
			if wasChunk then
				ensureChunk(file, self)
				recomputeDiagnostics(file, self)
			else
				local list = file.pendingList
				local pos = file.pendingPos or 1
				local fn = 0
				while list ~= nil and pos <= #list do
					local candidate = list[pos]
					pos = pos + 1
					local pending = file.pendingDirty
					if pending == nil or pending[candidate] then
						fn = candidate
						break
					end
				end
				file.pendingPos = pos
				if fn ~= 0 then
					if file.pendingDirty ~= nil then file.pendingDirty[fn] = nil end
					ensureFunction(file, self, fn)
				else
					file.pendingDirty, file.pendingList, file.pendingPos = nil, nil, nil
					file.checkPending = nil
					file.pendingChunk = false
					recomputeDiagnostics(file, self)
					return file.uri, true, "complete"
				end
			end
			return nil, true, wasChunk and "chunk" or "body"
		end
	end
	return nil, false
end

---@param file lye.engine.File
---@param workspace lye.engine.Workspace
---@return nil
local function prepareFile(file, workspace)
	file.ws = workspace
	file.metadataDirty = false
	buildFunctionNodes(file)
end

--- Publish a freshly built file record as the document at its uri and answer this version.
---@param self lye.engine.Workspace
---@param file lye.engine.File
---@param deferChecks boolean?
---@return lye.engine.Result
local function activateFile(self, file, deferChecks)
	self.lastEpoch = epoch(self.opts)
	---@type lye.engine.Result
	local initialResult = {
		parser = file.resumeTree or file.tree, tokens = assert(file.tokens),
		diagnostics = {}, inferCtx = nil,
		callTypes = {}, methods = {},
		module = 0, file = file, workspace = self, ws = self,
		doc = file.annotations,
	}
	file.result = initialResult
	prepareFile(file, self)
	if deferChecks then
		local pending, list = {}, {}
		for index = 1, #file.skeleton.functions do
			pending[index] = true
			list[index] = index
		end
		file.pendingDirty, file.pendingList, file.pendingPos = pending, list, 1
		file.pendingChunk, file.checkPending = true, true
	else
		local dirty = {}
		checkBodies(file, self, dirty, true)
		recomputeDiagnostics(file, self)
	end
	-- The result's read side (`byStart`, `scopes`, `signatures`) is a v2 shape a consumer reads
	-- directly; install the lazy metatable here so a workspace opened without going through the
	-- one-shot facade still answers it.
	if facadeHooks ~= nil then facadeHooks.install(file.result) end
	return file.result
end

---@param text string
---@param newText string
---@param length integer
---@return integer
---@return integer
local function firstDifference(text, newText, length)
	local limit = math.min(#text, length)
	local index = 1
	while index <= limit do
		local left = text:byte(index)
		local right = newText:byte(index)
		if left ~= right then return index, index - 1 end
		index = index + 1
	end
	return limit + 1, limit
end

---@class lye.engine.Edit
---@field start integer
---@field delete integer
---@field text string

--- Whether an edit's text can change what the lexer reads as a comment or string. A quote,
--- bracket or dash added or removed turns code into a string (or back) and can swallow or expose
--- whole `---@param` lines after it, which makes a shifted annotation list describe a document
--- the new text no longer has.
---@param text string
---@return boolean
local function lexicalChange(text)
	return text:find("-", 1, true) ~= nil or text:find("[", 1, true) ~= nil
		or text:find("]", 1, true) ~= nil or text:find("\"", 1, true) ~= nil
		or text:find("'", 1, true) ~= nil
end

--- Shift an unchanged annotation list over an edit that cannot create or destroy one.
---@param annotations lye.doc.File
---@param editStart integer
---@param editStop integer
---@param delta integer
---@param inserted string
---@param removed string the text the edit deleted
---@return lye.doc.File?
local function shiftedAnnotations(annotations, editStart, editStop, delta, inserted, removed)
	-- An annotation list is only reusable when the edit cannot change what the lexer reads as a
	-- comment. A quote, bracket or dash added or removed turns code into a string (or a string
	-- back into code), and a string can swallow or expose whole `---@param` lines after it; the
	-- old list then describes a document the new text no longer has.
	if lexicalChange(inserted) or lexicalChange(removed) then return nil end
	local list = annotations.annotations or {}
	for index = 1, #list do
		local annotation = list[index]
		-- The edit is adjacent to the annotation's own span on its comment line (an insertion at
		-- its end has editStop = editStart - 1), so a plain overlap test misses it and keeps a
		-- list that no longer describes the line.
		if annotation.start <= editStop + 1 and annotation.stop + 1 >= editStart then return nil end
	end
	---@type lye.doc.Annotation[]
	local out = {}
	for index = 1, #list do
		local annotation = list[index]
		if annotation.start > editStop then
			---@type table<string, unknown>
			local copy = {}
			for key, value in pairs(annotation) do copy[key] = value end
			for _, key in ipairs({ "start", "stop", "nameStart", "nameStop", "typeStart", "typeStop" }) do
				local at = copy[key] --[[@as integer?]]
				if at ~= nil then
					local position = assert(at)
					if position > editStop then copy[key] = position + delta end
				end
			end
			local typeSpans = copy.typeSpans --[[@as lye.doc.Span[]?]]
			if typeSpans ~= nil then
				---@type lye.doc.Span[]
				local spans = {}
				for spanIndex, span in ipairs(typeSpans) do
					spans[spanIndex] = { start = span.start + delta, stop = span.stop + delta }
				end
				copy.typeSpans = spans
			end
			out[index] = copy --[[@as lye.doc.Annotation]]
		else
			out[index] = annotation
		end
	end
	return { annotations = out, isDefinition = annotations.isDefinition }
end

---@param oldText string
---@param edit lye.engine.Edit|string
---@return string
---@return integer
---@return integer
local function applyEdit(oldText, edit)
	if type(edit) == "string" then
		local start, stop = firstDifference(oldText, edit, #oldText)
		return edit, start, stop
	end
	local start = edit.start
	local delete = edit.delete or 0
	return oldText:sub(1, start - 1) .. (edit.text or "") .. oldText:sub(start + delete),
		start, start + delete - 1
end

---@param uri string
---@param text string
---@param deferChecks boolean? leave the bodies for the step cursor and queries
---@return lye.engine.Result
function Workspace:open(uri, text, deferChecks)
	local path = Uri.toPath(uri)
	-- `.lye/defs` files are generated cache, not workspace source. Opening one must not register
	-- classes or globals that change every other file's diagnostics; the on-disk definitions are
	-- loaded by the definitions layer, not by an editor buffer.
	if path ~= nil and path:find("/.lye/defs/", 1, true) ~= nil then
		local tree = parser.new(text, nil, true):parse()
		return {
			parser = tree, tokens = tree.tokens, diagnostics = {},
			file = nil, workspace = self, ws = self, doc = nil,
		}
	end
	local file = buildFile(self, uri, text)
	self.files[uri] = file
	self.fileOrder[#self.fileOrder + 1] = file
	return activateFile(self, file, deferChecks)
end

--- Reopen an open document from its new text: exactly `close` and `open`, at the document's place
--- in the order. A reopen is a cold analysis of the text, so no inference answer computed for the
--- old text survives it: `close` clears the per-file rows and the type-id caches keyed by its
--- store, and the two caches it leaves alone are dropped here as well. The caller's deferral is
--- honoured; a synchronous caller's checks run after the reopen, not inside it.
---@param self lye.engine.Workspace
---@param file lye.engine.File
---@param text string
---@param deferChecks boolean?
---@return lye.engine.Result
local function reopen(self, file, text, deferChecks)
	local order = 0
	for index = 1, #self.fileOrder do
		if self.fileOrder[index] == file then order = index; break end
	end
	self:close(file.uri)
	self.sig.protectedRows, self.sig.statusRows = nil, nil
	local result = self:open(file.uri, text, true)
	local fresh = self.files[file.uri]
	if order ~= 0 and fresh ~= nil then
		for index = 1, #self.fileOrder do
			if self.fileOrder[index] == fresh then
				table.remove(self.fileOrder, index)
				break
			end
		end
		table.insert(self.fileOrder, order, fresh)
	end
	if not deferChecks and fresh ~= nil then completePending(fresh, self) end
	return result
end

--- Whether a faulted parse's problems outside `body` are exactly the problems the previous parse
--- already had there, moved by this edit. The warm records of a file that was already invalid
--- were built from those same recovered shapes; only the edited body's faults are new.
---@param previous lye.Tree
---@param current lye.Tree
---@param body lye.skeleton.Function
---@param editStop integer
---@param delta integer
---@return boolean
local function outsideProblemsMatch(previous, current, body, editStop, delta)
	---@type table<string, integer>
	local counts = {}
	for _, problem in ipairs(previous.diagnostics or {}) do
		local start, stop = problem.start or 0, problem.stop or 0
		if start > editStop then start, stop = start + delta, stop + delta end
		if start < body.bodyStart or stop > body.bodyStop then
			local key = start .. ":" .. stop .. ":" .. tostring(problem.message)
			counts[key] = (counts[key] or 0) + 1
		end
	end
	for _, problem in ipairs(current.diagnostics or {}) do
		local start, stop = problem.start or 0, problem.stop or 0
		if start < body.bodyStart or stop > body.bodyStop then
			local key = start .. ":" .. stop .. ":" .. tostring(problem.message)
			local held = counts[key]
			if held == nil or held == 0 then return false end
			counts[key] = held - 1
		end
	end
	for _, held in pairs(counts) do
		if held ~= 0 then return false end
	end
	return true
end

---@class lye.engine.SkeletonSnapshot the pre-edit skeleton facts `skeleton.update` may need
---@field declHash number
---@field functions lye.skeleton.Function[]
---@field indexById table<string, integer>
---@field hashes integer[]
---@field sigs integer[]
---@field globals string
---@field requires string

--- Whether a skeleton a faulted body edit rebuilt wholesale kept every record outside `body`
--- (the function holding the edit) equal to the old skeleton's. `skeleton.update` rebuilds when
--- the edit interns a string, which a faulted text can force for the body it rebuilds even though
--- nothing outside it moved; every other body's record is then still the cold one.
---@param old lye.engine.SkeletonSnapshot
---@param rebuilt lye.skeleton.Skeleton
---@param body lye.skeleton.Function
---@return boolean
local function outsideSkeletonSame(old, rebuilt, body)
	if #rebuilt.functions ~= #old.functions or rebuilt.declHash ~= old.declHash then
		return false
	end
	for index = 1, #rebuilt.functions do
		local record = rebuilt.functions[index]
		if record.start < body.start or record.stop > body.stop then
			local oldIndex = old.indexById[record.id]
			if oldIndex == nil or old.hashes[oldIndex] ~= record.bodyHash then return false end
			local sigHash = ((record.sigHash or 0) * 2 + (record.returnsHash or 0)) % 2 ^ 52
			if old.sigs[oldIndex] ~= sigHash then return false end
		end
	end
	---@param list {name: string}[]
	local function names(list)
		local out = {}
		for index = 1, #list do out[index] = list[index].name end
		return table.concat(out, "\0")
	end
	return names(rebuilt.globals) == old.globals and names(rebuilt.requires) == old.requires
end

--- Build the columns a hover reads for the open documents' checked bodies, within a time budget.
--- `body.touches` is built lazily on the first lookup in a body; an idle tick pays for it while the
--- editor is quiet, so a keystroke's first hover does not. The budget bounds one call in
--- microseconds; the answers are kept and the next tick continues where this one stopped.
---@param self lye.engine.Workspace
---@param budgetUs integer? microseconds to spend, 2000 by default
---@return integer built how many bodies gained their index
function Workspace:warm(budgetUs)
	local started = os.clock()
	local budget = (budgetUs or 2000) / 1000000
	local built = 0
	for index = 1, #self.fileOrder do
		local file = self.fileOrder[index]
		if file ~= nil and not file.removed then
			local chunk = file.chunkCheck
			if chunk ~= nil and chunk.declarationKeys == nil then
				prepareQuery(file, chunk)
				built = built + 1
				if os.clock() - started >= budget then return built end
			end
			if chunk ~= nil and chunk.touches == nil then
				buildBodyIndex(file, chunk)
				built = built + 1
				if os.clock() - started >= budget then return built end
			end
			for fn = 1, #file.checks do
				local body = file.checks[fn]
				if body ~= nil and body.declarationKeys == nil then
					prepareQuery(file, body)
					built = built + 1
					if os.clock() - started >= budget then return built end
				end
				if body ~= nil and body.touches == nil then
					buildBodyIndex(file, body)
					built = built + 1
					if os.clock() - started >= budget then return built end
				end
			end
		end
	end
	return built
end

---@param self lye.engine.Workspace
---@param uri string
---@param edit lye.engine.Edit|string
---@param deferChecks boolean? leave the dirty bodies for the query that needs one
---@return lye.engine.Result
function Workspace:change(uri, edit, deferChecks)
	local file = self.files[uri]
	if file == nil then return self:open(uri, type(edit) == "string" and edit or "") end
	local profile = self.profile
	local mark = profile and os.clock() or 0
	local text, editStart, editStop = applyEdit(file.text, edit)
	if text == file.text then
		-- An identical text is not an edit: running the resume, skeleton patch and check passes over
		-- it would rebuild state for a change that says nothing, and the answer must be the one the
		-- text already has. A deferred change still owes its bodies: a diagnostics pass over the
		-- same text is how the idle tick collects them.
		if not deferChecks then
			if file.checkPending then completePending(file, self) end
			completeReleased(file, self)
		end
		return file.result
	end
	local delta = #text - #file.text
	file.lastEdit = { start = editStart, stop = editStop, delta = delta }
	local editLength = editStop - editStart + 1
	if editLength < 0 then editLength = 0 end
	local previousTree = file.resumeTree or file.tree
	-- The tree one edit back is still readable (the binder reads it), so the resumed parse
	-- allocates fresh arenas and copies the kept prefix into them. A tree is never written into
	-- while another reader may still hold it.
	local resume = parser.resumeAt(previousTree, editStart)
	local tree = parser.new(text, resume, file.isDefinition):parse()
	tree.binderFrom = resume ~= nil and previousTree or nil --[[@as lye.Tree]]
	tree.binderDeclPrefix = resume and resume.declarationCount or 0
	tree.binderTokenIndex = resume and resume.tokenIndex or 0
	previousTree.binderFrom = nil
	if profile then profile.parse[assert(#assert(profile.parse)) + 1] = (os.clock() - mark) * 1e6; mark = os.clock() end
	local inserted = text:sub(editStart, editStart + editLength + delta - 1)
	local shifted = shiftedAnnotations(file.annotations, editStart, editStop, delta, inserted,
		file.text:sub(editStart, editStop))
	local annotations = shifted or doc.parse(text, tree.tokens)
	if profile then profile.annotations[assert(#assert(profile.annotations)) + 1] = (os.clock() - mark) * 1e6; mark = os.clock() end
	local oldSkeleton = file.skeleton
	local oldFunctions = oldSkeleton.functions
	local whollyInBody, dirtyBodyIndex, faultBodyIndex = false, 0, 0
	for index = 1, #oldFunctions do
		local held = oldFunctions[index]
		if held.bodyStart <= editStart and editStop <= held.bodyStop then
			-- The records are in source order, so a nested body comes after its parent: the last
			-- match is the innermost function holding the edit. The fault tolerance below keeps
			-- the outermost one, the body whose outside the recovered problems are measured on.
			if faultBodyIndex == 0 then faultBodyIndex = index end
			whollyInBody, dirtyBodyIndex = true, index
		end
	end
	-- `skeleton.update` patches the old records in place. Keep the edited body's span before it
	-- runs, so the new skeleton can be compared with the text the edit started from.
	local oldDirtyId, oldDirtyStart, oldDirtyStop, oldDirtyBodyStart, oldDirtyBodyStop
	if whollyInBody then
		local held = oldFunctions[dirtyBodyIndex]
		oldDirtyId, oldDirtyStart, oldDirtyStop = assert(held).id, assert(held).start, held.stop
		oldDirtyBodyStart, oldDirtyBodyStop = assert(held).bodyStart, assert(held).bodyStop
	end
	local rebuilt = false
	-- A patch is only safe inside one function body. Anything that crosses a declaration,
	-- signature or doc comment rebuilds the skeleton, which is what the skeleton contract says
	-- and what keeps a warm skeleton equal to a cold one after arbitrary edits.
	-- The previous hashes are read before the new skeleton exists: `skeleton.update` patches the
	-- old records in place where it can, so reading them afterwards compares the new hash with
	-- itself and misses the body the edit changed.
	local oldHashes = {}
	local oldSig = {}
	local oldIndexById = {}
	for index = 1, #oldFunctions do
		local record = oldFunctions[index]
		oldIndexById[record.id] = index
		oldHashes[index] = record.bodyHash
		oldSig[index] = ((record.sigHash or 0) * 2 + (record.returnsHash or 0)) % 2 ^ 52
	end
	local oldDeclHash = oldSkeleton.declHash
	local oldLearnedHash = oldSkeleton.learnedHash or 0
	local oldGlobals, oldRequires = {}, {}
	for index = 1, #oldSkeleton.globals do oldGlobals[index] = oldSkeleton.globals[index].name end
	for index = 1, #oldSkeleton.requires do oldRequires[index] = oldSkeleton.requires[index].name end
	oldGlobals, oldRequires = table.concat(oldGlobals, "\0"), table.concat(oldRequires, "\0")
	---@type lye.engine.SkeletonSnapshot
	local oldSnapshot = {
		declHash = oldDeclHash, functions = oldFunctions, indexById = oldIndexById,
		hashes = oldHashes, sigs = oldSig, globals = oldGlobals, requires = oldRequires,
	}
	-- Folding walks the whole tree looking for platform comparisons. It can only decide one from
	-- a selector term (`jit.os`, `jit.arch`, `ffi.os`, `ffi.arch`) or a constant that derives from
	-- one. When the previous tree had no folds and no derived names, the tree itself is the answer
	-- unless this text spells a selector base. The whole text is checked, not the edit: a selector
	-- typed one character at a time is only complete when its base has arrived, and a comparison
	-- around an existing selector can be typed anywhere. A tree that already has derived names
	-- keeps folding, because the edit may branch on one without spelling the selector again.
	local platformNames = file.platformNames
	local needsFold = file.tree ~= file.resumeTree
	if not needsFold then
		if platformNames == nil or next(platformNames) ~= nil then
			needsFold = true
		else
			needsFold = docPlatform.hasSelectorSource(text)
		end
	end
	local checkTree = needsFold
		and skeleton.foldTree(text, tree, self.opts and self.opts.target, file.isDefinition)
		or tree
	if needsFold or platformNames == nil then
		platformNames = docPlatform.derivedNames(checkTree,
			self.opts and self.opts.target)
	end
	local newSkeleton = whollyInBody
		and skeleton.update(oldSkeleton, checkTree, editStart, editStop, delta, annotations, file.tokens)
		or skeleton.build(text, checkTree, annotations)
	-- A kept chunk is read as if the edit stayed inside the edited body and everything outside it
	-- is token-identical. That holds only when the body's extent in the new tree is the old extent
	-- shifted by the edit: a recovered tree can end a function early, and a later edit that makes
	-- the text valid again lets it swallow the statements that were chunk statements. The old
	-- span check cannot see that; compare the new record with the span saved before the patch.
	-- The extent is compared whenever the new parse is valid: a recovered baseline is not by
	-- itself a reason to discard work. An invalid new parse has no reliable extents, and its
	-- existing body-fault tolerance (`outsideSkeletonSame`, `outsideProblemsMatch`) guards
	-- everything outside the body, so an edit that leaves the text invalid stays a body edit.
	local newValid = tree.diagnostics == nil or #tree.diagnostics == 0
	if whollyInBody and newValid then
		--- A position after the replaced range moves by the delta; one at or before it stays.
		---@param position integer
		local function shifted(position)
			return position > editStop and position + delta or position
		end
		local newIndex = newSkeleton.indexById ~= nil and newSkeleton.indexById[oldDirtyId] or 0
		local held = newIndex ~= 0 and newSkeleton.functions[newIndex] or nil
		if held == nil
			or held.start ~= shifted(assert(oldDirtyStart)) or held.stop ~= shifted(assert(oldDirtyStop))
			or held.bodyStart ~= shifted(assert(oldDirtyBodyStart))
			or held.bodyStop ~= shifted(assert(oldDirtyBodyStop)) then
			whollyInBody = false
		end
	end
	if profile then profile.skeleton[assert(#assert(profile.skeleton)) + 1] = (os.clock() - mark) * 1e6; mark = os.clock() end
	if tree.diagnostics ~= nil and #tree.diagnostics > 0 then
		-- A faulted parse keeps the warm state only when the fault is the body the edit stayed
		-- inside. The patch compared the recovered tree with the old skeleton and kept every
		-- record outside that body, so those bodies still describe this text, and the checker
		-- lowers the same recovered tree a cold analysis of that body lowers. The body's own hash
		-- moved, so it is rechecked and its findings are the cold ones. A problem reported
		-- elsewhere must be one the previous parse already had there (a file stays invalid while
		-- the writer edits another body); anything else leaves the other records unproved, and a
		-- cold reopen is the only answer guaranteed equal to `open` of this text.
		local isBodyFault = whollyInBody
		local body = isBodyFault and newSkeleton.functions[faultBodyIndex] or nil
		if body ~= nil and newSkeleton ~= oldSkeleton then
			-- The edit interned a string, so the patch rebuilt; accept the rebuild when every
			-- record outside the faulted body is the old one.
			isBodyFault = outsideSkeletonSame(oldSnapshot, newSkeleton, body)
		end
		if isBodyFault then
			isBodyFault = outsideProblemsMatch(previousTree, tree, assert(body), editStop, delta)
		end
		if not isBodyFault then return reopen(self, file, text, deferChecks) end
	end
	-- Move the diagnostics the signature memo already holds before `setFile` recomputes the
	-- entries the new text changed: a diagnostic recomputed at the new position must not be
	-- shifted again afterwards, or it lands one delta past a cold check of the same text.
	query.shiftDiagnostics(self.sig, file.sigFile.index, editStart, editStop, delta)
	-- The type-name list is a pure function of the `---@class`/`---@alias` comments. The annotation
	-- list is the real rule: an edit touching or near a comment rebuilds it, so `shifted` is nil
	-- and the names are recomputed. When the list is unchanged, the write window is only a cheap
	-- guard for a marker typed wholly inside the edit away from every old annotation. Reuse the
	-- old list otherwise; the old text is not live at this point to compare against.
	local typeNames = file.sigFile.typeNames
	if typeNames ~= nil then
		if shifted == nil then
			typeNames = nil
		else
			local first = math.max(1, editStart - 16)
			local last = math.min(#text, editStop + 16)
			local window = text:sub(first, last)
			if window:find("@class", 1, true) or window:find("@interface", 1, true)
				or window:find("@alias", 1, true) then
				typeNames = nil
			end
		end
	end
	local record = sigWorkspace.setFile(self.sig, file.path, text, newSkeleton, file.sigFile.tier or "owned",
		nil, nil, typeNames)
	if shifted ~= nil then
		local kept = sigLint.shift(file.lintDiagnostics, editStart, editStop, delta)
		sigLint.restore(self.sig, record.index, kept)
		file.lintDiagnostics = kept
	else
		file.lintDiagnostics = sigLint.check(self.sig, record.index, text, annotations, tree,
			file.isDefinition)
	end
	if profile then profile.setFile[assert(#assert(profile.setFile)) + 1] = (os.clock() - mark) * 1e6; mark = os.clock() end
	record.store = file.store
	file.text, file.tree, file.tokens, file.annotations = text, checkTree, tree.tokens, annotations
	file.resumeTree = tree
	file.platformInactive = (checkTree --[[@as { platformPlan: { ranges: lye.platform.Inactive[] }? }]].platformPlan and checkTree --[[@as { platformPlan: { ranges: lye.platform.Inactive[] }? }]].platformPlan.ranges) --[[@as lye.platform.Inactive[] ]]
	file.platformNames = platformNames
	file.skeleton, file.sigFile = newSkeleton, record
	buildFunctionNodes(file)
	file.metadataDirty = true
	file.metadataBuilt = false
	file.variables = nil
	file.byStart = nil
	file.byId = nil
	file.scopes = nil
	-- The lazy read side keeps a mark per part. Clearing the fields without the marks makes a
	-- later hover read `byStart` as built and answer nil.
	if facadeHooks ~= nil then
		facadeHooks.forget(file.result, "byId", "byStart", "variables", "scopes", "callTypes", "signatures")
	end
	if profile then profile.publish[assert(#assert(profile.publish)) + 1] = (os.clock() - mark) * 1e6; mark = os.clock() end
	file.result.parser, file.result.tokens = tree, tree.tokens
	file.result.doc = annotations
	file.result.diagnostics = file.diagnostics
	local newSig = {}
	local changedSignature = {}
	local signatureChanged = rebuilt or oldDeclHash ~= newSkeleton.declHash
	for index = 1, #newSkeleton.functions do
		local held = newSkeleton.functions[index]
		newSig[index] = ((held.sigHash or 0) * 2 + (held.returnsHash or 0)) % 2 ^ 52
		local oldIndex = oldIndexById[held.id]
		if oldIndex == nil or oldSig[oldIndex] ~= newSig[index] then
			signatureChanged = true
			changedSignature[index] = true
		end
	end
	if #oldFunctions ~= #newSkeleton.functions then signatureChanged = true end
	if oldLearnedHash ~= (newSkeleton.learnedHash or 0) then
		-- A body edit that moved the class's self-written fields rebinds that class, not the
		-- declarations: checkpoints still resume, but a retained body that read the binding has
		-- to validate against the new one. Validation is a dependency compare; only the readers
		-- of the moved class recheck.
		signatureChanged = true
	end
	-- A function's identity is its stable skeleton id and its hashes, never its position in the
	-- file: an edit can insert a function above another, and a splice can carry a function's rows
	-- at ids unrelated to the previous tree's position. Checks move by id below.
	local heldById = {}
	for index = 1, #oldFunctions do
		local held = file.checks[index]
		if held ~= nil then
			file.checks[index] = nil
			if held.functionId ~= nil then heldById[held.functionId] = held end
		end
	end
	local dirty = {}
	for index = 1, #newSkeleton.functions do
		local held = newSkeleton.functions[index]
		local oldIndex = oldIndexById[held.id]
		if oldIndex == nil or oldHashes[oldIndex] ~= held.bodyHash or changedSignature[index] then
			dirty[index] = true
		end
	end
	-- Recheck only the bodies whose own hash moved, whose signature moved, or which read a
	-- signature query whose structural key changed. An edit outside every body rebuilds the
	-- skeleton, but a body whose text, signature and recorded inputs all stayed the same is
	-- still the answer for the new text; its positions are shifted below.
	local chunkDirty = not whollyInBody
	local wasReleased = file.bodiesReleased == true
	file.bodiesReleased = nil
	if wasReleased then
		for index = 1, #newSkeleton.functions do dirty[index] = true end
		chunkDirty = true
	end
	-- A declaration edit moves what an annotation on a function means even when the function's
	-- own signature hash does not: a checkpoint recorded before it holds the old types, so no
	-- body resumes from one.
	local declarationChanged = oldDeclHash ~= newSkeleton.declHash
	local keyCache
	if signatureChanged and whollyInBody then
		keyCache = {}
		for index = 1, #newSkeleton.functions do
			local held = heldById[newSkeleton.functions[index].id]
			if not dirty[index] and held ~= nil
				and dependenciesChanged(self, held.dependencies, keyCache) then
				dirty[index] = true
			end
		end
		if file.chunkCheck ~= nil
			and dependenciesChanged(self, file.chunkCheck.dependencies, keyCache) then
			chunkDirty = true
		end
	end
	if not whollyInBody then
		-- A top-level edit can change a declaration, an annotation or a global a body reads, and
		-- the dependency keys a retained check recorded say whether it did.
		keyCache = keyCache or {}
		for index = 1, #newSkeleton.functions do
			local held = heldById[newSkeleton.functions[index].id]
			if not dirty[index] and held ~= nil
				and dependenciesChanged(self, held.dependencies, keyCache) then
				dirty[index] = true
			end
		end
	end
	for index = 1, #newSkeleton.functions do
		local fnRecord = newSkeleton.functions[index]
		local held = heldById[fnRecord.id]
		if held ~= nil then
			heldById[fnRecord.id] = nil
			if not dirty[index] and held.bodyHash == fnRecord.bodyHash
				and held.sigHash == (fnRecord.sigHash or 0)
				and freeNamesSame(held, checkTree, editStop, delta)
				and retainBody(file, held, index, editStart, editStop, delta) then
				file.checks[index] = held
				local parent = fnRecord.parent or 0
				if parent ~= 0 then
					local parentBody = file.checks[parent]
					if dirty[parent] or (parentBody ~= nil and parentBody.capturesUnverified) then
						-- The child's text did not move, but the capture types its check holds came
						-- from a parent this edit changed. Readers validate before trusting them;
						-- a reader that never asks costs nothing.
						held.capturesUnverified = true
					end
				end
			else
				dirty[index] = true
				releaseBody(held)
				if not deferChecks and not declarationChanged then
					local stash = file.previousChecks
					if stash == nil then stash = {}; file.previousChecks = stash end
					stash[index] = { body = held, start = editStart, stop = editStop,
						delta = delta, log = held.checkpoints ~= nil
							and pushEdit(held, editStart, editStop, delta) or nil }
				end
			end
		end
	end
	for _, held in pairs(heldById) do releaseBody(held) end
	-- The chunk's own findings move with the text, and unlike a function body it spans the edit:
	-- only the entries after the change shift.
	if not chunkDirty and file.chunkCheck ~= nil then
		if delta ~= 0 then
			local list = file.chunkCheck.diagnostics
			for index = 1, #assert(list) do
				local held = assert(list)[index]
				if assert(held).start > editStop then
					assert(held).start = assert(held).start + delta
					assert(held).stop = assert(held).stop + delta
				end
			end
		end
		-- The chunk was checked on the previous tree; its node-keyed columns and IR cannot
		-- answer this text until they are rebuilt against the current tree.
		retainChunk(file)
	end
	-- A body edit with no signature change keeps the signature findings; only their positions
	-- move. Move the cached rows now: a pending shift is lost when the next edit cannot be
	-- shifted, and a span that encloses the edit moves its stop, not only its start.
	if whollyInBody and not signatureChanged and not rebuilt and shifted ~= nil then
		local list = file.sigDiagnostics
		if list ~= nil and delta ~= 0 then
			for index = 1, #list do
				local entry = list[index]
				local start, stop = entry.start or 0, entry.stop or 0
				if start < editStart then
					-- unchanged
				elseif start <= editStop then
					start = editStart
				else
					start = start + delta
				end
				if stop < editStart then
					-- unchanged
				elseif stop <= editStop then
					stop = editStart
				else
					stop = stop + delta
				end
				entry.start, entry.stop = start, stop
			end
		end
		file.sigDiagShift, file.sigDiagFrom = delta, editStart
		file.sigDiagTextHash = file.contentHash
	else
		file.sigDiagShift, file.sigDiagFrom = nil, nil
		file.sigDiagnostics = nil
		file.sigDiagTextHash = nil
	end
	if profile then profile.dirty[assert(#assert(profile.dirty)) + 1] = (os.clock() - mark) * 1e6; mark = os.clock() end
	pendingCompactions = pendingCompactions + 1
	if deferChecks then
		-- A question needs one body, not the file. Drop the stale checks so no query reads an
		-- answer about the old text, and remember what a later full pass has to check. Pending
		-- sets merge: a second deferred change must not forget a body the first one left out.
		local pending = file.pendingDirty
		if pending == nil then pending = {}; file.pendingDirty = pending end
		for index = 1, #newSkeleton.functions do
			if dirty[index] then
				releaseBody(file.checks[index])
				file.checks[index] = nil
				pending[index] = true
			end
		end
		if chunkDirty then
			releaseBody(file.chunkCheck)
			file.chunkCheck = nil
		end
		file.pendingChunk = file.pendingChunk == true or chunkDirty
		file.checkPending = true
		-- A body-granular cursor: bodies are checked one at a time by `checkStep`, so the
		-- message loop can serve a request between two of them. The list is rebuilt from the
		-- merged pending set for this text.
		local list = {}
		for index in pairs(pending) do list[#list + 1] = index end
		table.sort(list)
		file.pendingList, file.pendingPos = list, 1
		dropPreviousChecks(file)
		compactStore()
		return file.result
	end
	-- The focus body is the innermost function holding the edit, and only its node matters
	-- (prepareQuery compares it). Resolving it through `bodyAtOffset` refreshed the body first,
	-- which checked it cold before `checkBodies` popped the resumable stash and checked it again.
	local focusNode = 0
	do
		local list = newSkeleton.functions
		local low, high, found = 1, #list, 0
		while low <= high do
			local middle = math.floor((low + high) / 2)
			if assert(list[middle]).start <= editStart then found = middle; low = middle + 1
			else high = middle - 1 end
		end
		local index = found
		while index ~= 0 do
			local held = list[index]
			if assert(held).start <= editStart and editStart <= assert(held).stop then
				focusNode = functionNode(file, index)
				break
			end
			index = assert(held).parent or 0
		end
	end
	self.focusNode = focusNode
	self.checking = (self.checking or 0) + 1
	local ok, err = pcall(checkBodies, file, self, dirty, chunkDirty)
	self.checking = self.checking - 1
	if not ok then error(err, 0) end
	self.focusNode = nil
	dropPreviousChecks(file)
	if profile then profile.check[assert(#assert(profile.check)) + 1] = (os.clock() - mark) * 1e6; mark = os.clock() end
	recomputeDiagnostics(file, self)
	if profile then profile.diagnostics[assert(#assert(profile.diagnostics)) + 1] = (os.clock() - mark) * 1e6 end
	compactStore()
	return file.result
end

--- Take a document out of the live set: its signature record is re-registered with `text` (the
--- editor's buffer for a parked file, the disk text for a closed one; nil when the file is gone),
--- every body it still holds is released so no compaction holder names a dropped store, and the
--- store goes. The caller has already removed the file from `files`/`fileOrder`.
---@param self lye.engine.Workspace
---@param file lye.engine.File
---@param text string?
---@return nil
local function detach(self, file, text)
	-- The buffer's rows go with it: its signature answers were computed in its own store, which
	-- is dropped below.
	sigWorkspace.removeFile(self.sig, file.path)
	-- A buffer of a file that is still on disk is that file again for everyone else: requires and
	-- class lookups keep resolving to it, and the removed slot is taken back. Only a file that is
	-- gone stays removed for its dependents. A parked buffer is registered with its unsaved text,
	-- so other documents' answers keep reading what the editor holds.
	if type(text) == "string" then
		local built = file.skeleton
		if text ~= file.text then built = skeleton.build(text, parser.new(text):parse()) end
		sigWorkspace.setFile(self.sig, file.path, text, built, sigPersist.loadedTier(self.sig, file.path), nil, true)
	end
	releaseBody(file.chunkCheck)
	for index = 1, #file.skeleton.functions do releaseBody(file.checks[index]) end
	dropPreviousChecks(file)
	---@cast file.store lye.types.Store
	file.store:drop()
	openStores = openStores - 1
	pendingCompactions = pendingCompactions + 1
	compactStore()
end

--- Park one open document: keep its findings and its signature record, drop everything the live
--- file holds. The next request for it reopens it from the editor's text through `Workspace:open`,
--- the same cold path a document that was never open takes.
---@param self lye.engine.Workspace
---@param uri string
---@return boolean parked
function Workspace:park(uri)
	local file = self.files[uri]
	if file == nil then return false end
	-- A file still owed a pass has no complete dependency set to keep, so it is parked without
	-- one and reopens on demand.
	if not file.checkPending then self:retain(uri) end
	self.files[uri] = nil
	for index = 1, #self.fileOrder do
		if self.fileOrder[index] == file then
			table.remove(self.fileOrder, index)
			break
		end
	end
	detach(self, file, file.text)
	return true
end

---@param self lye.engine.Workspace
---@param uri string
---@return nil
function Workspace:close(uri)
	local file = self.files[uri]
	if file == nil then return end
	self.files[uri] = nil
	for index = 1, #self.fileOrder do
		if self.fileOrder[index] == file then
			table.remove(self.fileOrder, index)
			break
		end
	end
	self.diagnosticsByUri[uri] = nil
	local handle = io.open(file.path, "rb")
	local onDisk = handle and handle:read("*a")
	if handle then handle:close() end
	detach(self, file, onDisk)
	-- The checker's columns are sized by the bodies of the documents it checked; with none open
	-- there is nothing to reuse them for, and they are tens of MiB after a 4k-line file. The
	-- scratch is module-wide, so it may only be dropped when no other workspace still holds a
	-- document: a second workspace in the same process keeps using the same columns.
	if #self.fileOrder == 0 and openStores == 0 then
		checkBody.resetAll()
		lower.resetState()
		sigSoft.release()
	end
end

---@param list lye.engine.Dependency[]
---@param seen table<integer, table<integer, table<number, boolean>>>
---@param dependencies lye.engine.Dependency[]?
---@return nil
local function mergeDependencies(list, seen, dependencies)
	if dependencies == nil then return end
	for index = 1, #dependencies do
		local held = dependencies[index]
		local byKind = seen[held.kind]
		if byKind == nil then byKind = {}; seen[held.kind] = byKind end
		local byFile = byKind[held.file]
		if byFile == nil then byFile = {}; byKind[held.file] = byFile end
		if not byFile[held.subKey] then
			byFile[held.subKey] = true
			list[#list + 1] = { kind = held.kind, file = held.file, subKey = held.subKey,
				key = held.key, version = held.version }
		end
	end
end

--- Keep what an open file's checks read, so its findings can outlive the file: `retainedChanged`
--- answers whether any of those reads would answer differently now. A body that is not checked
--- yet read nothing, so a file is retained once its check set is complete.
---@param self lye.engine.Workspace
---@param uri string
---@return boolean retained
function Workspace:retain(uri)
	local file = self.files[uri]
	if file == nil or file.checkPending or file.bodiesReleased then return false end
	local list, seen = {}, {}
	if file.chunkCheck ~= nil then mergeDependencies(list, seen, file.chunkCheck.dependencies) end
	for fn = 1, #file.skeleton.functions do
		local body = file.checks[fn]
		if body ~= nil then mergeDependencies(list, seen, body.dependencies) end
	end
	-- The file's own signature findings come from its declarations, its export and its
	-- requires: those are reads too.
	local index = file.sigFile.index
	local own = {}
	own[1] = { kind = query.Q_DECLS, file = index, subKey = 0 }
	own[2] = { kind = query.Q_EXPORT, file = index, subKey = 0 }
	local requires = file.skeleton.requires
	for at = 1, #requires do
		local nameId = self.sig.store:nameId(requires[at].name)
		if nameId ~= 0 then own[#own + 1] = { kind = query.Q_MODULE, file = index, subKey = nameId } end
	end
	for at = 1, #own do
		local held = own[at]
		query.get(self.sig, held.kind, held.file, held.subKey)
		local entry = query.find(self.sig, held.kind, held.file, held.subKey)
		held.key = entry and query.entryKey(self.sig, entry) or nil
		held.version = held.kind == query.Q_CLASSFIELDS and entry
			and query.entryChangedAt(self.sig, entry) or nil
	end
	mergeDependencies(list, seen, own)
	self.retained[uri] = { dependencies = list }
	return true
end

--- Whether a retained file's findings may have changed: a read it made answers differently, or
--- it was never retained.
---@param self lye.engine.Workspace
---@param uri string
---@param cache table<integer, table<integer, table<number, string|number|false>>> & { versions: table<integer, table<integer, table<number, number|false>>>? } shared by one validation pass
---@return boolean
function Workspace:retainedChanged(uri, cache)
	local held = self.retained[uri]
	if held == nil then return true end
	return dependenciesChanged(self, held.dependencies, cache)
end

---@param self lye.engine.Workspace
---@param uri string
---@return nil
function Workspace:forgetRetained(uri)
	self.retained[uri] = nil
end

--- Drop every document and the signature holder, then compact the global type store. A tool that
--- runs many independent workspaces in one process calls this between them.
---@param self lye.engine.Workspace
---@return nil
function Workspace:drop()
	-- A dropped workspace must not take part in any later global compaction. `liveWorkspaces`
	-- is weak, but a caller that still holds the workspace keeps it alive; a compaction would
	-- then call `sig.compactHeld` on it and register a fresh holder after this function released
	-- the workspace's holder list, so nothing would ever unregister it.
	liveWorkspaces[self] = nil
	local uris = {}
	for uri in pairs(self.files) do uris[#uris + 1] = uri end
	for index = 1, #uris do self:close(uris[index]) end
	sig.releaseDecls(self.sig)
	sig.compactHeld(self.sig)
	compactNow()
	-- The checker's per-workspace probes register holders too; release them after the documents
	-- are closed (closing can still type a body and build a probe) and before the compaction.
	checkCalls.releaseWorkspace(self.sig)
	-- A holder is a GC root in the global store: release every array this workspace registered, or
	-- the next workspace over the same paths inherits the last one's rows.
	local holders = assert(self.sig.holders)
	for index = 1, #holders do types.unregisterHolder(assert(holders[index])) end
	holders = {}
	self.sig.holders = holders
	-- A dropped signature workspace is never queried again. Its memo rows index a holder array
	-- that the last renumber did not rewrite (the workspace left `liveWorkspaces` first), so the
	-- answers are dropped rather than left naming another row.
	query.free(self.sig)
	self.sig.held = {}
	self.sig.recorded, self.sig.recordSeen = nil, nil
	-- The engine keeps every workspace it made for the file lookups; a dropped one is no longer
	-- an answer for any of them and must not keep its signatures alive.
	if forgetHook ~= nil then forgetHook(self) end
end

--- Run a global compaction now. Open documents are roots: their local stores and check
--- columns are rewritten in place. This is the only entry point a host or tool should call; a
--- document change compacts through the same function on its own cadence.
---@return boolean
function workspace.compact()
	compactNow()
	return true
end

---@param self lye.engine.Workspace
---@param uri string
---@return lye.engine.Result?
function Workspace:analysis(uri)
	local file = self.files[uri]
	return file and file.result or nil
end

---@param self lye.engine.Workspace
---@param uri string
---@return lye.engine.Diagnostic[]
---@param uri string
---@param force boolean?
---@param uri string
---@param force boolean?
function Workspace:diagnostics(uri, force)
	local file = self.files[uri]
	if file ~= nil and file.sigFile ~= nil then
		local version = self.sig.diagVersionByFile
			and self.sig.diagVersionByFile[file.sigFile.index] or nil
		if force or file.sigDiagVersion ~= version or file.sigDiagSource ~= file.sigFile then
			recomputeDiagnostics(file, self)
		end
	end
	return self.diagnosticsByUri[uri] or {}
end

---@param self lye.engine.Workspace
---@return lye.engine.Result[]
function Workspace:results()
	local out = {}
	for index = 1, #self.fileOrder do out[index] = self.fileOrder[index].result end
	return out
end

workspace.Workspace = Workspace
workspace.Constructor = constructor


--- Rebuild the facade metadata after a body edit, on the first query that needs it.
---@param result lye.engine.Result
---@return lye.engine.Result
function workspace.prepare(result)
	assert(result.file).metadataDirty = false
	return result
end

--- Build the whole-file metadata for a facade that reads every variable or scope. Ordinary
--- lookups answer from one declaration, so an open document retains no scope/variable tables.
---@param result lye.engine.Result
---@return lye.engine.Result
function workspace.ensureMetadata(result)
	local file = result.file
	ensureVariables(assert(file))
	result.byStart, result.byId, result.variables = assert(file).byStart, assert(file).byId, file.variables
	result.scopes = assert(file).scopes
	return result
end

--- The declaration a name reads at an offset, walking the scope chain the parser wrote.
---@param result lye.engine.Result
---@param name string
---@param offset integer
---@return lye.engine.Variable?
function workspace.lookup(result, name, offset)
	local file = result.file
	if assert(file).metadataBuilt then
		local scope = scopeAt(file, offset)
		while scope ~= nil do
			local list = scope.variables[name]
			if list ~= nil then
				for index = #list, 1, -1 do
					local variable = list[index]
					if variable.start <= offset then return variable end
				end
			end
			scope = scope.parent
		end
		return nil
	end
	local tree = assert(file).tree
	local declarations = tree.declarations
	local scope = scopeIdAt(tree, offset)
	local low, high, found = 1, tree:declarationCount(), 0
	while low <= high do
		local middle = math.floor((low + high) / 2)
		if declarations[middle].start <= offset then found = middle; low = middle + 1
		else high = middle - 1 end
	end
	if scope == 0 then
		for at = found, 1, -1 do
			local row = declarations[at]
				if tree:string(row.name) == name and scopeIdAt(tree, row.start) == 0 then
					if file.metadataBuilt then
						local held = assert(file.byStart)[row.start]
						if held ~= nil and held.id == at then return held end
					end
				return variableFor(file, at)
			end
		end
		return nil
	end
	while scope > 0 do
		local at = found
		local start = tree:scopeStartAt(scope)
		while at >= 1 and declarations[at].start >= start do
			local row = declarations[at]
				if row.start <= offset and tree:string(row.name) == name
					and scopeIdAt(tree, row.start) == scope then
					if file.metadataBuilt then
						local held = assert(file.byStart)[row.start]
						if held ~= nil and held.id == at then return held end
					end
				return variableFor(file, at)
			end
			at = at - 1
		end
		scope = parentScopeId(tree, scope)
		-- The synthetic chunk scope (id 0) holds declarations written above the first recorded
		-- block scope.
		if scope == 0 then
			for at = found, 1, -1 do
				local row = declarations[at]
				if row.start <= offset and tree:string(row.name) == name
					and scopeIdAt(tree, row.start) == 0 then
					return variableFor(file, at)
				end
			end
		end
	end
	return nil
end

--- The declarations visible at an offset, nearest first and one per name.
---@param result lye.engine.Result
---@param offset integer
---@return lye.engine.Variable[]
function workspace.visible(result, offset)
	local file = result.file
	ensureVariables(assert(file))
	local scope = scopeAt(assert(file), offset)
	local seen, out, count = {}, {}, 0
	while scope ~= nil do
		for name, list in pairs(scope.variables) do
			if seen[name] == nil then
				for index = #list, 1, -1 do
					local variable = list[index]
					if variable.start <= offset then
						seen[name] = true
						count = count + 1
						out[count] = variable
						break
					end
				end
			end
		end
		scope = scope.parent
	end
	return out
end

--- The innermost statement-list block whose source span holds the offset. Statement lists nest,
--- so the smallest span is unique; blocks that are not statement lists stored 0,0 and cannot win.
---@param ir lye.lower.Body?
---@param offset integer
---@return integer 0 when no statement list covers the offset
local function blockAtOffset(ir, offset)
	if ir == nil then return 0 end
	local found, foundSpan = 0, math.huge
	for index = 1, ir.blockCount do
		local held = ir.blocks[index]
		if held.start ~= 0 and held.start <= offset and offset <= held.stop then
			local span = held.stop - held.start
			if span < foundSpan then found, foundSpan = index, span end
		end
	end
	return found
end
---@param result lye.engine.Result
---@param variable lye.engine.Variable
---@param offset integer
---@return integer
function workspace.typeOf(result, variable, offset)
	local file = result.file
	local store = assert(file).store
	-- A chunk local initialised directly from `require` answers from the module export without
	-- checking the chunk: the declaration's own type is independent of the rest of the chunk.
	local declaration = variable.declaration
	if declaration ~= nil and variable.declaredType == nil and not declaration:isFunction()
		and variable.node ~= 0 and offset <= assert(file).tree:stop(variable.node)
		and functionIndexAt(file, variable.start) == 0 then
		local initial = declaration:valueIndex()
		if initial ~= nil and initial ~= 0 then
			local id = requireInitializerType(file, initial)
			if id ~= 0 then
				if store:kindOf(id) == types.KIND.object and store:hasFlag(id, types.FLAG.INFERRED) then
					id = store:widenObjectFields(id)
				end
				return id
			end
		end
	end
	local body = bodyAtOffset(file, offset)
	if body ~= nil and body.result.blockReached ~= nil then
		local ir = bodyIR(result.file, body)
		local block = blockAtOffset(ir, offset)
		if block ~= 0 and body.result.blockReached[block] == 0 then
			return store:neverType()
		end
	end
	local id = variableType(result.file, variable, offset)
	-- A mutable local's hover shows the shape a later write would widen it to: the literal fields
	-- are the construction site's, not the declaration's. Call checks still read the stored type,
	-- which keeps the literal tag a class-union parameter is matched by.
	if id ~= 0 and store:kindOf(id) == types.KIND.object
		and store:hasFlag(id, types.FLAG.INFERRED) then
		id = store:widenObjectFields(id)
	end
	return id
end

--- The field a class's declaration writes, or 0. A class row carries no fields: they are the
--- `---@field`s of the signatures that declared it, or the prelude's when the name is the
--- language's own (`string`, `ffi.namespace`).
---@param result lye.engine.Result
---@param base integer
---@param field string
---@return integer
local function classDeclaredField(result, base, field)
	local file = result.file
	local store = assert(file).store
	local declaration = store:declOf(base)
	local owner = declaration ~= 0 and store:nameText(store:declNameOf(declaration)) or nil
	if owner == nil then return 0 end
	-- An FFI class name may carry pointer suffixes (`file*`) that the skeleton's class row spells
	-- differently; compare the normalized names on both sides.
	local plainOwner = owner:gsub("%*+$", "")
	local ownerLast = plainOwner:match("([^%.]+)$")
	local ws = assert(file).ws.sig
	-- A class the language's own prelude declares keeps the prelude's fields. A copy of the
	-- written name minted while reading a definition source (the editor's meta files, a packed
	-- cache) is not the prelude class and carries no fields; answering from the prelude keeps the
	-- method's declared overloads. A class a document itself declares has a workspace source and
	-- still shadows the prelude name.
	if ws.classSource[base] == nil then
		local preludeId = ws.prelude.decls[owner] or 0
		if preludeId ~= 0 and preludeId ~= base then
			local found = store:fieldOf(preludeId, field)
			if found ~= nil and found ~= 0 then return found end
		end
	end
	for fileIndex = 1, ws.fileCount do
		local source = ws.files[fileIndex]
		local classes = source and source.skeleton and source.skeleton.classes
		for classIndex = 1, classes and #classes or 0 do
			local name = assert(assert(classes)[classIndex]).name
			local plain = name:gsub("%*+$", "")
			local plainLast = plain:match("([^%.]+)$")
			if plain == plainOwner or plainLast == ownerLast then
				local found = sigFields.fieldOf(ws, assert(source).index, classIndex, field)
				if found ~= 0 then return found end
			end
		end
	end
	return 0
end

--- Whether a type could hold a field the read cannot see: `any`, `unknown` and the open kinds.
--- An alias without a body is open; a plain class or object is closed.
---@param store lye.types.Store
---@param id integer
---@return boolean
local function isOpenFieldBase(store, id)
	local kind = store:kindOf(id)
	if kind == types.KIND.alias then
		local body = store:aliasBody(id)
		return body == nil or body == 0 or isOpenFieldBase(store, body)
	end
	return kind == types.KIND.any or kind == types.KIND.unknown
		or kind == types.KIND.generic or kind == types.KIND.infer
		or kind == types.KIND.extern or kind == types.KIND.error
end

--- The field a type declares, and whether it declares one at all. A member that only answers the
--- absent fallback (a class's open `unknown`, an object's nil) must not contribute to a union read:
--- otherwise the answer is whichever member the union row lists first, and that order follows row
--- creation rather than the types.
---@param result lye.engine.Result
---@param base integer
---@param field string
---@param offset integer?
---@return integer type
---@return boolean declared
local function declaredFieldType(result, base, field, offset)
	local file = result.file
	local store = assert(file).store
	local kind = store:kindOf(base)
	if kind == types.KIND.alias then
		local body = store:aliasBody(base)
		if body ~= nil and body ~= 0 then return declaredFieldType(result, body, field, offset) end
		return 0, false
	end
	if kind == types.KIND.intersection then
		local found, count = {}, 0
		for index = 1, store:memberCount(base) do
			local member, declared = declaredFieldType(result, store:memberAt(base, index), field, offset)
			if declared then
				count = count + 1
				found[count] = member
			end
		end
		if count == 0 then return 0, false end
		return count == 1 and found[1] or store:intersection(found, count), true
	end
	if kind == types.KIND.union then
		local found, count = {}, 0
		for index = 1, store:vecCount(1, base) do
			local member, declared = declaredFieldType(result, store:vecAt(1, base, index), field, offset)
			if declared then
				count = count + 1
				found[count] = member
			end
		end
		if count == 0 then return 0, false end
		return count == 1 and found[1] or store:union(found), true
	end
	-- A string reads the `string` table's fields: Lua points the string metatable's `__index` at
	-- it, so a method on a string or a string literal is that table's function.
	if kind == types.KIND.string or kind == types.KIND.stringLiteral then
		local library = sig.globalOf(assert(file).ws.sig, "string")
		if library ~= 0 then
			local found = store:fieldOf(library, field)
			if found ~= nil and found ~= 0 then return found, true end
		end
	end
	local held = store:fieldOf(base, field)
	if held ~= nil and held ~= 0 then return held, true end
	if kind == types.KIND.class then
		local found = classDeclaredField(result, base, field)
		if found ~= 0 then return found, true end
	end
	-- An index signature keyed by a string declares every name: `{[string]: number}`.
	local signature = store:indexOf(base)
	if signature then
		local keyType = typesAccess.indexKeyTypeOf(store, base, signature)
		local keyKind = keyType ~= 0 and store:kindOf(assert(keyType)) or types.KIND.invalid
		if (keyKind == types.KIND.string or keyKind == types.KIND.any)
			and signature.type ~= nil and signature.type ~= 0 then
			return signature.type, true
		end
	end
	return 0, false
end

--- The type a field read on `base` gives. A union answers the union of the members that declare
--- the field, so the answer never depends on the union row's member order; if none declares it,
--- an open member makes the answer `unknown` and a closed union answers nothing.
---@param result lye.engine.Result
---@param base integer
---@param field string
---@param offset integer?
---@return integer
function workspace.fieldType(result, base, field, offset)
	local file = result.file
	local store = assert(file).store
	local kind = store:kindOf(base)
	if kind == types.KIND.alias then
		local body = store:aliasBody(base)
		if body ~= nil and body ~= 0 then return workspace.fieldType(result, body, field, offset) end
	end
	if kind == types.KIND.intersection then
		-- A field belongs to the intersection when any member carries it, and its type is the
		-- intersection of the members that do: `(A & B).x` is `A.x & B.x` when both declare it,
		-- and just `A.x` when only one does.
		local found, count = {}, 0
		for index = 1, store:memberCount(base) do
			local member = workspace.fieldType(result, store:memberAt(base, index), field, offset)
			if member ~= nil and member ~= 0 then
				count = count + 1
				found[count] = member
			end
		end
		if count == 0 then return 0 end
		return count == 1 and found[1] or store:intersection(found, count)
	end
	if kind == types.KIND.union then
		local found, count, open = {}, 0, false
		for index = 1, store:vecCount(1, base) do
			local member = store:vecAt(1, base, index)
			local declared, declares = declaredFieldType(result, member, field, offset)
			if declares then
				count = count + 1
				found[count] = declared
			elseif isOpenFieldBase(store, member) then
				open = true
			end
		end
		if count == 0 then return open and store:unknownType() or 0 end
		return count == 1 and found[1] or store:union(found)
	end
	-- A string reads the `string` table's fields: Lua points the string metatable's `__index` at
	-- it, so a method on a string or a string literal is that table's function.
	if kind == types.KIND.string or kind == types.KIND.stringLiteral then
		local library = sig.globalOf(assert(file).ws.sig, "string")
		if library ~= 0 then
			local found = store:fieldOf(library, field)
			if found ~= nil and found ~= 0 then return found end
		end
	end
	local held = store:fieldOf(base, field)
	if held ~= nil and held ~= 0 then return held end
	if kind == types.KIND.class then
		local found = classDeclaredField(result, base, field)
		if found ~= 0 then return found end
	end
	return store:indexResult(base, field)
end

--- The lowered IR a result's instruction column belongs to, rebuilt from the current tree when the
--- check released it. A module that reads the checked instruction columns must use this rather
--- than lowering `body.node` itself: an edit renumbers the nodes after it, and a foreign lowering
--- has a different instruction layout than the column sized by the check.
---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@return lye.lower.Body
function workspace.bodyIR(file, body)
	return bodyIR(file, body)
end

---@param file lye.engine.File
---@param body lye.engine.BodyCheck
---@return boolean
function workspace.bodyIsCurrent(file, body)
	return bodyIsCurrent(file, body)
end

--- A plain global read whose name the file never writes resolves to the prelude without checking
--- the body: the checker's own global lookup reads the prelude first, so a builtin such as
--- `collectgarbage` does not need the chunk's requires loaded to answer.
---@param file lye.engine.File
---@param node integer
---@return integer
local function preludeGlobalType(file, node)
	local tree = file.tree
	if tree:kind(node) ~= ast.KIND.prefix then return 0 end
	local name = tree:callee(node)
	if not name or name == "" or tree:bindingOf(node) ~= 0 then return 0 end
	local env = file.ws and file.ws.sig
	local prelude = env and env.prelude
	if prelude == nil then return 0 end
	local record = file.sigFile or (env and file.sigFile and env.files[file.sigFile.index])
	local skeleton = file.skeleton or (record and record.skeleton)
	local globals = skeleton and skeleton.globals
	if globals ~= nil then
		for index = 1, #globals do
			if globals[index].name == name then return 0 end
		end
	end
	local store = file.store
	local globalsType = prelude.globals
	if globalsType and globalsType ~= 0 then
		local found = store:fieldOf(globalsType, name)
		if found and found ~= 0 then return found end
	end
	local modules = prelude.modules
	local moduleType = modules and modules[name]
	if moduleType and moduleType ~= 0 then return moduleType end
	return 0
end

---@param result lye.engine.Result
---@param node integer
---@return integer
function workspace.typeAtNode(result, node)
	local file = result.file
	local fast = preludeGlobalType(assert(file), node)
	if fast ~= 0 then return fast end
	local body = checkAtNode(assert(file), node)
	if body == nil then return 0 end
	if body.nodeTypesStale then refreshNodeTypes(assert(file), body) end
	local declaration = assert(file).tree.binding[node]
	local slot = declaration ~= 0 and slotOfDeclaration(file, body, declaration) or 0
	local instruction = instructionOfNode(file, body, node)
	local held = narrowedType(file, body, slot, instruction)
	if held ~= 0 then return held end
	return typeAtNode(body, node)
end

--- The module export, computed on first use so opening a file does not resolve its requires.
--- The full variable/scope metadata, built on demand. A caller that walks every declaration
--- (inlay hints, references) asks for it; a single lookup does not pay for the list.
---@param result lye.engine.Result
---@return lye.engine.Variable[]
function workspace.variables(result)
	local file = result.file
	if file == nil then return {} end
	ensureVariables(file)
	return assert(file.variables)
end

--- The whole-file list a single query does not need. These are the explicit accessors for code
--- that does need one; a declaration the file does not hold is an engine bug, not a nil answer.
---@param file lye.engine.File
---@param variable lye.engine.Variable
---@return lye.engine.Variable
local function metadataVariable(file, variable)
	ensureVariables(file)
	local held = assert(file.byStart)[variable.start]
	assert(held ~= nil, "variable metadata missing for `" .. tostring(variable.name) .. "`")
	return held
end


---@param file lye.engine.File
---@param variable lye.engine.Variable
---@return {at: integer}[]
function workspace.variableAssignments(file, variable)
	return metadataVariable(file, variable).assignments
end



--- A path changed on disk outside the editor: re-register the signature entry of a file this
--- workspace already read, drop one that disappeared, and let resolution answers recompute. An
--- open buffer is left alone; the editor's text is newer than the event. A path nobody read is
--- not registered: the next query that reaches it reads the new file.
---@param self lye.engine.Workspace
---@param paths string[]
---@return nil
function Workspace:invalidatePaths(paths)
	local reindex, reloaded = {}, false
	for index = 1, #paths do
		local raw = paths[index]
		-- The resolver and the signature workspace name a file canonically; a copy under a
		-- package's `target/` is indexed under its source, as discovery does.
		local path = resolve.canonical(raw, self.sig.config)
		path = resolve.sourceOfCopy(self.sig.config, path) or path
		resolve.invalidate(self.sig.config, raw)
		if path ~= raw then resolve.invalidate(self.sig.config, path) end
		local open = false
		for order = 1, #self.fileOrder do
			local held = self.fileOrder[order].path
			if held == path or held == raw then open = true; break end
		end
		-- An open buffer is newer than the event: `setFile` already registered its text and
		-- patched its names, so the save changes nothing here.
		if not open then
			local fileIndex = self.sig.fileByPath[path]
			local record = fileIndex and self.sig.files[fileIndex] or nil
			if record ~= nil and not record.removed and self.sig.removedPaths[path] == nil then
				local handle = io.open(path, "rb")
				local text = handle and handle:read("*a") or nil
				if handle ~= nil then handle:close() end
				if type(text) == "string" then
					local built = skeleton.build(text, parser.new(text):parse())
					sigWorkspace.setFile(self.sig, path, text, built, sigPersist.loadedTier(self.sig, path), nil, true)
				else
					sigWorkspace.removeFile(self.sig, path)
				end
			end
			reindex[#reindex + 1] = path
			reloaded = true
		end
	end
	if reloaded then
		-- Only the touched paths are re-indexed; a name whose declaring set moved is stamped
		-- once for the whole notification, not once per file.
		sigFields.reindexPaths(self.sig, reindex)
		-- A cdef name in a file no buffer holds is part of the same universe: a save that adds or
		-- removes a block changes what another file's `ffi.cdef` means.
		sigFfi.reindexPaths(self.sig, reindex)
		sigWorkspace.invalidateResolution(self.sig)
	end
end

---@param path string
---@return nil
function Workspace:invalidatePath(path)
	return self:invalidatePaths({ path })
end

---@param result lye.engine.Result
---@return integer
function workspace.moduleOf(result)
	-- The module answer is a store id. A text change and a compaction each invalidate whatever
	-- id a previous request cached, so read it from the signature memo every time; `exportOf` is
	-- itself memoized, so an unchanged module costs one query lookup.
	result.module = sig.exportOf(assert(result.file).ws.sig, assert(result.file).sigFile.index)
	return result.module
end

return workspace
