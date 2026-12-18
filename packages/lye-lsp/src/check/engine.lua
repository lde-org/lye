--[[
	The new checker behind `lye check`.

	One process reads and signs a batch before any body is lowered. With `jobs > 1` the signed
	workspaces are forked: each child checks only its shard on the state it inherited and writes
	the entries it found; the starting process merges them in the command line's path order, so the
	report is byte-identical to a single-process run.

	Every path below uses the same `engine_file` and `engine_options` modules, so a worker's
	diagnostics cannot drift from the local path.
]]

local fs = require("fs")
local env = require("env")
local shared = require("lye-lsp.check.shared")
local findings = require("lye-lsp.check.report")
local engineCache = require("lye-lsp.check.engine_cache")
local cache = require("lye-lsp.cache")
local sigWorkspace = require("lye-signature.workspace")
local sigPersist = require("lye-signature.persist")
local sigFields = require("lye-signature.fields")
local sigLint = require("lye-signature.lint")
local checkBody = require("lye-check.body")
local checkCalls = require("lye-check.calls")

-- Active traces pin their IR constants, snapshots and machine code for the process's lifetime.
-- A cycle's memory is bounded by how many traces and IR instructions are live, not by how many
-- files or chunks the run happens to have. Measured cold beat's parent peaks at ~13.25k active
-- traces / ~1.41M IR only on its last chunk, so it does not pay for a flush; a multi-root run
-- reaches the same budget with several chunks left and recompiles before the next chunk's pinned
-- constants accumulate.
local TRACE_ACTIVE_LIMIT = 17000
local TRACE_IR_LIMIT = 1700000

---@return boolean
local function traceBudgetExceeded()
	local ok, util = pcall(require, "jit.util")
	if not ok or type(util) ~= "table" then return false end
	local active, instructions = 0, 0
	for id = 1, 65535 do
		local info = util.traceinfo(id)
		if info ~= nil then
			active = active + 1
			instructions = instructions + (info.nins or 0)
			if active >= TRACE_ACTIVE_LIMIT or instructions >= TRACE_IR_LIMIT then return true end
		end
	end
	return false
end

--- Flush the JIT when this process has accumulated more trace memory than its budget allows.
---@return nil
local function flushTracesIfNeeded()
	if not traceBudgetExceeded() then return end
	pcall(require("jit").flush)
end

local engineCheck = {}
local releaseGroups

--- Why a path in a batch could not be read, in the wording the report prints after `error:`.
---@param path string
---@return string
local function readError(path)
	if not fs.exists(path) then
		return string.format("cannot read `%s`: no such file", path)
	end
	return string.format("cannot read `%s`: not readable", path)
end

---@param path string
---@return string
local function packageRootOf(path)
	return shared.packageOf(path) or shared.moduleRoot(path) or shared.absolute(env.cwd())
end

---@type table<string, { typeNameIndex: table<string, string[]>, importProviders: table<string, table<string, table<string, string[]>>>?, classProviders: table<string, table<string, string[]>>? }>
local discoveredRoots = {}

---@param value unknown
---@param memo table<unknown, unknown>
---@return unknown
local function copyTree(value, memo)
	if type(value) ~= "table" then return value end
	local held = memo[value]
	if held ~= nil then return held end
	local out = {}
	memo[value] = out
	for key, item in pairs(value) do out[key] = copyTree(item, memo) end
	return out
end

---@param workspace lye.sig.Workspace
---@param root string
---@return nil
local function discoverRoot(workspace, root)
	local cached = discoveredRoots[root]
	if cached ~= nil then
		workspace.typeNameIndex = copyTree(cached.typeNameIndex, {}) --[[@as table<string, string[]>]]
		workspace.importProviders = cached.importProviders
			and copyTree(cached.importProviders, {}) --[[@as table<string, table<string, table<string, string[]>>>]]
			or nil
		workspace.classProviders = cached.classProviders
			and copyTree(cached.classProviders, {}) --[[@as table<string, table<string, string[]>>]]
			or nil
		workspace.typeNameIndexScanned = true
		return
	end
	sigFields.discoverTypeNames(workspace)
	discoveredRoots[root] = {
		typeNameIndex = copyTree(workspace.typeNameIndex, {}) --[[@as table<string, string[]>]],
		importProviders = workspace.importProviders
			and copyTree(workspace.importProviders, {}) --[[@as table<string, table<string, table<string, string[]>>>]]
			or nil,
		classProviders = workspace.classProviders
			and copyTree(workspace.classProviders, {}) --[[@as table<string, table<string, string[]>>]]
			or nil,
	}
