--[[
	The two states a session runs as.

	`lye.Server` is the full language state: analyses, declarations, modules, the workspace index
	and the token caches. It runs inside the engine thread and in the indexer's headless session,
	and it is exactly what the language server always held.

	`lye.Host` is the main thread: the protocol server, the documents the editor holds, the frozen
	store of each root and the manifest. It holds no analysis at all; every answer comes from a
	record or from the engine.

	They share `gcDecision` and the `checkpoint` shape, and nothing else: a field of one is not a
	field of the other, so a reader of the full state never has to prove a table is there.
]]

local ffi = require("ffi")
local timing = require("lye-lsp.timing")
local cache = require("lye-lsp.cache")
local stdio = require("lye-rpc.stdio")

-- glibc keeps the pages a large array came from after the array is freed: the arena's arrays are
-- tens of megabytes and a collection gives most of them back, but a process that never says so
-- keeps the resident set at the document that needed the most. Trimming is a request to return
-- what is free, and a host without glibc simply does not have the symbol.
pcall(ffi.cdef, [[int malloc_trim(size_t pad);]])
local HAS_TRIM = pcall(function() return ffi.C.malloc_trim end)
local function trimFree()
	if not HAS_TRIM then return end
	pcall(ffi.C.malloc_trim, 0)
end

local GC_STEP_BYTES = 2 * 1024 * 1024
local GC_FULL_BYTES = 8 * 1024 * 1024
-- A full collection walks the whole live set, which for a document this server holds is tens of
-- milliseconds. A typing burst grows the heap past the full threshold on every keystroke, and
-- paying that pause between each of them is what the user feels; the first one is enough until the
-- burst has had time to settle. The collector's own pause runs in between, and a close collects
-- whatever the clock says. `timing.now()` counts milliseconds.
local GC_FULL_MILLISECONDS = 1000
-- One step is a bounded slice of the collector's work, not a full walk: enough to keep a typing
-- session from piling garbage up, small enough not to be the pause the user feels.
local GC_STEP_UNITS = 100
-- LuaJIT traces keep the objects they were compiled against alive: an analysis dropped by the
-- cache still costs its parse tree and types until the trace that read it is flushed. The cache
-- marks a drop, and a checkpoint at or above this heap size flushes the traces before collecting
-- again. Small sessions never reach it, so their warm traces are left alone.
local TRACE_HEAP_BYTES = 64 * 1024 * 1024
-- Closing is the one pass that has no next edit to recompile for, so a document large enough to
-- leave this much behind gives its traces back at once. Small sessions stay under it and keep
-- their warm code.
local TRACE_CLOSE_BYTES = 8 * 1024 * 1024

--- The main thread: documents, the manifest, and routing.
---@class lye.Host
---@field server lye.framework.Server
---@field thin boolean
---@field epoch integer
---@field lastHeap integer?
---@field dirty table<string, boolean>
---@field lastTexts table<string, string>
---@field lastIndexes table<string, lye.framework.LineIndex>
---@field lastMessageAt number?
---@field stores table<string, lye.store.Files>? the frozen store of each root
---@field pendingDiagnostics table<string, boolean>? documents whose answer is due
---@field checkpoint fun(self: lye.Host, force: boolean?): boolean, boolean

