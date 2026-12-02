--[[
What the workspace and the packages it can reach declare, and where the types they name are
written. Extracted from `language.lua` so the index behind it can change without the server
that asks.

The declarations are read from the persisted index: a warm session reads the entry for a root
and touches no source file, and a file watcher updates only the root an event belongs to. What
this module keeps on the server — `known`, `annotationsDigest`, `packageNames`,
`packageDigests`, `typeLocations` — is the contract the analyzer and the module cache read.
]]

local timing = require("lye-lsp.timing")
local sourceHelpers = require("lye-lsp.declarations.source")
local modules = require("lye-lsp.declarations.modules")
local watch = require("lye-lsp.declarations.watch")
local locate = require("lye-lsp.declarations.locate")
local stats = require("lye-lsp.declarations.stats")
local Index = require("lye-lsp.index")
local packages = require("lye-lsp.language.packages")

--- How many package entries stay loaded, and how much their declarations may hold. A monorepo can
--- name more packages than a session needs at once, and each entry holds every type its links
--- declare — `beat`'s own package is 28 MiB of names for 409 linked files. An entry is a cache:
--- the least recently used goes and is read again if a document in it is opened.
local MAX_PACKAGES = 8
local MAX_PACKAGE_BYTES = 64 * 1024 * 1024

--- The workspace/package scans, the declaration view, module names and files, and the locations
--- of the types they name. Every table it populates on the server is the contract the analyzer and
--- the module cache read: `known`, `typeLocations`, `annotationsDigest`, `packageNames`,
--- `packageDigests`.
---@class lye.Declarations
---@field lye lye.Server
---@field open table<string, table<string, boolean|lye.Type>> what each open document declares
---@field generation integer bumped whenever the layer a view is built from changes
---@field workspaceIndex lye.lsp.Index? the index of the first workspace root
---@field workspaceRoot string? the root that index was loaded for
---@field workspaceIndexes table<string, lye.lsp.Index> the index of every open workspace root
---@field knownByRoot table<string, table<string, boolean|lye.Type>> what each root declares
---@field digestByRoot table<string, string> each root's annotation digest
---@field packageIndexes table<string, lye.lsp.Index> the loaded package index per root
---@field packageOrder string[] loaded package roots, least recently used first
---@field packageBytes table<string, integer> the estimate each loaded package holds
---@field views table<string, { generation: integer, view: table<string, boolean|lye.Type> }> the view per open document
---@field indexes { workspace: fun(root: string): lye.lsp.Index?, package: fun(root: string): lye.lsp.Index? }? injected for tests
---@field base fun(self: lye.Declarations, uri: string?): table<string, boolean|lye.Type> the layers without open buffers
---@field moduleNames fun(self: lye.Declarations, prefix: string, from: string?): { name: string, path: string?, detail: string? }[] the modules a require could name
local Declarations = {}
Declarations.__index = Declarations

--- The module name a path has under a root, in the layout lde builds from. Exposed for a file
--- rename: the name a moved file answers to is the one its `require` strings have to become.
---@param root string
---@param path string
---@return string?
function Declarations:moduleNameFor(root, path)
	return sourceHelpers.moduleName(root, path)
end

---@param lye lye.Server
---@param indexes { workspace: fun(root: string): lye.lsp.Index?, package: fun(root: string): lye.lsp.Index? }?
function Declarations.new(lye, indexes)
	return setmetatable({
		lye = lye,
		open = {},
		generation = 0,
		packageIndexes = {},
		packageOrder = {},
		packageBytes = {},
		workspaceIndexes = {},
		knownByRoot = {},
		digestByRoot = {},
		views = {},
		indexes = indexes,
	}, Declarations)
end

--- Whether a plugin may declare a type this root's files should see. A plugin is code the server
--- has and a thread's state does not: only the server can ask one what it declares. A workspace or
--- package that names none is read in the thread pool; one that names any is read here, where the
--- plugin can answer.
---@param root string
---@return boolean
---@param self lye.Declarations
function Declarations:hasPluginDeclarations(root)
	local lye = self.lye
	if not lye then return false end
	local ok, entries = pcall(packages.pluginConfig, lye, "file://" .. root .. "/lye.json")
	return ok and type(entries) == "table" and #entries > 0
end

