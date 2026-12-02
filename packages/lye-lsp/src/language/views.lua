--[[
	Cached analysis views and the declarations each root contributes.
]]

local timing = require("lye-lsp.timing")
local classes = require("lye-doc.class")
local framework = require("lye-framework")
local Parser = require("lye-parser")
local ast = require("lye-parser.ast")
local AST_KIND, AST_STR = ast.KIND, ast.STR
local analyzer = require("lye-analyzer")
local platform = require("lye-analyzer.platform")
local requiresModule = require("lye-lsp.requires")
local typeArena = require("lye-doc.arena")
local types = require("lye-doc.type")
local TYPE_KIND, TYPE_FLAG = types.KIND, types.FLAG
local preludeModule = require("lye-lsp.language.prelude")
local PRELUDE = preludeModule.PRELUDE
local annotationEdits = require("lye-lsp.language.annotations")
local packages = require("lye-lsp.language.packages")


local views = {}

local function declarationsOf(file)
	return classes.declare({ file }, PRELUDE)
end

--- The classes and aliases every file in the workspace declares, each resolved to the type it
--- stands for.
---@param server lye.Server
---@return table<string, boolean|lye.Type>
function views.workspaceDeclarations(server)
	packages.useWorkspaceCache(server)
	return server.declarations:workspace()
end

--- The classes and aliases the modules linked into a package's `target/` declare, resolved.
---@param server lye.Server
---@param root string the package root
---@return table<string, boolean|lye.Type>
function views.packageDeclarations(server, root)
	return server.declarations:package(root)
end

--- What a document is analysed against: the workspace, its package, and what each open document
--- declared.
---@param server lye.Server
---@param uri string? the document the names are for, which decides which package's modules count
---@return table<string, boolean|lye.Type>
function views.declaredTypes(server, uri)
	return server.declarations:view(uri)
end

--- The declarations a document is read against, with the methods other files declare added to
--- their classes. The view is layered and shared, so the classes that gain a method are copied
--- rather than written into: one document's analysis must not change what the next one sees.
---@param server lye.Server
---@param uri string
---@return table<string, boolean|lye.Type> declared
---@return table<string, table<string, lye.Type>>? methods
function views.declaredWithMethods(server, uri)
	local declared = views.declaredTypes(server, uri)
	local methods = server.workspaceIndex:methods()
	if not next(methods) then return declared, methods end
	local copies = {}
	return setmetatable({}, {
		__index = function(_, name)
			local held = declared[name]
			local known = types.asType(held)
			if not known then return held end
			if not known:is(TYPE_KIND.class) then return held end
			local className = known:name() or name
			local fields = methods[className]
			if not fields then
				local last = className:match("([^%.]+)$")
				fields = last and methods[last] or nil
			end
			if not fields then return held end
			local copy = copies[name]
			if not copy then
				copy = types.copy(known)
				if not copy then return held end
				for method, fn in pairs(fields) do
					if copy:field(method) == nil then copy:setField(method, fn) end
				end
				copy:setFlag(TYPE_FLAG.WS_METHODS, true)
				copies[name] = copy
			end
			return copy
		end,
	}), methods
end

