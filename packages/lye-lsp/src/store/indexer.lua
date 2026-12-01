--[[
	The eager indexer: freeze a workspace into its store, and keep it frozen as files change.

	The indexer reads the workspace's file list, drops every path whose record is already current
	(same text, same analysis digest) and hands the rest to short-lived worker threads. A worker
	takes a shard of a few files, builds one headless language state, freezes the shard and ends:
	the thread is joined when it finishes, and a joined state gives its whole heap back to the
	process. A long-lived worker accumulated every module and declaration it had ever read, which
	is what made an index of this repository peak at gigabytes; a shard is small enough that two
	states in flight stay bounded.

	Nothing here blocks the server's loop. `start` and `saved` build a batch and return; the idle
	tick polls the shards, joins the finished ones and starts the next, and a workspace whose
	records are all current starts no threads at all.
]]

local fs = require("fs")
local rapidhash = require("rapidhash")
local files = require("lye-lsp.store.files")
local facts = require("lye-lsp.store.facts")

local indexer = {}

--- One shard's work in a thread: a root and the paths it owns.
---@class lye.store.IndexJob
---@field root string
---@field paths string[]

---@class lye.store.Entry
---@field key string
---@field hash string
---@field interface string
---@field deps string[]
---@field failed boolean?

-- What a thread answers: the records it wrote, by path.
---@class lye.store.IndexAnswer
---@field entries table<string, lye.store.Entry>

-- One thread this process waits for.
---@class lye.store.Thread
---@field done fun(self: lye.store.Thread): boolean
---@field join fun(self: lye.store.Thread): unknown
---@field detach fun(self: lye.store.Thread)

-- What this process holds between ticks.
---@class lye.store.IndexBatch
---@field root string
---@field shards string[][]
---@field nextShard integer
---@field handles lye.store.Thread[]
---@field shardStarted table<lye.store.Thread, number>
---@field pathsByHandle table<lye.store.Thread, string[]>
---@field entries table<string, lye.store.Entry>
---@field count integer how many paths the batch is for
---@field savedPath string? the file a save started, when this batch is that save's first half
---@field oldInterface string?
---@field dependents string[]
---@field token string progress token
---@field startedAt number
---@field hasUnreached boolean?
---@field isDraining boolean?

local state = {
	server = nil, ---@type lye.Server?
	root = nil, ---@type string? the last root, for a save before a start
	batch = nil, ---@type lye.store.IndexBatch?
	queue = {}, ---@type lye.store.IndexBatch[]
	pending = {}, ---@type table<string, boolean>
	wrapped = false,
	resumeAt = {}, ---@type table<string, number>
}

-- How many shard threads may run at once, and how many files one shard holds. Two states of a
-- few files each are what keeps an index under a few hundred megabytes; a bigger shard saves a
-- session's preparation and costs its heap, which is the trade this bounds.
local DEFAULT_WORKERS = 1
local DEFAULT_SHARD = 24
-- What the whole process may reach before another shard is started. The indexer shares a process
-- with the server; a second state is worth starting only while the first leaves room for it, and
-- a host whose baseline is already high gets one shard at a time rather than an eviction.
local DEFAULT_RSS_MB = 520

local function workerCount()
	local set = tonumber(os.getenv("LYE_INDEX_WORKERS") or "")
	if set and set >= 0 then return math.floor(set) end
	return DEFAULT_WORKERS
end

local function shardSize()
	local set = tonumber(os.getenv("LYE_INDEX_SHARD") or "")
	if set and set >= 1 then return math.floor(set) end
	return DEFAULT_SHARD
end

--- The process's resident memory, in bytes, or 0 where the host cannot say.
local function resident()
	local timing = require("lye-lsp.timing")
	return (timing.rss() or 0) * 1024
end

