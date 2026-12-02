--[[
	Headless checking.

	`check.files` composes the phases of one run: the pre-pass reads and lowers every file, the
	farm builds what a file is read against, the declaration phase resolves the batch's names, the
	scheduler plans the units, and the run phase executes them and reports what was found. Each
	phase is a module of its own; this one owns the order, the run's cache directory, and the
	public face a caller uses.

	A batch is read against itself before it is analysed: a name one file declares is not a typo in
	another. What that reading cost is kept between runs by content, plugins and code version, and
	the interfaces one analysis leaves are named against the batch so the next run or process reads
	them back as handles rather than as copies.
]]

local report = require("lye-lsp.report")
local timing = require("lye-lsp.timing")
local env = require("env")
local cache = require("lye-lsp.cache")
local shared = require("lye-lsp.check.shared")
local interface = require("lye-lsp.check.interface")
local prepass = require("lye-lsp.check.prepass")
local farm = require("lye-lsp.check.farm")
local declare = require("lye-lsp.check.declare")
local schedule = require("lye-lsp.check.schedule")
local run = require("lye-lsp.check.run")
local sourceCheck = require("lye-lsp.check.file")
local plugins = require("lye-lsp.check.plugins")
local expand = require("lye-lsp.check.expand")
local findings = require("lye-lsp.check.report")
local threaded = require("lye-lsp.check.threaded")

local check = {}

--- What this process has done so far; the counters are read after `check.files` returns.
function check.stats()
	return shared.stats
end

---@param path string
---@param elsewhere table<string, boolean|lye.Type>?
---@param modules table<string, { type: lye.Type? }>?
---@param reporter lye.Report?
---@param scopes table<string, table<string, boolean|lye.Type>>?
function check.file(path, elsewhere, modules, reporter, scopes)
	-- A single file is a run of its own: module resolution reads the filesystem again.
	plugins.beginRun()
	-- A file no active feature flag claims is not part of the program for this target: reading it
	-- would report on code a build never ships.
	if plugins.isInactiveFile(path) then return true end
	return sourceCheck.check(path, elsewhere, modules, reporter, scopes)
end

--- Every file a check with no paths named checks.
---@param root string
---@return string[]
function check.discover(root)
	return expand.discover(root)
end

--- The extensions the workspace's plugins claim.
---@param root string
---@return string[]
function check.extensions(root)
	return expand.extensions(root)
end

--- The files a list of arguments names, deduplicated.
---@param paths string[]
---@return string[]
function check.expand(paths)
	return expand.run(paths)
end

