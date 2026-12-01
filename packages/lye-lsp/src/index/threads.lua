--[[
	Reading a root's files in threads, for the language server.

	A check reads a project's files and exits, and forking is cheap there because the child starts
	with the modules and the definitions already read. A server runs for hours beside an editor:
	a fork copies the whole heap once per worker, and a workspace large enough to split is exactly
	the one whose heap is worth not copying. So the server reads its index in a small pool of
	threads instead. Each thread has a Lua state of its own, built when the pool is made, and the
	modules it requires stay loaded in it; a second workspace in the same session pays for reading
	files, not for starting a runtime.

	What crosses is copied, so a thread answers with plain records — the same tables `Index:record`
	makes — and the process that started it resolves their names and writes the entry. A file's
	plugins are the one thing a thread cannot see, because only the server knows which plugins read
	which package; `Declarations` only hands a root to the pool when it declares none, and a root
	that does is read in this process instead.

	`threading` is an ordinary dependency of the package, but a host that bundles lye may not carry
	it: every use is behind `pcall`, and a build that cannot start a thread reads its files here.
]]

local ffi = require("ffi")
local timing = require("lye-lsp.timing")
local parallel = require("lye-lsp.parallel")

local threads = {}

--- The most threads an index build uses. Two is enough to overlap the reads and parses of a big
--- root without multiplying the memory a session holds for a scan it does once.
local MAX_THREADS = 2

--- How many processors this machine has, or 4 when it will not say. `_SC_NPROCESSORS_ONLN` is 84
--- on Linux and Android, 58 on the BSDs and macOS.
local function cpuCount()
	for _, name in ipairs({ 84, 58 }) do
		local ok, value = pcall(function() return tonumber(ffi.C.sysconf(name)) end)
		if ok and value and value >= 1 then return value end
	end
	return 4
end

--- The pool the native module hands back, and the handle one submitted slice answers with: what
--- this file calls of them, and nothing more.
---@class lye.lsp.ThreadPool
---@field run fun(self: lye.lsp.ThreadPool, files: string[], kind: "workspace"|"package"): lye.lsp.ThreadHandle?
---@field close fun(self: lye.lsp.ThreadPool)

---@class lye.lsp.ThreadHandle
---@field join fun(self: lye.lsp.ThreadHandle): table<string, lye.lsp.IndexFile>, integer, number

---@type lye.lsp.ThreadPool?
local pool
---@type integer
local poolSize = 0
---@type boolean
local isMissing = false

--- How many threads an index build of this many files may use: the smaller of two and half the
--- machine, and none when a scan is too small to overlap.
---@param files integer
---@return integer
function threads.workers(files)
	if isMissing or files < 2 or not parallel.canThread() then return 1 end
	local half = math.floor(cpuCount() / 2)
	return math.max(1, math.min(MAX_THREADS, half, files))
end

--- Whether a pool can be made on this machine at all, without making one: the module is there and
--- the native library loads. Asked before a build plans around threads.
---@return boolean
function threads.available()
	if isMissing then return false end
	local ok, held = pcall(require, "threading")
	return ok and type(held) == "table"
end

--- What one thread does with its files: read and comment-lex each one, and answer with the
--- records and how many sources it read. It is the same work `Index:record` does; the thread's
--- own index exists so a record is made by the code the server uses, not a copy of it.
---@param files string[]
---@param kind "workspace"|"package"
---@return table<string, lye.lsp.IndexFile> records
---@return integer reads
---@return number heapKiB
local function readFiles(files, kind)
	local Index = require("lye-lsp.index")
	local index = Index.new({ kind = kind, parallel = false })
	local records, reads = {}, 0
	for _, path in ipairs(files) do
		local ok, record = pcall(index.record, index, path)
		if ok and record then
			records[path] = record
			reads += 1
		end
	end
	return records, reads, collectgarbage("count")
end

