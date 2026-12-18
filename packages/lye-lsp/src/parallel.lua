--[[
	Running a batch of files in several processes.

	A check reads a project's worth of tables and exits when it is done, and one file's diagnostics
	do not depend on another's analysis once the names the whole batch is read against are known:
	they depend on what the batch declares and on what the modules the file requires come to. So the
	files are handed out in groups across as many processes as the machine has cores, and this
	module gives back what they found in the order one process would have found it.

	`fork` is the cheap way to get those processes: a child starts with the definitions, the parsed
	annotations and the JIT's traces already made, where starting another `lye` would read all of it
	again. Windows has none, so the batch runs in one process there.
]]

local ffi = require("ffi")

local parallel = {}

pcall(ffi.cdef, [[
	int fork(void);
	int waitpid(int pid, int *status, int options);
	int getpid(void);
	void _exit(int status);
	long sysconf(int name);
	int pipe(int *fds);
	long read(int fd, void *buf, unsigned long count);
	long write(int fd, const void *buf, unsigned long count);
	int close(int fd);
]])

--- Whether this machine can run a batch in several processes. The symbol is looked up rather than
--- assumed, the way every other call to a symbol some systems do not have is.
local HAS_FORK = ffi.os ~= "Windows" and pcall(function() return ffi.C.fork end)

local requestedWorkers = nil

--- This process's pid, which names the files a batch's workers write their findings to.
local PID = 0
do
	local ok, value = pcall(function() return ffi.C.getpid() end)
	if ok then PID = tonumber(value) or 0 end
end

--- As many processors as the machine will admit to, and 4 when it will not say.
local function cpuCount()
	-- _SC_NPROCESSORS_ONLN: 84 on Linux and Android, 58 on the BSDs and macOS.
	for _, name in ipairs({ 84, 58 }) do
		local ok, value = pcall(function() return tonumber(ffi.C.sysconf(name)) end)
		if ok and value and value >= 1 then return value end
	end
	return 4
end

--- Whether this machine can fork at all. A caller that does something other than checking files —
--- building an index, say — asks before it plans for more than one process.
---@return boolean
function parallel.canFork()
	return HAS_FORK
end

--- Name the worker count for this run, as `--jobs` does on the command line.
---@param count integer?
---@return nil
function parallel.setWorkers(count)
	requestedWorkers = count
end

--- As many processors as this machine will admit to.
---@return integer
function parallel.cores()
	return cpuCount()
end

--- 600 MB total and 250 MB per worker: a fork starts from the parent's signed layer, and each
--- worker then builds one chunk's analysis. This caps an eight-core machine at two check workers
--- by default; the measurement that chose it saw a 633 MB total PSS under a 2.5 GB process cap.
local DEFAULT_CHECK_MEMORY_MB = 600
local DEFAULT_CHECK_WORKER_MB = 250

--- The most forked check shards this many files is worth. A check defaults to the machine's
--- processors, capped at eight and by the memory budget (`LYE_CHECK_MEMORY_MB` /
--- `LYE_CHECK_WORKER_MB`, 600/250 by default): workers share the parent's prepared state but each
--- copy-on-write child collects its own heap, so core count alone is not a safe default.
--- `LYE_WORKERS`/`--jobs` still names an exact count.
---@param files integer
---@return integer
function parallel.checkWorkers(files)
	if not HAS_FORK then return 1 end
	local explicit = requestedWorkers or tonumber(os.getenv("LYE_WORKERS") or "")
	if explicit and explicit >= 1 then return math.max(1, math.min(explicit, files)) end
	local budget = tonumber(os.getenv("LYE_CHECK_MEMORY_MB") or "") or DEFAULT_CHECK_MEMORY_MB
	local perWorker = tonumber(os.getenv("LYE_CHECK_WORKER_MB") or "") or DEFAULT_CHECK_WORKER_MB
	local budgeted = math.max(1, math.floor(budget / math.max(perWorker, 1)))
	return math.max(1, math.min(files, cpuCount(), 8, budgeted))
end

--- One record's field: a tab or a newline inside a message — or a path, which is only ever as odd
--- as a file name can be — would otherwise end the field or the line early.
---@param text string
---@class lye.parallel.Group
---@field files string[]
---@field sizes integer[] how many bytes each file is, parallel to `files`
---@field bytes integer