--- Check every file of a batch and report what was found. Returns whether the batch is clean.
--- `isExiting` says the process ends after this call, so its worker pool need not be torn down:
--- closing the states is a walk over their heaps that nothing after it can read.
---@param paths string[]
---@param reporter lye.Report?
---@param isExiting boolean?
---@return boolean
function check.files(paths, reporter, isExiting)
	-- A batch resolves each module name against the filesystem as it is now, not as an earlier
	-- run in this process found it.
	plugins.beginRun()
	-- A source file that is an inactive module of its package is left out of the run, the way a
	-- Rust module no `cfg` turns on is: nothing it contains is shipped, so nothing is reported.
	local active = {} ---@type string[]
	for _, path in ipairs(paths) do
		if not plugins.isInactiveFile(path) then active[#active + 1] = path end
	end
	paths = active
	local runStarted = shared.isScheduleDebug and timing.now() or 0
	-- Interfaces published early belong to the run that wrote them: a later run in this process
	-- writes its own, even under the same key.
	shared.publishedInterfaces = {}
	shared.notePublished = nil
	shared.holdsInterfaces = nil
	interface.reset()
	if shared.isScheduleDebug then
		shared.scheduleComputedBy = {}
		shared.scheduleComputedPath = {}
		shared.stats.schedule.computations = {}
		shared.stats.schedule.duplicates = 0
	end

	-- `--cold` must not reuse a previous run, but the workers of *this* run still share modules:
	-- without a common interface cache each of eight workers re-analyses the same libraries.
	-- A private directory gives the cold path intra-run sharing while keeping nothing afterwards.
	local previousRoot = cache.root()
	-- Whether this run reads a cache an earlier one kept. A cold run is given a private directory
	-- so its workers share what they work out, but nothing there is a previous answer and nothing
	-- is kept: the pre-pass is not asked of it.
	local isKept = cache.enabled()
	local runCache
	if not isKept then
		local dir = os.tmpname()
		os.remove(dir)
		if os.execute("mkdir -p " .. string.format("%q", dir)) then
			cache.setRoot(dir)
			cache.setEnabled(true)
			runCache = dir
		end
	end
	---@param ok boolean
	local function finish(ok)
		-- The version a cold run named was for its own entries only: a later run in this process
		-- hashes the code again rather than writing under a name it did not earn.
		if not isKept then cache.setVersion(nil) end
		if runCache then
			cache.setEnabled(false)
			cache.setRoot(previousRoot)
			os.execute("rm -rf " .. string.format("%q", runCache))
			runCache = nil
		elseif isKept then
			-- The entries this run wrote are what the next one reads: drop the oldest if this
			-- version's directory now holds more than its budget.
			cache.sweep()
		end
		return ok
	end

	-- A cold run names no version it could read an earlier answer under, and pays nothing to
	-- hash the code that would decide one.
	if not isKept then cache.setVersion("cold") end

	reporter = reporter or report.new()

	-- The pool the pre-pass and the units share: a state that has read the batch is warm for
	-- the analysis, and the process that starts it owns closing it however this returns.
	local pool, poolWorkers = threaded.openPool(paths, reporter)
	local isOk = false
	local sectionOk, sectionErr = pcall(function()
		local prepassed = prepass.run(paths, isKept, pool, poolWorkers)

		-- What an earlier run kept, when this one can read it: everything a file is read against,
		-- hashed, so an answer that is still the answer is reported without working it out again. A
		-- cold run reads nothing an earlier one wrote, so it asks nothing of the cache here.
		local store = nil ---@type lye.check.Store?
		if cache.enabled() then
			store = farm.Store.new(paths, prepassed.keysByPath, shared.docsByText, not isKept)
		end
		if store and isKept then
			---@type table<string, { text: string, key: string, diagnostics: lye.DiagnosticEntry[] }>
			local held = {}
			local missing = false
			for _, path in ipairs(paths) do
				local key = prepassed.keysByPath[path]
				local source = prepassed.sourcesByPath[path]
				-- A file that could not be read, or could not be parsed, is not one a run kept an
				-- answer for: it is checked, and the check reports what is wrong with it.
				local entry = type(source) == "string" and key and shared.docsByText[key]
				and store:hit(path, key, shared.packageOf(path))
				if not entry then
					missing = true
					break
				end
				held[path] = entry
			end
			-- Every file is what a previous run read: report what it found and analyse nothing. A
			-- single file that is not is enough to make this an ordinary run. The debug view skips
			-- this early answer so it can build and print the graph the warm schedule would use.
			if not missing and not shared.isScheduleDebug then
				local passed = true
				for _, path in ipairs(paths) do
					local source = prepassed.sourcesByPath[path] or ""
					if not findings.entries(reporter, path, source, held[path].diagnostics) then
						passed = false
					end
				end
				isOk = finish(passed)
				return
			end
		end

		-- The names the declarations are serialized under, built before `classes.declare` can add to
		-- the prepared definitions: a worker reads them against its own prelude, and both sides must
		-- name the same handles.
		shared.declarationNames()
		local declared = declare.run(paths, prepassed.parsedFiles, prepassed.methodLists,
			prepassed.filesByRoot, prepassed.methodsByRoot)
		local scheduled = schedule.run({
			paths = paths,
			sourcesByPath = prepassed.sourcesByPath,
			keysByPath = prepassed.keysByPath,
			writtenByPath = prepassed.writtenByPath,
			requiresByPath = prepassed.requiresByPath,
			store = store,
		})

		-- The batch is worked through by worker threads when there is more than one worth starting.
		-- The declarations cross once, serialized into shared memory; each worker reads them into its
		-- own arena and runs only the units its slice owns. A pool that cannot start returns nil, and
		-- this process runs the units itself.
		if not shared.isScheduleDebug then
			local fromThreads = threaded.run(paths, reporter, {
				declared = declared, store = store, prepassed = prepassed, scheduled = scheduled,
			}, pool, poolWorkers)
			if fromThreads ~= nil then
				isOk = finish(fromThreads)
				return
			end
		end

		-- No pool took the batch, so this process runs every unit and nothing it writes has another
		-- reader: a cold run's directory is this run's own. Its interface and finding entries exist
		-- only so a worker can read what another wrote, and writing them here would be paid for
		-- nobody. A warm store is kept for the runs after this one, so it still writes.
		if store and store.isCold then store.isShared = false end

		local ran = run.execute({
			paths = paths, units = scheduled.units, plan = scheduled.plan,
			declared = declared.declared, scopes = declared.scopes, store = store,
			batchByKey = scheduled.batchByKey, cachedFindings = scheduled.cachedFindings,
			unreadable = scheduled.unreadable, sourcesByPath = prepassed.sourcesByPath,
			keysByPath = prepassed.keysByPath, reporter = reporter,
		})
		if shared.isScheduleDebug and runStarted ~= 0 then
			local scheduleGraph = require("lye-lsp.schedule")
			local display = scheduleGraph.graph(scheduled.groupOrder, scheduled.moduleAt, true)
			local displayUnits = scheduleGraph.units(display)
			local ranks = {} ---@type table<string, integer>
			for _, unit in ipairs(scheduled.units) do
				for _, node in ipairs(unit.members) do ranks[node.id] = unit.rank end
			end
			require("lye-lsp.schedule_report").print({
				runStarted = runStarted, runEnded = timing.now(), cwd = shared.absolute(env.cwd()),
				graph = display, units = displayUnits, events = ran.unitEvents or {}, ranks = ranks,
				computed = shared.stats.schedule.computations, computedBy = shared.scheduleComputedBy,
				computedPath = shared.scheduleComputedPath, workerCount = 1,
			})
		end
		isOk = finish(ran.isOk)
	end)
	-- A check that ends the process leaves the pool to the kernel: closing four states measured
	-- 110 ms of a run that exits right after.
	if pool ~= nil and not isExiting then pcall(pool.close, pool) end
	if not sectionOk then error(sectionErr, 0) end
	return isOk
end

return check
