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
]])

--- Whether this machine can run a batch in several processes. The symbol is looked up rather than
--- assumed, the way every other call to a symbol some systems do not have is.
local HAS_FORK = ffi.os ~= "Windows" and pcall(function() return ffi.C.fork end)

--- This process's pid, which names the files a batch's workers write their findings to.
-- Whether this state is a thread of a check that split its batch. A thread cannot fork — its
-- process already has several states, and a child would inherit only this one — so a check that
-- runs inside one does its work here. Set once by the worker before it reads anything.
local inThread = false

--- Say this state is a worker thread of a check. Every later `workers` answers one.
---@param value boolean
function parallel.setInThread(value)
	inThread = value
end

--- Whether this state is a worker thread.
---@return boolean
function parallel.inThread()
	return inThread
end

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
function parallel.canFork()
	return HAS_FORK
end

--- The part of `threading.native.api` this program reads. The C struct is typed as plain cdata
--- across a module boundary, so the one field that answers whether a compiled program exports
--- its modules gets a declared shape here.
---@class lye.lsp.NativeApi: ffi.cdata*
---@field preload unknown? the preload entry `lde_preload` names, nil when the binary exports none

--- Whether a thread's own Lua state could load this program's modules. From source, `package.path`
--- names every module; in an `lde compile`d program they live behind `lde_preload`, which the
--- threading library resolves when it loads. A binary that exports nothing leaves the pointer nil,
--- and its pool waits for a thread that has already died, so this answers before a pool is made
--- rather than after it hangs.
---@return boolean
function parallel.canThread()
	if package.searchpath and package.searchpath("lye-lsp.check", package.path) ~= nil then
		return true
	end
	local ok, native = pcall(require, "threading.native")
	if not ok or type(native) ~= "table" then return false end
	---@type lye.lsp.NativeApi?
	local api = native.api
	return api ~= nil and api.preload ~= nil
end

--- This process's pid, which names the files a forked worker writes.
function parallel.pid()
	return PID
end

--- As many processors as this machine will admit to.
function parallel.cores()
	return cpuCount()
end

--- The most worker threads a batch of this many files is worth splitting across, or 1 for this
--- process. Below a handful of files a thread costs more than it saves; `LYE_WORKERS` names the
--- number when a caller wants one, and `LYE_WORKERS=1` keeps the work here.
---@param files integer
function parallel.workers(files)
	if inThread then return 1 end
	local wanted = tonumber(os.getenv("LYE_WORKERS") or "")
	if wanted and wanted >= 1 then return math.max(1, math.min(wanted, files)) end
	if files < 8 then return 1 end
	-- Four is where a thread's own interfaces stop being the run's memory bill on this repository:
	-- six finished the self-check faster but held 1.7 GiB, four held 1.27 GiB for 0.9 s more.
	-- The old process pool started eight; a state is much heavier than a forked child.
	return math.max(1, math.min(cpuCount(), 4, files))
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
---@param outOf (fun(index: integer): string?)? where each slice's answer is written; the check
--- batch's own files when a caller does not say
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
		local lightest = slices[1]
		for index = 2, workers do
			if slices[index].bytes < lightest.bytes then lightest = slices[index] end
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
---@param spawn fun(): integer? process creation, injectable for a test that watches or refuses it
---@return integer workers how many processes ran a slice
---@return integer fellBack how many slices a failed child left to this process
function parallel.dispatch(slices, work, spawn)
	spawn = spawn or function() return ffi.C.fork() end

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
			-- work a second time, in a process the parent is not watching.
			ffi.C._exit(work(slice, index, true) and 0 or 2)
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

return parallel
