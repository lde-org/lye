--[[
	The farm: what a package links into its `target/`, and what a run keeps for the next one.

	A file is read against two things that are not its own annotations — the batch's declarations
	and everything linked into its package's `target/`, because a dependency's class is as real to
	it as its own. Both are resolved once per package and merged into a scope.

	The store is what a run keeps between runs: the digest of every annotation in the batch and of
	each package's links, and the text of the files read on the way. A check builds one; a one-file
	check and a run with the cache off have none.
]]

local fs = require("fs")
local rapidhash = require("rapidhash")
local cache = require("lye-lsp.cache")
local doc = require("lye-doc")
local classes = require("lye-doc.class")
local methodIndex = require("lye-lsp.method_index")
local shared = require("lye-lsp.check.shared")
local plugins = require("lye-lsp.check.plugins")
local types = require("lye-doc.type")

local farm = {}

--- The class a batch declares, read together with the one a package links. The batch's own
--- fields win — they are the files this run is about — and the linked class fills in what only
--- it knows. One package's stub then adds to a dependency's full `lua.State` rather than
--- replacing it for every package of the run.
---@param preferred boolean|lye.Type the batch's answer, when it built one
---@param linked boolean|lye.Type what the package links into `target/`
---@return boolean|lye.Type
function farm.mergeDeclared(preferred, linked)
	if not types.isType(preferred) or not types.isType(linked) then return preferred end
	if preferred:kind() ~= types.KIND.class or linked:kind() ~= types.KIND.class then
		return preferred
	end
	local merged = types.copy(preferred)
	if merged == nil then return preferred end
	for index = 1, linked:fieldCount() do
		local name, held = linked:fieldAt(index)
		if merged:field(name) == nil then merged:setField(name, held) end
	end
	return merged
end

--- Whether a document declares anything a namespace can hold: a class, an alias or an enum. A file
--- with only `@param`/`@return` annotations declares no name, and `classes.declare` reads nothing
--- from it; most linked files of this repository are like that, and skipping them is most of what
--- resolving a package's links costs.
---@param file lye.doc.File
---@return boolean
function farm.declares(file)
	for _, annotation in ipairs(file.annotations) do
		local tag = annotation.tag
		if tag == "class" or tag == "alias" or tag == "enum" then return true end
	end
	return false
end