--- How many analyses are held. One is about eight megabytes for two thousand lines, and what an
--- editor has open is unbounded, so the least recently used is dropped and analysed again on the
--- next request for it — which costs one analysis, not correctness. Measured with four such
--- documents open: two held is 43 MiB where four is 61. The count is the cache's for now; the byte
--- budget is what replaces it.
---@param uri string
---@param from integer? the byte the change starts at, in the text the held parse was for
---@param server lye.Server
---@return lye.Tree?
function views.analyze(server, uri, from)
	---@type lye.framework.Document?
	local document = server.server.documents:get(uri)
	if not document then return nil end
	local view = packages.view(server, uri)
	if not view then return nil end
	-- The first analysis of a cold session needs the whole require closure worked out, and the
	-- resolution it does on demand is one module at a time. Do the closure in the thread pool
	-- first; a warm session, a small closure or one with no pool to run it leaves this as it was.
	require("lye-lsp.modules.prewarm").first(server, uri, view.text)
	local started = timing.now()
	local incremental = os.getenv("LYE_INCREMENTAL") ~= "0"
	---@type integer?
	local fromOffset = incremental and from or nil

	-- Resume from the tree the held parse left. A lowered document is analysed as it stands:
	-- resuming at an offset of the text the editor holds would be resuming from a text this
	-- analysis never read.
	local resume
	if incremental and fromOffset and view.map:isEmpty() then
		local held = server.cache.parsed[uri]
		if held then resume = Parser.resumeAt(held.parsed, fromOffset) end
	end

	local declaredStarted = timing.now()
	local declared, methods = views.declaredWithMethods(server, uri)
	timing.detail("declared-types", declaredStarted)

	-- The counters are the analyzer's plain table: it measures its phases with `os.clock`, and
	-- nothing here is asked for unless a timing run wants to read it.
	local counters = timing.detailed() and {} or nil
	local options
	if incremental then
		options = {
			uri = uri, previous = server.cache.previous[uri], from = fromOffset,
			incremental = true, reuse = true, rebase = true, counters = counters,
			declarationsVersion = server.declarations.generation,
			modulesVersion = server.modules.version,
			methods = methods,
			target = packages.target(server, uri),
		}
	else
		-- The cold path: the previous result and the offset are not offered at all.
		options = {
			uri = uri, incremental = false, counters = counters,
			declarationsVersion = server.declarations.generation,
			modulesVersion = server.modules.version,
			methods = methods,
			target = packages.target(server, uri),
		}
	end

	---@param name string
	local function moduleAt(name) return packages.moduleType(server, name, uri) end
	---@param message string
	local function reportPlugin(message) server.server:log(message, framework.LOG.warning) end
	local analysisStarted = timing.now()
	-- What the analysis costs the session is its rows, not its source: a 53 KB document of a real
	-- project holds half a million. The cache's budget is charged by that, so a session with a
	-- large document open keeps fewer analyses instead of holding the arena at its peak.
	local arenaBefore = typeArena.global():stats().live
	local names = analyzer.analyze(view.text, PRELUDE, declared, moduleAt,
	resume, server.cache:annotationsFor(uri, view.text), nil, packages.isDefinition(server, uri),
	view.specs, reportPlugin, options)
	names.arenaRows = math.max(0, typeArena.global():stats().live - arenaBefore)
	timing.detail("analyzer-call", analysisStarted, "bytes=%d rows=%d", #view.text, names.arenaRows)
	if counters then
		timing.detail("analyzer-phases", analysisStarted,
		"parse=%.1f checks=%.1f checkCalls=%.1f typing=%.1f typing2=%.1f inferParams=%.1f contextual=%.1f scopes=%.1f setup=%.1f reuse=%.1f finalize=%.1f",
		(counters.parse or 0) * 1000, (counters.checkReport or 0) * 1000,
		(counters.checkCalls or 0) * 1000, (counters.typing or 0) * 1000,
		(counters.typing2 or 0) * 1000, (counters.inferParams or 0) * 1000,
		(counters.contextual or 0) * 1000, (counters.scopes or 0) * 1000,
		(counters.itemsBuild or 0) * 1000 + (counters.itemIndexes or 0) * 1000
		+(counters.declare or 0) * 1000 + (counters.methods or 0) * 1000,
		(counters.reuseTime or 0) * 1000, (counters.finalize or 0) * 1000)
	end
	local parsed = names.parser

	-- Type errors from annotations belong in the same list as syntax errors, but the parse tree is
	-- the parser's own: it is what the next text resumes from, and a diagnostic the analyzer
	-- appended here would be carried into that parse and appended again. So the combined list
	-- lives beside the tree, keyed by it, and the tree itself stays parser-only.
	---@type lye.parser.Problem[]
	local diagnostics = {}
	for index = 1, #parsed.diagnostics do diagnostics[index] = parsed.diagnostics[index] end
	for _, entry in ipairs(names.diagnostics) do
		diagnostics[#diagnostics + 1] = entry --[[@as lye.parser.Problem]]
	end
	-- A `require` naming a module neither the workspace, its packages, nor the definitions
	-- provide is not typed; the reader is told rather than every use becoming unknown.
	for at = 1, parsed:kindCount(AST_KIND.call) do
		local node = parsed:kindAt(AST_KIND.call, at)
		if parsed:calleeId(node) == AST_STR.require and parsed:argCount(node) >= 1 then
			local argument = parsed:argAt(node, 1)
			local name = parsed:value(argument)
			if parsed:kind(argument) == AST_KIND.string and type(name) == "string"
			and not packages.moduleFile(server, name, uri)
			-- A failure `pcall` catches is not a fault, and a branch this target cannot run is
			-- not part of the program: neither is told the module is missing.
			and not requiresModule.isGuarded(parsed, node)
			and not platform.covers(names.inactive or {}, parsed:start(node)) then
				-- A module a feature flag gated is not missing by accident: say which flag opens it.
				local message = packages.unavailableMessage(server, name, uri)
					or string.format("module `%s` is not found", name)
				diagnostics[#diagnostics + 1] = {
					message = message,
					severity = 1, code = "missing-module",
					start = parsed:start(argument), stop = parsed:stop(argument),
				} --[[@as lye.parser.Problem]]
			end
		end
	end
	-- An inactive module of the package is not part of the program for this target: its code is
	-- not shipped, so nothing about it is reported. The parse still happened, for the views.
	if packages.isInactiveFile(server, uri) then diagnostics = {} end
	server.analysisDiagnostics[parsed] = diagnostics
	if names.doc then
		server.declaredBy[uri] = declarationsOf(names.doc)
		-- The declarations of the new text are the open-document layer every view reads.
		server.declarations:declared(uri, server.declaredBy[uri])
	end
	server.cache:store(uri, names, view, server.epoch, names.arenaRows)
	-- What this text declares, kept for the next edit: an edit that does not touch an annotation
	-- leaves it standing, and recomputing it over the whole document is a cost a keystroke should
	-- not carry. The first analysis of a document pays it once.
	if view.map:isEmpty() then
		server.annotationFingerprints = server.annotationFingerprints or {}
		if server.annotationFingerprints[uri] == nil then
			server.annotationFingerprints[uri] = annotationEdits.annotationFingerprint(view.text)
		end
	end
	if server.fastTokens_ then server.fastTokens_[uri] = nil end
	server.dirty[uri] = nil

	local items, reused = 0, 0
	if counters then items, reused = counters.items or 0, counters.reused or 0 end
	timing.detail("analyze", started, "bytes=%d resumed=%s items=%s reused=%s",
	#view.text, resume and "1" or "0", tostring(items), tostring(reused))
	return parsed
end

--- Enforce the analysis budget after an answer has been published, and say what it holds when
--- `LYE_TIMING=1` asks. It is never called between an analysis and its diagnostics: an evicted
--- document is a full-parse miss on the next request, not a missing answer on this one.
---@param server lye.Server
function views.evictCache(server)
	local started = timing.now()
	local stats = server.cache:evict()
	timing.detail("cache", started, "entries=%d bytes=%d analyses=%d analysisBytes=%d parsedBytes=%d",
	stats.entries, stats.bytes, stats.analyses, stats.analysisBytes, stats.parsedBytes)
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