--- What one process was handed.
---@class lye.parallel.Slice
---@field files string[]
---@field bytes integer
---@field out string where its findings are written
---@field pid integer? the process that took it, when one was forked for it
---@field ranInParent boolean? whether this process ran the slice itself, after a child failed or because it kept it

--- Wait for one child and say what it ended with: its exit code, or nothing when a signal ended it.
---@param pid integer
local function waitFor(pid)
	local status = ffi.new("int[1]")
	while true do
		local waited = ffi.C.waitpid(pid, status, 0)
		if waited == pid then
			-- The low byte carries a signal in place of an exit code.
			if status[0] % 256 ~= 0 then return nil end
			return math.floor(status[0] / 256) % 256
		end
		-- EINTR: a signal arrived, and the child is still the one being waited for.
		if waited == -1 and ffi.errno() ~= 4 then return nil end
	end
end

--- The status of a child that has ended, for a caller that started it itself.
parallel.waitFor = waitFor

--- Hand the groups out to as many slices as there are workers. A group is the unit a worker's
--- module cache works in — a package's files resolve one another and read the same linked names —
--- so it stays whole when it fits; a group larger than one worker's share of the batch is split
--- into pieces in the order its files were written, because one package holding most of the batch
--- is what leaves every other worker waiting for it. The largest piece goes onto the lightest
--- slice, so no worker is handed twice what another was.
---@param groups lye.parallel.Group[]
---@param workers integer
---@param outOf (fun(index: integer): string?)? where each slice's answer is written, the check batch's own files when a caller does not say
local function splitWork(groups, workers, outOf)
	local total = 0
	for _, group in ipairs(groups) do total += group.bytes end
	local share = math.max(math.floor(total / workers), 1)

	local pieces = {}
	for _, group in ipairs(groups) do
		local files, bytes = {}, 0
		for index, path in ipairs(group.files) do
			local size = group.sizes and group.sizes[index] or 0
			if #files > 0 and bytes + size > share then
				pieces[#pieces + 1] = { files = files, bytes = bytes }
				files, bytes = {}, 0
			end
			files[#files + 1] = path
			bytes += size
		end
		if #files > 0 then pieces[#pieces + 1] = { files = files, bytes = bytes } end
	end

	local slices = {} ---@type lye.parallel.Slice[]
	for index = 1, workers do
		slices[index] = { files = {}, bytes = 0, out = outOf and outOf(index) or "" }
		-- A file left over from a run this pid happens to repeat would read as this run's result.
		os.remove(slices[index].out)
	end
	table.sort(pieces, function(a, b) return a.bytes > b.bytes end)
	for _, piece in ipairs(pieces) do
		local lightest = assert(slices[1])
		for index = 2, workers do
			local candidate = assert(slices[index])
			if candidate.bytes < lightest.bytes then lightest = candidate end
		end
		for _, path in ipairs(piece.files) do lightest.files[#lightest.files + 1] = path end
		lightest.bytes += piece.bytes
	end
	for _, slice in ipairs(slices) do table.sort(slice.files) end
	return slices
end

--- Hand the groups out as slices, for a caller that writes something other than diagnostics — an
--- index record, say — and runs the slices itself.
parallel.splitWork = splitWork

--- Run a slice's work in a forked child, and the slice this process keeps while the children run.
--- `work` writes wherever the slice says its answer goes and returns whether it did. A child that
--- ends with anything but success leaves its slice to this process, which runs it again: a caller
--- that merges what the children wrote never sees a missing shard.
---@param slices lye.parallel.Slice[]
---@param work fun(slice: lye.parallel.Slice, index: integer, isChild: boolean): boolean
---@param spawn (fun(): integer?)? process creation, injectable for a test that watches or refuses it
---@return integer workers how many processes ran a slice
---@return integer fellBack how many slices a failed child left to this process
function parallel.dispatch(slices, work, spawn)
	spawn = spawn or function()
		if not HAS_FORK then return nil end
		return ffi.C.fork()
	end

	-- Everything this process has buffered goes out before a copy of it exists, so a child that
	-- writes cannot echo it a second time.
	io.stdout:flush()
	io.stderr:flush()

	local started = 0
	for index = 2, #slices do
		local slice = slices[index]
		if #slice.files == 0 then break end
		local pid = spawn()
		if pid == 0 then
			-- The child. It must not come back: returning would run the rest of this process's
			-- work a second time, in a process the parent is not watching. A slice that throws is
			-- a failed child, so the parent runs it again rather than this process continuing.
			local ok, done = pcall(work, slice, index, true)
			ffi.C._exit(ok and done and 0 or 2)
		end
		if pid and pid > 0 then
			slice.pid = pid
			started += 1
		else
			-- No fork: the rest of the slices are this process's to run.
			break
		end
	end

	local fellBack = 0
	-- The slice this process keeps is worked while the children run, so no core sits idle.
	for index, slice in ipairs(slices) do
		if not slice.pid and #slice.files > 0 then
			slice.ranInParent = true
			work(slice, index, false)
		end
	end

	for index, slice in ipairs(slices) do
		if slice.pid then
			if waitFor(slice.pid) ~= 0 then
				-- A worker that could not write its record leaves its files to this process.
				fellBack += 1
				slice.ranInParent = true
				work(slice, index, false)
			end
		end
	end
	return 1 + started, fellBack
end

--- Fork `workers` processes and hand each one a claim reader over a pipe of indices
--- 0..count-1, largest work first when the caller ordered them. Every process claims one
--- index at a time until the pipe is empty; results are merged by path by the caller, so
--- scheduling cannot change output order.
---@param count integer
---@param workers integer
---@param work fun(worker: integer, isChild: boolean, claim: fun(): integer?, count: integer): boolean
---@param spawn (fun(): integer?)? process creation, injectable for tests
---@return integer workers how many processes ran work
---@return integer fellBack failed children the caller must recover
function parallel.dispatchClaims(count, workers, work, spawn)
	if count <= 0 then return 0, 0 end
	workers = math.max(1, math.min(workers, count))
	spawn = spawn or function()
		if not HAS_FORK then return nil end
		return ffi.C.fork()
	end
	io.stdout:flush()
	io.stderr:flush()
	local fds = ffi.new("int[2]")
	if ffi.C.pipe(fds) ~= 0 then error("parallel: cannot create claim pipe", 0) end
	local readfd, writefd = tonumber(fds[0]), tonumber(fds[1])
	local tokens = ffi.new("uint32_t[?]", count)
	for index = 0, count - 1 do tokens[index] = index end
	local data = ffi.cast("uint8_t*", tokens)
	local total = count * 4
	local written = 0
	while written < total do
		local wrote = tonumber(ffi.C.write(writefd, data + written, total - written))
		if wrote ~= nil and wrote > 0 then
			written = written + wrote
		elseif wrote == -1 and ffi.errno() == 4 then
			-- EINTR: retry the write.
		else
			ffi.C.close(readfd); ffi.C.close(writefd)
			error("parallel: cannot write claim tokens", 0)
		end
	end

	---@return fun(): integer?
	local function makeClaim()
		local token = ffi.new("uint32_t[1]")
		local bytes = ffi.cast("uint8_t*", token)
		return function()
			local got = 0
			while got < 4 do
				local n = tonumber(ffi.C.read(readfd, bytes + got, 4 - got))
				if n ~= nil and n > 0 then
					got = got + n
				elseif n == 0 then
					return nil
				elseif n == -1 and ffi.errno() == 4 then
					-- EINTR: retry the read.
				else
					return nil
				end
			end
			return tonumber(token[0])
		end
	end

	local started = 0
	local pids = {}
	for index = 2, workers do
		local pid = spawn()
		if pid == 0 then
			ffi.C.close(writefd)
			local claim = makeClaim()
			local ok, done = pcall(work, index, true, claim, count)
			ffi.C.close(readfd)
			ffi.C._exit(ok and done and 0 or 2)
		elseif pid and pid > 0 then
			pids[#pids + 1] = pid
			started = started + 1
		else
			break
		end
	end
	ffi.C.close(writefd)
	local localOk, localDone = pcall(work, 1, false, makeClaim(), count)
	ffi.C.close(readfd)
	local fellBack = 0
	for index = 1, #pids do
		if waitFor(assert(pids[index])) ~= 0 then fellBack = fellBack + 1 end
	end
	if not localOk then error(localDone, 0) end
	if localDone == false then error("parallel: parent worker failed", 0) end
	return 1 + started, fellBack
end

return parallel
