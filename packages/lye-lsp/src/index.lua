--[[
	The declarations of a root's files, kept between runs.

	Every file of a workspace is comment-lexed for its annotations and the classes and aliases it
	declares, once, and the answer is written as one cache entry: the annotations of each file, the
	locations and declaration lines of the types it writes, and the namespace they resolve to. A
	later session reads that entry instead of reading every source file, and asks each file's
	metadata — size and modification time — whether its part of the answer is still its own. Only a
	file whose metadata moved is read again.

	Nothing read from an entry is code, and an entry that is missing, corrupt, older than the schema
	or written by other code is a miss rather than an error: the caller builds the index again.

	A package root gets an entry of the same shape for the files linked into its `target/`: what a
	document there can `require`. It depends on those links and their contents alone, never on the
	workspace entry.
]]

local fs = require("fs")
local cache = require("lye-lsp.cache")
local timing = require("lye-lsp.timing")
local entryHelpers = require("lye-lsp.index.entry")
local parallelIndex = require("lye-lsp.index.parallel")
local threadIndex = require("lye-lsp.index.threads")
local lifecycle = require("lye-lsp.index.lifecycle")

local sep = string.sub(package.config, 1, 1)

---@class lye.lsp.IndexAnnotation
---@field tag string
---@field name string?
---@field text string?
---@field type string?
---@field typeText string?
---@field start integer
---@field stop integer
---@field typeStart integer?
---@field typeStop integer?
---@field nameStart integer?
---@field nameStop integer?

---@class lye.lsp.IndexLocation
---@field uri string
---@field start integer
---@field stop integer

---@class lye.lsp.IndexType
---@field location lye.lsp.IndexLocation
---@field lines string

--- What a session keeps of a file once its entry is on disk: enough to tell whether the file
--- moved, where its types are written and whether it is a definition.
---@class lye.lsp.IndexRecord
---@field hash string
---@field size integer
---@field mtime number
---@field isDefinition boolean
---@field types table<string, lye.lsp.IndexType>

--- A file's whole record, as an entry is built and written.
---@class lye.lsp.IndexFile : lye.lsp.IndexRecord
---@field annotations lye.lsp.IndexAnnotation[]
---@field pluginAnnotations lye.lsp.IndexAnnotation[]? the classes and aliases its plugins declare
---@field methods lye.WorkspaceMethod[]

---@class lye.lsp.IndexEntry
---@field schema integer
---@field root string
---@field codeVersion string
---@field annotationsDigest string
---@field linkDigest string? the files and their hashes, for a package entry
---@field files table<string, lye.lsp.IndexFile>
---@field known table<string, boolean|lye.Type>? each name the root declares, resolved

---@class lye.lsp.IndexOptions
---@field kind "workspace"|"package"? what a root is when a call does not say
---@field read fun(path: string): string? the source of a file, injectable for counting
---@field stat fun(path: string): fs.Stat? the metadata of a file
---@field log fun(note: string)? where a cap is reported instead of stderr
---@field max integer? how many files to index at most
---@field parallel boolean? false makes every build serial, whatever the file count
---@field threads boolean? read the root in the session's thread pool; a server sets this
---@field canFork boolean? whether a build may fork; by default the platform and `parallel` decide
---@field workers integer? how many processes a build may use
---@field minBytes integer? the source bytes below which a build stays serial; 0 forks on file count alone
---@field fork fun(): integer? process creation, injectable for a test that counts or refuses it
---@field onShard fun(slice: lye.parallel.Slice, index: integer): string? a test hook
---@field declarations fun(path: string, source: string, annotations: lye.doc.File?): lye.doc.File[]? what the file's plugins declare
---@field base lye.doc.Namespace? the definitions every class is read through
---@field thin boolean? once an entry is on disk, keep only each file's `IndexRecord` in memory
--- "fail" makes a child end without a record; "short" makes it write one that does not read.

---@class lye.lsp.Index
---@field options lye.lsp.IndexOptions
---@field kind_ "workspace"|"package"
---@field read fun(path: string): string?
---@field stat fun(path: string): fs.Stat?
---@field entry_ lye.lsp.IndexEntry? the entry last adopted, until it is thinned
---@field root_ string? the root of the entry last adopted
---@field files_ table<string, lye.lsp.IndexRecord>? each file of the entry last adopted
---@field known_ table<string, boolean|lye.Type>? what the entry last adopted declares
---@field digest_ string? the annotations digest of the entry last adopted
---@field linkDigest_ string? the link digest of the entry last adopted, for a package
---@field record fun(self: lye.lsp.Index, path: string): lye.lsp.IndexFile? the record one file is read into
---@field typeLocations_ table<string, lye.lsp.IndexType>? where each type the entry declares is written
---@field stats_ { index: number, built: integer, loaded: integer, files: integer, reads: integer, workers: integer, fellBack: integer, threadHeaps: number[]? }
local Index = {}
Index.__index = Index
local SCHEMA = entryHelpers.SCHEMA
Index.SCHEMA = SCHEMA

