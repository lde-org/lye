--[[
	One thread's side of a check.

	The process that started the run hands a worker its prepared batch once, and then one unit at a
	time as the plan releases them. This module keeps the session that second and later units use:
	the declarations read from shared memory, the state the analysis fills, and the interfaces it
	keeps. Nothing here decides what runs next; the plan in the starting process does that, so a
	module is worked out once for the whole batch rather than once per thread.
]]

local worker = {}

--- A unit as a worker sees it: identity and members. The plan and the ranks stay in the process
--- that schedules; a worker only needs to know which nodes its unit owns, and whether the run's
--- longest chain starts with it. A one-process run hands its own units over and says nothing of
--- chains: it has no worker whose pace to set.
---@class lye.check.WorkerUnit
---@field id integer
---@field members lye.schedule.Node[]
---@field startsChain boolean?

---@class lye.check.ThreadSetup
---@field paths string[]
---@field units lye.check.WorkerUnit[]
---@field keysByPath table<string, string>
---@field batchByKey table<string, string>
---@field cachedFindings table<string, lye.DiagnosticEntry[]>
---@field unreadable table<string, string>
---@field declarationAddress string
---@field declarationLength integer
---@field store lye.check.Store?
---@field cacheRoot string
---@field cacheVersion string?
---@field cacheEnabled boolean
---@field publishAddress string? eight bytes a unit's publish word is set in
---@field leftAddress string eight bytes holding how many units this run has left
---@field isPrepass nil a setup is never a pre-pass share; the field is what tells the two apart

--- The declarations a serialized batch reads back as. A boundary: the reader answers `unknown`,
--- and these two tables are what the payload promises.
---@param value unknown
---@return { declared: table<string, boolean|lye.Type>, scopes: table<string, table<string, boolean|lye.Type>> }?
local function declarationsOf(value)
	if type(value) ~= "table" then return nil end
	local declared, scopes = value["declared"], value["scopes"]
	if type(declared) ~= "table" or type(scopes) ~= "table" then return nil end
	return { declared = declared, scopes = scopes }
end

--- The session this state works units with, made by the first job.
---@type lye.check.Session?
local session

--- How many units this state has run, so a report of what it holds can be tied to its share.
local unitsRan = 0

--- This state's own name, taken when it reads the batch. A pool hands jobs to whichever worker is
--- free, so the process that started them cannot tell which state ran what: a job answers with
--- this, and every count the run reports is grouped by it.
local workerId = ""

--- Which units the run's longest chain starts with, from the batch this state read: they run with
--- a slower collector pace than the rest (`schedule.collectorPause`).
local startsChain = {} ---@type table<integer, boolean>

--- A job that only asks what this state still holds. The states answer at the same time: each
--- waits at a barrier until the job count it was given have all arrived, so the pool cannot hand
--- two of them to one state while another still waits.
---@class lye.check.ReportRequest
---@field reportAddress string
---@field reportCount integer

--- What reading the batch cost this state before its first unit: the declarations copied out of
--- shared memory, then read, then the session made. Asked only by a run that explains itself.
---@class lye.check.SetupMarks
---@field copyMs number
---@field decodeMs number
---@field prepareMs number
---@field heap number
---@field heapCopied number? heap after the declarations were copied out of shared memory
---@field heapDecoded number? heap after they were read into this state's arena
---@field heapPrepared number? heap after the session was made
---@field heapPrelude number? heap after the definitions were prepared