--- Work a shard in this state. A record that cannot be written is said on stderr and left out of
--- the answer; the next start finds it stale.
---@param payload lye.store.IndexJob
---@return lye.store.IndexAnswer
function indexer.work(payload)
	-- Every analysis here leaves a tree and its rows for the collector, as a check's does.
	collectgarbage("setpause", 100)
	local session = facts.open(payload.root)
	local entries = {} ---@type table<string, lye.store.Entry>
	for _, path in ipairs(payload.paths) do
		local entry, err = facts.writeFile(payload.root, path, session)
		if entry then
			entries[path] = entry
			if (tonumber(os.getenv("LYE_INDEX_WORKERS") or "1") or 1) <= 1 then
				-- One writer means the manifest can be named per file: an interrupted or
				-- timed-out shard still leaves every record it finished readable.
				files.open(payload.root):merge({ [path] = entry })
			end
		else
			-- A failed file is named in the manifest with the hash of the text that failed: the
			-- indexer does not try it again until its text changes, and the router sends it to
			-- the engine meanwhile.
			io.stderr:write("lye index: " .. tostring(err) .. "\n")
			local text = fs.read(path)
			if type(text) == "string" then
				entries[path] = { key = "", hash = rapidhash.hex(text), interface = "", deps = {},
					failed = true }
			end
		end
	end
	return { entries = entries }
end