---@param options lye.lsp.IndexOptions?
---@return lye.lsp.Index
function Index.new(options)
	options = options or {}
	return setmetatable({
		options = options,
		kind_ = options.kind or "workspace",
		read = options.read or fs.read,
		stat = options.stat or fs.stat,
		stats_ = { index = 0, built = 0, loaded = 0, files = 0, reads = 0, workers = 0, fellBack = 0,
			threadHeaps = nil },
	}, Index)
end

--- A cap the caller asked for is said out loud, with what it left behind, rather than silently
--- trimming what the root declares.
---@param note string
---@param self lye.lsp.Index
function Index:notice(note)
	local log = self.options.log
	if log then
		log(note)
		return
	end
	io.stderr:write("lye index: " .. note .. "\n")
	io.stderr:flush()
end

--- The key an entry for `root` is written under. A package entry names its kind, so a workspace
--- index and a package index of the same directory do not overwrite each other.
---@param root string
---@param kind "workspace"|"package"?
---@param self lye.lsp.Index
function Index:key(root, kind)
	root = entryHelpers.normalize(root)
	if (kind or self.kind_) == "package" then
		return cache.key("index", tostring(SCHEMA), "package", root, cache.codeVersion())
	end
	return cache.key("index", tostring(SCHEMA), root, cache.codeVersion())
end

---@param opts { max: integer? }?
---@param self lye.lsp.Index
function Index:cap(opts)
	local max = (opts and opts.max) or self.options.max
	if max and max > 0 then return math.floor(max) end
	local set = tonumber(os.getenv("LYE_INDEX_MAX_FILES") or "")
	if set and set > 0 then return math.floor(set) end
	return nil
end