--- Make the session a worker uses for every unit it is handed.
---@param payload lye.check.ThreadSetup
---@return lye.check.SetupMarks
local function setup(payload)
	local ffi = require("ffi")
	local timing = require("lye-lsp.timing")
	local isDetailed = timing.detailed()
	local started = isDetailed and timing.now() or 0
	local shared = require("lye-lsp.check.shared")
	local parallel = require("lye-lsp.parallel")
	parallel.setInThread(true)
	-- A thread's state is made after the process that started the check set its collector, so it
	-- keeps the default pause rather than the one the whole batch runs with. That is the setting
	-- a worker wants: its heap is one of several the process holds at once, and collecting sooner
	-- is what keeps their sum within the run's budget. Measured on this repository, four workers
	-- take the same wall time at either setting and hold a sixth less.
	workerId = tostring({})
	local cache = require("lye-lsp.cache")
	cache.setRoot(payload.cacheRoot)
	cache.setEnabled(payload.cacheEnabled == true)
	if payload.cacheVersion then cache.setVersion(payload.cacheVersion) end

	local threading = require("threading")
	local block = threading.sharedFromAddress(payload.declarationAddress)
	local bytes = ffi.string(ffi.cast("const char*", block:ptr()), payload.declarationLength)
	block:release()
	local copied = isDetailed and timing.now() or 0
	local heapCopied = isDetailed and timing.heap() or 0

	local serial = require("lye-doc.serial")
	local decoded, decodeErr = serial.read(bytes, shared.declarationNames())
	local decodedAt = isDetailed and timing.now() or 0
	local heapDecoded = isDetailed and timing.heap() or 0
	local names = declarationsOf(decoded)
	if names == nil then
		error("threaded: the declarations did not read back: " .. tostring(decodeErr), 0)
	end
	local declared, scopes = names.declared, names.scopes
	require("lye-lsp.check.interface").useBatch(declared)

	local leftWord = threading.atomic(threading.sharedFromAddress(payload.leftAddress))
	local store = payload.store
	if store ~= nil then store = setmetatable(store, require("lye-lsp.check.farm").Store) end

	startsChain = {}
	for _, unit in ipairs(payload.units) do
		if unit.startsChain then startsChain[unit.id] = true end
	end
	session = require("lye-lsp.check.run").prepare({
		paths = payload.paths, units = payload.units,
		declared = declared, scopes = scopes, store = store,
		batchByKey = payload.batchByKey, cachedFindings = payload.cachedFindings,
		unreadable = payload.unreadable, keysByPath = payload.keysByPath,
		evictInterfaces = true,
		unitsLeft = function() return leftWord:get() end,
	})
	if not isDetailed then
		return { copyMs = 0, decodeMs = 0, prepareMs = 0, heap = 0 }
	end
	local preparedAt = timing.now()
	local heapPrepared = timing.heap()
	-- The definitions are built when the first analysis asks for them; preparing them here under a
	-- detailed run makes their share of the state measurable.
	shared.prelude()
	local heapPrelude = timing.heap()
	return {
		copyMs = copied - started, decodeMs = decodedAt - copied,
		prepareMs = preparedAt - decodedAt, heap = heapPrelude,
		heapCopied = heapCopied, heapDecoded = heapDecoded,
		heapPrepared = heapPrepared, heapPrelude = heapPrelude,
	}
end

--- What a unit cost: the counters one worker's answer moves.
---@class lye.check.UnitDelta
---@field analyses integer
---@field hits integer
---@field loaded integer
---@field misses integer
---@field stored integer

--- What a worker still holds when it is done: the interfaces it read, the documents it parsed, and
--- the heap those and its definitions come to. Asked by a run that explains itself.
---@class lye.check.HeldNow
---@field modules integer
---@field interfaces integer
---@field documents integer
---@field analyses integer
---@field heap number the heap before a collection
---@field collected number the heap after one
---@field sample string? a key this state holds, so two reports can be told apart
---@field unitsRan integer? how many units this state ran
---@field worker string? this state's own name

--- What a worker answers for one unit: what its collector kept, and what the unit cost.
---@class lye.check.UnitAnswer
---@field entries lye.Report.Finding[]?
---@field delta lye.check.UnitDelta?
---@field computed string[]?
---@field ready boolean?
---@field elapsed number? milliseconds the unit took in this state
---@field startedAt number? when the unit began, on the run's clock
---@field publishedAt number? when the unit first published an interface a dependent may read
---@field endedAt number? when the unit finished, on the run's clock
---@field heap number? this state's heap in KiB after the unit
---@field loadMs number? milliseconds spent reading interfaces others wrote
---@field saveMs number? milliseconds spent writing this unit's interfaces
---@field loads integer? interface entries read
---@field saves integer? interface entries written
---@field entryHits integer? reads that found a usable entry
---@field absent integer? reads that found no entry
---@field wrongText integer? entries written for another text
---@field wrongKey integer? entries written by another version
---@field corrupt integer? entries that did not read back
---@field analyzeMs number? milliseconds spent in module analyses
---@field analyzeCount integer? module analyses run
---@field slow lye.check.AnalyzeCosts["slow"]? module analyses that took 100ms or more
---@field setup lye.check.SetupMarks?
---@field held lye.check.HeldNow?
---@field worker string? this state's own name

