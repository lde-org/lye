--[[
	The first answer of a session, before any module of the file's `require` closure is known:
	the closure is worked out in the session's thread pool, in the order its requires force, and
	what each module comes to is written to the module cache. The analysis that follows then
	finds every module it asks for already answered.

	The workers use the very resolution this session would: each one deserialises the declaration
	views the server would hand the analyzer, resolves a unit's module files through the real
	`Modules:resolvePath`, and writes the record and cache entry the session would have written.
	A closure with a require cycle is left to the session when the opened file is one of its
	members: which member sees the cycle's placeholder first is the analysis order, and only the
	session has that.

	Nothing here decides an answer the session would not have made. If a worker cannot start, the
	closure is not worth the threads, or a step fails, the session's own resolution runs as it
	always did; the records already written are answers it may reuse, never ones it must.
]]

local ffi = require("ffi")
local fs = require("fs")
local cache = require("lye-lsp.cache")
local scheduling = require("lye-lsp.schedule")
local timing = require("lye-lsp.timing")
local parallel = require("lye-lsp.parallel")
local platform = require("lye-analyzer.platform")
local modulesPrelude = require("lye-lsp.modules.prelude")

local prewarm = {}

--- A closure smaller than this is cheaper to resolve in the session than to hand to a pool.
local MIN_MODULES = 16

--- How long the pool may take before the session stops waiting and resolves the rest itself.
local MAX_MS = 30000

--- Whether a session asked not to pre-warm, for a run that wants the sequential path.
local function isOn()
	return os.getenv("LYE_PREWARM") ~= "0"
end

--- The thread worker's function. It closes over nothing: the pool copies its upvalues into every
--- state, and a module name is the only thing it needs from this one.
---@param payload false|lye.prewarm.Setup
---@param unitId integer
local function runJob(payload, unitId)
	return require("lye-lsp.modules.prewarm_worker").run(payload, unitId)
end

---@param path string
local function uriOf(path)
	return "file://" .. path
end

--- The module cache key a file's answer is kept under, and the hash of its text. The key names
--- what the answer was read against, so an entry a previous session wrote is the answer only when
--- all of it is unchanged.
---@param lye lye.Server
---@param path string
---@param target lye.Target?
---@param targetDigest string
---@return string? key
---@return string? textHash
function prewarm.moduleKey(lye, path, target, targetDigest)
	local written = fs.read(path)
	if type(written) ~= "string" then return nil end
	local textHash = require("rapidhash").hex(written)
	local owner = lye:packageRoot(uriOf(path))
	if owner then lye.declarations:package(owner) end
	local plugin = require("lye-plugin")
	return cache.key("module", textHash, lye.annotationsDigest or "",
		(lye.packageDigests or {})[owner] or "", plugin.digest(lye:plugins(uriOf(path))), targetDigest), textHash
end

--- Whether the module cache already answers most of what the opened file needs: a warm session
--- resolves the closure from its entries as it types, and reading them again here would only copy
--- that work. Two direct modules with an entry this code version wrote are enough to say so.
---@param lye lye.Server
---@param direct string[]
---@param target lye.Target?
---@param targetDigest string
local function isWarm(lye, direct, target, targetDigest)
	local known = modulesPrelude.namedPreludeTypes(lye.prelude)
	local probes, held = 0, 0
	for _, path in ipairs(direct) do
		if probes >= 2 then break end
		local key, textHash = prewarm.moduleKey(lye, path, target, targetDigest)
		if key then
			probes += 1
			local entry = cache.load(key, known)
			if entry and entry.key == cache.codeVersion() and entry.text == textHash
				and type(entry.typeHash) == "string" then
				held += 1
			end
		end
	end
	return probes > 0 and held == probes
end