--- The full language state: the engine thread and the indexer's headless session.
---@class lye.Server
---@field attach fun(server: lye.framework.Server, options: table<string, unknown>?): lye.Host|lye.Server build a session on a connection the caller owns
---@field start fun(): lye.Host build the server on stdio and run it
---@field server lye.framework.Server
---@field analysis table<string, lye.Tree>
---@field analysisDiagnostics table<lye.Tree, lye.parser.Problem[]> the combined syntax and type problems of each analysis, beside its tree
---@field names table<string, lye.analyzer.Result>
---@field packageRoots table<string, string|boolean>? which package each path belongs to, by `find`
---@field packageNames table<string, table<string, boolean|lye.Type>>? what each package's `target/` declares
---@field packageDigests table<string, string>? the digest of each package's links, keyed by root
---@field typeLocations table<string, { location: lye.DefinitionLocation, lines: string }>? where each class or alias is written
---@field annotationsDigest string? the digest of every annotation the workspace scan read
---@field declarations lye.Declarations the workspace/package declarations and their view
---@field modules lye.Modules what each required file gives, and the digest of the open documents
---@field prelude lye.analyzer.Prelude the definitions, prepared once for every analysis
---@field declaredBy table<string, table<string, boolean|lye.Type>> what each document declares, kept after its analysis is dropped
---@field known table<string, boolean|lye.Type>? what every file in the workspace declares, resolved
---@field order string[] the documents whose analyses are held, least recently used first
---@field cache lye.AnalysisCache the analyses, parses, predecessors and annotations this session holds
---@field epoch integer how many changes this session has seen, which a held result is recorded against
---@field definitions lye.Definitions? the definitions, indexed by name, built once
---@field plugins_ table<string, lye.plugin.Spec[]>? the plugins each package asked for, loaded once
---@field lastFull integer? the epoch of the last full workspace scan
---@field views table<string, lye.View>? what lye reads of each open document, and the way back
---@field dirty table<string, boolean> documents whose analysis is stale
---@field lastHeap number? the heap size at the last collection checkpoint
---@field dirtyAt table<string, number>? when each dirty document last changed, so the newest is analysed first
---@field dirtyEpoch table<string, integer>? which change count last marked each dirty document, breaking a tie on the clock
---@field tokens_ table<string, lye.lsp.TokenCache>? the token answer for a document that has not changed since it was worked out
---@field fastTokens_ table<string, lye.lsp.TokenCache>? a lexical answer for a text whose type pass is still pending
---@field lastTexts table<string, string> the text each document held at the last change
---@field lastIndexes table<string, lye.framework.LineIndex> the line index of that text
---@field annotationFingerprints table<string, string>? what each document's annotations hash to
---@field pendingChanges table<string, lye.framework.Change[]>? the edits since the last answer
---@field pendingChangeTexts table<string, string>? the text those edits were written in
---@field lastMessageAt number? when the last message arrived, for the pause that ends a burst
---@field viewByIndex table<lye.framework.LineIndex, lye.View>? the same, found by a line index a range was written with
---@field workspace lye.lsp.WorkspaceSymbol[]? the symbols of the workspace, listed once
---@field workspaceIndex lye.Workspace the lexical index of every file, for references and rename
---@field settings table<string, table<string, string>>? the `.editorconfig` per directory
---@field checkpoint fun(self: lye.Server, force: boolean?): boolean, boolean
---@field boundMemory fun(self: lye.Server, force: boolean?): lye.type.ArenaStats?
---@field useWorkspaceCache fun(self: lye.Server)
---@field packageRoot fun(self: lye.Server, uri: string?): string?
---@field definitionIndex fun(self: lye.Server): lye.Definitions
---@field textOf fun(self: lye.Server, uri: string): string?
---@field requirePaths fun(self: lye.Server, uri: string?): string[]
---@field plugins fun(self: lye.Server, uri: string?): lye.plugin.Spec[]
---@field isDefinition fun(self: lye.Server, uri: string): boolean

--- The module a language session is built from.
---@class lye.LanguageModule
---@field new fun(server: lye.framework.Server, options: table<string, unknown>?): lye.Host|lye.Server
---@field newHost fun(server: lye.framework.Server): lye.Host
---@field newServer fun(server: lye.framework.Server): lye.Server
---@field gcDecision fun(grown: number, force: boolean?): boolean, boolean
---@field attach fun(server: lye.framework.Server, options: { thin: boolean? }?): lye.Host|lye.Server
---@field start fun(): lye.Host
---@field attachHost fun(server: lye.framework.Server): lye.Host
---@field attachServer fun(server: lye.framework.Server): lye.Server

---@type lye.LanguageModule
local Lye = {}

