--[[
	Checking a batch in worker threads.

	The process that starts a check reads the batch once, builds the declarations once, and hands
	the declaration graph to the workers as one block of shared memory; a worker copies the bytes
	out of that block and reads the graph into its own arena, beside its own prepared definitions.
	Nothing else of the declaration phase is rebuilt per thread.

	A worker builds the schedule from the same prepared maps and runs only the units that own one of
	its paths; the interfaces a unit publishes go to the run's cache, which every worker reads and
	writes under its own temporary name. The process that started them merges what they found and
	writes one report, in the batch's own path order, so the answer does not depend on which thread
	ran what.

	A unit's interface is what its dependents need, and its own checks run after it is published. So
	the worker sets a word in shared memory when the interface is in the cache, and the process
	holding the plan releases the dependents from it while the producer still runs — the release a
	one-process run makes at the same point. The run's longest chain is then the chain of publishes,
	which is what bounds how many threads can win.

	A worker's state is a Lua state of its own: the declarations, the definitions and the types the
	analysis builds are its own once it has read them. Only the serialized declarations and a few
	prepared tables cross, and they cross by being copied once at the start of the thread's work.
]]

local ffi = require("ffi")
local timing = require("lye-lsp.timing")
local parallel = require("lye-lsp.parallel")
local shared = require("lye-lsp.check.shared")
local run = require("lye-lsp.check.run")
local scheduling = require("lye-lsp.schedule")

local threaded = {}

--- The pool and handles this file uses: the native module's own objects, whose shapes are only
--- what is called here. Declared as classes so an answer read from one has the shape the worker
--- answered with rather than `any`.
---@class lye.check.WorkerHandle
---@field join fun(self: lye.check.WorkerHandle): lye.check.UnitAnswer
---@field done fun(self: lye.check.WorkerHandle): boolean

---@class lye.check.WorkerPool
---@field run fun(self: lye.check.WorkerPool, payload: lye.check.ThreadSetup|lye.check.PrepassSlice|false, unitId: integer): lye.check.WorkerHandle?
---@field close fun(self: lye.check.WorkerPool)

