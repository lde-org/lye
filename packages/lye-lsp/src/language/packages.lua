--[[
	Module, package and plugin resolution for a document URI.
]]

local fs = require("fs")
local framework = require("lye-framework")
local position = require("lye-framework.position")
local json = require("lye-json")
local Uri = require("lye-resolve.uri")
local cache = require("lye-lsp.cache")
local config = require("lye-lsp.config")
local features = require("lye-lsp.features")
local plugin = require("lye-plugin")
local requireCompletion = require("lye-plugin-require")


local packages = {}

---@param server lye.Server
---@param prefix string
---@param from string? the document the completion is for, which says which layout it uses
---@return { name: string, path: string?, detail: string? }[]
function packages.moduleNames(server, prefix, from)
	local analyzer = require("lye-engine")
	local sourcePaths = require("lye-lsp.language.source_paths")
	---@type { name: string, path: string?, detail: string? }[]
	local found = {}
	---@type table<string, boolean>
	local seen = {}
	---@param name string
	---@param path string?
	---@param detail string?
	local function addModule(name, path, detail)
		found[#found + 1] = { name = name, path = path, detail = detail }
	end
	local root = from and server.server:rootFor(from) or server.server.rootPath
	local usesLde = from ~= nil and packages.packageRoot(server, from) ~= nil
	if not usesLde and root and root ~= "" then
		usesLde = fs.exists(root .. "/lde.json")
	end
	if root and root ~= "" and not usesLde and from ~= nil then
		for _, file in ipairs(analyzer.workspaceFiles(from)) do
			local name = sourcePaths.moduleName(root, file.path)
			if name and name:sub(1, #prefix) == prefix and not seen[name] then
				seen[name] = true
				addModule(name, file.path, nil)
			end
		end
	end
	local definitions = server:definitionIndex()
	for name in pairs(definitions.modules) do
		if name:sub(1, #prefix) == prefix and not seen[name] then
			seen[name] = true
			addModule(name, nil, "LuaJIT")
		end
	end
	table.sort(found, function(left, right) return left.name < right.name end)
	return found
end

--- A builtin module's path from the engine's own prelude, without building the whole definitions
--- index. A name the prelude does not know falls through to the definition index below.
---@param server lye.Server
---@param name string
---@param from string?
---@return string?
local function builtinModulePath(server, name, from)
	local names = from and server.names and server.names[from]
	local file = names and rawget(names, "file")
	local ws = file and file.ws
	local prelude = ws and ws.sig and ws.sig.prelude
	if prelude ~= nil and prelude.modules ~= nil and prelude.modules[name] ~= nil then
		local definitionsIndex = require("lye-lsp.definitions")
		return definitionsIndex.pathFor(require("lye-defs"), name)
	end
	return nil
end

--- The file a module name resolves to before feature guards: the engine's module resolver
--- answers every workspace, package and lde layout; a builtin's generated definition file is the
--- only path the resolver does not own.
---@param server lye.Server
---@param name string
---@param from string?
---@return string?
local function moduleFileCandidate(server, name, from)
	local analyzer = require("lye-engine")
	local found = from and analyzer.modulePath(from, name) or nil
	if found then return found end
	local lazyBuiltin = builtinModulePath(server, name, from)
	if lazyBuiltin then return lazyBuiltin end
	local builtin = server:definitionIndex().modules[name]
	return builtin and builtin.path or nil
end

--- The file a module name resolves to, without the declarations layer: the engine's resolver
--- plus a builtin's generated definition file.
---@param server lye.Server
---@param name string
---@param from string? the document the require is written in
---@param guard lye.platform.Guard?
---@return string?
function packages.moduleFile(server, name, from, guard)
	local found = moduleFileCandidate(server, name, from)
	if not found then return nil end
	local workspaceRoot = from and server.server:rootFor(from) or server.server.rootPath
	if features.disabledDependency(from and packages.packageRoot(server, from), name, workspaceRoot, guard) then
		return nil
	end
	if features.isInactiveFile(found, workspaceRoot, guard) then return nil end
	return found
end

--- Why a module a feature flag gated is not found, naming the flags that would open it.
---@param server lye.Server
---@param name string
---@param from string? the document the require is written in
---@param guard lye.platform.Guard?
---@return string? message
function packages.unavailableMessage(server, name, from, guard)
	local workspaceRoot = from and server.server:rootFor(from) or server.server.rootPath
	local owner = from and packages.packageRoot(server, from)
	local reason = features.unavailableMessage(owner, name, workspaceRoot, guard)
	if reason then return reason end
	local found = moduleFileCandidate(server, name, from)
	if not found then return nil end
	local flags = features.inactiveFileFlags(found, workspaceRoot, guard)
	if not flags then return nil end
	return features.message(name, flags)
end

--- The directory of the lde package a document belongs to: the nearest one above it that declares
--- itself with an `lde.json`. That file is what makes the layout knowable — the package is the unit
--- lde resolves within, and everything it can `require` is linked into that package's `target/`.
---@param server lye.Server
---@param uri string?
---@return string?
function packages.packageRoot(server, uri)
	local root = server.server.rootPath
	if not uri or not root then return nil end
	local path = Uri.toPath(uri)
	local at = path:match("^(.*)/[^/]+$")
	while at and #at >= #root do
		if server.packageRoots then
			local held = server.packageRoots[at]
			if type(held) == "string" then return held end
			if held then return at end
		end
		local handle = io.open(at .. "/lde.json", "rb")
		if handle then
			handle:close()
			server.packageRoots = server.packageRoots or {}
			server.packageRoots[at] = at
			return at
		end
		server.packageRoots = server.packageRoots or {}
		server.packageRoots[at] = false
		at = at:match("^(.*)/[^/]+$")
	end
end

--- Whether a document is an inactive module of its package: no flag claiming it is active for the
--- target, so the file is not part of the program and nothing is reported from it.
---@param server lye.Server
---@param uri string?
---@return boolean
function packages.isInactiveFile(server, uri)
	if not uri then return false end
	local path = Uri.toPath(uri)
	local workspaceRoot = server.server:rootFor(uri) or server.server.rootPath
	return features.isInactiveFile(path, workspaceRoot)
end

--- The platform a document's comparisons are read against: its package's `lye.json`, then the
--- workspace's, the same order the search paths and the diagnostic policy are read in. Nothing
--- named means the host, which is what the analysis assumes when this answer is nil.
---@param server lye.Server
---@param uri string?
---@return lye.Target?
function packages.target(server, uri)
	local settings = config.forPath(packages.packageRoot(server, uri), server.server:rootFor(uri))
	return settings and settings.target or nil
end

--- Whether a document is a definition file: one named `.d.lua` describes a library the way a
--- `---@meta` file does, and the analyzer holds it to its annotations rather than to a body.
---@param server lye.Server
---@param uri string
---@return boolean
function packages.isDefinition(server, uri)
	return uri:match("%.d%.lua$") ~= nil
end

--- The `plugins` a document's package and its workspace listed, in that order: the package's
--- entries first, since a package that says something about a plugin means it, and each entry read
--- from the file that wrote it — the rule `requirePaths` follows.
---@param server lye.Server
---@param uri string?
---@return string[]
function packages.pluginConfig(server, uri)
	local out, seen = {}, {}
	---@param dir string?
	local function read(dir)
		if not dir or seen[dir] then return end
		seen[dir] = true
		local handle = io.open(dir .. "/lye.json", "rb")
		if not handle then return end
		local written = handle:read("*a")
		handle:close()
		local ok, config = pcall(json.decode, written)
		if not ok or type(config) ~= "table" or type(config.plugins) ~= "table" then return end
		for _, entry in ipairs(config.plugins) do
			if type(entry) == "string" and entry ~= "" then
				-- A relative path is read from the file that wrote it, and a name is left as it is
				-- for the package's own resolution.
				local named = entry:sub(1, 1) ~= "!" and not Uri.isAbsolute(entry)
				and (entry:sub(1, 1) == "." or entry:sub(-4) == ".lua")
				out[#out + 1] = named and (dir .. "/" .. entry:gsub("^%./", "")) or entry
			end
		end
	end
	read(packages.packageRoot(server, uri))
	read(server.server:rootFor(uri))
	return out
end

--- The plugins a package asked for, loaded once per package: a plugin is code, and code that is
--- loaded again on every keystroke is code that is loaded for nothing.
---@param server lye.Server
---@param uri string?
---@return lye.plugin.Spec[]
function packages.plugins(server, uri)
	local root = packages.packageRoot(server, uri) or server.server.rootPath
	server.plugins_ = server.plugins_ or {}
	local held = server.plugins_[root or ""]
	if held then return held end
	-- The require-completion plugin is a package of its own. It is on unless the workspace wrote
	-- `!lye-plugin-require`; its hooks are already linked in, so it is not loaded from a path.
	local entries = {}
	local wantsRequire, explicit = true, false
	for _, entry in ipairs(packages.pluginConfig(server, uri)) do
		if entry == "!lye-plugin-require" then
			wantsRequire = false
		elseif entry == "lye-plugin-require" then
			explicit = true
		else
			entries[#entries + 1] = entry
		end
	end
	---@param message string
	local function report(message)
		-- A fault in a plugin is the plugin author's to fix, and the user's to see once.
		server.server:log(message, framework.LOG.warning)
	end
	---@param name string
	local function pluginAt(name)
		-- A plugin named rather than pathed is a module, and a module of this package is one lde
		-- linked into its `target/`: the same place `require` finds, so `lde add` is how one is
		-- installed and `lye.json` is where it is turned on.
		return packages.moduleFile(server, name, uri)
	end
	local specs = plugin.load(entries, root, pluginAt, report)
	if wantsRequire or explicit then
		table.insert(specs, 1, plugin.spec(requireCompletion, "lye-plugin-require", report))
	end
	server.plugins_[root or ""] = specs
	return specs
end

--- The file extensions the workspace's plugins claim, as selectors an LSP client can use. Only
--- extensions other than `lua` are returned: a `.lua` document is already in the client's default
--- selector, and registering it twice would make every provider run twice.
---@param server lye.Host|lye.Server
---@return { scheme: string, pattern: string }[]?
function packages.extensionSelectors(server)
	local root = server.server.rootPath
	if not root then return nil end
	-- Loaded here rather than at module load: a workspace with no plugin never pays for the walk.
	local check = require("lye-lsp.check")
	local selectors = {}
	for _, extension in ipairs(check.extensions(root)) do
		local clean = extension:gsub("^%.", "")
		if clean ~= "" and clean ~= "lua" then
			selectors[#selectors + 1] = { scheme = "file", pattern = "**/*." .. clean }
		end
	end
	if #selectors == 0 then return nil end
	return selectors
end

--- What lye reads of a document, and the way back to what the editor holds. A plugin for another
--- language lowers the document — `lye.json` names it — and then the analysis reads the lowered
--- text while every position and range an editor sees is the one it wrote. With nothing lowered
--- the text is the document itself and the map moves nothing.
---@class lye.View
---@field source string the document as the editor holds it
---@field sourceIndex lye.framework.LineIndex the line index of that text
---@field text string what the analysis reads
---@field index lye.framework.LineIndex the line index of that text
---@field map lye.plugin.Map
---@field specs lye.plugin.Spec[]

---@param server lye.Server
---@param uri string
---@return lye.View?
function packages.view(server, uri)
	---@type lye.framework.Document?
	local document = server.server.documents:get(uri)
	if not document then return nil end
	server.views = server.views or {}
	server.viewByIndex = server.viewByIndex or {}
	local held = server.views[uri]
	if held and held.source == document.text then return held end

	local specs = packages.plugins(server, uri)
	local context = {
		uri = uri, source = document.text, text = document.text, root = packages.packageRoot(server, uri),
	}
	local map = plugin.lower(specs, context, function(message)
		server.server:log(message, framework.LOG.warning)
	end)
	local view = {
		source = document.text, sourceIndex = document.lineIndex,
		text = map.text, index = document.lineIndex, map = map, specs = specs,
	}
	if not map:isEmpty() then
		-- The lowered text is its own text: a line index of its own is what turns an offset of it
		-- into a position, and nothing else reads the one it replaced.
		view.index = position.buildLineIndex(view.text)
	end
	if held then
		-- The view this one replaces was found by the line index of the text it was built from, and
		-- a keystroke builds a new one: leaving the old pair behind keeps a document's worth of
		-- lowered text and its map alive for every keystroke of a session.
		if server.viewByIndex[held.sourceIndex] == held then server.viewByIndex[held.sourceIndex] = nil end
		if held.index ~= held.sourceIndex and server.viewByIndex[held.index] == held then
			server.viewByIndex[held.index] = nil
		end
	end
	server.views[uri] = view
	server.viewByIndex[document.lineIndex] = view
	server.viewByIndex[view.index] = view
	return view
end

--- What a plugin is handed for a position: the document, both texts, and the original offset.
---@param server lye.Server
---@param uri string
---@param offset integer byte offset into the document the editor holds
---@param diagnostics lye.lsp.Diagnostic[]?
---@return lye.plugin.NavigationContext?
function packages.navigationContext(server, uri, offset, diagnostics)
	local view = packages.view(server, uri)
	local nameTable = server.names
	local names = nameTable and nameTable[uri]
	if not view or not names then return nil end
	return {
		uri = uri, source = view.source, text = view.text, offset = offset,
		parsed = names.parser, analysis = names, map = view.map, diagnostics = diagnostics,
		specs = view.specs,
	}
end

--- Where the map of a document is, from a line index that belongs to it: a range is written with
--- the text it was read from, and that pair is the document's own.
---@param server lye.Server
---@param index lye.framework.LineIndex?
---@return lye.View?
function packages.viewOf(server, index)
	return index and server.viewByIndex and server.viewByIndex[index] or nil
end

--- Where this session keeps what it works out: the workspace the editor opened, so a second
--- editor on the same project reads what the first one worked out. A run that named a directory —
--- `LYE_CACHE_DIR`, or the command line — has said where it wants everything, and this leaves it
--- there.
---@param server lye.Server|lye.Host
---@return nil
function packages.useWorkspaceCache(server)
	local root = server.server.rootPath
	local isKnown = root ~= nil and root ~= ""
	if isKnown and not cache.named() then cache.setRoot(root .. "/.lye") end
	-- Once per session, before it writes anything: entries of another build, and whatever this one
	-- left beyond its budget, are not answers read again. The session sweeps again as it idles.
	if isKnown or cache.named() then cache.startupSweep() end
end

--- What one document declares, which `declaredBy` keeps after its analysis is dropped.
---@param file lye.doc.File

return packages