--- The pool, made when the first build wants one. A failure to make it is remembered: a host with
--- no native library and no bundled `threading` falls back to this process for the session rather
--- than failing every scan.
---@param count integer
local function getPool(count)
	if isMissing then return nil end
	if pool and poolSize == count then return pool end
	if pool then
		pcall(pool.close, pool)
		pool, poolSize = nil, 0
	end
	local ok, made = pcall(function()
		local threading = require("threading")
		return threading.pool(count, readFiles)
	end)
	if not ok or type(made) ~= "table" then
		isMissing = true
		return nil
	end
	---@cast made lye.lsp.ThreadPool
	pool, poolSize = made, count
	return pool
end

---@class lye.lsp.ThreadBuild
---@field isOk boolean
---@field workers integer
---@field reads integer
---@field heaps number[] the Lua heap each thread held when it answered, KiB
---@field records table<string, lye.lsp.IndexFile>? the files each thread read, by path

--- Read a root's files in this process's thread pool. The answer holds every file's record and
--- the bytes of each thread's state, which is what the session reports when it is asked what a
--- scan costs.
---@param paths string[]
---@param sizes table<string, integer>
---@param kind "workspace"|"package"
---@return lye.lsp.ThreadBuild
function threads.build(paths, sizes, kind)
	local workers = threads.workers(#paths)
	if workers <= 1 then return { isOk = false, workers = 0, reads = 0, heaps = {} } end
	local held = getPool(workers)
	if not held then return { isOk = false, workers = 0, reads = 0, heaps = {} } end

	-- The largest file goes onto the lightest slice, so no thread is handed twice what another is.
	local slices = {} ---@type string[][]
	local sliceBytes = {}
	for index = 1, workers do
		slices[index] = {}
		sliceBytes[index] = 0
	end
	local sorted = {}
	for _, path in ipairs(paths) do sorted[#sorted + 1] = path end
	table.sort(sorted, function(left, right)
		local leftSize, rightSize = sizes[left] or 0, sizes[right] or 0
		if leftSize ~= rightSize then return leftSize > rightSize end
		return left < right
	end)
	for _, path in ipairs(sorted) do
		local lightest = 1
		for index = 2, workers do
			if sliceBytes[index] < sliceBytes[lightest] then lightest = index end
		end
		slices[lightest][#slices[lightest] + 1] = path
		sliceBytes[lightest] += sizes[path] or 0
	end
	local used = {}
	for index = 1, workers do
		if #slices[index] > 0 then used[#used + 1] = slices[index] end
	end
	if #used < 2 then return { isOk = false, workers = 0, reads = 0, heaps = {} } end

	local started = timing.now()
	local handles = {} ---@type lye.lsp.ThreadHandle[]
	---@param index integer
	local function submit(index)
		local ok, handle = pcall(held.run, held, used[index], kind)
		if not ok or handle == nil then return false end
		handles[#handles + 1] = handle
		return true
	end
	local nextIndex = 1
	while nextIndex <= #used do
		if submit(nextIndex) then
			nextIndex += 1
		else
			-- Every thread is busy with a slice already handed over: join one before handing out
			-- another, which is what a pool without a blocking `run` asks a caller to do.
			if #handles == 0 then return { isOk = false, workers = 0, reads = 0, heaps = {} } end
			local first = assert(table.remove(handles, 1))
			local ok = pcall(first.join, first)
			if not ok then return { isOk = false, workers = 0, reads = 0, heaps = {} } end
		end
	end

	local merged, reads, heaps = {}, 0, {}
	while #handles > 0 do
		local handle = assert(table.remove(handles, 1))
		local ok, records, count, heap = pcall(handle.join, handle)
		if not ok or type(records) ~= "table" then
			return { isOk = false, workers = 0, reads = 0, heaps = {} }
		end
		for path, record in pairs(records) do merged[path] = record end
		reads += tonumber(count) or 0
		heaps[#heaps + 1] = tonumber(heap) or 0
	end
	timing.detail("index-threads", started, "workers=%d files=%d reads=%d", #used, #paths, reads)
	return { isOk = true, workers = #used, reads = reads, heaps = heaps, records = merged }
end

--- Stop every thread. A session that is going away does not need them, and a test that measures
--- the process it lives in should not carry a pool from the last one.
function threads.close()
	if pool then
		pcall(pool.close, pool)
		pool, poolSize = nil, 0
	end
end

return threads