--- What a checkpoint should do, from how many bytes the heap grew since the last one. Kept apart
--- from `checkpoint` so the policy is testable without a server or a collector.
---@param grown number bytes the heap grew
---@param force boolean? a document closed, which makes the answer worth the pause
---@return boolean collect
---@return boolean full
function Lye.gcDecision(grown, force)
	if force or grown >= GC_FULL_BYTES then return true, true end
	if grown >= GC_STEP_BYTES then return true, false end
	return false, false
end

---@class lye.HostMethods: lye.Host
local Host = {}
Host.__index = Host

---@class lye.ServerMethods: lye.Server
local Server = {}
Server.__index = Server

--- The main thread's state.
---@param server lye.framework.Server
---@return lye.Host
function Lye.newHost(server)
	local host = setmetatable({
		server = server, thin = true, dirty = {}, epoch = 0,
		lastTexts = {}, lastIndexes = {}, lastHeap = timing.heap(),
	}, Host)
	-- The engine thread reads the workspace roots and the cache location from this state.
	require("lye-lsp.engine").configure(host)
	return host
end

--- The full language state.
---@param server lye.framework.Server
---@return lye.Server
function Lye.newServer(server)
	local Declarations = require("lye-lsp.declarations")
	local Modules = require("lye-lsp.modules")
	local AnalysisCache = require("lye-lsp.analysis_cache")
	local Workspace = require("lye-lsp.workspace")
	local preludeModule = require("lye-lsp.language.prelude")

	local lye = setmetatable({
		server = server, declaredBy = {}, dirty = {}, epoch = 0, prelude = preludeModule.PRELUDE,
		lastTexts = {}, lastIndexes = {}, tokens_ = {}, fastTokens_ = {},
		lastHeap = timing.heap(),
		-- The combined problems of each analysis are keyed weakly by its tree: a tree nothing
		-- holds does not keep its problem list alive.
		analysisDiagnostics = setmetatable({}, { __mode = "k" }),
	}, Server)
	-- The cache owns `analysis`, `names` and `order`; it publishes the same tables on `lye`,
	-- because the declaration and module facades read them and must see what it clears.
	lye.cache = AnalysisCache.new(lye)
	lye.declarations = Declarations.new(lye)
	lye.modules = Modules.new(lye)
	lye.workspaceIndex = Workspace.new(lye)
	return lye
end

--- Either state, by the option a caller passes.
---@param server lye.framework.Server
---@param options { thin: boolean? }?
---@return lye.Host|lye.Server
function Lye.new(server, options)
	if options and options.thin then return Lye.newHost(server) end
	return Lye.newServer(server)
end

-- A main thread that holds no analysis still holds its documents and the JSON a session carries,
-- so the same bounded collection applies, without an arena to walk.
---@param self lye.Host
---@param force boolean?
---@return boolean collected
---@return boolean full
function Host:checkpoint(force)
	local started = timing.now()
	local grown = (timing.heap() - (self.lastHeap or 0)) * 1024
	local collect, full = Lye.gcDecision(grown, force)
	if collect then
		if full then collectgarbage("collect") else collectgarbage("step", GC_STEP_UNITS) end
		self.lastHeap = timing.heap()
		trimFree()
	end
	-- The session's resident set is this process's, whichever thread holds what: the mark is
	-- written here so a session with the engine closed still reports one per checkpoint.
	timing.memory(started, collect)
	return collect, full
end