--- The names the modules linked into a package's `target/` declare. A dependency's class is as
--- real to a file as its own package's, and a check that only knew the files it was handed reported
--- every `clap.Args` and `process.Child` as a type nothing declares — which is what the editor,
--- reading the same `target/`, does not.
---@param root string the package root
---@param cache table<string, table<string, boolean|lye.Type>>
---@param paths string[]? the files under `target/`, when a run has already listed them
function farm.linkedDeclarations(root, cache, paths)
	local held = cache[root]
	if held then return held end
	local found = {}
	local target = shared.absolute(root) .. "/target"
	if fs.isdir(target) then
		-- Every file's names are read into one namespace before any is resolved: a class of one
		-- file holds a field whose type is an alias of another — `lde.Package.Config.features` is
		-- `lde.Package.Config.FeatureDefinitions` — and resolving the class with the file it is
		-- written in alone left that field a name nothing stands for. A link farm holds the same
		-- file under every package that depends on it, so the walk stops at the cap rather than
		-- reading the closure of every closure; a run whose cache has already listed the farm —
		-- its digest is taken over the same files — hands the list over instead of walking again.
		local parsedFiles = {} ---@type lye.doc.File[]
		---@type { methods: lye.WorkspaceMethod[], fromLinks: boolean }[]
		local methodLists = {}
		-- A package often links its own source into `target/` beside its dependencies. Those files
		-- are the batch's own and are resolved by their own analysis; a definition module of a
		-- dependency is the one whose namespaced methods (`function State:…` for `lua.State`) the
		-- link alone can attach.
		local ownPrefix = target .. "/" .. (shared.absolute(root):match("([^/]+)$") or "")
		---@param file string
		local function read(file)
			if #parsedFiles >= 2000 then return end
			local source = shared.readSource(file)
			if type(source) ~= "string" then return end
			local key = shared.textKey(source)
			local parsed = shared.docsByText[key]
			if parsed == nil then
				local isOk, one = pcall(doc.parse, source)
				---@cast one lye.doc.File
				if isOk then shared.docsByText[key] = one end
				if isOk then parsed = one else parsed = nil end
			end
			if type(parsed) == "table" then
				if farm.declares(parsed) then parsedFiles[#parsedFiles + 1] = parsed end
				local analysis = plugins.analysisKey(file, source)
				local declarations = shared.declarationsByKey[analysis]
				if not declarations then
					declarations = plugins.pluginDeclarations(file, source, parsed)
					shared.declarationsByKey[analysis] = declarations
				end
				for _, declaration in ipairs(declarations) do
					if farm.declares(declaration) then parsedFiles[#parsedFiles + 1] = declaration end
				end
				local methods = shared.methodsByText[shared.textKey(source)]
				if not methods then
					methods = methodIndex.scan(source, parsed.annotations)
					shared.methodsByText[shared.textKey(source)] = methods
				end
				methodLists[#methodLists + 1] = {
					methods = methods, fromLinks = file:sub(1, #ownPrefix) ~= ownPrefix,
				}
			end
		end
		if paths then
			for _, file in ipairs(paths) do read(file) end
		else
			for file in fs.scan(target, "**/*.lua", {
				absolute = true, followSymlinks = true, ignore = shared.ignored,
			}) do
				---@cast file string
				read(file)
			end
		end
		-- What each name means, resolved once for the whole package: a dependency's alias is as
		-- real to a reader as its own, and a bare name refuses every argument made of it.
		found = classes.declare(parsedFiles, shared.prelude())
		for _, entry in ipairs(methodLists) do
			methodIndex.add(found, entry.methods, entry.fromLinks)
		end
	end
	cache[root] = found
	return found
end

--- What a run keeps for the next one: the digest of everything a file is read against, and the
--- text of the files read on the way. `check.files` builds one; `check.file` and a run with the
--- cache off have none, and every file is then checked the way it always was.
---
--- There is no size/mtime manifest: measured on this repository, a warm run over the unchanged
--- tree is 0.08-0.10 s, of which hashing the sources is under the noise — a manifest would add a
--- second thing to validate and save nothing. A file's text key is its content hash, and a change
--- to it is the one thing that makes the entry a miss.
---@class lye.check.Store
---@field annotations string the digest of every annotation in the batch, which `declared` is built from
---@field keys table<string, string> the text key of each file of the batch, by path
---@field hashes table<string, string|false> the text key of a file read on demand, by path
---@field farms table<string, string> each package's `target/` digest, by package root
---@field farmFiles table<string, string[]> the files each digest was taken over
---@field roots string[] the packages the batch belongs to, sorted
---@field farmDigest string? the digest of every one of their `target/` trees
---@field isCold boolean whether nothing this run writes is read again, so a farm digest names no earlier answer
---@field isShared boolean? whether another process of this run may read what this one writes; nil means it may
local Store = {}
Store.__index = Store

---@param paths string[]
---@param keysByPath table<string, string>
---@param docsByText table<string, lye.doc.File|false>
---@param isCold boolean? whether this run keeps nothing, so no answer it writes can be read again
function Store.new(paths, keysByPath, docsByText, isCold)
	local parts = {}
	for _, path in ipairs(paths) do
		local key = keysByPath[path]
		local parsed = key and docsByText[key]
		parts[#parts + 1] = path
		if parsed then
			for _, annotation in ipairs(parsed.annotations) do
				-- Everything `classes.declare` reads from an annotation, and nothing that moves
				-- with it: a run whose annotations hash the same declares the same names.
				parts[#parts + 1] = (annotation.tag or "") .. "\0" .. (annotation.name or "") .. "\0"
				.. (annotation.text or "") .. "\0" .. (annotation.type or "") .. "\0"
				.. (annotation.typeText or "")
			end
		end
	end
	local roots, seen = {}, {}
	for _, path in ipairs(paths) do
		local root = shared.packageOf(path)
		if root and not seen[root] then
			seen[root] = true
			roots[#roots + 1] = root
		end
	end
	table.sort(roots)
	return setmetatable({
		annotations = rapidhash.hex(table.concat(parts, "\1")),
		keys = keysByPath, hashes = {}, farms = {}, farmFiles = {}, roots = roots,
		isCold = isCold == true,
	}, Store)
end

--- The text key of a file, read and hashed once: what a dependency's text is says whether an
--- answer that depended on it still holds.
---@param path string
---@param self lye.check.Store
function Store:keyOf(path)
	local held = self.hashes[path]
	if held ~= nil then return held end
	local text = shared.readSource(path)
	held = type(text) == "string" and shared.textKey(text) or false
	self.hashes[path] = held
	return held
end

--- Everything linked into a package's `target/`, and the digest of their texts: a change to any
--- of them changes what a file of that package is read against.
---@param owner string
---@param self lye.check.Store
function Store:farm(owner)
	local held = self.farms[owner]
	if held then return held end
	-- A run that keeps nothing reads nothing back, so a digest over what a file was read against
	-- has no earlier answer to separate this one from: the salt is the same for every worker of
	-- the run, and hashing every linked file to name it would be paid for no reader.
	if self.isCold then
		self.farms[owner] = ""
		return ""
	end
	local files = {} ---@type string[]
	local target = shared.absolute(owner) .. "/target"
	if fs.isdir(target) then
		for file in fs.scan(target, "**/*.lua", {
			absolute = true, followSymlinks = true, ignore = shared.ignored,
		}) do
			---@cast file string
			files[#files + 1] = file
		end
		table.sort(files)
	end
	local parts = {}
	for _, path in ipairs(files) do parts[#parts + 1] = path .. "=" .. tostring(self:keyOf(path)) end
	self.farmFiles[owner] = files
	self.farms[owner] = rapidhash.hex(table.concat(parts, "\1"))
	return self.farms[owner]
end

--- One digest over every package's links: an interface is read against all of them, because the
--- same module is reached through whichever package's `target/` the requiring file sits in, and
--- the answer must not depend on that. The batch's annotations already invalidate every interface
--- together, so this is no coarser than the digest beside it.
---@param self lye.check.Store
function Store:farmsDigest()
	local held = self.farmDigest
	if held then return held end
	if self.isCold then
		self.farmDigest = ""
		return ""
	end
	local parts = {}
	for _, root in ipairs(self.roots) do parts[#parts + 1] = self:farm(root) end
	self.farmDigest = rapidhash.hex(table.concat(parts, "\1"))
	return self.farmDigest
end

--- The entry a previous run left for this file, when the file, the batch's annotations and the
--- package's `target/` are all what they were: what a file of that package can require is what is
--- linked there, so that digest covers every module an analysis of it could have read.
---@param path string
---@param key string
---@param owner string?
---@param self lye.check.Store
function Store:hit(path, key, owner)
	-- A cold run nothing shares with writes no entry, so every question is answered before the
	-- directory is asked: the file read would be a miss every time.
	if self.isCold and self.isShared == false then return nil end
	local packageFarm = owner and self:farm(owner) or ""
	local entry = cache.load(cache.key(key, self.annotations, packageFarm, path))
	if not entry or entry.text ~= key or entry.key ~= cache.codeVersion() then return nil end
	return entry
end

--- Keep what this file came to, against the same digest the next run will ask its questions with.
---@param path string
---@param key string
---@param owner string?
---@param entries { start: integer, stop: integer?, severity: integer?, code: string?, message: string }[]
---@param self lye.check.Store
function Store:keep(path, key, owner, entries)
	-- A cold run that no worker shares with has no reader for this entry: it would be written to
	-- a directory the run deletes and never asked for. The answer is already the caller's.
	if self.isCold and self.isShared == false then return end
	local stored = {}
	for index, entry in ipairs(entries) do
		stored[index] = {
			start = entry.start, stop = entry.stop or entry.start,
			severity = entry.severity, code = entry.code, message = entry.message,
		}
	end
	local packageFarm = owner and self:farm(owner) or ""
	cache.save(cache.key(key, self.annotations, packageFarm, path), {
		text = key, key = cache.codeVersion(), diagnostics = stored,
	})
end

--- What a file of a package is read against: what the batch declares and everything linked into
--- the package's `target/`, merged once per package. The merge is what makes a dependency's class
--- as real to a file as its own, and what an alias of another file means where it is used.
---@param owner string
---@param scopes table<string, table<string, boolean|lye.Type>>
---@param elsewhere table<string, boolean|lye.Type>?
---@param store lye.check.Store?
function farm.scopeFor(owner, scopes, elsewhere, store)
	local held = scopes[owner]
	if held then return held end
	local scope = {}
	-- What is linked into `target/` is what a file can require. The batch is read on top: a
	-- package that links its own source there may have an older copy, and the files being checked
	-- are the ones this run is about.
	for name, value in pairs(farm.linkedDeclarations(owner, scopes, store and store.farmFiles[owner])) do
		scope[name] = value
	end
	-- A name this package links is its own answer; another package's copy only fills what this
	-- one does not link, so one package's linked stub cannot replace another's full class.
	for name, value in pairs(elsewhere or {}) do
		if scope[name] == nil then scope[name] = value end
	end
	scopes[owner] = scope
	return scope
end

farm.Store = Store

return farm
