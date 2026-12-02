--[[
	The run phase: work through the planned units and report what the batch came to.

	A worker thread runs this with only the units its slice owns; this process runs every unit when
	there is one worker. Each unit checks its files first, then settles the module-only members,
	then publishes the interfaces its dependents wait for. Whoever started the workers merges what
	they found and writes one report, so the order never depends on which thread ran what.

	A unit's members are read once for their interfaces before its files are checked, and read
	again when a member met a require cycle: an answer that stored a placeholder's unknown before
	the module it cycles with settled is not the answer that module now gives. A file is checked
	against interfaces that are final, so the same text gives the same findings however the units
	were split between threads.
]]

local ffi = require("ffi")
local arena = require("lye-doc.arena")
local types = require("lye-doc.type")
local report = require("lye-lsp.report")
local timing = require("lye-lsp.timing")
local shared = require("lye-lsp.check.shared")
local analyze = require("lye-lsp.check.analyze")
local sourceCheck = require("lye-lsp.check.file")
local findings = require("lye-lsp.check.report")

-- How many times a unit's members may be read again for their interfaces. Each pass sees the
-- answers the previous one settled, so a cycle of n members converges in at most n passes; the cap
-- is a guard against a malformed graph, not an expected cost.
local MAX_INTERFACE_PASSES = 6

-- How many module interfaces a worker keeps between units. A state that keeps every answer it
-- ever read scales with the batch; one that keeps a working set reloads an evicted answer from the
-- run's cache, which is one read. The number is a working set for a dependency graph: a unit reads
-- its members' dependencies, and the modules a later unit shares with it are few. Measured on this
-- repository's own check, they are not few: a worker ran through 98-114 modules, and a limit of 48
-- sent about a third of every unit's reads back to the cache, re-analyzing some of them. 256 keeps
-- the working set of a check this size in hand — the peak heap stays where the analyses put it,
-- because the interfaces name rows of the same arena — and the run ends 10-15% sooner. A batch far
-- larger than this one still evicts, and a bound that does not grow with the batch is what keeps a
-- worker's memory a working set rather than a copy of the run.
local INTERFACE_LIMIT = 256

-- How many times the arena's growth budget a check waits for before it reclaims. Every collection
-- runs a full collector cycle, and on this repository the walks were a fifth of a one-process
-- run: the rows a unit leaves behind are dead, but a walk per unit buys memory a batch process
-- does not need to hold between two units. Three times the budget — the arena collects at half
-- its live set's size, so one and a half live sets — took a third of the walks off a one-process
-- check without raising its peak resident set, because the collector's own pace (`setpause`) is
-- what decides how much garbage stands at each walk. A worker thread measures the same.
local COLLECT_FACTOR = 3

-- How few unfinished units make a collection not worth its walk: the units left are a serial tail,
-- so the walk is charged to the chain, and what it frees is memory the run is about to drop.
local ENDGAME_UNITS = 12

-- `malloc_trim` gives the allocator's free pages back instead of keeping them for the next
-- analysis. A worker state runs many units, so what one analysis left behind is held for the
-- whole run unless it is trimmed; the symbol is asked for and not insisted on, the way the
-- server does.
pcall(ffi.cdef, [[int malloc_trim(size_t pad);]])
local HAS_TRIM = pcall(function() return ffi.C.malloc_trim end)
local function trimFree()
	if not HAS_TRIM then return end
	pcall(ffi.C.malloc_trim, 0)
end

local run = {}

---@class lye.check.RunInput
---@field paths string[]
---@field units lye.schedule.Unit[]
---@field plan lye.schedule.Plan
---@field declared table<string, boolean|lye.Type>
---@field scopes table<string, table<string, boolean|lye.Type>>
---@field store lye.check.Store?
---@field batchByKey table<string, string>
---@field cachedFindings table<string, lye.DiagnosticEntry[]>
---@field unreadable table<string, string>
---@field sourcesByPath table<string, string>
---@field keysByPath table<string, string>
---@field reporter lye.Report

---@class lye.check.RunResult
---@field isOk boolean
---@field unitEvents table<integer, { worker: integer, started: number, ended: number }>?

