--[[
	Cached analysis views and the declarations each root contributes.
]]

local timing = require("lye-lsp.trace")
local framework = require("lye-framework")
local ast = require("lye-parser.ast")
local AST_KIND, AST_STR = ast.KIND, ast.STR
local analyzer = require("lye-engine")
local platform = require("lye-doc.platform")
local guards = require("lye-lsp.check.guard")
local requiresModule = require("lye-lsp.requires")
local packages = require("lye-lsp.language.packages")
local config = require("lye-lsp.config")
local cache = require("lye-lsp.cache")
local fs = require("fs")


local views = {}

---@class lye.ExtractEnv
---@field names lye.engine.Result?
---@field text string?
---@field uri string?
---@field index lye.framework.LineIndex?
---@field encoding string?
---@field definitionIndex lye.Definitions?
---@field toRange (fun(start: integer, stop: integer): lye.lsp.Range)?
---@field toPosition (fun(offset: integer): integer, integer)?
---@field moduleFile (fun(name: string, from: string): string?)?
---@field typeTarget (fun(name: string, uri: string): lye.DefinitionLocation?)?
---@field pluginHover (fun(offset: integer): string|{ contents: string? }|nil)?

--- The combined findings of one analysis: the parser's own problems, the analyzer's findings
--- and the modules a require names but nothing provides. The list lives beside the parse tree
--- because the tree resumes into the next parse and must not carry appended findings.
---@param server lye.Server
---@param uri string
---@param parsed lye.Tree
---@param names lye.engine.Result
---@return lye.parser.Problem[]
local function combineDiagnostics(server, uri, parsed, names)
	-- Type errors from annotations belong in the same list as syntax errors, but the parse tree is
	-- the parser's own: it is what the next text resumes from, and a diagnostic the analyzer
	-- appended here would be carried into that parse and appended again. So the combined list
	-- lives beside the tree, keyed by it, and the tree itself stays parser-only.
	---@type lye.parser.Problem[]
	local diagnostics = {}
	for index = 1, #parsed.diagnostics do diagnostics[index] = parsed.diagnostics[index] end
	for _, entry in ipairs(names.diagnostics) do
		diagnostics[#diagnostics + 1] = entry
	end
	-- A `require` naming a module neither the workspace, its packages, nor the definitions
	-- provide is not typed; the reader is told rather than every use becoming unknown.
	local inactive = platform.inactiveForTree(parsed, packages.target(server, uri))
	local file = names.file
	local resolveGuard = file ~= nil and file.ws ~= nil and file.sigFile ~= nil
		and guards.resolver(file.ws.sig, file.sigFile, file.skeleton) or nil
	for at = 1, parsed:kindCount(AST_KIND.call) do
		local node = parsed:kindAt(AST_KIND.call, at)
		if parsed:calleeId(node) == AST_STR.require and parsed:argCount(node) >= 1 then
			local argument = parsed:argAt(node, 1)
			local name = parsed:value(argument)
			local atOffset = parsed:start(node)
			-- A platform guard that names a feature's own platform counts it for this require:
			-- the arm runs on that platform even when the configured target is another one.
			local guard = platform.guardAt(parsed, atOffset, resolveGuard)
			if parsed:kind(argument) == AST_KIND.string and type(name) == "string"
			and not packages.moduleFile(server, name, uri, guard)
			-- A failure `pcall` catches is not a fault, and a branch this target cannot run is
			-- not part of the program: neither is told the module is missing.
			and not requiresModule.isGuarded(parsed, node)
			and not platform.covers(inactive, atOffset) then
				-- A module a feature flag gated is not missing by accident: say which flag opens it.
				local message = packages.unavailableMessage(server, name, uri, guard)
					or string.format("cannot find module `%s`", name)
				---@type lye.parser.Problem
				local problem = {
					message = message,
					severity = 1, code = "unresolved-module",
					start = atOffset, stop = atOffset,
				}
				diagnostics[#diagnostics + 1] = problem
			end
		end
	end
	-- An inactive module of the package is not part of the program for this target: its code is
	-- not shipped, so nothing about it is reported. The parse still happened, for the views.
	if packages.isInactiveFile(server, uri) then diagnostics = {} end
	return diagnostics
end

--- The combined findings of one analysis, computed on first ask. A deferred open leaves this
--- for the pass that publishes it.
---@param server lye.Server
---@param uri string
---@param parsed lye.Tree
---@param names lye.engine.Result
---@return lye.parser.Problem[]
function views.combinedDiagnostics(server, uri, parsed, names)
	local held = server.analysisDiagnostics[parsed]
	if held ~= nil then return held end
	held = combineDiagnostics(server, uri, parsed, names)
	server.analysisDiagnostics[parsed] = held
	return held
end

--- Rebuild a document's diagnostics from the engine result without extracting declarations.
--- Background progress publishes from here: declaration extraction is a full doc parse and must
--- stay off the path a request waits behind.
---@param server lye.Server
---@param uri string
---@return lye.Tree?
function views.refreshDiagnostics(server, uri)
	local names = server.names and server.names[uri]
	local parsed = names and names.parser
	if names == nil or parsed == nil then return nil end
	server.analysisDiagnostics[parsed] = combineDiagnostics(server, uri, parsed, names)
	return parsed
end

--- How many analyses are held. One is about eight megabytes for two thousand lines, and what an
--- editor has open is unbounded, so the least recently used is dropped and analysed again on the
--- next request for it — which costs one analysis, not correctness. Measured with four such
--- documents open: two held is 43 MiB where four is 61. The count is the cache's for now; the byte
--- budget is what replaces it.
---@param server lye.Server
---@param uri string
---@param from integer? the byte the change starts at, in the text the held parse was for
---@param deferChecks boolean? leave bodies for the step cursor
---@param light boolean? a request that reads one body only
---@return lye.Tree?
function views.analyze(server, uri, from, deferChecks, light)
	---@type lye.framework.Document?
	local document = server.server.documents:get(uri)
	if not document then return nil end
	local view = packages.view(server, uri)
	if not view then return nil end
	-- The first analysis of a cold session needs the whole require closure worked out, and the
	-- resolution it does on demand is one module at a time. Do the closure in the thread pool
	-- first; a warm session, a small closure or one with no pool to run it leaves this as it was.
	local started = timing.now()
	local incremental = os.getenv("LYE_INCREMENTAL") ~= "0"
	---@type integer?
	local fromOffset = incremental and from or nil

	-- Resume from the tree the held parse left. A lowered document is analysed as it stands:
	-- resuming at an offset of the text the editor holds would be resuming from a text this
	-- analysis never read.
	local engineEdit
	if incremental and view.map:isEmpty() then
		local span = server.cache.spans[uri]
		local held = server.cache.parsed[uri]
		if span ~= nil and held ~= nil then
			local stop = #view.text - span.suffix
			local removed = #held.source - span.prefix - span.suffix
			if stop >= span.from - 1 and removed >= 0 then
				engineEdit = {
					start = span.from, delete = removed,
					text = view.text:sub(span.from, stop),
				}
			end
		end
	end

	-- The counters are the analyzer's plain table: it measures its phases with `os.clock`, and
	-- nothing here is asked for unless a timing run wants to read it.
	local counters = timing.detailed() and {} or nil
	local options
	if incremental then
		options = {
			uri = uri, previous = server.cache.previous[uri], from = fromOffset,
			engineEdit = engineEdit, deferChecks = deferChecks == true,
			incremental = true, reuse = true, rebase = true, counters = counters,
			root = server.server:rootFor(uri) or server.server.rootPath,
			target = packages.target(server, uri),
		}
	else
		-- The cold path: the previous result and the offset are not offered at all.
		options = {
			uri = uri, incremental = false, counters = counters, deferChecks = deferChecks == true,
			root = server.server:rootFor(uri) or server.server.rootPath,
			target = packages.target(server, uri),
		}
	end

	-- The signature cache lives under the session's cache directory. Only dependencies are
	-- written to it (the idle pass does that); an opened document is always read from its text.
	if cache.enabled() then
		options.cacheDir = cache.root() .. "/signatures"
	end

	local settings = config.forPath(packages.packageRoot(server, uri), server.server:rootFor(uri))
	local policy = config.policy(settings)
	if policy ~= nil then
		options.strict = policy.strict == true
		local severities = {}
		for code, severity in pairs(policy.severity or {}) do
			if severity ~= nil then severities[code] = severity end
		end
		for code in pairs(policy.disable or {}) do severities[code] = 0 end
		options.severities = severities
	end

	-- The plugin toggle for the FFI dialect; module resolution belongs to the engine resolver.
	local ffiOn = true
	for _, entry in ipairs(packages.pluginConfig(server, uri)) do
		if entry == "!ffi" then ffiOn = false end
	end
	options.engineFFI = ffiOn

	local analysisStarted = timing.now()
	-- What the analysis costs the session is its rows, not its source: a 53 KB document of a real
	-- project holds half a million. The cache's budget is charged by that, so a session with a
	-- large document open keeps fewer analyses instead of holding the arena at its peak.
	options.isDefinition = packages.isDefinition(server, uri)
	local names = analyzer.analyzeDocument(view.text, options)
	local parsed = names.parser

	-- A deferred layout owes no diagnostics yet: the idle pass that completes its checks is the
	-- first reader, and resolving every `require` here would make the first answer pay a module
	-- scan nothing has asked to see.
	local diagnostics
	if deferChecks ~= true then
		diagnostics = combineDiagnostics(server, uri, parsed, names)
		server.analysisDiagnostics[parsed] = diagnostics
	else
		-- The same tree is handed back when the text did not change (a dependency changed, a
		-- same-text reopen), so a list keyed by it may describe an older answer. Clear it here;
		-- the pass that publishes this layout computes the current one.
		server.analysisDiagnostics[parsed] = nil
	end
	server.cache:store(uri, names, view, server.epoch)
	-- The engine's check set may still be pending: the next idle tick completes it and
	-- publishes, and the deferred pass itself must not publish stale findings.
	server.deferredChecks = server.deferredChecks or {}
	server.deferredChecks[uri] = names.file ~= nil and names.file.checkPending == true
	if deferChecks then
		server.deferredEpoch = server.deferredEpoch or {}
		server.deferredEpoch[uri] = server.epoch
	end
	if server.fastTokens_ then server.fastTokens_[uri] = nil end
	server.dirty[uri] = nil

	local items, reused = 0, 0
	if counters then items, reused = counters.items or 0, counters.reused or 0 end
	timing.detail("analyze", started, "bytes=%d resumed=%s items=%s reused=%s",
	#view.text, engineEdit ~= nil and "1" or "0", tostring(items),
	tostring(reused))
	return parsed
end

--- Analyse a document for a request that reads one body: the text is laid out, and the body's
--- own query checks it, so the request never waits for the rest of the file or workspace.
---@param server lye.Server
---@param uri string
---@return lye.Tree?
function views.ensureForFeature(server, uri)
	return views.analyze(server, uri, nil, true)
end

--- Enforce the analysis budget after an answer has been published, and say what it holds when
--- `LYE_TRACE=timing` asks. It is never called between an analysis and its diagnostics: an evicted
--- document is a full-parse miss on the next request, not a missing answer on this one.
---@param server lye.Server
---@return nil
function views.evictCache(server)
	local started = timing.now()
	local stats = server.cache:evict()
	timing.detail("cache", started, "entries=%d bytes=%d analyses=%d analysisBytes=%d parsedBytes=%d",
	stats.entries, stats.bytes, stats.analyses, stats.analysisBytes, stats.parsedBytes)
end

--- The live analysis for a feature request, creating it on demand. `analysed` also requires
--- the checked-variables answer, which a just-parsed document does not have yet.
---@param server lye.Server
---@param uri string
---@param analysed boolean?
---@return lye.engine.Result?
function views.featureNames(server, uri, analysed)
	local held = server.names
	local names = held and held[uri]
	if names ~= nil and (not analysed or names.variables) then return names end
	views.ensureForFeature(server, uri)
	held = server.names
	return held and held[uri]
end

---@param server lye.Server
---@param uri string
---@return string?
---@return lye.framework.LineIndex?
function views.textOf(server, uri)
	local view = packages.view(server, uri)
	if not view then return nil end
	return view.text, view.index
end

---@param server lye.Server
---@param text string the text the offsets were read from
---@param index lye.framework.LineIndex
---@param start integer
---@param stop integer
---@return lye.lsp.Range

return views