--- The Lua files of a root, in path order. A workspace leaves out `target/` — it mirrors other
--- packages and would be walked many times over — and a name beginning with `.` is a directory no
--- walk enters and not a module the workspace reads.
---@param root string
---@param kind "workspace"|"package"
---@param max integer?
---@return string[]
---@param self lye.lsp.Index
function Index:scan(root, kind, max)
	local dir = kind == "package" and (root .. sep .. "target") or root
	local paths = {} ---@type string[]
	if not fs.isdir(dir) then return paths end
	---@param name string
	local function workspaceIgnore(name) return entryHelpers.isHidden(name) or name == "target" end
	local ignore = kind == "package" and entryHelpers.isHidden or workspaceIgnore
	for path in fs.scan(dir, "**/*.lua", {
		absolute = true,
		followSymlinks = kind == "package",
		ignore = ignore,
	}) do
		paths[#paths + 1] = path
	end
	table.sort(paths)
	if max and #paths > max then
		local found = #paths
		for index = #paths, max + 1, -1 do paths[index] = nil end
		self:notice(string.format("cap %d files, %d found, %d left unindexed under %s", max, found,
			found - max, dir))
	end
	return paths
end

--- Build the entry for a root by reading every file it has. A large root is read by several
--- processes when this machine can fork; each shard's records come back through the cache's own
--- serializer and are merged here, so no decoded type graph crosses a process boundary. Nothing
--- is written; `save` is the caller saying the answer is worth keeping, and it writes once.
---@param root string
---@param opts lye.lsp.IndexOptions? `kind`, `max`, and the fork options for a test
---@return lye.lsp.IndexEntry
---@param self lye.lsp.Index
function Index:build(root, opts)
	opts = opts or {}
	local started = timing.now()
	root = entryHelpers.normalize(root)
	local kind = opts.kind or self.kind_
	self.kind_ = kind
	local entry = { schema = SCHEMA, root = root, codeVersion = cache.codeVersion(), files = {} }
	local paths = self:scan(root, kind, self:cap(opts))
	local readsBefore = self.stats_.reads
	local workers, fellBack = 1, 0
	local isShared = false
	-- A server reads its roots in its own thread pool: forking would copy a session's heap once
	-- per worker, for a scan it does once. A caller that injected a reader, a stat or a fork is a
	-- test counting what a build does, and is kept on the path it asked for.
	local threaded = opts.threads
	if threaded == nil then threaded = self.options.threads end
	if threaded and (opts.read or opts.stat or opts.fork or opts.onShard
		or opts.declarations or self.options.declarations
		or opts.parallel or self.options.parallel) then
		threaded = false
	end
	if threaded then
		local sizes = entryHelpers.sizesOf(paths, self.stat)
		local built = threadIndex.build(paths, sizes, kind)
		if built.isOk then
			for path, record in pairs(built.records or {}) do entry.files[path] = record end
			workers, isShared = built.workers, true
			self.stats_.threadHeaps = built.heaps
			self.stats_.reads += built.reads
		else
			-- A pool this host cannot start, or a thread that failed: the root is read here. A
			-- scan that answers is worth more than one that is split.
			workers, fellBack = 1, 0
		end
	end
	local maySplit, sizes = false, nil
	if not threaded then maySplit, sizes = self:parallelWanted(paths, opts) end
	if maySplit then
		local isOk, used, failed = self:buildShards(entry, root, paths, sizes or {}, opts)
		if isOk then
			workers, fellBack, isShared = used, failed, true
		else
			-- A split that cannot answer the whole root is no answer: the entry is built again
			-- from the files, never merged from the shards that happened to arrive.
			entry.files = {}
			workers, fellBack = 1, failed
		end
	end
	if not isShared then
		for _, path in ipairs(paths) do
			local record = self:record(path)
			if record then entry.files[path] = record end
		end
	end
	entry.annotationsDigest = entryHelpers.digestOf(entry)
	if kind == "package" then entry.linkDigest = entryHelpers.linkDigestOf(entry) end
	entry.known = entryHelpers.knownOf(entry, self.options.base)
	self:adopt(entry)
	self.stats_.built += 1
	self.stats_.workers += workers
	self.stats_.fellBack += fellBack
	self.stats_.index += timing.now() - started
	timing.mark("index", started, string.format("built=1 loaded=0 files=%d reads=%d workers=%d%s",
		entryHelpers.countFiles(entry), self.stats_.reads - readsBefore, workers,
		fellBack > 0 and (" fellBack=" .. fellBack) or ""))
	return entry
end

--- The entry last adopted, whole; nil once it was thinned.
---@param self lye.lsp.Index
function Index:entry()
	return self.entry_
end

--- The files the current entry holds, each with its hash, metadata and types.
---@param self lye.lsp.Index
---@return table<string, lye.lsp.IndexRecord>
function Index:files()
	return self.files_ or {}
end

--- Every file's whole record, what it annotates included: the entry in memory while it is whole,
--- the one on disk once it was thinned. Only a lookup of what a file annotates needs this, and that
--- is rare enough to read the entry back for.
---@param self lye.lsp.Index
---@return table<string, lye.lsp.IndexFile>
function Index:fullFiles()
	if self.entry_ then return self.entry_.files end
	local root = self.root_
	local held = root and self:open(root, { kind = self.kind_ }) or nil
	return held and held.files or {}
end

---@param path string
---@param self lye.lsp.Index
function Index:file(path)
	local files = self.files_
	return files and files[path] or nil
end

--- Each name the root declares, resolved to the type it stands for.
---@param self lye.lsp.Index
---@return table<string, boolean|lye.Type>
function Index:known()
	return self.known_ or {}
end

--- Where each class or alias of the root is written.
---@param self lye.lsp.Index
function Index:typeLocations()
	return self.typeLocations_ or {}
end

--- What every file of the root annotates, as the workspace digest a module is keyed on.
---@param self lye.lsp.Index
function Index:digest()
	return self.digest_ or ""
end

--- What a package's links are, as the digest a module of that package is keyed on.
---@param self lye.lsp.Index
function Index:linkDigest()
	return self.linkDigest_
end

---@param path string
---@param self lye.lsp.Index
function Index:isDefinition(path)
	local record = self:file(path)
	return record ~= nil and record.isDefinition == true
end

--- `index` is the milliseconds spent reading and validating entries, the rest are counts: how
--- often an entry was built, how often one was read and trusted, how many files it holds, how many
--- source files were read, how many processes the builds used, and how many shards a failed child
--- left to this process.
---@param self lye.lsp.Index
function Index:stats()
	local held = self.stats_
	return {
		index = held.index,
		built = held.built,
		loaded = held.loaded,
		files = held.files,
		reads = held.reads,
		workers = held.workers,
		fellBack = held.fellBack,
		threadHeaps = held.threadHeaps,
	}
end

Index.record = lifecycle.record
Index.adopt = lifecycle.adopt
Index.sync = lifecycle.sync
Index.refresh = lifecycle.refresh
Index.load = lifecycle.load
Index.open = lifecycle.open
Index.save = lifecycle.save
Index.thin = lifecycle.thin
Index.update = lifecycle.update
Index.parallelBytes = parallelIndex.parallelBytes
Index.parallelWanted = parallelIndex.parallelWanted
Index.parallelWorkers = parallelIndex.parallelWorkers
Index.workShard = parallelIndex.workShard
Index.buildShards = parallelIndex.buildShards

return Index