--- What one pass over the plan calls.
	---@class lye.check.Handlers
	---@field run fun(unitId: integer, collector: lye.Collector, interfaceReady: fun(): nil?)
	---@field stats fun(): table<string, integer>
	---@field computed fun(): string[]
	---@field absorb fun(unitId: integer, entries: lye.Report.Finding[], delta: table<string, integer>, computed: string[], worker: integer?, started: number?, ended: number?, paths: table<string, string>?): nil
	---@field paths fun(): table<string, string>


--- What one session is made of: the batch's units and what they are read against. A worker state
--- makes the same session from the payload the starting process sent, so the fields it needs are
--- the ones this class names rather than the whole of `RunInput`.
---@class lye.check.SessionInput
---@field paths string[]
---@field units lye.check.WorkerUnit[]
---@field declared table<string, boolean|lye.Type>
---@field scopes table<string, table<string, boolean|lye.Type>>
---@field store lye.check.Store?
---@field batchByKey table<string, string>
---@field cachedFindings table<string, lye.DiagnosticEntry[]>
---@field unreadable table<string, string>
---@field sourcesByPath table<string, string>? the batch's texts, when this state read them
---@field keysByPath table<string, string>
---@field evictInterfaces boolean? drop interfaces this state no longer needs at each unit's end
---@field unitsLeft fun(): integer? how many units the run has not finished, when it can say

--- What a session keeps: the worker state, the answers it has read, and the function that works
--- one unit. A worker thread hands this to the plan one unit at a time.
---@class lye.check.Session
---@field runUnit fun(unitId: integer, collector: lye.Collector, interfaceReady: fun()?): unknown
---@field statsNow fun(): table<string, integer>
---@field pathsNow fun(): table<string, string>
---@field heldNow fun(): lye.check.HeldNow
---@field unitEvents table<integer, { worker: integer, started: number, ended: number }>?