--- The names a view is read from, from every layer a view can have: the workspace's declarations,
--- the package's linked names, and what each open document declared.
---@param lye lye.Server
---@param root string the package root, or "" for a file in no package
local function layerNames(lye, root)
	local names = {} ---@type table<string, boolean>
	for name in pairs(lye.known or {}) do names[name] = true end
	local linked = lye.packageNames and lye.packageNames[root]
	if linked then
		for name in pairs(linked) do names[name] = true end
	end
	for _, declared in pairs(lye.declarations.open or {}) do
		for name in pairs(declared) do names[name] = true end
	end
	return names
end

--- A layered declaration view flattened into a plain table, so the serializer can write it: a
--- layer holds no keys of its own, and its answer for a name comes from the table below it.
---@param names table<string, boolean>
---@param view table<string, boolean|lye.Type>
local function flatten(names, view)
	local flat = {} ---@type table<string, boolean|lye.Type>
	for name in pairs(names) do flat[name] = view[name] end
	return flat
end

--- Resolve the closure of one document in a pool of threads and keep every module answer.
---@param lye lye.Server
---@param text string the document's text
---@param target lye.Target?
---@param targetDigest string
---@param direct string[] the module files the document requires directly
local function run(lye, text, target, targetDigest, direct)
	local started = timing.now()
	local documents = lye.server.documents

	-- The closure walk this session's own resolution would make, requiring by requiring. The edges
	-- are recorded as they resolve: a worker reads what this session would have resolved.
	local edges = {} ---@type table<string, table<string, boolean|string>>
	local nodes = {} ---@type table<string, lye.schedule.Node>
	local moduleInfo = {} ---@type table<string, lye.schedule.Node|false>
	---@param path string
		local function nodeOf(path)
		local held = moduleInfo[path]
		if held ~= nil then return held or nil end
		local source = fs.read(path)
		if type(source) ~= "string" then
			moduleInfo[path] = false
			return nil
		end
		local owner = lye:packageRoot(uriOf(path))
		local node = {
			id = path, kind = "module", path = path, source = source,
			owner = owner, scopeRoot = owner, weight = #source, isMissing = false,
		}
		nodes[path] = node
		moduleInfo[path] = node
		return node
	end
	---@param owner string? the package whose `target/` holds the module, when the walk knows it
	---@param name string
	---@param from string? the file the require is written in
		local function moduleAt(owner, name, from)
		from = from or owner
		local path = from and lye.declarations:moduleFile(name, uriOf(from)) or nil
		if path and not fs.read(path) then path = nil end
		local byName = from and edges[from] or nil
		if from and not byName then
			byName = {} ---@type table<string, boolean|string>
			edges[from] = byName
		end
		if from and byName then byName[name] = path or false end
		if not path then return nil end
		return nodeOf(path --[[@as string ]])
	end

	-- The roots are the files the document requires. The document itself is not one: its analysis
	-- is the session's, with the checks and the options an opened document is read with.
	local roots = {} ---@type lye.schedule.Node[]
	for _, path in ipairs(direct) do
		local node = nodeOf(path)
		if node then roots[#roots + 1] = node end
	end
	if #roots == 0 then return false end
	local graph = scheduling.graph(roots, moduleAt)
	local units = scheduling.units(graph)
	local plan = scheduling.plan(units)
	if #graph.nodes < MIN_MODULES or #units < 2 then return false end

	-- A file that is one of the closure's members is not this pre-warm's to read: a worker analyses
	-- it as a module where the session reads it as an open document, and the answers differ. Any
	-- open document is the same kind of exception.
	for _, node in ipairs(graph.nodes) do
		if node.path and documents and documents:get(uriOf(node.path)) then return false end
	end

	-- The declarations a worker reads each module against, and the digests that key its answers.
	lye.declarations:workspace()
	local rootsOf = {} ---@type table<string, string>
	local rootSet = {} ---@type table<string, boolean>
	for _, node in ipairs(graph.nodes) do
		local path = node.path
		if path then
			local root = lye:packageRoot(uriOf(path)) or ""
			rootsOf[path] = root
			if not rootSet[root] then
				rootSet[root] = true
				if root ~= "" then lye.declarations:package(root) end
			end
		end
	end
	local views, bases = {}, {}
	for root in pairs(rootSet) do
		local representative
		for path, held in pairs(rootsOf) do
			if held == root then representative = path break end
		end
		if representative then
			local uri = uriOf(representative)
			local names = layerNames(lye, root)
			views[root] = flatten(names, lye.declarations:view(uri))
			bases[root] = flatten(names, lye.declarations:base(uri))
		end
	end

	local packageDigests = {}
	for root in pairs(rootSet) do
		packageDigests[root] = (lye.packageDigests or {})[root] or ""
	end

	-- What a worker is handed besides the declarations: which file each name resolves to, the
	-- target, and the units the plan hands out. Plain data and type graphs only — the serializer
	-- carries no code and no server across.
	local workerUnits = {} ---@type { id: integer, members: { id: string, path: string }[] }[]
	for _, unit in ipairs(units) do
		local members = {} ---@type { id: string, path: string }[]
		for _, node in ipairs(unit.members) do
			if node.path then members[#members + 1] = { id = node.id, path = node.path } end
		end
		workerUnits[#workerUnits + 1] = { id = unit.id, members = members }
	end

	---@class lye.prewarm.Payload
	local payload = {
		views = views, bases = bases, edges = edges, rootsOf = rootsOf,
		packageDigests = packageDigests, annotationsDigest = lye.annotationsDigest or "",
		target = target, units = workerUnits,
	}
	local known = modulesPrelude.namedPreludeTypes(lye.prelude)
	local okBytes, bytes = pcall(require("lye-doc.serial").write, payload, known)
	if not okBytes or type(bytes) ~= "string" then return false end

	-- Two states is where this repository's own closure is worth the memory: the longest chain
	-- bounds the wait, so a third bought half a second and held another analysis arena at once.
	-- `LYE_WORKERS` still names a number for a caller that wants one.
	local workers = parallel.workers(#graph.nodes)
	if os.getenv("LYE_WORKERS") == nil then workers = math.min(workers, 2) end
	workers = math.min(workers, #units)
	if workers < 2 then return false end

	local okThreading, threading = pcall(require, "threading")
	if not okThreading or type(threading) ~= "table" then return false end

	local okPool, pool = pcall(threading.pool, workers, runJob)
	if not okPool or type(pool) ~= "table" then return false end
	local block = threading.shared(#bytes)
	ffi.copy(ffi.cast("char*", block:ptr()), bytes, #bytes)
	---@class lye.prewarm.Setup
	local setup = {
		address = block:address(), length = #bytes,
		cacheRoot = cache.root(), cacheVersion = cache.codeVersion(), cacheEnabled = cache.enabled(),
	}

	local free = {} ---@type integer[]
	for index = 1, workers do free[index] = index end
	local busy = {} ---@type { handle: lye.prewarm.Handle, unitId: integer }[]
	local active = 0
	local failure ---@type string?
	local deadline = started + MAX_MS

	---@param slot integer
	---@param unitId integer
	local function submit(slot, unitId)
		local handle = pool:run(false, unitId)
		if not handle then
			failure = "a worker did not take a unit"
			return false
		end
		busy[slot] = { handle = handle, unitId = unitId }
		active += 1
		return true
	end

	---@param slot integer
	local function take(slot)
		local job = busy[slot]
		busy[slot] = nil
		active -= 1
		local answer = job.handle:join()
		if type(answer) ~= "table" or answer.ok ~= true then
			failure = "a worker did not finish a unit"
			return
		end
		plan:done(job.unitId)
		free[#free + 1] = slot
	end

	local function fill()
		while #free > 0 do
			local unit = plan:next()
			if not unit then break end
			local slot = table.remove(free)
			if slot == nil or not submit(slot, unit.id) then break end
		end
	end

	-- A worker that fails throws out of `join`; the pool and its states are closed whatever
	-- happened, so a failed pre-warm leaves no thread holding an arena for the session's life.
	local isOk = pcall(function()
		local setups = {} ---@type lye.prewarm.Handle[]
		for _ = 1, workers do
			local handle = pool:run(setup, -1)
			if not handle then
				failure = "a worker did not start"
				return
			end
			setups[#setups + 1] = handle
		end
		for _, handle in ipairs(setups) do
			local answer = handle:join()
			if type(answer) ~= "table" or answer.ready ~= true then
				failure = "a worker did not read the declarations"
				return
			end
		end

		while failure == nil do
			fill()
			if failure ~= nil then break end
			if active == 0 then
				if plan:left() > 0 then failure = "the plan has units but none can start" end
				break
			end
			if timing.now() > deadline then
				failure = "the pool took too long"
				break
			end
			local slot = nil
			while slot == nil do
				fill()
				if failure ~= nil then break end
				for index = 1, workers do
					local job = busy[index]
					if job ~= nil and job.handle:done() then
						slot = index
						break
					end
				end
				if slot == nil then
					if timing.now() > deadline then
						failure = "the pool took too long"
						break
					end
					threading.sleep(1)
				end
			end
			if failure ~= nil then break end
			if slot ~= nil then take(slot) end
		end
	end)

	for index = 1, workers do
		local job = busy[index]
		if job ~= nil then pcall(job.handle.join, job.handle) end
	end
	pcall(pool.close, pool)
	block:release()
	if not isOk and failure == nil then failure = "a worker failed" end
	if failure ~= nil then
		timing.detail("prewarm-failed", started, "%s", failure)
		return false
	end
	timing.detail("prewarm", started, "workers=%d modules=%d units=%d", workers, #graph.nodes, #units)
	return true
end

--- Work the opened document's require closure out in parallel before its analysis starts, when
--- the module cache holds nothing for it yet. Answers whether the closure was kept; false means
--- the session's own resolution runs as it always did.
---@param lye lye.Server
---@param uri string
---@param text string the text the analysis is about to read
function prewarm.first(lye, uri, text)
	---@param reason string
	local function skip(reason)
		timing.detail("prewarm-skip", timing.now(), "%s", reason)
		return false
	end
	if not isOn() then return skip("off") end
	if lye.prewarming then return skip("already") end
	if not cache.enabled() then return skip("cache-off") end
	if parallel.inThread() then return skip("in-thread") end
	if not parallel.canThread() then return skip("no-threads") end
	local modules = lye.modules
	if next(modules.entries) ~= nil or modules.misses > 0 then return skip("warm-in-memory") end
	if not lye.server.documents or not lye.server.documents:get(uri) then return skip("no-document") end
	-- A configured plugin is code only this state has; a worker cannot ask it what it declares.
	local packages = require("lye-lsp.language.packages")
	local roots = lye.server.rootPaths or { lye.server.rootPath }
	for _, root in ipairs(roots) do
		if root and #packages.pluginConfig(lye, uriOf(root)) > 0 then return skip("plugins") end
	end

	local target = packages.target(lye, uri)
	local targetDigest = platform.digest(target)
	-- `moduleKey` asks the declarations for the package digests; the workspace is the first of them.
	lye.declarations:workspace()
	local names = scheduling.requiresOf(text)
	local direct = {} ---@type string[]
	for _, name in ipairs(names) do
		local path = lye.declarations:moduleFile(name, uri)
		if path and fs.read(path) then direct[#direct + 1] = path end
	end
	if #direct == 0 then return skip("no-direct") end
	if isWarm(lye, direct, target, targetDigest) then return skip("warm-cache") end

	lye.prewarming = true
	local ok, kept = pcall(run, lye, text, target, targetDigest, direct)
	lye.prewarming = nil
	if not ok then
		timing.detail("prewarm-failed", timing.now(), "%s", tostring(kept))
		return false
	end
	if kept ~= true then return skip("not-run") end
	return true
end

return prewarm