--- Answer what this state holds, once every report job the run asked for has arrived.
---@param request lye.check.ReportRequest
---@return lye.check.UnitAnswer
local function reportHeld(request)
	local threading = require("threading")
	local timing = require("lye-lsp.timing")
	local block = threading.sharedFromAddress(request.reportAddress)
	local arrived = threading.atomic(block)
	arrived:add(1)
	local deadline = timing.now() + 10000
	while arrived:get() < request.reportCount and timing.now() < deadline do
		threading.sleep(2)
	end
	block:release()
	local held = session ~= nil and session.heldNow() or nil
	if held then
		held.unitsRan = unitsRan
		held.worker = workerId
	end
	return { ready = true, held = held }
end

--- Run the job the pool handed over. A table payload makes the session; a `false` payload asks
--- for one more unit from the session already made; a report request asks what this state holds.
--- Nothing here closes over a module-local, so the function the pool dumps has no upvalues to
--- copy.
---@param payload lye.check.ThreadSetup|lye.check.PrepassSlice|false
---@param unitId integer a unit id, -1 for a setup job, -2 for a report of what is held
---@param request lye.check.ReportRequest? the barrier a report job answers at
---@param publishAddress string? eight bytes this state sets a unit's publish word in, when its
---	interface is in the run's cache and the units that need it may start
---@return lye.check.UnitAnswer
function worker.run(payload, unitId, request, publishAddress)
	-- A pre-pass job is the other thing a worker is handed: a share of the batch to read before
	-- any unit runs, whose answers go to the run's cache for the process that holds the plan.
	if payload ~= false and payload.isPrepass == true then
		return require("lye-lsp.check.prepass").runSlice(payload)
	end
	if request ~= nil then return reportHeld(request) end
	local setupMarks ---@type lye.check.SetupMarks?
	if payload ~= false then setupMarks = setup(payload) end
	if unitId < 0 then
		return { ready = true, setup = setupMarks, worker = workerId }
	end
	if session == nil then error("threaded: a unit arrived before the declarations", 0) end
	local timing = require("lye-lsp.timing")
	local isDetailed = timing.detailed()
	local report = require("lye-lsp.report")
	local collector = report.collect()
	local started = isDetailed and timing.now() or 0
	local before = session.statsNow()
	local interface = require("lye-lsp.check.interface")
	local analyzeModule = require("lye-lsp.check.analyze")
	if isDetailed then
		interface.takeCosts()
		analyzeModule.takeCosts()
	end
	-- A dependent's analysis needs this unit's interface, not its checks: say so the moment the
	-- interface is in the run's cache, so the process that holds the plan can start a dependent
	-- while this unit still runs. `runUnit` calls it only for a unit whose interface may be
	-- published early, which is the same rule a one-process run follows.
	local publishedAt ---@type number?
	local publishBlock ---@type threading.Shared?
	---@type fun()?
	local publish = nil
	if publishAddress ~= nil then
		local threading = require("threading")
		publishBlock = threading.sharedFromAddress(publishAddress)
		local word = threading.atomic(publishBlock, unitId * 8)
		publish = function()
			if isDetailed and publishedAt == nil then publishedAt = timing.now() end
			word:set(1)
		end
	end
	collectgarbage("setpause", require("lye-lsp.schedule").collectorPause(startsChain[unitId]))
	session.runUnit(unitId, collector, publish)
	if publishBlock ~= nil then publishBlock:release() end
	unitsRan += 1
	local after = session.statsNow()
	---@type lye.check.UnitDelta
	local delta = {
		analyses = after.analyses - before.analyses,
		hits = after.hits - before.hits,
		loaded = after.loaded - before.loaded,
		misses = after.misses - before.misses,
		stored = after.stored - before.stored,
	}
	local shared = require("lye-lsp.check.shared")
	local answer ---@type lye.check.UnitAnswer
	answer = { entries = collector.collect, computed = shared.takeComputed(), delta = delta }
	if isDetailed then
		answer.worker = workerId
		local costs = interface.takeCosts()
		answer.endedAt = timing.now()
		answer.startedAt = started
		answer.publishedAt = publishedAt
		answer.elapsed = answer.endedAt - started
		answer.heap = timing.heap()
		answer.loadMs = costs.loadMs
		answer.saveMs = costs.saveMs
		answer.loads = costs.loads
		answer.saves = costs.saves
		answer.entryHits = costs.hits
		answer.absent = costs.absent
		answer.wrongText = costs.wrongText
		answer.wrongKey = costs.wrongKey
		answer.corrupt = costs.corrupt
		local analyses = analyzeModule.takeCosts()
		answer.analyzeMs = analyses.ms
		answer.analyzeCount = analyses.count
		answer.slow = analyses.slow
	end
	return answer
end

return worker