---@param kind "workspace"|"package"
---@param root string
---@return lye.lsp.Index
---@param self lye.Declarations
function Declarations:newIndex(kind, root)
	local provider = self.indexes and self.indexes[kind]
	local injected = provider and provider(root)
	if injected then return injected end
	---@type lye.lsp.IndexOptions
	local options = {
		base = self.lye and self.lye.prelude or nil,
		-- A server does not fork: a child would start with a copy of this session's whole heap
		-- for a scan it does once. The build reads the root in the session's thread pool instead,
		-- and in this process when it names a plugin whose declarations only it can ask for.
		parallel = false,
		-- A session reads `known`, the digests and where types are written; what each file
		-- annotates is on disk for the rare lookup that needs it.
		thin = true,
	}
	if self:hasPluginDeclarations(root) then
		options.threads = false
		options.declarations = function(path, source, annotations)
			return self:pluginDeclarations(path, source, annotations)
		end
	else
		options.threads = true
	end
	if kind == "package" then options.kind = "package" end
	return Index.new(options)
end

--- Merge where each loaded root writes its types. A name declared twice belongs to the first root
--- that has it: the workspace, then each package root in path order, so a load and a build of the
--- same session answer the same.
---@param self lye.Declarations
function Declarations:mergeLocations()
	local merged = {}
	---@param index lye.lsp.Index?
	local function add(index)
		if not index then return end
		for name, held in pairs(index:typeLocations()) do
			if merged[name] == nil then merged[name] = held end
		end
	end
	for _, index in pairs(self.workspaceIndexes) do add(index) end
	local roots = {}
	for root in pairs(self.packageIndexes) do roots[#roots + 1] = root end
	table.sort(roots)
	for _, root in ipairs(roots) do
		-- A root whose names were cleared is read again on the next `package` call; until then
		-- what its index still remembers was read from a disk that has moved on.
		local names = self.lye.packageNames
		if names and names[root] ~= nil then
			add(self.packageIndexes[root])
		end
	end
	self.lye.typeLocations = merged
end

--- Rebuild the one table the analyzer and the type lookups read from the loaded roots. A single
--- root is its own table; several are layered in the order the client opened them, so the first
--- declaration of a name wins without copying every name into a new map.
---@param self lye.Declarations
function Declarations:mergeKnown()
	local roots = {}
	for _, root in ipairs(self.lye.server.rootPaths or {}) do
		local held = self.knownByRoot[root]
		if held then roots[#roots + 1] = held end
	end
	for _, held in pairs(self.knownByRoot) do
		local listed = false
		for _, known in ipairs(roots) do
			if known == held then listed = true break end
		end
		if not listed then roots[#roots + 1] = held end
	end
	if #roots == 0 then
		self.lye.known = self.lye.known or {}
	elseif #roots == 1 then
		self.lye.known = roots[1]
	else
		self.lye.known = setmetatable({}, {
			__index = function(_, name)
				for _, held in ipairs(roots) do
					local value = held[name]
					if value ~= nil then return value end
				end
				return nil
			end,
		})
	end
	local digests = {}
	for root, digest in pairs(self.digestByRoot) do digests[#digests + 1] = root .. "\0" .. digest end
	table.sort(digests)
	self.lye.annotationsDigest = table.concat(digests, "\0")
end

--- Load one workspace root's entry, build and write it when there is none, and fill what the
--- session reads from it. A load that does not have to read anything is the warm start;
--- `lye.known` is set to nil by the watcher's full invalidation, and that rebuilds rather than
--- trusts.
---@param self lye.Declarations
---@param requested string? the root to read; the client's first root when nil
function Declarations:ensureWorkspace(requested)
	local lye = self.lye
	lye:useWorkspaceCache()
	local root = requested or lye.server.rootPath
	if not root or root == "" then
		lye.known = lye.known or {}
		return self.workspaceIndex
	end
	root = root:gsub("[/\\]+$", "")
	local index = self.workspaceIndexes[root]
	if index and lye.known and self.knownByRoot[root] then
		if root == lye.server.rootPath then self.workspaceIndex = index end
		return index
	end
	local started = timing.now()
	local rebuild = index ~= nil and lye.known == nil
	if not index then
		index = self:newIndex("workspace", root)
		self.workspaceIndexes[root] = index
		-- A new root brings a view that may have read the old set of roots; its own package
		-- entries are still this session's, so only the views are dropped.
		self.views = {}
	end
	if not self.workspaceIndex or root == lye.server.rootPath then
		self.workspaceIndex = index
		self.workspaceRoot = root
	end
	if rebuild then
		index:save(index:build(root, { kind = "workspace" }))
	else
		local entry = index:load(root, { kind = "workspace" })
		if not entry then index:save(index:build(root, { kind = "workspace" })) end
	end
	local stats = index:stats()
	timing.mark("workspace-scan", started, string.format(
	"files=%d built=%d loaded=%d reads=%d", stats.files, stats.built, stats.loaded, stats.reads))
	self.knownByRoot[root] = index:known()
	self.digestByRoot[root] = index:digest()
	self:mergeKnown()
	self.generation += 1
	self:mergeLocations()
	return index
end

--- The classes and aliases every file in the workspace declares, each resolved to the type it
--- stands for. Read once from the index: a warm session touches no source file.
---@param self lye.Declarations
function Declarations:workspace()
	local roots = self.lye.server.rootPaths or { self.lye.server.rootPath }
	for _, root in ipairs(roots) do
		if root then self:ensureWorkspace(root) end
	end
	local known = self.lye.known or {}
	self.lye.known = known
	return known
end

---@param root string
---@param self lye.Declarations
function Declarations:touchPackage(root)
	local order = self.packageOrder
	for index = #order, 1, -1 do
		if order[index] == root then table.remove(order, index) end
	end
	order[#order + 1] = root
	---@param dropped string
	local function drop(dropped)
		self.packageIndexes[dropped] = nil
		self.packageBytes[dropped] = nil
		local names, digests = self.lye.packageNames, self.lye.packageDigests
		if names then names[dropped] = nil end
		if digests then digests[dropped] = nil end
	end
	local bytes = 0
	for _, held in pairs(self.packageBytes) do bytes += held end
	while #order > MAX_PACKAGES or bytes > MAX_PACKAGE_BYTES do
		local victim
		for index = 1, #order do
			if order[index] ~= root then
				victim = index
				break
			end
		end
		if not victim then break end
		local dropped = table.remove(order, victim)
		---@cast dropped string
		bytes -= self.packageBytes[dropped] or 0
		drop(dropped)
	end
end

--- The classes and aliases the modules linked into a package's `target/` declare, resolved.
---
--- This is what a project laid out as several lde packages needs and a flat repository does not:
--- the modules a document can `require` are exactly the ones lde linked beside it, and a
--- dependency's classes are as real to it as its own. The entry is keyed by the links and the
--- contents behind them, so a changed link is a different answer and the workspace is untouched.
---@param root string the package root
---@return table<string, boolean|lye.Type>
---@param self lye.Declarations
function Declarations:package(root)
	local lye = self.lye
	if not root then return {} end
	lye.packageNames = lye.packageNames or {}
	lye.packageDigests = lye.packageDigests or {}
	local held = lye.packageNames[root]
	if held ~= nil then
		self:touchPackage(root)
		return held
	end
	local started = timing.now()
	local index = self.packageIndexes[root]
	if index then
		-- The names were dropped by the watcher's full invalidation: the entry is read again
		-- rather than asked whether its metadata still looks the same.
		index:save(index:build(root, { kind = "package" }))
	else
		index = self:newIndex("package", root)
		self.packageIndexes[root] = index
		local entry = index:load(root, { kind = "package" })
		if not entry then index:save(index:build(root, { kind = "package" })) end
	end
	lye.packageNames[root] = index:known()
	lye.packageDigests[root] = index:linkDigest() or ""
	-- A name is a key and a type handle; a file record holds its annotations, types and method
	-- list. Both are counted, because a package of linked dependencies is not small either way.
	local knownNames, files = 0, 0
	for _ in pairs(lye.packageNames[root]) do knownNames += 1 end
	for _ in pairs(index:files()) do files += 1 end
	self.packageBytes[root] = knownNames * 512 + files * 512
	self:touchPackage(root)
	local stats = index:stats()
	timing.detail("package-scan", started, "files=%d built=%d loaded=%d reads=%d root=%s",
	stats.files, stats.built, stats.loaded, stats.reads, root)
	self.generation += 1
	self:mergeLocations()
	return lye.packageNames[root]
end

--- The declarations that do not come from an open buffer: the workspace, the document's package
--- and the definitions. A module's answer depends on the open buffers only for the names they
--- actually shadow, and this is the layer to compare against to find those.
---@param uri string?
---@return table<string, boolean|lye.Type>
---@param self lye.Declarations
function Declarations:base(uri)
	local workspaceRoot = sourceHelpers.rootFor(self.lye.server, uri)
	self:ensureWorkspace(workspaceRoot)
	local top = (workspaceRoot and self.knownByRoot[workspaceRoot]) or {}
	local root = uri and self.lye:packageRoot(uri)
	if root then top = sourceHelpers.layer(self:package(root), top) end
	return top
end

--- A document has been analysed: its declarations are the open-document layer of every view, and
--- a view cached against the previous layer is no longer the answer.
---@param uri string
---@param declarations table<string, boolean|lye.Type>
---@param self lye.Declarations
function Declarations:declared(uri, declarations)
	self.open[uri] = declarations
	self.generation += 1
end

--- A document's text moved on: drop its layer. The analysis that follows calls `declared` with the
--- declarations of the new text.
---@param uri string
---@param self lye.Declarations
function Declarations:documentChanged(uri)
	self.open[uri] = nil
	self.generation += 1
end

--- What every view was built from has changed, and nothing built so far is an answer about the
--- project on disk. The open documents keep their layers — they are still the text the editor
--- holds — but every cached view is dropped and the next one is built anew.
---@param self lye.Declarations
function Declarations:invalidate()
	self.generation += 1
	self.views = {}
end

--- The client changed the folders it has open. A root that left is dropped with what it declared;
--- one that arrived is read on the next view or symbol request.
---@param self lye.Declarations
---@param roots string[]
function Declarations:setRoots(roots)
	local keep = {}
	for _, root in ipairs(roots) do keep[root:gsub("[/\\]+$", "")] = true end
	for root in pairs(self.workspaceIndexes) do
		if not keep[root] then
			self.workspaceIndexes[root] = nil
			self.knownByRoot[root] = nil
			self.digestByRoot[root] = nil
		end
	end
	self.views = {}
	self.generation += 1
	self:mergeKnown()
	self:mergeLocations()
end

--- The document is closed: its layer went with `documentChanged`, and a view built while it was
--- open cannot stand in for one built without it.
---@param uri string
---@param self lye.Declarations
function Declarations:documentClosed(uri)
	self.open[uri] = nil
	self:invalidate()
end


--- What a document is analysed against, as a cached view: what each open document declared, then
--- the document's own package, then the workspace. The layers are metatables, not copies — the
--- analyzer only indexes `elsewhere[text]`, and a view lives until the generation it was built for
--- changes.
---
--- Only an open document's view is kept: an editor asks about the same buffer again and again,
--- while a closed file's view is a cache entry nothing will ask for. A module URI reached through
--- `require` is answered and forgotten rather than accumulated for the session's lifetime.
---@param uri string? the document the names are for
---@param self lye.Declarations
function Declarations:view(uri)
	local key = uri or ""
	local cached = self.views[key]
	if cached and cached.generation == self.generation then return cached.view end
	local workspaceRoot = sourceHelpers.rootFor(self.lye.server, uri)
	self:ensureWorkspace(workspaceRoot)
	local top = (workspaceRoot and self.knownByRoot[workspaceRoot]) or {}
	local root = uri and self.lye:packageRoot(uri)
	if root then top = sourceHelpers.layer(self:package(root), top) end
	for _, declarations in pairs(self.open) do top = sourceHelpers.layer(declarations, top) end
	if uri and self.lye.server.documents and self.lye.server.documents:get(uri) then
		self.views[key] = { generation = self.generation, view = top }
	end
	return top
end



Declarations.pluginDeclarations = modules.pluginDeclarations
Declarations.moduleNames = modules.moduleNames
Declarations.moduleFile = modules.moduleFile
Declarations.moduleFileCandidate = modules.moduleFileCandidate
Declarations.moduleUnavailableMessage = modules.unavailableMessage
Declarations.watchedFiles = watch.watchedFiles
Declarations.typeLocation = locate.typeLocation
Declarations.fieldLocation = locate.fieldLocation
Declarations.targetOfType = locate.targetOfType
Declarations.stats = stats.stats

return Declarations
