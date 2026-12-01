--[[
	The interface a module's analysis leaves for the runs after it: the key it is kept under, the
	names it is written with, and the one write a typing phase makes before its checks run.

	An interface is a type graph, and most of a graph is other documents' classes. Those classes
	are the handles the batch's `classes.declare` built, so this module names them — `lye.Tree` is
	one entry rather than its whole reachable graph — and reads them back through the same names.
	The definitions' own types are named the same way, by identity, because a signature is looked
	up by the type it was built for.
]]

local cache = require("lye-lsp.cache")
local types = require("lye-doc.type")
local shared = require("lye-lsp.check.shared")
local timing = require("lye-lsp.timing")

local interface = {}

-- What reading and writing interfaces cost this process, for a run asked to explain itself. A
-- worker publishes an interface by writing an entry some other worker reads back, so this is the
-- price of crossing a process boundary; a one-process run pays it only for what an earlier run
-- kept.
interface.costs = { loads = 0, saves = 0, loadMs = 0, saveMs = 0,
	hits = 0, absent = 0, wrongKey = 0, wrongText = 0, corrupt = 0 }

--- Take what the counters moved since the last ask, and start them at zero.
---@return { loads: integer, saves: integer, loadMs: number, saveMs: number,
---	hits: integer, absent: integer, wrongKey: integer, wrongText: integer, corrupt: integer }
function interface.takeCosts()
	local held = interface.costs
	interface.costs = { loads = 0, saves = 0, loadMs = 0, saveMs = 0,
		hits = 0, absent = 0, wrongKey = 0, wrongText = 0, corrupt = 0 }
	return held
end

--- The names a written interface may use for the batch's own declarations. A class another file
--- declares is the handle every file of the batch resolves that name to, so an interface can name
--- it instead of embedding its fields: `lye.Tree` is one entry rather than its whole reachable
--- graph, and every interface that mentions it shrinks the same way. Aliases are named too, for
--- the same reason. Built once the run has declared its names; nil until then.
---@type { names: table<unknown, string>, tables: table<string, unknown> }?
local batchTypes

--- What an interface may write by name and read back: the definitions' own types, by identity, and
--- the batch's declared classes and aliases. Merged once per run.
---@type { names: table<unknown, string>, tables: table<string, unknown> }?
local knownTypesCache

--- Name the batch's declarations for this run. Called after every `classes.declare` the run makes,
--- so the handles an interface holds are the ones these names resolve to in every process.
---@param declared table<string, boolean|lye.Type>
function interface.useBatch(declared)
	-- A name is chosen the same way in every process: `pairs` has no order, and a handle reached
	-- under several spellings must be written by the same one wherever it is written, or a reader
	-- resolves it to a different table. The smallest spelling is the one taken.
	local chosen = {} ---@type table<unknown, string>
	for name, held in pairs(declared) do
		if types.isType(held) then
			local previous = chosen[held]
			-- A package-qualified spelling is the one another package's declaration cannot take:
			-- `pkg|Class` names the class that package's scope reads, where a bare `Class` is the
			-- batch's merged fallback and may name a different handle in another run.
			local qualified = name:find("|", 1, true) ~= nil
			if previous == nil then
				chosen[held] = name
			else
				local previousQualified = previous:find("|", 1, true) ~= nil
				if (qualified and not previousQualified) or (qualified == previousQualified and name < previous) then
					chosen[held] = name
				end
			end
		end
	end
	local names, tables = {}, {}
	for held, name in pairs(chosen) do
		local written = "batch:" .. name
		names[held] = written
		tables[written] = held
	end
	batchTypes = { names = names, tables = tables }
	knownTypesCache = nil
end

--- Forget the names an earlier run in this process declared. A run that reads no interface never
--- sets them, and one that follows it must not resolve names against the batch before it.
function interface.reset()
	batchTypes = nil
	knownTypesCache = nil
end

--- What an interface may write by name and read back.
local function knownTypes()
	if knownTypesCache then return knownTypesCache end
	local held = shared.namedPreludeTypes()
	if not batchTypes then return held end
	local names, tables = {}, {}
	for value, name in pairs(held.names) do names[value] = name end
	for name, value in pairs(held.tables) do tables[name] = value end
	for value, name in pairs(batchTypes.names) do
		-- The definitions' own name wins when both name one handle: a field's type is looked up
		-- by the name the definitions gave it.
		if names[value] == nil then names[value] = name end
	end
	for name, value in pairs(batchTypes.tables) do tables[name] = value end
	knownTypesCache = { names = names, tables = tables }
	return knownTypesCache