end

--- The module file an editor resolves for a name the workspace does not contain, such as the
--- harness `lde test` preloads. The signature workspace asks this before reporting a require as
--- unresolved; without the callback a test file could not `require("lde-test")`.
---@param root string
---@return lye.resolve.Config
local function workspaceConfig(root)
	local config = require("lye-resolve").config(root)
	config.modules = function(name)
		local path = shared.installedLdeTest(name)
		if path == nil then return nil end
		local handle = io.open(path, "rb")
		if handle == nil then return nil end
		local text = handle:read("*a")
		handle:close()
		return text
	end
	return config
end

--- The signature cache this run reads and keeps, beside the editor's: under the run's cache
--- directory, so `--cache` and `LYE_CACHE_DIR` move it and `--cold` or `LYE_CACHE=off` leave it
--- unread and unwritten. Entries are keyed by content and carry their dependencies' hashes, so
--- a warm run reads only answers that are still this text's.
---@return string?
local function signatureDir()
	if not cache.enabled() then return nil end
	return cache.root() .. "/signatures"
end

--- Keep what this run worked out: the batch's own files, and every dependency it built from
--- source rather than read back.
---@param ws lye.sig.Workspace
---@param owned integer[] the batch's file indexes
---@return nil
local function keepSignatures(ws, owned)
	if ws.cacheDir == nil then return end
	for index = 1, #owned do sigPersist.persist(ws, owned[index]) end
	while sigPersist.persistStep(ws) do end
end

--- Write the files a body load built from source but no owned-file pass wrote: they are answers
--- the next session can validate from entry headers alone. The queue is per workspace, so the
--- drain is too. This runs after the checks; before them only the owned batch and the require
--- closure are queued.
---@param ws lye.sig.Workspace
---@return nil
local function drainSignatures(ws)
	while sigPersist.persistStep(ws) do end
end