--- How many threads this run may start, or 0 when it does the work here. A schedule debug run
--- keeps the in-process path it explains, a caller that collects findings keeps them in its own
--- state, and a batch too small for a worker stays here.
---@param paths string[]
---@param reporter lye.Report?
---@return integer workers
function threaded.wanted(paths, reporter)
	if shared.isScheduleDebug then return 0 end
	if parallel.inThread() then return 0 end
	if not parallel.canThread() then return 0 end
	if reporter and reporter.collect then return 0 end
	local workers = parallel.workers(#paths)
	if workers <= 1 then return 0 end
	local ok = pcall(require, "threading")
	if not ok then return 0 end
	return workers
end

--- One worker's answer: whether its share checked clean, what it found, and what the run cost.
---@class lye.check.ThreadShard
---@field isOk boolean
---@field findings lye.Report.Finding[]
---@field stats { analyses: integer, hits: integer, loaded: integer, misses: integer, stored: integer }
---@field elapsed number
---@field heap number

--- The job the pool runs. It closes over nothing, so the function the pool dumps has no
--- upvalues to copy into the worker's state.
---@param payload lye.check.ThreadSetup|false
---@param unitId integer
---@param request lye.check.ReportRequest?
---@param publishAddress string?
local function runJob(payload, unitId, request, publishAddress)
	return require("lye-lsp.check.worker").run(payload, unitId, request, publishAddress)
end

--- The declaration graph as the bytes a worker reads. `declared` and `scopes` are handles of this
--- process's arena, so they are named against the definitions and written as graphs; the shared
--- block holds the bytes until every worker has read them.
---@param declared lye.check.Declared
---@return threading.Shared? block
---@return integer length
---@return string? err
local function exportDeclarations(declared)
	local serial = require("lye-doc.serial")
	local names = shared.declarationNames()
	local ok, bytes = pcall(serial.write, { declared = declared.declared, scopes = declared.scopes }, names)
	if not ok or type(bytes) ~= "string" then return nil, 0, tostring(bytes) end
	local threading = require("threading")
	local block = threading.shared(#bytes)
	ffi.copy(ffi.cast("char*", block:ptr()), bytes, #bytes)
	return block, #bytes, nil
end

--- The pool a check runs its workers in, or nil when the work stays here. The process that
--- starts the check owns it: it is made before the pre-pass, so the same states read the batch
--- and then the units, and closing it is that process's to do on every way out.
---@param paths string[]
---@param reporter lye.Report?
---@return lye.check.WorkerPool? pool
---@return integer workers
function threaded.openPool(paths, reporter)
	local workers = threaded.wanted(paths, reporter)
	if workers == 0 then return nil, 0 end
	local threading = require("threading")
	---@type lye.check.WorkerPool
	local pool = threading.pool(workers, runJob)
	return pool, workers
end

--- Check `paths` across a pool of threads. The plan in this process hands one unit at a time to
--- a free worker, so a module is analysed once for the batch and every worker's dependents read the
--- interface it published. Findings are printed here, in the batch's path order, and the answer is
--- whether the batch is clean — the same contract `check.files` has for its callers.
--- Nil says no pool was made and the caller should do its own work.
---@param paths string[]
---@param reporter lye.Report
---@param prepared { declared: lye.check.Declared, store: lye.check.Store?, prepassed: lye.check.Prepass, scheduled: lye.check.Scheduled }
---@param given lye.check.WorkerPool? the pool the caller owns, when it made one
---@param givenWorkers integer? how many workers that pool has
---@return boolean? isOk
function threaded.run(paths, reporter, prepared, given, givenWorkers)
	local ownsPool = given == nil
	local workers = given and givenWorkers or threaded.wanted(paths, reporter)
	if workers == nil or workers == 0 then return nil end
	local scheduled = prepared.scheduled
	local plan = scheduled.plan
	-- The graph bounds what more threads can win: a unit waits for every dependency's interface, so
	-- the longest weighted chain is time no other worker can shorten. When that chain is most of
	-- the work, extra workers only add states to hold; the default follows the graph, and
	-- `LYE_WORKERS` still names a number for a caller that wants one.
	local totalWork, criticalWork = 0, 0
	for _, unit in ipairs(scheduled.units) do
		totalWork += math.max(unit.weight, 1)
		criticalWork = math.max(criticalWork, unit.rank)
	end
	if os.getenv("LYE_WORKERS") == nil and criticalWork > 0 then
		local useful = math.ceil(totalWork / criticalWork)
		workers = math.min(workers, math.max(1, useful))
	end
	workers = math.min(workers, plan:count())
	if workers < 2 then return nil end

	local probeExport = timing.detailed() and timing.now() or 0
	local block, length = exportDeclarations(prepared.declared)
	if block == nil then return nil end
	if probeExport ~= 0 then timing.detail("check-export", probeExport, "bytes=%d", length) end

	local cacheModule = require("lye-lsp.cache")
	local prepassed = prepared.prepassed
	local isDetailed = timing.detailed()
	local threading = require("threading")
	-- What a worker says when its unit has published its interface: one word per unit in shared
	-- memory. A dependent's analysis needs the interface, not the producer's own checks, so the
	-- process that holds the plan releases the dependents as soon as the word is set — the same
	-- early release a one-process run makes from `Plan:interfaceReady`.
	local publishBlock = threading.shared((#scheduled.units + 1) * 8)
	local publishAddress = publishBlock:address()
	-- How many units are unfinished, for the workers to read: the last few units of a batch are
	-- the tail of a chain, and a collection there stalls the only unit that can run next for a
	-- walk over the whole arena. The garbage it would sweep is only what the last units left.
	local leftBlock = threading.shared(8)
	local leftAddress = leftBlock:address()
	local leftWord = threading.atomic(leftBlock)
	---@param value integer
	local function setLeft(value) leftWord:set(value) end
	setLeft(plan:left())
	-- What a worker is handed: the plan's units by identity, and where each member's file is. The
	-- texts are not sent. A worker reads the file of the unit it runs and of every module it
	-- requires, exactly as it does for a module no unit owns, so the batch's source is held once —
	-- in the process that read it — rather than once per state.
	-- The units that start the run's longest chain collect at a slower pace than the rest
	-- (`schedule.collectorPause`).
	local workerUnits = {} ---@type lye.check.WorkerUnit[]
	for _, unit in ipairs(scheduled.units) do
		local members = {} ---@type lye.schedule.Node[]
		for _, node in ipairs(unit.members) do
			members[#members + 1] = {
				id = node.id, kind = node.kind, weight = node.weight, path = node.path,
				owner = node.owner, scopeRoot = node.scopeRoot, isBuiltin = node.isBuiltin,
				files = node.files, isMissing = node.isMissing,
				text = shared.textKey(node.written or node.source or ""),
			}
		end
		workerUnits[#workerUnits + 1] = {
			id = unit.id, members = members, startsChain = scheduling.startsChain(unit, criticalWork),
		}
	end
	---@type lye.check.ThreadSetup
	local payload = {
		paths = paths,
		units = workerUnits,
		keysByPath = prepassed.keysByPath,
		batchByKey = scheduled.batchByKey,
		cachedFindings = scheduled.cachedFindings,
		unreadable = scheduled.unreadable,
		declarationAddress = block:address(),
		declarationLength = length,
		store = prepared.store,
		cacheRoot = cacheModule.root(),
		cacheVersion = cacheModule.codeVersion(),
		cacheEnabled = cacheModule.enabled(),
		publishAddress = publishAddress,
		leftAddress = leftAddress,
	}

	-- What the workers were not sent is not this process's to keep either. The parsed documents,
	-- their methods and the index records were the declaration phase's inputs; the schedule is
	-- built and the checks read their own files. Collecting them now is what keeps the process
	-- that started the workers from holding a second copy of the batch beside theirs.
	prepassed.parsedFiles = {}
	prepassed.methodLists = {}
	prepassed.filesByRoot = {}
	prepassed.methodsByRoot = {}
	prepassed.writtenByPath = {}
	prepassed.requiresByPath = {}
	prepassed.records = nil
	collectgarbage("collect")

	local started = timing.now()
	---@type lye.check.WorkerPool
	local pool = given or threading.pool(workers, runJob)

	---@param message string
	local function abandon(message)
		if ownsPool then pool:close() end
		block:release()
		publishBlock:release()
		leftBlock:release()
		timing.detail("check-threads-failed", started, "%s", message)
		return nil
	end

	-- Every worker reads the declarations once, before the plan hands out its first unit.
	local setups = {} ---@type lye.check.WorkerHandle[]
	for index = 1, workers do
		local handle = pool:run(payload, -1)
		if handle == nil then return abandon("a worker did not start") end
		setups[index] = handle
	end
	---@type table<string, lye.check.SetupMarks>
	local setupByWorker = {}
	---@type string[]
	local setupOrder = {}
	for index = 1, workers do
		local answer = setups[index]:join()
		if answer.ready ~= true then return abandon("a worker did not read the declarations") end
		if isDetailed and answer.setup and answer.worker then
			setupByWorker[answer.worker] = answer.setup
			setupOrder[#setupOrder + 1] = answer.worker
		end
	end
	timing.detail("check-workers", started, "workers=%d", workers)

	local found = {} ---@type table<string, lye.Report.Finding[]>
	local totals = { analyses = 0, hits = 0, loaded = 0, misses = 0, stored = 0 }
	---@type lye.check.WorkerJob[]
	local busy = {}
	local free = {}
	for index = 1, workers do free[index] = index end
	local active = 0
	local failure ---@type string?

	-- What each worker cost, when the run explains itself: what it was handed, how long it ran,
	-- what it spent reading and writing interfaces, and the largest heap it reached. A pool hands
	-- jobs to whichever state is free, so the counts are grouped by the name a state answers with.
	---@class lye.check.UnitEvent
	---@field sub number when the plan handed the unit out, on the run's clock
	---@field start number? when the worker began it
	---@field pub number? when the worker published its interface
	---@field ready number? when this process saw the publish word and released its dependents
	---@field done number? when the worker finished it

	--- A unit a worker is running: enough to see the publish word and account for the wait.
	---@class lye.check.WorkerJob
	---@field handle lye.check.WorkerHandle
	---@field unitId integer
	---@field submittedAt number
	---@field publishedAt number?

	---@class lye.check.WorkerTrace
	---@field worker string
	---@field units integer
	---@field busy number
	---@field joinMs number
	---@field loadMs number
	---@field saveMs number
	---@field loads integer
	---@field saves integer
	---@field analyses integer
	---@field hits integer
	---@field loaded integer
	---@field misses integer
	---@field stored integer
	---@field entryHits integer
	---@field absent integer
	---@field wrongText integer
	---@field wrongKey integer
	---@field corrupt integer
	---@field analyzeMs number
	---@field analyzeCount integer
	---@field publishMs number time from a unit's start to its interface being published
	---@field tailMs number time a unit ran after publishing, which an early release overlaps
	---@field peak number
	---@field number integer the order this state first answered in
	---@type table<string, lye.check.WorkerTrace>
	local traces = {}
	---@type string[]
	local traceOrder = {}
	---@param worker string
	local function traceOf(worker)
		local held = traces[worker]
		if held == nil then
			held = {
				worker = worker, units = 0, busy = 0, joinMs = 0, loadMs = 0, saveMs = 0,
				loads = 0, saves = 0, analyses = 0, hits = 0, loaded = 0, misses = 0, stored = 0,
				entryHits = 0, absent = 0, wrongText = 0, wrongKey = 0, corrupt = 0,
				analyzeMs = 0, analyzeCount = 0, publishMs = 0, tailMs = 0, peak = 0,
				number = #traceOrder + 1,
			}
			traces[worker] = held
			traceOrder[#traceOrder + 1] = worker
		end
		return held
	end
	if isDetailed then
		for _, worker in ipairs(setupOrder) do traceOf(worker) end
	end
	-- Which worker first worked each analysis key out, so a key read twice can be reported as a
	-- module another worker had already answered.
	local computedBy = {} ---@type table<string, string>
	local duplicates = {} ---@type string[]
	---@type table<integer, number>
	local unitCost = {}
	---@type table<integer, lye.check.UnitEvent>?
	local timeline = isDetailed and {} or nil
	---@param unit lye.schedule.Unit?
	local function depsOf(unit)
		if unit == nil then return "" end
		local ids = {} ---@type integer[]
		for id in pairs(unit.dependencies) do ids[#ids + 1] = id end
		table.sort(ids)
		return table.concat(ids, ",")
	end

	-- The publish word of each unit, and whether its dependents were released from it. The word is
	-- set by the worker after the interface is in the run's cache, so a dependent that reads it
	-- finds the entry the producer wrote.
	---@type table<integer, threading.Atomic>
	local publishFlag = {}
	---@type table<integer, boolean>
	local earlyReleased = {}
	local earlyCount = 0

	--- Release the dependents of every in-flight unit that has published its interface.
	local function releasePublished()
		for index = 1, workers do
			local job = busy[index]
			if job ~= nil and not earlyReleased[job.unitId] then
				local flag = publishFlag[job.unitId]
				if flag == nil then
					flag = threading.atomic(publishBlock, job.unitId * 8)
					publishFlag[job.unitId] = flag
				end
				if flag:get() ~= 0 then
					earlyReleased[job.unitId] = true
					earlyCount += 1
					job.publishedAt = timing.now()
					plan:interfaceReady(job.unitId)
				end
			end
		end
	end

	---@param slot integer
	---@param unitId integer
	local function submit(slot, unitId)
		local handle = pool:run(false, unitId, nil, publishAddress)
		if handle == nil then
			failure = "a worker did not take a unit"
			return false
		end
		busy[slot] = { handle = handle, unitId = unitId, submittedAt = timing.now() }
		active += 1
		return true
	end

	---@param slot integer
	local function take(slot)
		local job = busy[slot]
		busy[slot] = nil
		active -= 1
		local joined = timing.now()
		local answer = job.handle:join()
		local worker = answer.worker or "?"
		local trace = isDetailed and traceOf(worker) or nil
		local name = trace ~= nil and ("w" .. trace.number) or "w0"
		if isDetailed and timeline ~= nil then
			unitCost[job.unitId] = answer.elapsed or 0
			local event = timeline[job.unitId]
			if event == nil then
				event = { sub = job.submittedAt }
				timeline[job.unitId] = event
			end
			event.start = answer.startedAt
			event.pub = answer.publishedAt
			event.ready = job.publishedAt
			event.done = answer.endedAt
		end
		if isDetailed and trace ~= nil then
			trace.joinMs += timing.now() - joined
			trace.units += 1
			trace.busy += answer.elapsed or 0
			trace.loadMs += answer.loadMs or 0
			trace.saveMs += answer.saveMs or 0
			trace.loads += answer.loads or 0
			trace.saves += answer.saves or 0
			trace.entryHits += answer.entryHits or 0
			trace.absent += answer.absent or 0
			trace.wrongText += answer.wrongText or 0
			trace.wrongKey += answer.wrongKey or 0
			trace.corrupt += answer.corrupt or 0
			trace.analyzeMs += answer.analyzeMs or 0
			trace.analyzeCount += answer.analyzeCount or 0
			if answer.startedAt and answer.publishedAt and answer.endedAt then
				trace.publishMs += answer.publishedAt - answer.startedAt
				trace.tailMs += answer.endedAt - answer.publishedAt
			end
			trace.peak = math.max(trace.peak, answer.heap or 0)
			if (answer.elapsed or 0) >= 1000 and answer.slow then
				local unit = scheduled.units[job.unitId]
				local label = unit and unit.members[1] and (unit.members[1].path or unit.members[1].id) or "?"
				for _, entry in ipairs(answer.slow) do
					io.stderr:write(string.format(
						"lye timing: slow-module unit=%s took=%dms bytes=%d batch=%s path=%s\n",
						label, math.floor(entry.ms), entry.bytes, tostring(entry.batch), entry.path))
				end
			end
			for _, key in ipairs(answer.computed or {}) do
				local first = computedBy[key]
				if first == nil then
					computedBy[key] = name
				elseif first ~= name then
					if not computedBy["#" .. key] then
						computedBy["#" .. key] = first
						duplicates[#duplicates + 1] = key
					end
				end
			end
		end
		local delta = answer.delta
		if isDetailed and delta and trace ~= nil then
			trace.analyses += delta.analyses
			trace.hits += delta.hits
			trace.loaded += delta.loaded
			trace.misses += delta.misses
			trace.stored += delta.stored
		end
		totals.analyses += delta and delta.analyses or 0
		totals.hits += delta and delta.hits or 0
		totals.loaded += delta and delta.loaded or 0
		totals.misses += delta and delta.misses or 0
		totals.stored += delta and delta.stored or 0
		shared.noteComputed(answer.computed or {}, name)
		for _, entry in ipairs(answer.entries or {}) do
			local list = found[entry.path]
			if not list then
				list = {}
				found[entry.path] = list
			end
			list[#list + 1] = entry
		end
		plan:done(job.unitId)
		setLeft(plan:left())
		free[#free + 1] = slot
	end

	--- Hand every ready unit to a free worker.
	local function fill()
		while #free > 0 do
			local unit = plan:next()
			if not unit then break end
			local slot = table.remove(free)
			if slot == nil or not submit(slot, unit.id) then break end
		end
	end

	while failure == nil do
		fill()
		if failure ~= nil then break end
		if active == 0 then
			if plan:left() > 0 then failure = "the plan has units but none can start" end
			break
		end
		-- Wait for a worker to finish. A unit that published its interface releases its dependents
		-- while it still runs, so the ready queue is filled before the wait resumes.
		local slot = nil
		while slot == nil do
			releasePublished()
			fill()
			if failure ~= nil then break end
			for index = 1, workers do
				local job = busy[index]
				if job ~= nil and job.handle:done() then
					slot = index
					break
				end
			end
			if slot == nil then threading.sleep(1) end
		end
		if failure ~= nil then break end
		if slot ~= nil then take(slot) end
	end

	-- A failed run leaves its workers to be joined, so no thread is left holding a state.
	for index = 1, workers do
		local job = busy[index]
		if job ~= nil then pcall(job.handle.join, job.handle) end
	end
	local endedAt = timing.now()
	---@type table<string, lye.check.HeldNow>
	local heldByWorker = {}
	if isDetailed then
		for worker, trace in pairs(traces) do
			local setup = setupByWorker[worker]
			if setup then trace.peak = math.max(trace.peak, setup.heap) end
		end
		-- Every state is busy with one of these until all of them have answered, so the pool cannot
		-- hand two to one state while another's own report still waits.
		local reportBlock = threading.shared(8)
		---@type lye.check.ReportRequest
		local request = { reportAddress = reportBlock:address(), reportCount = workers }
		local handles = {} ---@type lye.check.WorkerHandle[]
		for _ = 1, workers do
			local handle = pool:run(false, -2, request)
			if handle ~= nil then handles[#handles + 1] = handle end
		end
		for _, handle in ipairs(handles) do
			local answer = handle:join()
			local where = answer.held
			if where and where.worker then heldByWorker[where.worker] = where end
		end
		reportBlock:release()
	end
	if ownsPool then pcall(pool.close, pool) end
	block:release()
	publishBlock:release()
	leftBlock:release()
	if failure ~= nil then return abandon(failure) end

	if isDetailed then
		-- What every worker was handed: the units by identity, each member's path and text digest,
		-- and the declarations in shared memory. The texts themselves stay here.
		local nodes = 0
		for _, unit in ipairs(scheduled.units) do nodes += #unit.members end
		local keyCount = 0
		for _ in pairs(prepassed.keysByPath) do keyCount += 1 end
		---@param bytes number
		local function kib(bytes)
			return string.format("%dKiB", math.floor(bytes / 1024))
		end
		timing.mark("check-threads-batch", endedAt, string.format(
			"units=%d nodes=%d paths=%d keys=%d declarations=%s work=%s critical=%s",
			#scheduled.units, nodes, #paths, keyCount, kib(length), kib(totalWork), kib(criticalWork)))
		local wall = endedAt - started
		local busyTotal = 0
		for _, trace in pairs(traces) do busyTotal += trace.busy end
		timing.mark("check-threads", endedAt, string.format(
			"workers=%d units=%d busy=%dms early=%d", workers, #scheduled.units,
			math.floor(busyTotal), earlyCount))
		if timeline ~= nil and os.getenv("LYE_TIMELINE") == "1" then
			for id, event in pairs(timeline) do
				local unit = scheduled.units[id]
				local label = unit and unit.members[1] and (unit.members[1].path or unit.members[1].id) or "?"
				io.stderr:write(string.format(
					"lye trace: unit=%d sub=%.0f start=%.0f pub=%.0f ready=%.0f done=%.0f deps=%s label=%s\n",
					id, event.sub - started, (event.start or 0) - started, (event.pub or 0) - started,
					(event.ready or 0) - started, (event.done or 0) - started,
					depsOf(unit), label))
			end
		end
		for _, worker in ipairs(traceOrder) do
			local trace = traces[worker]
			local where = heldByWorker[worker]
			local setup = setupByWorker[worker]
			io.stderr:write(string.format(
				"lye timing: worker-%d units=%d busy=%dms idle=%dms join=%dms loads=%d load=%dms saves=%d save=%dms"
					.. " analyses=%d hits=%d loaded=%d misses=%d stored=%d"
					.. " entries=%d absent=%d wrongText=%d wrongKey=%d corrupt=%d"
					.. " analyzes=%d analyze=%dms publish=%dms tail=%dms"
					.. " setup=%dms copy=%dms decode=%dms prepare=%dms"
					.. " heaps=%d/%d/%d/%dKiB"
					.. " heap=%dKiB collected=%dKiB peak=%dKiB"
					.. " modules=%d interfaces=%d docs=%d ran=%d\n",
				trace.number, trace.units, math.floor(trace.busy),
				math.floor(math.max(0, wall - trace.busy)),
				math.floor(trace.joinMs), trace.loads, math.floor(trace.loadMs), trace.saves,
				math.floor(trace.saveMs), trace.analyses, trace.hits, trace.loaded, trace.misses,
				trace.stored, trace.entryHits, trace.absent, trace.wrongText, trace.wrongKey,
				trace.corrupt, trace.analyzeCount, math.floor(trace.analyzeMs),
				math.floor(trace.publishMs), math.floor(trace.tailMs),
				math.floor(setup and setup.copyMs + setup.decodeMs + setup.prepareMs or 0),
				math.floor(setup and setup.copyMs or 0), math.floor(setup and setup.decodeMs or 0),
				math.floor(setup and setup.prepareMs or 0),
				math.floor(setup and setup.heapCopied or 0), math.floor(setup and setup.heapDecoded or 0),
				math.floor(setup and setup.heapPrepared or 0), math.floor(setup and setup.heapPrelude or 0),
				math.floor(where and where.heap or 0), math.floor(where and where.collected or 0),
				math.floor(trace.peak),
				where and where.modules or 0, where and where.interfaces or 0,
				where and where.documents or 0, where and where.unitsRan or 0))
		end
		local pathOf = {} ---@type table<string, string>
		for _, unit in ipairs(scheduled.units) do
			for _, node in ipairs(unit.members) do
				if node.path then pathOf[node.id] = node.path end
			end
		end
		local slow = {} ---@type { id: integer, ms: number, label: string }[]
		for id, ms in pairs(unitCost) do
			local member = scheduled.units[id] and scheduled.units[id].members[1]
			slow[#slow + 1] = { id = id, ms = ms,
				label = member and (member.path or member.id) or "?" }
		end
		table.sort(slow, function(a, b) return a.ms > b.ms end)
		for index = 1, math.min(8, #slow) do
			local entry = slow[index]
			io.stderr:write(string.format("lye timing: slow-unit-%d=%dms %s\n",
				index, math.floor(entry.ms), entry.label))
		end
		table.sort(duplicates)
		local detail = {}
		for _, key in ipairs(duplicates) do
			detail[#detail + 1] = string.format("%s(first w%s, %s)", key,
				computedBy[key] and computedBy[key]:sub(2) or "?",
				pathOf[key] or "unknown")
		end
		io.stderr:write(string.format("lye timing: check-threads-duplicates=%d%s\n", #duplicates,
			#duplicates > 0 and (" " .. table.concat(detail, " ")) or ""))
	end

	shared.stats.analyses += totals.analyses
	shared.stats.interfaces.hits += totals.hits
	shared.stats.interfaces.loaded += totals.loaded
	shared.stats.interfaces.misses += totals.misses
	shared.stats.interfaces.stored += totals.stored

	local isOk = run.report(paths, found, scheduled.unreadable, scheduled.cachedFindings,
		prepassed.sourcesByPath, reporter)
	timing.detail("check-threads", started, "workers=%d", workers)
	return isOk
end

return threaded