--- What keeps the full state's memory bounded, run between messages whether or not the editor is
--- quiet. An editor whose files are being rewritten sends a change, its pulls and the watcher's
--- events without a pause, and a bound that waited for quiet never ran: the arena grew until the
--- process was killed. Both steps are amortized, so a session that is not growing pays one
--- comparison.
---@param self lye.Server
---@param force boolean? a close: flush and walk whatever the growth
---@return lye.type.ArenaStats? reclaimed what the arena gave back, when it collected
function Server:boundMemory(force)
	local typeArena = require("lye-doc.arena")
	local arena = typeArena.global()
	-- One comparison when the arena has not grown enough to be worth a walk: the steady case.
	if not force and not arena:collectDue() then return nil end
	-- A document the cache evicted is unreachable from Lua but not from the traces that read it,
	-- and rows a trace keeps alive are rows the arena cannot reclaim, so the flush comes first.
	local heapBytes = timing.heap() * 1024
	if self.cache.traceGarbage
	and (heapBytes >= TRACE_HEAP_BYTES or (force and heapBytes >= TRACE_CLOSE_BYTES)) then
		jit.flush()
		self.lastFull = timing.now()
		self.cache.traceGarbage = false
	end
	-- Rows the last analyses left behind are unreachable now that their results were dropped. The
	-- walk runs a full collection of its own, and only once the arena has allocated half again its
	-- live set, which keeps its cost proportional to what was allocated; a close walks it at once,
	-- since the arrays are then sized for what survives rather than for the session's peak.
	local started = timing.now()
	local reclaimed = arena:collect()
	self.lastHeap = timing.heap()
	timing.detail("arena", started, "freed=%d live=%d slab=%d field=%d maps=%d",
		reclaimed.free, reclaimed.live, reclaimed.slab, reclaimed.fieldSlab, reclaimed.maps)
	trimFree()
	return reclaimed
end

--- The memory bound, then a bounded collection of the Lua heap when the editor is quiet.
---@param self lye.Server
---@param force boolean? collect fully whatever the growth
---@return boolean collected
---@return boolean full
function Server:checkpoint(force)
	local started = timing.now()
	local reclaimed = self:boundMemory(force)
	-- The editor may already be sending the next key. A heap collection started now is a pause
	-- the handler for that key waits through, and the Lua collector's own pace covers it until
	-- the next quiet moment; the bound above has already run.
	if not force and stdio.readable() then return reclaimed ~= nil, reclaimed ~= nil end
	local grown = (timing.heap() - (self.lastHeap or 0)) * 1024
	local collect, full = Lye.gcDecision(grown, force)
	if full and not force then
		local now = timing.now()
		if self.lastFull ~= nil and now - self.lastFull < GC_FULL_MILLISECONDS then
			-- Downgrade to a bounded step: the pause a full walk costs belongs between bursts.
			full = false
		end
		if full then self.lastFull = now end
	end
	if collect then
		if full then collectgarbage("collect") else collectgarbage("step", GC_STEP_UNITS) end
		self.lastHeap = timing.heap()
	end
	-- The cache a server writes is on disk, where a check would sweep it at the end of its run.
	-- A session has no end, so the quiet point is where it looks at what it has written.
	cache.maybeSweep()
	if collect and not reclaimed then trimFree() end
	collect = collect or reclaimed ~= nil
	timing.memory(started, collect)
	return collect, full
end

-- The core facade the declaration and module layers are written against.
---@param self lye.Server
function Server:useWorkspaceCache()
	local packages = require("lye-lsp.language.packages")
	return packages.useWorkspaceCache(self)
end

---@param self lye.Server
---@param uri string?
function Server:packageRoot(uri)
	local packages = require("lye-lsp.language.packages")
	return packages.packageRoot(self, uri)
end

---@param self lye.Server
function Server:definitionIndex()
	local definition = require("lye-lsp.language.definition")
	return definition.definitionIndex(self)
end

---@param self lye.Server
---@param uri string
function Server:textOf(uri)
	local views = require("lye-lsp.language.views")
	return views.textOf(self, uri)
end

---@param self lye.Server
---@param uri string?
---@return string[]
function Server:requirePaths(uri)
	local packages = require("lye-lsp.language.packages")
	return packages.requirePaths(self, uri)
end

---@param self lye.Server
---@param uri string?
function Server:plugins(uri)
	local packages = require("lye-lsp.language.packages")
	return packages.plugins(self, uri)
end

---@param self lye.Server
---@param uri string
function Server:isDefinition(uri)
	local packages = require("lye-lsp.language.packages")
	return packages.isDefinition(self, uri)
end

return Lye
