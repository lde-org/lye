--[[
	Building a root across processes: whether a build is worth splitting, how many workers it
	may use, and how the shards' records come back.
]]

local ffi = require("ffi")
local parallel = require("lye-lsp.parallel")
local cache = require("lye-lsp.cache")
local entryHelpers = require("lye-lsp.index.entry")
local shardFiles = require("lye-lsp.index.shard")

local MIN_PARALLEL_FILES = 64
local MIN_PARALLEL_BYTES = 4 * 1024 * 1024
local MAX_WORKERS = 8

local parallelIndex = {}

--- The least source a build must hold for a split to be worth it. `minBytes = 0` in a test or a
--- benchmark forks on file count alone, and so does `LYE_INDEX_PARALLEL=1` — the escape hatch for a
--- workspace where this measurement does not hold.
---@param opts lye.lsp.IndexOptions
---@param self lye.lsp.Index
function parallelIndex.parallelBytes(self, opts)
	local least = opts.minBytes
	if least == nil then least = self.options.minBytes end
	if least ~= nil then return math.max(least, 0) end
	local set = os.getenv("LYE_INDEX_PARALLEL")
	if set == "1" or set == "on" then return 0 end
	return MIN_PARALLEL_BYTES
end

--- Whether a build of this root should be split across processes: enough files and enough source
--- behind them for the fork to pay for itself, a machine that has `fork`, and nothing that said no.
--- `LYE_INDEX_PARALLEL=0` forces one process, `=1` forks on file count alone, and unset follows the
--- measured byte gate.
---@param paths string[]
---@param opts lye.lsp.IndexOptions
---@return boolean wanted whether the build should be split
---@return table<string, integer>? sizes the bytes each file is, given along with a yes
---@param self lye.lsp.Index
function parallelIndex.parallelWanted(self, paths, opts)
	local wanted = opts.parallel
	if wanted == nil then wanted = self.options.parallel end
	if wanted == false then return false end
	local set = os.getenv("LYE_INDEX_PARALLEL")
	if set == "0" or set == "off" then return false end
	if #paths < MIN_PARALLEL_FILES then return false end
	local canFork = opts.canFork
	if canFork == nil then canFork = self.options.canFork end
	if canFork == nil then canFork = ffi.os ~= "Windows" and parallel.canFork() end
	if canFork ~= true then return false end
	-- Statting every file is the one thing a build that stays serial must not pay for, so the
	-- bytes are only asked for once the cheap gates have said the split is at least possible.
	local sizes, bytes = entryHelpers.sizesOf(paths, self.stat)
	if bytes < self:parallelBytes(opts) then return false end
	return true, sizes
end

--- How many processes a build of this many files may use.
---@param paths string[]
---@param opts lye.lsp.IndexOptions
---@param self lye.lsp.Index
function parallelIndex.parallelWorkers(self, paths, opts)
	local wanted = opts.workers or self.options.workers
	if wanted and wanted >= 1 then
		return math.max(1, math.min(math.floor(wanted), MAX_WORKERS, #paths))
	end
	return math.max(1, math.min(parallel.cores(), MAX_WORKERS, #paths))
end

--- Work one shard: read its files and write their records where the parent reads them. The same
--- function runs in a child and in this process, so a shard a child abandoned is simply done
--- again. A test hook may make a child fail before it writes, or write a short record and claim
--- success, which is the two ways a shard can be lost.
---@param slice lye.parallel.Slice
---@param index integer
---@param isChild boolean
---@param hook fun(slice: lye.parallel.Slice, index: integer): string?
---@param self lye.lsp.Index
function parallelIndex.workShard(self, slice, index, isChild, hook)
	if isChild and hook then
		local mode = hook(slice, index)
		if mode == "fail" then return false end
		if mode == "short" then return cache.writeWhole(slice.out, "LYE1short") end
	end
	local files, reads = {}, 0
	for _, path in ipairs(slice.files) do
		local record = self:record(path)
		if record then
			files[path] = record
			reads += 1
		end
	end
	return shardFiles.writeShard(slice, files, reads)
end

--- Build a root's files across processes and fill `entry` from their records, sorted by path. A
--- shard that ends without a record is worked again here; anything else strange gives up on the
--- split rather than merging part of a root.
---@param entry lye.lsp.IndexEntry
---@param root string
---@param paths string[]
---@param sizes table<string, integer>
---@param opts lye.lsp.IndexOptions
---@return boolean isOk
---@return integer workers how many processes ran a shard
---@return integer fellBack how many shards this process had to take over
---@param self lye.lsp.Index
function parallelIndex.buildShards(self, entry, root, paths, sizes, opts)
	local workers = self:parallelWorkers(paths, opts)
	local groups = entryHelpers.groupsOf(root, paths, sizes)
	local token = string.format("%d-%d-%d", parallel.pid(), os.time(), math.random(1, 1000000000))
	local dir = shardFiles.recordDirectory()
	local slices = parallel.splitWork(groups, workers, function(index)
		return string.format("%s/%s-%d.rec", dir, token, index)
	end)
	local hook = opts.onShard or self.options.onShard
	---@param slice lye.parallel.Slice
	---@param index integer
	---@param isChild boolean
	local function work(slice, index, isChild)
		return self:workShard(slice, index, isChild, hook)
	end
	local started, failed = parallel.dispatch(slices, work, opts.fork or self.options.fork)

	local merged, reads = {}, 0
	for index, slice in ipairs(slices) do
		if #slice.files > 0 then
			local shard = shardFiles.readShard(slice)
			if not shard and not slice.ranInParent then
				-- A child that claimed a record did not leave one that reads: its shard is this
				-- process's to do, the way a child that ended badly already was.
				failed += 1
				slice.ranInParent = true
				work(slice, index, false)
				shard = shardFiles.readShard(slice)
			end
			if not shard then
				for _, later in ipairs(slices) do os.remove(later.out) end
				return false, 1, failed + 1
			end
			-- A shard this process worked counted its reads as it read; a child's are only in the
			-- record it left.
			if not slice.ranInParent then reads += math.floor(tonumber(shard.reads) or 0) end
			for path, record in pairs(shard.files) do merged[path] = record end
		end
	end
	self.stats_.reads += reads

	-- Sorted by path, so a split build and a serial one produce the same entry.
	local sorted = {}
	for path in pairs(merged) do sorted[#sorted + 1] = path end
	table.sort(sorted)
	for _, path in ipairs(sorted) do entry.files[path] = merged[path] end
	return true, started, failed
end


return parallelIndex