--- Keep the signed batch before any body is lowered. What a check writes into the signature
--- workspace must not decide what the cache holds, or the cache would depend on --jobs.
---@param groups table<string, lye.check.Group>
---@return nil
local function persistGroups(groups)
	for _, group in pairs(groups) do
		---@type integer[]
		local owned = {}
		for index = 1, #group.files do
			local held = group.files[index]
			if held ~= nil then owned[#owned + 1] = held.file.index end
		end
		keepSignatures(group.workspace, owned)
	end
end


--- Register a group's require closure in one workspace. The closure loads dependency files
--- before any body query can, so a lazy load cannot change which body asked first.
---@param group lye.check.Group
---@param bindAliases boolean?
local function closeRequirements(group, bindAliases)
	local ws = group.workspace
	local signatureModule = require("lye-signature.module")
	---@type integer[]
	local queue = {}
	---@type table<integer, boolean>
	local seen = {}
	for index = 1, #group.files do
		local held = group.files[index]
		if held ~= nil and not seen[held.file.index] then
			seen[held.file.index] = true
			queue[#queue + 1] = held.file.index
		end
	end
	local at = 1
	while at <= #queue do
		local fileIndex = queue[at]
		at = at + 1
		local record = fileIndex ~= nil and ws.files[fileIndex] or nil
			if record ~= nil then
				for requireIndex = 1, #record.skeleton.requires do
					local target = signatureModule.requiredFile(ws, record.index,
						record.skeleton.requires[requireIndex].name)
					if target ~= nil and not seen[target.index] then
						seen[target.index] = true
						queue[#queue + 1] = target.index
					end
				end
			end
			require("lye-lsp.gcbudget").tick()
		end
	if bindAliases then require("lye-signature.persist").bindDeferredAliases(ws) end
end

--- Read and sign a batch whose files belong to one package root, directly into that root's
--- workspace. `live`, when supplied, maps package roots to workspaces retained while that root
--- still has files in later chunks, so a split package is discovered and signed once.
---@param paths string[]
---@param live table<string, { root: string, workspace: lye.sig.Workspace }>?
---@return table<string, lye.check.Group> groups
---@return table<string, { group: lye.check.Group, entry: lye.check.PreparedFile }> byPath
local function prepareDirect(paths, live)
	local plugins = require("lye-lsp.check.plugins")
	require("lye-lsp.gcbudget").beginPrepare()
	require("lye-signature.query").checkCleanBoundary("prepareGroups")
	local parser = require("lye-parser")
	local doc = require("lye-doc")
	local skeleton = require("lye-skeleton")
	local resolve = require("lye-resolve")
	local preludeBytes = require("lye-prelude")
	---@type table<string, lye.check.Group>
	local groups = {}
	---@type table<string, { group: lye.check.Group, entry: lye.check.PreparedFile }>
	local byPath = {}
	-- Small prepared trees are kept within a fixed node budget so workers do not parse the
	-- same small files a second time; large files are still reparsed in the worker to keep the
	-- pre-fork heap bounded.
	local retainedNodes = 0
	local RETAINED_NODE_LIMIT = 30000
	for _, path in ipairs(paths) do
		local fullPath = shared.absolute(path)
		local root = packageRootOf(fullPath)
		local group = groups[root]
		if group == nil then
			local workspace
			if live ~= nil then
				local held = live[root]
				if held == nil then
					workspace = sigWorkspace.new(workspaceConfig(root), preludeBytes, signatureDir())
					discoverRoot(workspace, root)
					live[root] = { root = root, workspace = workspace }
				else
					workspace = held.workspace
				end
			else
				workspace = sigWorkspace.new(workspaceConfig(root), preludeBytes, signatureDir())
				discoverRoot(workspace, root)
			end
			group = { root = root, files = {}, workspace = workspace }
			groups[root] = group
		end
		local text = fs.read(fullPath)
		if type(text) == "string" then
			local groupWorkspace = group.workspace
			local written, map = plugins.lowered(path, text)
			local tree = parser.new(written, nil, shared.isDefinitionPath(fullPath)):parse()
			local annotations = doc.parse(written, tree.tokens)
			local canonical = resolve.canonical(fullPath, groupWorkspace.config)
			local built = live == nil and sigPersist.sharedSkeleton(canonical, written) or nil
			if built == nil then
				built = skeleton.build(written, tree, annotations)
			end
			local file = sigWorkspace.setFile(groupWorkspace, fullPath, written, built, "owned")
			local definition = shared.isDefinitionPath(fullPath)
				or annotations.isDefinition == true or built.definition == true
			sigLint.check(groupWorkspace, file.index, written, annotations, tree, definition)
			local nodeCount = tree:nodeCount()
			---@type lye.check.PreparedFile
			local entry = { path = path, fullPath = fullPath, text = text, file = file,
				nodeCount = nodeCount }
			if live == nil and nodeCount <= 800 and retainedNodes + nodeCount <= RETAINED_NODE_LIMIT then
				retainedNodes = retainedNodes + nodeCount
				entry.written, entry.map, entry.tree, entry.built = written, map, tree, built
			end
			group.files[#group.files + 1] = entry
			byPath[path] = { group = group, entry = entry }
			require("lye-lsp.gcbudget").tick()
		end
	end
	local ffiModule = require("lye-signature.ffi")
	-- Larger roots prepare first, so their dependency skeletons can be shared with the small
	-- roots in the same batch. Sharing immediately after each root's closure also keeps the
	-- first root from leaving its dependencies for every later root to parse again.
	---@type lye.check.Group[]
	local groupList = {}
	for _, group in pairs(groups) do groupList[#groupList + 1] = group end
	---@param a lye.check.Group
	---@param b lye.check.Group
	table.sort(groupList, function(a, b)
		if #a.files ~= #b.files then return #a.files > #b.files end
		return a.root < b.root
	end)
	local prepared = 0
	for _, group in ipairs(groupList) do
		for index = 1, #group.files do
			local held = group.files[index]
			if held ~= nil then ffiModule.ensure(group.workspace, held.file.index) end
			prepared = prepared + 1
			if prepared % 16 == 0 then require("lye-lsp.gcbudget").tick() end
		end
	end
	persistGroups(groups)
	for _, group in ipairs(groupList) do
		closeRequirements(group, false)
		ffiModule.prepare(group.workspace)
		sigPersist.shareEntries(group.workspace)
	end
	require("lye-signature.query").checkCleanBoundary("prepareDirect")
	return groups, byPath
end

--- Rebuild the parse and lowered text for the one file being checked. The signature workspace
--- keeps the declarations every other file needs; the parse used to build them is not one.
---@param entry lye.check.PreparedFile
local function materialize(entry)
	if entry.tree ~= nil then return entry end
	local plugins = require("lye-lsp.check.plugins")
	local parser = require("lye-parser")
	local skeleton = require("lye-skeleton")
	local written, map = plugins.lowered(entry.path, entry.text)
			local tree = parser.new(written, nil, shared.isDefinitionPath(entry.path)):parse()
			entry.written, entry.map, entry.tree = written, map, tree
			entry.nodeCount = tree:nodeCount()
			entry.built = entry.file.skeleton or skeleton.build(written, tree)
	return entry
end

--- The findings of one prepared file, before the report turns them into lines and columns.
---@param entry lye.check.PreparedFile
---@param group lye.check.Group
---@param path string
---@return lye.DiagnosticEntry[]
local function entriesFor(entry, group, path)
	materialize(entry)
	if entry.tree == nil then error("engine: prepared file has no tree") end
	if entry.written == nil then error("engine: prepared file has no lowered text") end
	if entry.built == nil then error("engine: prepared file has no skeleton") end
	local engineFile = require("lye-lsp.check.engine_file")
	local engineOptions = require("lye-lsp.check.engine_options")
	return engineFile.entries(entry.tree, entry.written, entry.built, entry.file,
		group.workspace, engineOptions.of(path), entry.text, entry.map, path)
end


--- Give one chunk's signature workspace and type rows back before the next chunk is built.
--- A check has no live documents between chunks, so the workspace is not queried again; its
--- declarations, holders and per-workspace checker probes are released, then the global store is
--- compacted so the next chunk starts from the rows still reachable.
---@param groups table<string, { workspace: lye.sig.Workspace }>
function releaseGroups(groups)
	local sigModule = require("lye-signature")
	local types = require("lye-types")
	for _, group in pairs(groups) do
		local ws = group.workspace
		ws.frozen = nil
		sigModule.dropStores(ws)
		sigModule.compactHeld(ws)
		checkCalls.releaseWorkspace(ws)
		local holders = ws.holders or {}
		for index = 1, #holders do types.unregisterHolder(holders[index]) end
		ws.holders = {}
		require("lye-signature.query").free(ws)
		ws.held = {}
		ws.files, ws.fileByPath, ws.removedPaths = {}, {}, {}
	end
	-- The global type store is deliberately not compacted between chunks. Its rows are also
	-- referenced by the packed signature cache's query keys, and a renumber without a live
	-- workspace to bracket it changes later class/field answers. The references below are
	-- dropped; rows still reachable through the run's caches stay, which is the cost of keeping
	-- chunk answers identical. The under-1 GB result above is reached without that compaction.
	require("lye-signature.query").checkCleanBoundary("releaseGroups")
end

---@param files string[]
---@param byPath table<string, { group: lye.check.Group, entry: lye.check.PreparedFile }>
---@return nil
local function closeSliceBodies(files, byPath)
	---@type table<lye.sig.Workspace, integer[]>
	local byWorkspace = {}
	for _, path in ipairs(files) do
		local found = byPath[path]
		if found ~= nil then
			local ws = found.group.workspace
			local list = byWorkspace[ws]
			if list == nil then list = {}; byWorkspace[ws] = list end
			list[#list + 1] = found.entry.file.index
		end
	end
	local sig = require("lye-signature")
	for ws, list in pairs(byWorkspace) do sig.closeForBodies(ws, list) end
end

--- Check one batch in this process.
---@param paths string[]
---@param reporter lye.Report
---@param batch lye.check.EngineCache?
---@param groups table<string, lye.check.Group>
---@param byPath table<string, { group: lye.check.Group, entry: lye.check.PreparedFile }>
---@return boolean
local function checkLocal(paths, reporter, batch, groups, byPath)
	local isOk = true
	local checked = 0
	closeSliceBodies(paths, byPath)
	local maxNodes = 0
	for _, path in ipairs(paths) do
		local found = byPath[path]
		local count = found and found.entry.nodeCount or 0
		if count > maxNodes then maxNodes = count end
	end
	if maxNodes > 0 then require("lye-lower").reserveCapacity(maxNodes) end
	for _, path in ipairs(paths) do
		local found = byPath[path]
		if found == nil then
			require("lye-lsp.report").error(reporter, path, readError(path))
			isOk = false
		else
			---@type lye.DiagnosticEntry[]?
			local entries = nil
			local ok, err = pcall(function()
				entries = entriesFor(found.entry, found.group, path)
			end)
			if not ok then
				require("lye-lsp.report").error(reporter, path, path .. ": " .. tostring(err))
				isOk = false
			else
				if entries == nil then error("engine: entries were not captured") end
				if batch ~= nil then engineCache.keep(path, batch, entries) end
				if not findings.entries(reporter, path, found.entry.text, entries) then isOk = false end
			end
			-- The tree, lowered text and skeleton of a checked file are not read by another
			-- file: the signature workspace keeps what a dependency needs. Give them back before
			-- the next file, or one run holds every parse of the batch at once. The checker's
			-- scratch is sized by the largest body seen; it is reset between files as the engine
			-- resets it when a workspace closes.
			found.entry.tree, found.entry.written, found.entry.built = nil, nil, nil
				found.entry.map = nil
				checkBody.reuseState()
				require("lye-lsp.gcbudget").tickFile(#found.entry.text)
				checked = checked + 1
		end
	end
	return isOk
end




--- Check one batch across forked workers. The signatures are derived once; a child inherits
--- them without copying and checks only its slice, so a body check never depends on which process
--- ran another file. Findings are merged in the command line's path order.
---@param paths string[]
---@param reporter lye.Report
---@param jobs integer
---@param batch lye.check.EngineCache?
---@param groups table<string, lye.check.Group>
---@param byPath table<string, { group: lye.check.Group, entry: lye.check.PreparedFile }>
---@param allowFlush boolean?
---@return boolean
local function checkParallel(paths, reporter, jobs, batch, groups, byPath, allowFlush)
	local json = require("lye-json")
	local parallel = require("lye-lsp.parallel")
	---@type table<string, boolean>
	local readable = {}
	for _, path in ipairs(paths) do if byPath[path] ~= nil then readable[path] = true end end
	local workers = math.min(jobs, math.max(#paths, 1))
	---@type { path: string, size: integer, index: integer }[]
	local ordered = {}
	for index = 1, #paths do
		local path = paths[index]
		local found = byPath[path]
		local size = found ~= nil and #found.entry.text or 0
		ordered[index] = { path = path, size = size, index = index }
	end
	---@param left { size: integer, index: integer }
	---@param right { size: integer, index: integer }
	table.sort(ordered, function(left, right)
		if left.size ~= right.size then return left.size > right.size end
		return left.index < right.index
	end)
	---@type string[]
	local outs = {}
	for index = 1, workers do
		outs[index] = os.tmpname()
		os.remove(outs[index])
	end
	---@param out string
	---@return table<string, lye.check.WorkerRow>?
	local function readRows(out)
		local handle = io.open(out, "rb")
		if handle == nil then return nil end
		local bytes = handle:read("*a")
		handle:close()
		local rows, decodeError = json.tryDecode(bytes)
		if rows == nil or decodeError ~= nil or type(rows) ~= "table" then return nil end
		---@type table<string, lye.check.WorkerRow>
		local answers = {}
		for _, row in ipairs(rows) do
			if type(row) ~= "table" or type(row.path) ~= "string" then return nil end
			local pathValue = row.path
			if type(pathValue) == "string" then
				answers[pathValue] = {
					path = pathValue,
					error = row.error,
					entries = row.entries,
				}
			end
		end
		return answers
	end
	---@param worker integer
	---@param isChild boolean
	---@param claim fun(): integer?
	---@param count integer
	---@return boolean
	local function runClaimed(worker, isChild, claim, count)
		local budget = require("lye-lsp.gcbudget")
		if isChild then budget.configure("child", count) end
		budget.beginSlice()
		if allowFlush ~= false then flushTracesIfNeeded() end
		local rows = {}
		while true do
			local ordinal = claim()
			if ordinal == nil then break end
			local item = ordered[ordinal + 1]
			if item ~= nil then
				local path = item.path
				local found = byPath[path]
				if found ~= nil then
					local entry = found.entry
					local nodeCount = entry.nodeCount or 0
					if nodeCount > 0 then require("lye-lower").reserveCapacity(nodeCount) end
					local ok, entries = xpcall(function()
						return entriesFor(entry, found.group, path)
					end, function(err) return tostring(err) end)
					entry.tree, entry.written, entry.built = nil, nil, nil
					entry.map = nil
					checkBody.reuseState()
					budget.tickFile(#entry.text)
					if ok then
						rows[#rows + 1] = { path = path, entries = entries }
					else
						rows[#rows + 1] = { path = path, error = entries }
					end
				end
			end
		end
		local out = assert(outs[worker])
		local part = out .. ".part"
		local handle = assert(io.open(part, "wb"))
		handle:write(json.encode(rows))
		handle:close()
		os.rename(part, out)
		for _, group in pairs(groups) do drainSignatures(group.workspace) end
		return true
	end
	local isOk = true
	local ok, err = pcall(function()
		-- Freeze with every declaration the chunk's files can name before the fork, exactly
		-- as the local path does. Freezing per claimed file left whichever file a worker
		-- happened to claim first deciding the preload set, so the answer could depend on
		-- work-stealing order. Collect after it so its temporary index allocations are not
		-- inherited as the child's live baseline.
		closeSliceBodies(paths, byPath)
		require("lye-signature.query").checkCleanBoundary("beforeFork")
		require("lye-lsp.gcbudget").collect()
		local count = #ordered
		if count > 16000 then
			error("engine: dynamic work queue exceeds pipe capacity", 0)
		end
		parallel.dispatchClaims(count, workers, runClaimed)
		---@type table<string, lye.check.WorkerRow>
		local answers = {}
		for index = 1, #outs do
			local rows = readRows(outs[index])
			if rows ~= nil then
				for path, row in pairs(rows) do answers[path] = row end
			end
		end
		-- A failed child leaves its claimed paths unanswered; the parent checks only those.
		for _, path in ipairs(paths) do
			if readable[path] and answers[path] == nil then
				local found = byPath[path] --[[@as { group: lye.check.Group, entry: lye.check.PreparedFile }?]]
				if found ~= nil then
					local entry = found.entry
					local group = found.group
					local okEntry, entries = xpcall(function()
						return entriesFor(entry, group, path)
					end, function(err) return tostring(err) end)
					entry.tree, entry.written, entry.built = nil, nil, nil
					entry.map = nil
					checkBody.reuseState()
					require("lye-lsp.gcbudget").tickFile(#entry.text)
					answers[path] = {
						path = path,
						error = (not okEntry) and tostring(entries) or nil,
						entries = okEntry and entries or nil,
					}
				end
			end
		end
		for _, path in ipairs(paths) do
			local row = answers[path]
			if not readable[path] then
				require("lye-lsp.report").error(reporter, path, readError(path))
				isOk = false
			elseif row == nil then
				require("lye-lsp.report").error(reporter, path, path .. ": the worker did not answer")
				isOk = false
			elseif row.error ~= nil then
				require("lye-lsp.report").error(reporter, path, path .. ": " .. tostring(row.error))
				isOk = false
			else
				local found = byPath[path]
				local text = found ~= nil and found.entry.text or ""
				local entries = row.entries
				if entries == nil then entries = {} end
				local healthy = findings.entries(reporter, path, text, entries)
				if batch ~= nil then engineCache.keep(path, batch, entries) end
				if not healthy then isOk = false end
			end
		end
	end)
	for index = 1, #outs do
		os.remove(outs[index])
		os.remove(outs[index] .. ".part")
	end
	if not ok then error(err, 0) end
	return isOk
end

---@param paths string[]
---@param reporter lye.Report
---@return boolean
function engineCheck.files(paths, reporter)
	discoveredRoots = {}
	reporter = reporter or require("lye-lsp.report").new()
	-- An unchanged battle has an answer before any parser, lowerer or signature reader runs.
	-- The batch key includes every text and every option, so this is only taken when the whole
	-- input is what the previous run saw.
	local batch = cache.enabled() and engineCache.prepare(paths) or nil
	if batch ~= nil and #paths > 0 then
		---@type table<string, lye.DiagnosticEntry[]>
		local loaded = {}
		local all = true
		for _, path in ipairs(paths) do
			local source = batch.sources[path]
			local entries = source ~= nil and engineCache.load(path, batch) or nil
			if entries == nil then all = false; break end
			loaded[path] = entries
		end
		if all then
			local isOk = true
			for _, path in ipairs(paths) do
				local source = batch.sources[path]
				local entries = loaded[path]
				if source == nil or entries == nil then
					isOk = false
				elseif not findings.entries(reporter, path, source, entries) then
					isOk = false
				end
			end
			return isOk
		end
	end
	-- The signature facade registers the modules its submodules reach upward through, so it comes
	-- before any of them load. A cache hit above returns without needing any of it.
	require("lye-signature")
	require("lye-signature.ffi").resetPreparation()
	require("lye-signature.query").checkCleanBoundary("engineCheck.files")
	require("lye-lsp.check.plugins").beginRun()
	-- A batch's signatures and the declarations they build are the run's largest live state.
	-- A whole repository can be many packages and tens of thousands of lines; a chunk is signed,
	-- checked, reported and dropped before the next exists. A class declared outside the chunk is
	-- loaded through the signature cache's name index when a file asks for it, exactly as a
	-- dependency is. `LYE_CHECK_CHUNK` names another size for a measurement.
	local isOk = true
	---@type table<string, boolean>
	local roots = {}
	for _, path in ipairs(paths) do
		roots[packageRootOf(shared.absolute(path))] = true
	end
	local rootCount = 0
	for _ in pairs(roots) do rootCount = rootCount + 1 end
	-- A small package set can keep one signed workspace per root across chunks, while a small
	-- chunk bounds the parent's working set. A repository with many package roots signs each
	-- chunk fresh; the trace budget above flushes only when the process's live traces exceed it.
	local useLive = rootCount <= 2
	-- Single-root batches retain one workspace across chunks, so a tighter preparation
	-- headroom keeps the pre-fork heap within the memory cap without re-reading signatures.
	require("lye-lsp.gcbudget").setBatchHeadroom(32, 24)
	require("lye-lsp.gcbudget").setPrepareHeadroom(useLive and 32 or 96)
	require("lye-lsp.gcbudget").setByteInterval(not useLive and 350 * 1024 or nil)
	local requestedChunk = tonumber(os.getenv("LYE_CHECK_CHUNK") or "")
	local chunkSize = requestedChunk or (useLive and 100 or 136)
	if chunkSize < 1 then chunkSize = 1 end
	---@type table<string, { root: string, workspace: lye.sig.Workspace }>?
	local live = useLive and {} or nil
	---@type table<string, integer>
	local remaining = {}
	if useLive then
		for _, path in ipairs(paths) do
			local root = packageRootOf(shared.absolute(path))
			remaining[root] = (remaining[root] or 0) + 1
		end
	end
	---@type string[][]
	local chunks = {}
	if useLive then
		for first = 1, #paths, chunkSize do
			---@type string[]
			local chunk = {}
			for index = first, math.min(#paths, first + chunkSize - 1) do
				local path = paths[index]
				if path ~= nil then chunk[#chunk + 1] = path end
			end
			chunks[#chunks + 1] = chunk
		end
	else
		-- Multi-root batches never split a package root across chunks. Roots stay in first-seen
		-- order and are bin-packed up to the target size; one larger root gets its own chunk.
		---@type table<string, string[]>
		local rootFiles = {}
		---@type string[]
		local rootOrder = {}
		for _, path in ipairs(paths) do
			local root = packageRootOf(shared.absolute(path))
			local files = rootFiles[root] --[[@as string[]?]]
			if files == nil then
				files = {}
				rootFiles[root] = files
				rootOrder[#rootOrder + 1] = root
			end
			local held = assert(files)
			held[#held + 1] = path
		end
		---@type string[]
		local current = {}
		for _, root in ipairs(rootOrder) do
			local files = assert(rootFiles[root])
			if #current > 0 and #current + #files > chunkSize then
				chunks[#chunks + 1] = current
				current = {}
			end
			for index = 1, #files do current[#current + 1] = files[index] end
			if #current >= chunkSize then
				chunks[#chunks + 1] = current
				current = {}
			end
		end
		if #current > 0 then chunks[#chunks + 1] = current end
	end
	local loopOk, loopErr = pcall(function()
		for chunkIndex = 1, #chunks do
			local chunk = assert(chunks[chunkIndex])
			local moreChunks = chunkIndex < #chunks
			if moreChunks then flushTracesIfNeeded() end
			local groups, byPath = prepareDirect(chunk, live)
			local jobs = require("lye-lsp.parallel").checkWorkers(#chunk)
			local healthy
			if #chunk > 1 and jobs > 1 then
				healthy = checkParallel(chunk, reporter, jobs, batch, groups, byPath, moreChunks)
			else
				healthy = checkLocal(chunk, reporter, batch, groups, byPath)
			end
			if not healthy then isOk = false end
			for _, path in ipairs(chunk) do
				local found = byPath[path]
			if found ~= nil then
				found.entry.tree, found.entry.written, found.entry.built = nil, nil, nil
				found.entry.map = nil
			end
			end
			for _, group in pairs(groups) do drainSignatures(group.workspace) end
			local liveTable = live
			if liveTable ~= nil then
				for _, path in ipairs(chunk) do
					local root = packageRootOf(shared.absolute(path))
					local count = (remaining[root] or 0) - 1
					if count <= 0 then remaining[root] = nil else remaining[root] = count end
				end
				---@type table<string, { root: string, workspace: lye.sig.Workspace }>
				local done = {}
				for root, count in pairs(remaining) do
					local held = liveTable[root]
					if count <= 0 and held ~= nil then
						done[root] = held
						liveTable[root] = nil
						remaining[root] = nil
					end
				end
				if next(done) ~= nil then releaseGroups(done) end
			else
				releaseGroups(groups)
				-- In a cold multi-root check no workspace survives the chunk and no packed
				-- signature cache carries ids across chunks. Drop the chunk's global rows before
				-- signing the next chunk, so a larger dispatch chunk does not accumulate every
				-- earlier chunk's type graph on top of the new workspaces.
				if batch == nil and not cache.enabled() then
					checkBody.resetAll()
					require("lye-lower").resetState()
					require("lye-signature.soft").release()
					require("lye-types").compact()
					require("lye-signature.prelude").refreshAll()
				end
			end
			if moreChunks then require("lye-lsp.gcbudget").collect() end
		end
		if live ~= nil then
			for _, held in pairs(live) do
				if held ~= nil then
					drainSignatures(held.workspace)
					releaseGroups({ [held.root] = held })
				end
			end
		end
	end)
	if not loopOk then error(loopErr, 0) end
	return isOk
end

---@param path string
---@param reporter lye.Report
---@return boolean?
function engineCheck.file(path, reporter)
	local fullPath = shared.absolute(path)
	if type(fs.read(fullPath)) ~= "string" then
		return nil, readError(path)
	end
	return engineCheck.files({ path }, reporter)
end

return engineCheck
