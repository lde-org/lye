--[[
	What one module's text came to, and what a `require` of it answers.

	An analysis is worked out once per text in this process: a file's own check and a module-only
	unit both end at it. A module already read is answered from memory, then from what an earlier
	run kept, and only then analysed. A require cycle gets a mutable placeholder that is promoted
	when the outer analysis finishes, so the caller's value settles instead of staying unknown.

	A placeholder settles too late for a value that was already stored into an export: `m.inner =
	require("m")` and `return m` keeps the unknown the placeholder stood for, because the analysis
	that wrote the field has finished by the time the placeholder is promoted. So an analysis that
	met a cycle is marked, and the run reads its unit's members again once the modules they cycle
	with are settled: what the placeholder stood for is then in hand, and the export is the answer
	a one-file check gives.
]]

local analyzer = require("lye-analyzer")
local types = require("lye-doc.type")
local TYPE_KIND = types.KIND
local shared = require("lye-lsp.check.shared")
local plugins = require("lye-lsp.check.plugins")
local interface = require("lye-lsp.check.interface")
local farm = require("lye-lsp.check.farm")
local timing = require("lye-lsp.timing")

local analyze = {}

-- What module analyses cost this process, for a run that explains itself: the time they took, how
-- many there were, and the ones that took long enough to explain a slow unit. A worker that reads
-- a module on demand because a unit reached it before its own unit ran is how two states come to
-- work the same text out twice, so the paths here are what that diagnosis is about.
---@class lye.check.AnalyzeCosts
---@field count integer
---@field ms number
---@field slow { path: string, ms: number, bytes: number, batch: boolean }[]

---@type lye.check.AnalyzeCosts
local costs = { count = 0, ms = 0, slow = {} }

--- Take what the counters moved since the last ask, and start them at zero.
---@return lye.check.AnalyzeCosts
function analyze.takeCosts()
	local held = costs
	costs = { count = 0, ms = 0, slow = {} }
	return held
end

-- The analyses running in this process, innermost last. A cycle is met while one of them is still
-- being worked out: the placeholder it takes can be baked into that analysis' exported type, so
-- every analysis on the stack is an analysis to read again once the cycle has settled.
---@type string[]
local analysisStack = {}

--- What each analysis on the stack has read, its own table. A unit reads a cycle's members again
--- when one of them settles to a different answer, and this says which members that answer
--- reached: a member nothing read is not read again.
---@type table<string, boolean>[]
local readsStack = {}