---@param input lye.check.SessionInput
---@return lye.check.Session
local function prepare(input)
	local units = input.units
	local unitCount = #units
	local declared, scopes, store = input.declared, input.scopes, input.store
	local batchByKey = input.batchByKey
	local sourcesByPath, keysByPath = input.sourcesByPath or {}, input.keysByPath or {}
	local evictInterfaces = input.evictInterfaces == true
	local unitsLeft = input.unitsLeft
	local isDebug, stats = shared.isScheduleDebug, shared.stats

	local unitEvents = isDebug and {} or nil

	-- What a working process keeps: the answers it has read and the scopes it has merged. A child
	-- inherits the scopes the pre-pass built, copy-on-write, so no worker reads a package's links
	-- for itself.
	analyze.reset()
	local workerState = analyze.newState()
	workerState.scopes = scopes

	---@param unitId integer
	---@param collector lye.Collector
	---@param interfaceReady fun()? the signal that this unit has published every interface
	local function runUnit(unitId, collector, interfaceReady)
		local unit = units[unitId]
		-- Which members' interfaces are in hand, and how many are still owed. The unit says so
		-- once every one of them is: its dependents wait for the answers, not for the findings the
		-- checks below produce.
		local memberKeys = {} ---@type table<string, boolean>
		local isPublished = {} ---@type table<string, boolean>
		local unpublished = #unit.members
		for _, node in ipairs(unit.members) do memberKeys[node.id] = true end
		---@param key string
		local function memberPublished(key)
			if not memberKeys[key] or isPublished[key] then return end
			isPublished[key] = true
			unpublished -= 1
			if unpublished == 0 and interfaceReady then interfaceReady() end
		end
		-- A require cycle's answer is settled across its members: a member's type can still hold a
		-- placeholder another member promotes when it is analysed, so only a unit of one publishes
		-- before it finishes.
		local previousNote = shared.notePublished
		shared.notePublished = #unit.members == 1 and memberPublished or nil
		local previousHolds = shared.holdsInterfaces
		shared.holdsInterfaces = #unit.members > 1

		-- What each member's answer says, for telling a pass that settled something from one that
		-- read the same answer again.
		---@param key string
		local function interfaceText(key)
			local held = workerState.modules[key]
			return held and held.type and types.display(held.type) or nil
		end
		local settled = {} ---@type table<string, string|false>
		for _, node in ipairs(unit.members) do settled[node.id] = interfaceText(node.id) or false end
		---@param node lye.schedule.Node
		---@param isForced boolean?
		---@return boolean isChanged
		local function readMember(node, isForced)
			if isForced then
				analyze.forget(node.id)
				workerState.modules[node.id] = nil
			end
			analyze.ensureInterface(node, workerState, declared, store, batchByKey, isForced)
			local shown = interfaceText(node.id) or false
			if shown == settled[node.id] then return false end
			settled[node.id] = shown
			return true
		end
		-- Read every member once for its interface. A dependency is analysed before the unit that
		-- needs it, so this pass usually settles everything; only a require cycle's placeholder
		-- can make a later pass say something different.
		shared.analysisConsumers = {}
		for _, node in ipairs(unit.members) do readMember(node, false) end
		-- Then read again what may still hold a placeholder: the analyses that met a cycle, which
		-- is what a require cycle makes of its members. A member whose answer changes brings the
		-- members that read it back too, so a pass reads only what the one before it left
		-- doubtful, and the unit stops when nothing it re-read said anything new.
		local pending, inPending = {}, {} ---@type lye.schedule.Node[], table<string, boolean>
		---@param list lye.schedule.Node[]
		local function requeue(list)
			for _, node in ipairs(list) do
				if not inPending[node.id] then
					inPending[node.id] = true
					pending[#pending + 1] = node
				end
			end
		end
		if next(shared.analysisConsumers) then
			local cycleMet = shared.analysisConsumers
			---@type lye.schedule.Node[]
			local consumers = {}
			for _, node in ipairs(unit.members) do
				if cycleMet[node.id] then consumers[#consumers + 1] = node end
			end
			requeue(consumers)
		end
		shared.analysisConsumers = {}
		for _ = 2, MAX_INTERFACE_PASSES do
			local take = pending
			pending, inPending = {}, {}
			if #take == 0 then break end
			---@type lye.schedule.Node[]
			local changed = {}
			for _, node in ipairs(take) do
				if readMember(node, true) then changed[#changed + 1] = node end
			end
			-- What read a changed member reads it again: its analysis stored the answer the member
			-- has just stopped giving.
			---@type lye.schedule.Node[]
			local nextList = {}
			for _, node in ipairs(changed) do
				for _, reader in ipairs(unit.members) do
					local reads = shared.readsOf(reader.id)
					if reads and reads[node.id] then nextList[#nextList + 1] = reader end
				end
			end
			requeue(nextList)
		end
		shared.analysisConsumers = {}
		shared.resetReads()
		-- Every member's answer is final now: write each once, for the workers that will read it.
		-- A file member's own check reuses this analysis rather than saving again, so it owes the
		-- write too; only a unit of one publishes from inside its analysis.
		if shared.holdsInterfaces then
			for _, node in ipairs(unit.members) do
				analyze.saveInterface(node, workerState, store)
			end
		end
		shared.holdsInterfaces = previousHolds

		-- Files next: their analysis is already in hand, unless a member changed in a later pass,
		-- in which case reading them is what reports the final answer.
		for _, node in ipairs(unit.members) do
			if node.kind == "file" then
				---@param path string
				local function checkPath(path)
					-- A worker is not sent the batch's texts: a path it holds no text for is read
					-- here, which is what the one-process check did in the first place.
					local source = sourcesByPath[path]
					local passed, err = sourceCheck.checkSource(path, declared, workerState.modules, collector,
						workerState.scopes, source, keysByPath[path], source ~= nil, store,
						batchByKey, true)
					if passed ~= true and err then
						-- A file that cannot be read reports to whoever asked, and the name of the
						-- file is what that report is about, so it travels with the rest.
						collector.collect[#collector.collect + 1] = { path = path, err = err }
					end
				end
				local canonical = node.path --[[@as string ]]
				checkPath(canonical)
				for _, path in ipairs(node.files or {}) do
					if path ~= canonical then checkPath(path) end
				end
			end
		end
		for _, node in ipairs(unit.members) do
			if node.kind == "module" then
				analyze.ensureInterface(node, workerState, declared, store, batchByKey)
			end
		end
		-- A file whose analysis was already done inside this unit still owes the interface its
		-- dependents will load; the answer is in hand, so this writes it rather than reading it.
		for _, node in ipairs(unit.members) do
			if node.kind == "file" and not shared.interfacesByText[node.id] then
				analyze.ensureInterface(node, workerState, declared, store, batchByKey)
			end
		end
		shared.notePublished = previousNote
		-- An answer that came from this process's cache or the run's cache published nothing: the
		-- interface is in hand now all the same.
		for _, node in ipairs(unit.members) do memberPublished(node.id) end
		-- The unit's full analyses are done with: only the interfaces and the findings are kept.
		-- Dropping them before the collection is what makes a worker's arena a function of the
		-- interfaces it holds rather than of every file it has ever read.
		shared.analysesByText = {}
		shared.moduleOnlyByText = {}
		shared.cyclePlaceholders = {}
		shared.analysisConsumers = {}
		-- A worker's state is one of several: what this unit read is kept only while it is worth
		-- more than the read that brings it back.
		if evictInterfaces then analyze.evict(workerState, INTERFACE_LIMIT) end
		-- The last units of a big batch are the tail of a chain: one walk stalls the only unit that
		-- can run next, and the garbage it would sweep is only what those units left behind. A
		-- batch no bigger than the tail collects as it always did, so a session that keeps the
		-- result does not carry a small check's garbage; the walk also still happens on the big
		-- batch's last unit for the same reason.
		local left = unitsLeft and (unitsLeft() or 0) or 0
		local isEndgame = unitCount > ENDGAME_UNITS and left >= 2 and left <= ENDGAME_UNITS
		if not isEndgame and arena.global():maybeCollect(COLLECT_FACTOR) ~= nil then trimFree() end
	end

	---@return table<string, integer>
	local function statsNow()
		return {
			analyses = stats.analyses, hits = stats.interfaces.hits,
			loaded = stats.interfaces.loaded, misses = stats.interfaces.misses,
			stored = stats.interfaces.stored,
		}
	end

	local function pathsNow()
		return shared.scheduleComputedPath
	end

	--- What this state still holds: the answers it has read and the documents it parsed. A
	--- worker's memory is a function of these, so a run that explains itself reports them, with
	--- the heap as it stands and after a collection that tells live memory from what the last
	--- analysis left behind.
	---@return lye.check.HeldNow
	local function heldNow()
		local modules, interfaces, documents, analyses = 0, 0, 0, 0
		for _ in pairs(workerState.modules) do modules += 1 end
		for _ in pairs(shared.interfacesByText) do interfaces += 1 end
		for _ in pairs(shared.docsByText) do documents += 1 end
		for _ in pairs(shared.analysesByText) do analyses += 1 end
		local heap = timing.heap()
		collectgarbage("collect")
		local sample ---@type string?
		for key in pairs(workerState.modules) do
			if sample == nil or key < sample then sample = key end
		end
		return {
			modules = modules, interfaces = interfaces, documents = documents,
			analyses = analyses, heap = heap, collected = timing.heap(), sample = sample,
		}
	end

	return {
		runUnit = runUnit, statsNow = statsNow, pathsNow = pathsNow, unitEvents = unitEvents,
		heldNow = heldNow,
	}
end

run.prepare = prepare

--- Say what a set of findings means, in the batch's path order. Both the process that ran every
--- unit and the one that merged what its threads found report through this, so the lines and the
--- exit answer depend only on the findings.
---@param paths string[]
---@param found table<string, lye.Report.Finding[]>
---@param unreadable table<string, string>
---@param cachedFindings table<string, lye.DiagnosticEntry[]>
---@param sourcesByPath table<string, string>
---@param reporter lye.Report
---@return boolean isOk
function run.report(paths, found, unreadable, cachedFindings, sourcesByPath, reporter)
	local isOk = true
	for _, path in ipairs(paths) do
		local entries = found[path]
		if entries then
			for _, entry in ipairs(entries) do
				if entry.err then
					io.stderr:write(entry.err .. "\n")
					isOk = false
				else
					report.diagnostic(reporter, entry.path, entry.line or 1, entry.column or 1,
					entry.severity, entry.message)
					-- An unused local is a hint, and a build step that fails on one is a build step
					-- nobody keeps: it is printed and it does not decide the exit code.
					if entry.severity == nil or entry.severity <= 2 then isOk = false end
				end
			end
		elseif cachedFindings[path] then
			if not findings.entries(reporter, path, sourcesByPath[path] or "", cachedFindings[path]) then
				isOk = false
			end
		elseif unreadable[path] then
			report.error(reporter, path, unreadable[path])
			isOk = false
		end
	end
	return isOk
end

--- Work every unit of the plan in this state.
---@param input lye.check.RunInput
---@return lye.check.RunResult
function run.execute(input)
	input.unitsLeft = input.unitsLeft or function() return input.plan:left() end
	local session = prepare(input)
	local paths, plan = input.paths, input.plan
	local found = {} ---@type table<string, lye.Report.Finding[]>
	---@param entries lye.Report.Finding[]
	local function addFindings(entries)
		for _, entry in ipairs(entries) do
			local list = found[entry.path]
			if not list then
				list = {}
				found[entry.path] = list
			end
			list[#list + 1] = entry
		end
	end

	local stats = shared.stats
	---@param unitId integer
	---@param entries lye.Report.Finding[]
	---@param delta table<string, integer>
	---@param computed string[]
	---@param worker integer?
	---@param started number?
	---@param ended number?
	---@param paths table<string, string>?
	local function absorb(unitId, entries, delta, computed, worker, started, ended, paths)
		stats.analyses += delta.analyses or 0
		stats.interfaces.hits += delta.hits or 0
		stats.interfaces.loaded += delta.loaded or 0
		stats.interfaces.misses += delta.misses or 0
		stats.interfaces.stored += delta.stored or 0
		if shared.isScheduleDebug and paths then
			for key, path in pairs(paths) do
				if not shared.scheduleComputedPath[key] then shared.scheduleComputedPath[key] = path end
			end
		end
		local index = worker or 0
		local who = index == 0 and "main" or ("w" .. index)
		shared.noteComputed(computed or {}, who)
		addFindings(entries)
		local unitEvents = session.unitEvents
		if unitEvents and started and ended then
			unitEvents[unitId] = { worker = worker or 0, started = started, ended = ended }
		end
	end

	---@param currentPlan lye.schedule.Plan
	---@param handlers lye.check.Handlers
	---@param costs table<integer, number>? filled with each unit's wall time when a run explains itself
	local function runHere(currentPlan, handlers, costs)
		while true do
			local unit = currentPlan:next()
			if not unit then break end
			local collector = report.collect()
			local started = timing.now()
			handlers.run(unit.id, collector, function() currentPlan:interfaceReady(unit.id) end)
			local ended = timing.now()
			if costs then costs[unit.id] = ended - started end
			handlers.absorb(unit.id, collector.collect,
				{ analyses = 0, hits = 0, loaded = 0, misses = 0, stored = 0 },
				handlers.computed(), 0, started, ended, handlers.paths())
			currentPlan:done(unit.id)
		end
	end

	local startedPool = timing.detailed() and timing.now() or nil
	---@type table<integer, number>?
	local unitCosts = startedPool and {} or nil
	if startedPool then
		local interfaceModule = require("lye-lsp.check.interface")
		interfaceModule.takeCosts()
	end
	runHere(plan, {
		run = session.runUnit, stats = session.statsNow, computed = shared.takeComputed,
		absorb = absorb, paths = session.pathsNow,
	}, unitCosts)
	if startedPool and unitCosts then
		local costs = {} ---@type { id: integer, ms: number, label: string }[]
		for id, ms in pairs(unitCosts) do
			local unit = input.units[id]
			local label = unit and unit.members[1] and (unit.members[1].path or unit.members[1].id) or "?"
			costs[#costs + 1] = { id = id, ms = ms, label = label }
		end
		table.sort(costs, function(a, b) return a.ms > b.ms end)
		for index = 1, math.min(8, #costs) do
			local entry = costs[index]
			io.stderr:write(string.format("lye timing: slow-unit-%d=%dms %s\n",
				index, math.floor(entry.ms), entry.label))
		end
	end
	if startedPool then timing.detail("check-run", startedPool) end
	if startedPool then
		local interfaceModule = require("lye-lsp.check.interface")
		local costs = interfaceModule.takeCosts()
		local held = session.heldNow()
		timing.mark("check-run-stats", startedPool, string.format(
			"units=%d analyses=%d loads=%d load=%dms saves=%d save=%dms heap=%dKiB modules=%d interfaces=%d docs=%d",
			#input.units, stats.analyses, costs.loads, math.floor(costs.loadMs), costs.saves,
			math.floor(costs.saveMs), math.floor(held.heap), held.modules, held.interfaces, held.documents))
	end
	stats.schedule.forked = 0
	stats.schedule.inProcess = true

	local isOk = run.report(paths, found, input.unreadable or {}, input.cachedFindings or {},
		input.sourcesByPath or {}, input.reporter)
	return { isOk = isOk, unitEvents = session.unitEvents }
end

return run