--- The module name a path's own file has, for the dependency order.
---@param root string
---@param path string
local function moduleName(root, path)
	local prefix = root:gsub("[/\\]+$", "") .. "/"
	if path:sub(1, #prefix) ~= prefix then return nil end
	local relative = path:sub(#prefix + 1):gsub("%.lua$", "")
	local name = relative:gsub("/init$", ""):gsub("[/\\]", ".")
	local pkg, rest = name:match("^packages%.([%w_%-]+)%.src%.(.+)$")
	if pkg then return pkg .. "." .. rest end
	name = name:gsub("^target%.([%w_%-]+)%.", "%1.")
	return name
end

--- The module names a text requires.
---@param text string
---@return string[]
local function requiredNames(text)
	local out = {}
	for name in text:gmatch("require%s*%(?%s*[\"']([%w_%.%-]+)[\"']%s*%)?") do
		out[#out + 1] = name
	end
	return out
end

--- Order files so a file's own dependencies are frozen before it: a later shard then reads the
--- interfaces an earlier one wrote instead of analysing them again.
---@param root string
---@param paths string[]
---@param sources table<string, string>
local function dependencyOrder(root, paths, sources)
	local byName = {} ---@type table<string, string>
	for _, path in ipairs(paths) do
		local name = moduleName(root, path)
		if name and byName[name] == nil then byName[name] = path end
	end
	local required = {} ---@type table<string, string[]>
	for _, path in ipairs(paths) do
		local list, seen = {}, {}
		for _, name in ipairs(requiredNames(sources[path] or "")) do
			local target = byName[name]
			if target and target ~= path and not seen[target] then
				seen[target] = true
				list[#list + 1] = target
			end
		end
		required[path] = list
	end
	local order = {} ---@type string[]
	local mark = {} ---@type table<string, integer>
	---@param path string
	local function visit(path)
		if mark[path] then return end
		mark[path] = 1
		for _, dep in ipairs(required[path] or {}) do visit(dep) end
		mark[path] = 2
		order[#order + 1] = path
	end
	for _, path in ipairs(paths) do visit(path) end
	return order
end

--- Send a progress notification, when the framework's connection can carry one.
---@param server lye.Host|lye.Server
---@param token string
---@param value table<string, unknown>
local function progress(server, token, value)
	local connection = server.server and server.server.connection
	if not connection or type(connection.notify) ~= "function" then return end
	pcall(connection.notify, connection, "$/progress", { token = token, value = value })
end

--- Whether a record for `path` is current for the text on disk, without reading the record: the
--- manifest says the key and the hash, and a record file is written whole before its entry is.
---@param root string
---@param store lye.store.Files
---@param path string
---@param entry lye.store.Entry?
---@param text string
local function isCurrent(root, store, path, entry, text)
	if not entry then return false end
	if entry.hash ~= rapidhash.hex(text) then return false end
	if entry.failed then return true end
	if entry.key ~= files.key(root, path, text) then return false end
	return fs.exists(store.dir .. "/" .. entry.key:sub(1, 2) .. "/" .. entry.key)
end

--- The paths under a root that need a record, with the texts already read for ordering.
---@param root string
---@param store lye.store.Files
---@return string[] missing
---@return string[] all
---@return table<string, string> sources
local function stalePaths(root, store)
	local check = require("lye-lsp.check")
	local all = check.discover(root)
	local manifest = store:manifest()
	local missing, sources = {}, {}
	for _, path in ipairs(all) do
		local text = fs.read(path)
		if type(text) == "string" then
			sources[path] = text
			if not isCurrent(root, store, path, manifest[path], text) then
				missing[#missing + 1] = path
			end
		end
	end
	return missing, all, sources
end

--- Split an ordered list into shards of at most `shardSize` files.
---@param paths string[]
local function shard(paths)
	local size = shardSize()
	local out = {} ---@type string[][]
	local current = {} ---@type string[]
	for _, path in ipairs(paths) do
		current[#current + 1] = path
		if #current >= size then
			out[#out + 1] = current
			current = {}
		end
	end
	if #current > 0 then out[#out + 1] = current end
	return out
end

--- Start one shard in a thread that ends when it does. A host that cannot start one runs the
--- shard here; the alternative is no index at all.
---@param batch lye.store.IndexBatch
---@param paths string[]
---@return lye.store.Thread?
local function spawnShard(batch, paths)
	local root = batch.root
	local ok, handle = pcall(function()
		local threading = require("threading")
		return threading.spawn(function()
			return require("lye-lsp.store.indexer").work({ root = root, paths = paths })
		end)
	end)
	if ok and handle then return handle end
	-- No thread could be started: the shard's files stay stale and a later window retries them.
	batch.hasUnreached = true
	return nil
end

--- Run as many shards as the worker bound allows.
---@param batch lye.store.IndexBatch
local function fill(batch)
	if batch.isDraining then return end
	local limit = workerCount()
	local set = tonumber(os.getenv("LYE_INDEX_RSS_MB") or "")
	local maxRss = (set and set >= 1 and set or DEFAULT_RSS_MB) * 1024 * 1024
	while #batch.handles < limit and batch.nextShard <= #batch.shards do
		if #batch.handles > 0 and resident() > maxRss then break end
		local paths = batch.shards[batch.nextShard]
		batch.nextShard += 1
		local handle = spawnShard(batch, paths)
		if handle then
			batch.handles[#batch.handles + 1] = handle
			batch.shardStarted[handle] = require("lye-lsp.timing").now()
			batch.pathsByHandle[handle] = paths
		end
	end
end

--- Make a batch for a list of paths, already ordered and split.
---@param root string
---@param paths string[]
---@param savedPath string?
---@param oldInterface string?
---@param dependents string[]
---@return lye.store.IndexBatch
local function makeBatch(root, paths, savedPath, oldInterface, dependents)
	local unique, list = {}, {}
	for _, path in ipairs(paths) do
		if not unique[path] then
			unique[path] = true
			list[#list + 1] = path
			state.pending[path] = true
		end
	end
	return {
		root = root, shards = shard(list), nextShard = 1, handles = {}, shardStarted = {},
		pathsByHandle = {}, entries = {},
		count = #list, startedAt = require("lye-lsp.timing").now(),
		savedPath = savedPath, oldInterface = oldInterface, dependents = dependents,
		token = "lye-index-" .. tostring(os.time()) .. "-" .. tostring(math.random(1, 1e9)),
	}
end

--- Begin a batch, or queue it behind the one in flight.
---@param batch lye.store.IndexBatch
local function enqueue(batch)
	if #batch.shards == 0 then return end
	if state.batch then
		state.queue[#state.queue + 1] = batch
		return
	end
	state.batch = batch
	if state.server then
		progress(state.server, batch.token, { kind = "begin", title = "Indexing", cancellable = false })
	end
	fill(batch)
end

--- Finish the batch in flight: merge what its threads wrote, name it in the manifest once, and
--- start the next one. A save whose file's interface changed adds its dependents now.
local function finishBatch()
	local batch = state.batch
	if not batch then return end
	local store = files.open(batch.root)
	store:merge(batch.entries)
	local savedPath = batch.savedPath
	if savedPath then
		local entry = batch.entries[savedPath]
		if entry and entry.interface ~= (batch.oldInterface or "") and #batch.dependents > 0 then
			local dependents = {} ---@type string[]
			for _, path in ipairs(batch.dependents) do
				if path ~= savedPath and not state.pending[path] then dependents[#dependents + 1] = path end
			end
			if #dependents > 0 then
				state.queue[#state.queue + 1] = makeBatch(batch.root, dependents, nil, nil, {})
			end
		end
	end
	for _, shardPaths in ipairs(batch.shards) do
		for _, path in ipairs(shardPaths) do state.pending[path] = nil end
	end
	if state.server then
		progress(state.server, batch.token, {
			kind = "end", message = string.format("%d files", batch.count),
		})
	end
	if batch.savedPath == nil and batch.hasUnreached then
		-- The window's budget ran out with files never reached. They stay stale and a later
		-- idle window reads the next slice; nothing is silently given up on.
		state.resumeAt[batch.root] = require("lye-lsp.timing").now() + 5000
	end
	state.batch = nil
	local next_ = table.remove(state.queue, 1)
	if next_ then
		state.batch = next_
		if state.server then
			progress(state.server, next_.token, { kind = "begin", title = "Indexing", cancellable = false })
		end
		fill(next_)
	end
end

--- Poll the shards in flight. Called from the server's idle tick; nil when nothing is running so
--- the idle handler's own delay stands, or a small delay while a batch still is.
---@return number?
function indexer.idle()
	local batch = state.batch
	if not batch then
		-- A window that did not reach every file leaves the rest stale; the next window starts
		-- after a pause, one shard at a time, until each file has a record or a real failure.
		local root = state.root
		local at = root and state.resumeAt[root] or nil
		if root and at and require("lye-lsp.timing").now() >= at then
			state.resumeAt[root] = nil
			local store = files.open(root)
			local missing, _, sources = stalePaths(root, store)
			if #missing > 0 then
				enqueue(makeBatch(root, dependencyOrder(root, missing, sources)))
				return 10
			end
		end
		if #state.queue > 0 then
			local next_ = assert(table.remove(state.queue, 1))
			state.batch = next_
			if state.server then
				progress(state.server, next_.token, { kind = "begin", title = "Indexing", cancellable = false })
			end
			fill(next_)
			return 10
		end
		return nil
	end
	local setTotal = tonumber(os.getenv("LYE_INDEX_TOTAL_MS") or "")
	local totalLimit = setTotal and setTotal >= 1 and setTotal or 60000
	local elapsed = require("lye-lsp.timing").now() - batch.startedAt
	if elapsed > totalLimit then
		-- The work window is over: stop starting shards and let the one in flight finish, so its
		-- thread is joined and its heap goes back. Files nobody reached stay stale for the next
		-- window. A shard that never finishes is the watchdog's business, not this deadline's.
		batch.isDraining = true
	end
	local finished = {} ---@type lye.store.Thread[]
	local remaining = {} ---@type lye.store.Thread[]
	local set = tonumber(os.getenv("LYE_INDEX_SHARD_MS") or "")
	local limitMs = set and set >= 1 and set or 180000
	local now = require("lye-lsp.timing").now()
	for _, handle in ipairs(batch.handles) do
		local startedAt = batch.shardStarted[handle] or now
		if handle:done() then
			finished[#finished + 1] = handle
		elseif now - startedAt > limitMs then
			-- A file whose analysis or position answers never come back must not hold the index
			-- for ever. The thread is let go, the shard's finished records stand, and the paths
			-- it did not reach are found stale by the next start.
			io.stderr:write(string.format("lye index: a shard ran %dms; leaving it\n",
				math.floor(now - startedAt)))
			batch.hasUnreached = true
			pcall(handle.detach, handle)
			batch.shardStarted[handle] = nil
			batch.pathsByHandle[handle] = nil
		else
			remaining[#remaining + 1] = handle
		end
	end
	batch.handles = remaining
	for _, handle in ipairs(finished) do
		batch.shardStarted[handle] = nil
		batch.pathsByHandle[handle] = nil
		local ok, answer = pcall(handle.join, handle)
		if ok and type(answer) == "table" then
			local held = answer --[[@as lye.store.IndexAnswer]]
			-- A shard is named in the manifest as soon as its thread ends, so an index that is
			-- interrupted leaves the work it did usable rather than unreachable bytes.
			local wrote = {} ---@type table<string, lye.store.Entry>
			for path, entry in pairs(held.entries or {}) do
				batch.entries[path] = entry
				wrote[path] = entry
			end
			if next(wrote) ~= nil then files.open(batch.root):merge(wrote) end
		end
	end
	fill(batch)
	if #batch.handles == 0 and (batch.nextShard > #batch.shards or batch.isDraining) then
		if batch.nextShard <= #batch.shards then batch.hasUnreached = true end
		batch.nextShard = #batch.shards + 1
		finishBatch()
		return state.batch and 10 or 5000
	end
	return 10
end

--- Poll from the idle tick the session already installs, without replacing it.
---@param server lye.Host|lye.Server
local function installIdle(server)
	if state.wrapped then return end
	local connection = server.server and server.server.connection
	if not connection then return end
	local previous = connection.onIdle
	connection:setIdleHandler(function()
		local delay = previous and previous()
		local mine = indexer.idle()
		if mine and (type(delay) ~= "number" or delay > mine) then return mine end
		return delay
	end)
	state.wrapped = true
end

--- Whether a record for `path` is being built.
---@param path string
---@return boolean
function indexer.pending(path)
	path = files.pathOf(path)
	return state.pending[path] == true
end

--- Whether the indexer has work in flight or queued.
---@return boolean
function indexer.active()
	return state.batch ~= nil or #state.queue > 0
end

--- Index a workspace root in the background. Every path whose record is already current is left
--- alone; only the rest is read.
---@param server lye.Host|lye.Server
---@param root string
---@return boolean
function indexer.start(server, root)
	root = root:gsub("[/\\]+$", "")
	if workerCount() == 0 then return false end
	if state.batch and state.batch.root == root then return false end
	state.server, state.root = server, root
	local store = files.open(root)
	installIdle(server)
	local missing, all, sources = stalePaths(root, store)
	if #missing == 0 then
		if server then
			progress(server, "lye-index-" .. tostring(os.time()), {
				kind = "end", message = string.format("%d files up to date", #all),
			})
		end
		return false
	end
	enqueue(makeBatch(root, dependencyOrder(root, missing, sources)))
	return true
end

--- A file was saved: read it again, then the files whose stored analysis read it, when its
--- interface changed.
---@param server lye.Host|lye.Server
---@param uri string
---@return boolean
function indexer.saved(server, uri)
	if workerCount() == 0 then return false end
	local path = files.pathOf(uri)
	state.server = state.server or server
	local root = state.root
	if not root then
		root = server.server and type(server.server.rootFor) == "function" and server.server:rootFor(uri) or nil
		root = root or path:match("^(.*)/[^/]+$") or "."
		state.root = root
	end
	installIdle(server)
	local store = files.open(root)
	local entry = store:manifest()[path]
	local dependents = store:dependents(path)
	enqueue(makeBatch(root, { path }, path, entry and entry.interface or "", dependents))
	return true
end

--- Join what is in flight and forget the work. A thread that is still running is detached: the
--- process is ending or the session is resetting, and nothing waits for its answer.
function indexer.close()
	local batch = state.batch
	if batch then
		for _, handle in ipairs(batch.handles) do pcall(handle.detach, handle) end
		batch.handles = {}
	end
	for _, queued in ipairs(state.queue) do queued.handles = {} end
	state.batch, state.queue = nil, {}
	state.pending = {}
end

--- Forget the root: a test, or a session that closes its workspace.
function indexer.reset()
	indexer.close()
	state.server, state.root = nil, nil
	state.resumeAt = {}
end

return indexer