end

--- The key an interface is kept under: the module's analysis key — its text and the plugins that
--- read it — the code that read it, and what it was read against. What it was read against is the
--- batch's annotations and everything linked into the packages of the batch: a module's
--- `require`s resolve through a package's `target/`, so a change to any linked file can change the
--- answer. The key does not name the requiring file or the package whose `target/` happened to
--- hold the module: two callers read the same module and must find the same answer.
---@param key string the module's analysis key
---@param store lye.check.Store
local function interfaceKey(key, store)
	return cache.key("interface", key, cache.codeVersion(), store.annotations, store:farmsDigest())
end

--- The interface a previous run kept for a module, when its text, its plugins and everything it
--- was read against are unchanged. A `false` module is kept too, as the answer a module that
--- returns nothing came to. Anything else — an entry from another version, a corrupt one, one a
--- concurrent run is writing — is a miss.
---@param key string
---@param store lye.check.Store
---@param digest string the digest of the lowered text the interface is about
---@return { type: lye.Type? }?
function interface.load(key, store, digest)
	---@type number?
	local started = timing.detailed() and timing.now() or nil
	local entry, present = cache.load(interfaceKey(key, store), knownTypes())
	if started then
		local costs = interface.costs
		costs.loads += 1
		costs.loadMs += timing.now() - started
		if not present then
			costs.absent += 1
		elseif entry == nil then
			costs.corrupt += 1
		elseif entry.key ~= cache.codeVersion() then
			costs.wrongKey += 1
		elseif entry.text ~= digest then
			costs.wrongText += 1
		else
			costs.hits += 1
		end
	end
	if not entry or entry.key ~= cache.codeVersion() or entry.text ~= digest then
		return nil
	end
	local module = entry.module
	if module == false then return { type = nil } end
	if not types.isType(module) then return nil end
	return { type = module }
end

--- Keep a module's interface for the runs after this one. A write that cannot happen is a miss
--- then, not an error: the answer is already in hand.
---@param key string
---@param store lye.check.Store
---@param digest string the digest of the lowered text the interface is about
---@param module lye.Type?
function interface.save(key, store, digest, module)
	-- Nothing was asked for this interface and nothing will be: a cold run's own directory goes
	-- with the run, and this process is the only reader its units have.
	if store.isCold and store.isShared == false then return false end
	---@type number?
	local started = timing.detailed() and timing.now() or nil
	local saved = cache.save(interfaceKey(key, store), {
		text = digest, key = cache.codeVersion(), module = module or false,
	}, knownTypes())
	if started then
		local costs = interface.costs
		costs.saves += 1
		costs.saveMs += timing.now() - started
	end
	return saved
end

--- Publish what an analysis said `require` of its text comes to, as soon as every type is settled
--- and before its checks run: a dependent in another process takes this answer and starts, while
--- the checks that follow still run here.
---
--- Only an answer the analyzer says is settled is published. A module type can still hold a
--- placeholder the checks promote in place, and a copy written here would never see that
--- promotion: a dependent would read a type the producer no longer has. `isModuleSettled` is the
--- analyzer's promise that nothing mutable is reachable from the answer; without it the unit
--- publishes when it finishes, as it always did.
---@param key string the analysis key
---@param path string the file it is about
---@param written string the text lye reads
---@param store lye.check.Store? what this run keeps, when it keeps anything
---@param result lye.analyzer.Result
function interface.publish(key, path, written, store, result)
	local isSettled = (result --[[@as { isModuleSettled: boolean? } ]]).isModuleSettled
	if isSettled ~= true then return end
	local owner = shared.packageOf(path)
	if store and owner and not shared.publishedInterfaces[key] then
		shared.publishedInterfaces[key] = true
		if interface.save(key, store, shared.textKey(written), result.module) then
			shared.stats.interfaces.stored += 1
		end
	end
	if shared.notePublished then shared.notePublished(key) end
end

--- The options an analysis is given: its own, and the promise to publish its interface when the
--- typing phase ends. Outside a unit — a one-file check, say — there is no one waiting on it, so
--- the options are handed back as they were.
---@param key string
---@param path string
---@param written string
---@param store lye.check.Store?
---@param options table<string, unknown>?
function interface.publicationOptions(key, path, written, store, options)
	if not shared.notePublished then return options end
	options = options or {}
	---@param result lye.analyzer.Result
	local function onTyped(result) interface.publish(key, path, written, store, result) end
	options.onTyped = onTyped
	return options
end

return interface
