--[[
	Reading, adopting and bringing an index entry back in line with the files on disk.
]]

local doc = require("lye-doc")
local rapidhash = require("rapidhash")
local methodIndex = require("lye-lsp.method_index")
local timing = require("lye-lsp.timing")
local cache = require("lye-lsp.cache")
local sourceHelpers = require("lye-lsp.index.source")
local entryHelpers = require("lye-lsp.index.entry")

local lifecycle = {}

-- More than this share of a root's files changing in one go makes a rebuild cheaper than editing
-- the entry file by file. At least one changed file is always an update: a three-file root where
-- two files changed is a rebuild, but one changed file is not.
local REBUILD_SHARE = 0.1

--- Read and comment-lex one file: its hash and metadata, what it annotates, where its classes and
--- aliases are written. The source is dropped before the next file is read.
---@param path string
---@return lye.lsp.IndexFile?
---@param self lye.lsp.Index
function lifecycle.record(self, path)
	local source = self.read(path)
	if type(source) ~= "string" then return nil end
	self.stats_.reads += 1
	local isOk, parsed = pcall(doc.parse, source)
	local record = {
		hash = rapidhash.hex(source), annotations = {}, pluginAnnotations = {},
		types = {}, methods = {},
	}
	if isOk then
		---@cast parsed lye.doc.File
		record.isDefinition = parsed.isDefinition
		sourceHelpers.appendAnnotations(record.annotations, parsed.annotations)
		sourceHelpers.collectTypes(record.types, path, source, parsed.annotations)
		record.methods = methodIndex.scan(source, parsed.annotations)
	end
	-- What the file's plugins declare is part of what the workspace knows. The callback is the
	-- caller's, because only it knows which plugins read this package; an index that does not get
	-- one records the source's own annotations alone.
	if isOk and self.options.declarations then
		local ok, files = pcall(self.options.declarations, path, source, parsed)
		if ok and type(files) == "table" then
			for _, file in ipairs(files) do
				sourceHelpers.appendAnnotations(record.pluginAnnotations, file.annotations or {})
			end
		end
	end
	local held = self.stat(path)
	-- A stat's fields are integers, which on this runtime are cdata: the cache writes numbers.
	record.size = held and tonumber(held.size) or #source
	record.mtime = held and tonumber(held.modifyTime) or 0
	record.isDefinition = record.isDefinition == true
	return record
end

---@param entry lye.lsp.IndexEntry
---@param self lye.lsp.Index
function lifecycle.adopt(self, entry)
	self.entry_ = entry
	self.root_ = entry.root
	self.typeLocations_ = entryHelpers.typesOf(entry)
	if type(entry.known) ~= "table" then entry.known = entryHelpers.knownOf(entry, self.options.base) end
	self.files_ = entry.files
	self.known_ = entry.known
	self.digest_ = entry.annotationsDigest
	self.linkDigest_ = entry.linkDigest
	local files = 0
	for _ in pairs(entry.files) do files += 1 end
	self.stats_.files = files
end

--- Keep only each file's `IndexRecord` once the entry is on disk. What a file annotates and the
--- methods it declares are what `known` and the digests were made from, and both are already made;
--- a change reads the entry back from disk before it edits it (`update`), and a lookup of an
--- annotation reads it back too (`fullFiles`). In this repository that is about 14 MiB of a
--- session's heap, for the workspace and its package together. An index not asked to be thin, or
--- whose entry could not be written, keeps the whole entry.
---@param self lye.lsp.Index
function lifecycle.thin(self)
	local entry = self.entry_
	if not entry or not self.options.thin then return end
	local records = {} ---@type table<string, lye.lsp.IndexRecord>
	for path, file in pairs(entry.files) do
		records[path] = {
			hash = file.hash, size = file.size, mtime = file.mtime,
			isDefinition = file.isDefinition, types = file.types,
		}
	end
	self.files_ = records
	self.entry_ = nil
end