---@param key string
local function noteRead(key)
	local reads = readsStack[#readsStack]
	if reads then reads[key] = true end
end

--- Say that the analysis now running met a cycle, and so may have stored a placeholder's unknown
--- in what it exports. Every analysis it is nested in carries the same risk: the value it returns
--- may hold it.
local function noteCycle()
	for _, key in ipairs(analysisStack) do shared.analysisConsumers[key] = true end
end

---@param key string
function analyze.enter(key)
	analysisStack[#analysisStack + 1] = key
	readsStack[#readsStack + 1] = {}
end

function analyze.leave()
	local key = analysisStack[#analysisStack]
	local reads = readsStack[#readsStack]
	readsStack[#readsStack] = nil
	analysisStack[#analysisStack] = nil
	if key ~= nil and reads ~= nil then shared.readsByText[key] = reads end
end

--- Forget the analyses this process was in the middle of. A run that follows one which failed part
--- way must not be told a module is still being read.
function analyze.reset()
	analysisStack = {}
	readsStack = {}
end

--- Work a text out again, so a call after a cycle's members have settled sees the answer they now
--- give rather than the one they gave while they were still being read.
---@param key string
function analyze.forget(key)
	shared.readsByText[key] = nil
	shared.analysesByText[key] = nil
	shared.moduleOnlyByText[key] = nil
	shared.interfacesByText[key] = nil
	shared.cyclePlaceholders[key] = nil
	shared.publishedInterfaces[key] = nil
end

---@param key string
---@return lye.Type? placeholder
local function cyclePlaceholder(key)
	local placeholder = shared.cyclePlaceholders[key]
	if not placeholder then
		placeholder = types.mutable()
		shared.cyclePlaceholders[key] = placeholder
	end
	return placeholder
end

--- Promote the placeholder a cycle handed to an inner analysis and forget that the module is
--- being read.
---@param key string
---@param names lye.analyzer.Result
local function settleCycle(key, names)
	local cycle = shared.cyclePlaceholders[key]
	if cycle and names.module ~= nil then
		---@cast cycle lye.Type
		types.promote(cycle, names.module)
	end
end

--- The interface an analysis may read, as a value of its own. A file that writes a field on a
--- module table (`analyzer.analyze = ...` in a test) is describing its own view of the module;
--- the analysis records that write on the type it was handed, and handing every file the same
--- table made one file's test double the answer every later file read. The top-level object and
--- its fields are copied; a class reached through a field is shared, as a class is a declaration
--- rather than a table a file builds.
---@param held lye.Type?
local function interfaceValue(held)
	local known = types.asType(held)
	if not known then return held end
	if known:is(TYPE_KIND.object) and not types.isMutable(known) then return types.copy(known) end
	return known
end

--- What one module's text came to, worked out once in this process: the analysis both a file's
--- own check and a module-only unit end at. `own` is what the text is read against, which is the
--- scope of the package the requiring side belongs to.
---@param path string the module's file
---@param written string the text lye reads
---@param key string the analysis key
---@param own table<string, boolean|lye.Type>?
---@param modules table<string, { type: lye.Type? }>
---@param analysing table<string, boolean>
---@param scopes table<string, table<string, boolean|lye.Type>>?
---@param batch table<string, string>?
---@param store lye.check.Store?
---@param isBuiltin boolean?
---@param options table<string, unknown>? the analysis options a caller adds to
---@return lye.analyzer.Result
---@return boolean didAnalyze
local function analyzeModuleAt(path, written, key, own, modules, analysing, scopes, batch, store, isBuiltin, options)
	local names = shared.analysesByText[key]
	if names ~= nil then return names, false end
	shared.stats.analyses += 1
	shared.recordComputed(key, path)
	---@param inner string
	local function innerModule(inner)
		return analyze.moduleOf(path, inner, modules, analysing, own, scopes, batch, store)
	end
	---@param message string
	local function reportPlugin(message) io.stderr:write("check: " .. message .. "\n") end
	local batchPath = batch and batch[key]
	local started = timing.detailed() and timing.now() or 0
	options = options or {}
	options.target = plugins.targetOf(path)
	analyze.enter(key)
	names = analyzer.analyze(written, shared.prelude(), own, innerModule, nil,
	shared.docsByText[key] --[[@as lye.doc.File? ]], batchPath == nil,
	isBuiltin == true or shared.isDefinitionPath(path),
	isBuiltin and {} or plugins.pluginsFor(path), reportPlugin,
	interface.publicationOptions(key, path, written, store, options))
	analyze.leave()
	if started ~= 0 then
		local took = timing.now() - started
		costs.count += 1
		costs.ms += took
		if took >= 100 then
			costs.slow[#costs.slow + 1] = {
				path = path, ms = took, bytes = #written, batch = batchPath ~= nil,
			}
		end
	end
	shared.analysesByText[key] = names
	shared.moduleOnlyByText[key] = batchPath == nil
	return names, true
end

--- The type `require("name")` has in `path`: lde links every module a package can reach under its
--- `target/`, so one rule answers a dependency and a sibling alike. `ffi` and the rest of the
--- engine's modules are named in the definitions rather than in a file, and come from there.
---@param path string the file the require is written in
---@param name string
---@param modules table<string, { type: lye.Type? }> what each module came to, by the text it was read from
---@param analysing table<string, boolean> the modules being read, so a cycle ends
---@param elsewhere table<string, boolean|lye.Type>? what the batch declares
---@param scopes table<string, table<string, boolean|lye.Type>>? the scope of each package
---@param batch table<string, string>? the files being checked, by their text
---@param store lye.check.Store? what the run keeps between runs, whose farm list is reused here
function analyze.moduleOf(path, name, modules, analysing, elsewhere, scopes, batch, store)
	local owner = shared.packageOf(path)
	-- A file outside an lde package (a bootstrap script at a repository root, say) still
	-- reaches the engine's builtin modules: `require("ffi")` and `require("jit")` are in the
	-- definitions, not in a package's `target/`. It also reaches the files its project's
	-- `lye.json` search paths name: a project without an `lde.json` is read from where its
	-- search paths are written, not only from the run's own directory.
	local root = assert(owner or shared.moduleRoot(path), "a checked module has a root")
	local found = plugins.modulePath(root, name)
	local builtin = not found and plugins.builtinModule(name) or nil
	if not found and not builtin then
		return nil
	end
	if not found then found = "<builtin>/" .. name end

	---@cast found string
	local source = builtin or shared.readSource(found)
	if type(source) ~= "string" then
		return nil
	end
	local written = plugins.lowered(found, source)
	local key = plugins.analysisKey(found, written)

	-- What the module came to is kept, including when it came to nothing: a package that requires
	-- another is read once for the whole run rather than once per file that names it — and the
	-- same file reached through another package's link is the same module and is not read again.
	local cached = modules[key] or shared.interfacesByText[key]
	if cached then
		shared.stats.interfaces.hits += 1
		noteRead(key)
		return interfaceValue(cached.type)
	end
	-- A module that requires its way back here is still being read: give the caller a placeholder
	-- that is promoted when the outer analysis finishes, rather than dropping the interface.
	if analysing[key] then
		noteCycle()
		noteRead(key)
		return cyclePlaceholder(key)
	end

	-- What an earlier run kept, when nothing the module was read against has changed: the same
	-- answer two package slices, or two runs, would otherwise pay to work out twice. A builtin
	-- has no package of its own — the definitions are not a file this run reads a `require`
	-- against — but its answer is still the run's to share, or every file outside a package that
	-- requires it works the same module out again.
	local ownerOfModule = shared.packageOf(found --[[@as string ]]) or owner
	local shares = ownerOfModule ~= nil or builtin ~= nil
	if store and shares then
		local kept = interface.load(key, store, shared.textKey(written))
		if kept then
			shared.stats.interfaces.loaded += 1
			modules[key] = kept
			shared.interfacesByText[key] = kept
			noteRead(key)
			return interfaceValue(kept.type)
		end
	end

	-- The module's own `require`s resolve within its package, so it is read with a resolver of its
	-- own — and the analysis is the one the editor would do, definitions and all.
	analysing[key] = true
	-- Read against what the batch declares as well: a signature written with a class or an alias
	-- another file declares is otherwise an unresolved name, and every caller is then refused
	-- against a type that has no meaning outside the file it was written in.
	-- A module that is one of the files being checked is read the way its own check reads it — its
	-- package's scope, diagnostics and all — so that answer serves both and no file is read twice
	-- in two contexts. Anything else is read for its type alone: its diagnostics are not this
	-- run's to report, so the passes that only build them are left out.
	local batchPath = batch and batch[key]
	local own = batchPath
	and farm.scopeFor(shared.packageOf(batchPath) or path, scopes or {}, elsewhere, store)
	or elsewhere
	local names, didAnalyze = analyzeModuleAt(found, written, key, own, modules, analysing, scopes,
	batch, store, builtin ~= nil)
	settleCycle(key, names)
	analysing[key] = nil
	if didAnalyze then shared.stats.interfaces.misses += 1 end
	local held = { type = names.module }
	modules[key] = held
	shared.interfacesByText[key] = held
	if store and shares and not shared.publishedInterfaces[key] then
		local keptStore = store --[[@as lye.check.Store ]]
		if interface.save(key, keptStore, shared.textKey(written), names.module) then
			shared.stats.interfaces.stored += 1
		end
	end
	noteRead(key)
	return interfaceValue(names.module)
end

--- What a process keeps while it works through units: the module answers it has read and the
--- scopes it has merged. One state per process, handed to every unit it runs, so a module read
--- for one unit is not read again for the next.
---@class lye.check.State
---@field modules table<string, { type: lye.Type? }>
---@field scopes table<string, table<string, boolean|lye.Type>>
---@field analysing table<string, boolean>
function analyze.newState()
	return { modules = {}, scopes = {}, analysing = {} }
end

--- The text a node is analysed from. The pre-pass hands a worker its digest rather than the text
--- itself; when the analysis has to run, the file is read and lowered here, the same way any
--- module the schedule did not walk is read.
--- A builtin has no file to read: its text is the definition this run ships, found by the
--- `<builtin>/name` path the schedule gave it. A worker is sent the node without its text, so
--- without this it analysed the empty string and published an answer saying the module was
--- nothing, which a dependent in another worker could read instead of the module's own.
---@param node lye.schedule.Node
---@return string written
local function writtenOf(node)
	if node.written then return node.written end
	if node.source then return node.source end
	if node.path then
		local source = shared.readSource(node.path)
		if type(source) == "string" then return plugins.lowered(node.path, source) end
		local builtinName = node.path:match("^<builtin>/(.+)$")
		local builtin = builtinName and plugins.builtinModule(builtinName) or nil
		if builtin then return plugins.lowered(node.path, builtin) end
	end
	return ""
end

--- The digest of the text a node is analysed from: what the pre-pass computed for the batch it
--- sent, or this state's own for a node it was not sent.
---@param node lye.schedule.Node
---@return string digest
local function digestOf(node)
	return node.text or shared.textKey(node.written or node.source or "")
end

--- Drop the oldest interfaces a state holds until it keeps at most `limit`. A worker runs a share
--- of the batch and keeps every interface it ever read; the ones an earlier unit needed are not
--- needed again unless a later unit requires that module, and then the run's cache answers in one
--- read. Evicting before the unit's collection is what lets that state's arena reclaim the rows.
---@param state lye.check.State
---@param limit integer
---@return integer evicted
function analyze.evict(state, limit)
	local count = 0
	for _ in pairs(state.modules) do count += 1 end
	if count <= limit then return 0 end
	local evicted = 0
	for key in pairs(state.modules) do
		state.modules[key] = nil
		shared.interfacesByText[key] = nil
		evicted += 1
		if count - evicted <= limit then break end
	end
	return evicted
end

--- Work out one module unit's interface, from this process's memory, the run's cache, or an
--- analysis. A dependency is analysed before the units that need it, so this usually finds the
--- answer already written; the analysis is here for a batch checked without a cache and for a
--- `require` the static walk could not see.
---@param node lye.schedule.Node
---@param state lye.check.State
---@param elsewhere table<string, boolean|lye.Type>?
---@param store lye.check.Store?
---@param batch table<string, string>?
---@param isForced boolean? read the node again even when the run's cache has an answer: what it
--- exports may hold a placeholder a cycle settled after it was written
function analyze.ensureInterface(node, state, elsewhere, store, batch, isForced)
	local key = node.id
	local cached = state.modules[key] or shared.interfacesByText[key]
	if cached then
		shared.stats.interfaces.hits += 1
		return cached.type
	end
	if state.analysing[key] then
		noteCycle()
		return cyclePlaceholder(key)
	end

	local owner = node.owner
	-- A builtin's answer is the run's to share even when the file that requires it belongs to no
	-- package, just as it is when `moduleOf` reads the same text on demand.
	local shares = owner ~= nil or node.isBuiltin == true
	if store and shares and not isForced then
		local kept = interface.load(key, store, digestOf(node))
		if kept then
			shared.stats.interfaces.loaded += 1
			state.modules[key] = kept
			shared.interfacesByText[key] = kept
			return kept.type
		end
	end

	state.analysing[key] = true
	local own = node.scopeRoot
	and farm.scopeFor(node.scopeRoot, state.scopes, elsewhere, store)
	or elsewhere
	-- A file of the batch is read the way its own check reads it, so the answer an earlier unit
	-- asks for and the finding the file's own check reports come from one analysis: both name the
	-- document the same way.
	local options = batch and batch[key] and { uri = node.path or key, root = node.owner } or nil
	local names, didAnalyze = analyzeModuleAt(node.path or key, writtenOf(node), key,
	own or {}, state.modules, state.analysing, state.scopes, batch, store, node.isBuiltin == true, options)
	settleCycle(key, names)
	state.analysing[key] = nil
	if didAnalyze then shared.stats.interfaces.misses += 1 end
	local held = { type = names.module }
	state.modules[key] = held
	shared.interfacesByText[key] = held
	-- A unit whose members are settled together publishes nothing before it finishes, so the
	-- passes that read its members again would each write the same interface: the write that
	-- matters is the one after the last pass (`saveInterface`).
	if store and shares and not shared.publishedInterfaces[key] and not shared.holdsInterfaces then
		if interface.save(key, store, digestOf(node), names.module) then
			shared.stats.interfaces.stored += 1
		end
	end
	return names.module
end

--- Keep a member's interface for the workers that read it, once its unit has settled every member.
--- A unit of one already wrote it as it was read; a unit of many reads its members again pass by
--- pass and has nothing to publish until the last one. The last answer replaces any earlier write
--- of the same key: another state may have worked the text out on demand, and that shape is not
--- the one the unit settled on.
---@param node lye.schedule.Node
---@param state lye.check.State
---@param store lye.check.Store?
function analyze.saveInterface(node, state, store)
	local held = state.modules[node.id]
	if not held then return end
	if node.owner == nil and node.isBuiltin ~= true then return end
	if store then
		if interface.save(node.id, store, digestOf(node), held.type) then
			shared.stats.interfaces.stored += 1
		end
	end
end

return analyze