--- Bring `entry` back in line with the files a root has now: a file whose metadata moved is read
--- and hashed, a file that is gone is dropped, a file that is new is read. `forced` names the
--- paths an event already said changed, which are read even when their metadata did not move.
--- `removed` is how many files the caller already took out of the entry, so the rebuild decision
--- counts them too.
---@param entry lye.lsp.IndexEntry
---@param root string
---@param kind "workspace"|"package"
---@param opts { max: integer? }?
---@param forced table<string, boolean>?
---@param removed integer?
---@return "stable"|"updated"|"rebuild"
---@param self lye.lsp.Index
function lifecycle.sync(self, entry, root, kind, opts, forced, removed)
	local paths = self:scan(root, kind, self:cap(opts))
	local present = {}
	for _, path in ipairs(paths) do present[path] = true end

	-- What moved is settled before any file is read, so a root most of which moved is built
	-- again without hashing the files twice.

	local removedCount = 0
	for path in pairs(entry.files) do
		if not present[path] then removedCount += 1 end
	end
	local suspects = {}
	for _, path in ipairs(paths) do
		local record = entry.files[path]
		if not record or (forced and forced[path]) then
			suspects[#suspects + 1] = path
		else
			local held = self.stat(path)
			if not held or not entryHelpers.isCurrent(record, held) then suspects[#suspects + 1] = path end
		end
	end
	if removedCount + #suspects > math.max(1, math.floor(#paths * REBUILD_SHARE)) then return "rebuild" end

	local isDirty = removedCount > 0
	for path in pairs(entry.files) do
		if not present[path] then entry.files[path] = nil end
	end
	for _, path in ipairs(suspects) do
		local record = entry.files[path]
		local fresh = self:record(path)
		if not fresh then
			entry.files[path] = nil
			isDirty = true
		elseif not record then
			entry.files[path] = fresh
			isDirty = true
		elseif fresh and fresh.hash ~= record.hash then
			entry.files[path] = fresh
			isDirty = true
		else
			-- Rewritten with the same text: the metadata is all that moved.
			record.size, record.mtime = fresh.size, fresh.mtime
			isDirty = true
		end
	end
	return isDirty and "updated" or "stable"
end

---@param entry lye.lsp.IndexEntry
---@param kind "workspace"|"package"
---@param self lye.lsp.Index
function lifecycle.refresh(self, entry, kind)
	entry.annotationsDigest = entryHelpers.digestOf(entry)
	if kind == "package" then entry.linkDigest = entryHelpers.linkDigestOf(entry) end
	entry.known = entryHelpers.knownOf(entry, self.options.base)
end

--- Read the entry for a root, or nil when there is none this run can trust. A root whose files
--- moved is brought back in line — or, when most of it moved, built again — and the entry is
--- written back for the next run.
---@param root string
---@param opts { kind: "workspace"|"package"?, max: integer? }?
---@param self lye.lsp.Index
function lifecycle.load(self, root, opts)
	opts = opts or {}
	local started = timing.now()
	root = entryHelpers.normalize(root)
	local kind = opts.kind or self.kind_
	local entry = cache.load(self:key(root, kind))
	local isUsable = entry ~= nil and entryHelpers.isValidEntry(entry, root)
		and (kind ~= "package" or type(entry.linkDigest) == "string")
	if not isUsable then
		self.stats_.index += timing.now() - started
		return nil
	end
	---@cast entry lye.lsp.IndexEntry
	self.kind_ = kind
	local state = self:sync(entry, root, kind, opts)
	-- What an entry says about itself has to match what it holds, or it is a wrong answer that
	-- survived validation rather than a miss.
	local isStale = state == "stable" and (entryHelpers.digestOf(entry) ~= entry.annotationsDigest
		or (kind == "package" and entryHelpers.linkDigestOf(entry) ~= entry.linkDigest))
	if state == "rebuild" or isStale then
		local rebuilt = self:build(root, opts)
		self:save(rebuilt)
		self.stats_.index += timing.now() - started
		return rebuilt
	end
	if state == "updated" then self:refresh(entry, kind) end
	self:adopt(entry)
	-- An entry read back unchanged is the one on disk; one brought in line is thin once written.
	if state == "updated" then self:save(entry) else self:thin() end
	self.stats_.loaded += 1
	self.stats_.index += timing.now() - started
	return entry
end

--- Read the entry for a root without syncing, building or writing anything: a caller that only
--- wants to consult a warm index — a check, say — gets the entry this run can trust or nil. A
--- missing, corrupt, older or differently-rooted entry is a miss, never an error.
---@param root string
---@param opts { kind: "workspace"|"package"? }?
---@param self lye.lsp.Index
function lifecycle.open(self, root, opts)
	opts = opts or {}
	root = entryHelpers.normalize(root)
	local kind = opts.kind or self.kind_
	local entry = cache.load(self:key(root, kind))
	if not entryHelpers.isValidEntry(entry, root) then return nil end
	---@cast entry lye.lsp.IndexEntry
	if kind == "package" and type(entry.linkDigest) ~= "string" then return nil end
	return entry
end

--- Write an entry for the next run. What each file annotates is written; the namespace those
--- annotations resolve to is not, because building it from them costs less than reading the types
--- back and the entry is most of the file's size. A cache that cannot be written is not an error.
---@param entry lye.lsp.IndexEntry?
---@param self lye.lsp.Index
function lifecycle.save(self, entry)
	entry = entry or self.entry_
	if not entry then return false end
	local persisted = {
		schema = entry.schema,
		root = entry.root,
		codeVersion = entry.codeVersion,
		annotationsDigest = entry.annotationsDigest,
		files = entry.files,
	}
	if entry.linkDigest ~= nil then persisted.linkDigest = entry.linkDigest end
	local isSaved = cache.save(self:key(entry.root, self.kind_), persisted)
	if isSaved and entry == self.entry_ then self:thin() end
	return isSaved
end

--- Apply what a file watcher reported, then bring the rest of the root in line. `changes` holds
--- file paths, or `{ path, removed }` tables: a path an event named is read even when its
--- metadata still looks unchanged.
---@param root string
---@param changes (string|{ path: string, removed: boolean? })[]
---@param opts { kind: "workspace"|"package"?, max: integer? }?
---@param self lye.lsp.Index
function lifecycle.update(self, root, changes, opts)
	opts = opts or {}
	local started = timing.now()
	root = entryHelpers.normalize(root)
	local kind = opts.kind or self.kind_
	local entry = cache.load(self:key(root, kind))
	if not entry or not entryHelpers.isValidEntry(entry, root)
		or (kind == "package" and type(entry.linkDigest) ~= "string") then
		local built = self:build(root, opts)
		self:save(built)
		self.stats_.index += timing.now() - started
		return built
	end
	---@cast entry lye.lsp.IndexEntry
	self.kind_ = kind

	local forced, removed = {}, 0
	for _, change in ipairs(changes or {}) do
		local path = type(change) == "table" and change.path or change
		if type(path) == "string" then
			if type(change) == "table" and change.removed then
				if entry.files[path] ~= nil then
					entry.files[path] = nil
					removed += 1
				end
			else
				forced[path] = true
			end
		end
	end

	local state = self:sync(entry, root, kind, opts, forced, removed)
	if state == "rebuild" then
		local rebuilt = self:build(root, opts)
		self:save(rebuilt)
		self.stats_.index += timing.now() - started
		return rebuilt
	end
	self:refresh(entry, kind)
	self:adopt(entry)
	self:save(entry)
	self.stats_.loaded += 1
	self.stats_.index += timing.now() - started
	return entry
end


return lifecycle
