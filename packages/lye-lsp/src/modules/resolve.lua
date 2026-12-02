--[[
	Resolving a module name to the type its file returns: the cache is read first, then the file is
	written through the plugin pipeline and analysed, and the answer is kept for the next ask.
]]

local rapidhash = require("rapidhash")
local fs = require("fs")
local cache = require("lye-lsp.cache")
local types = require("lye-doc.type")
local analyzer = require("lye-analyzer")
local platform = require("lye-analyzer.platform")
local plugin = require("lye-plugin")
local framework = require("lye-framework")
local timing = require("lye-lsp.timing")
local modulesPrelude = require("lye-lsp.modules.prelude")
local requiresModule = require("lye-lsp.modules.requires")
local records = require("lye-lsp.modules.records")

local resolve = {}

--- What `require("name")` comes to, read from the kept entry or analysed. `from` is the document
--- the require is written in, which says which package it resolves within; `target` is the
--- platform its platform comparisons are read against.
---@param self lye.Modules
---@param name string
---@param from string?
---@param target lye.Target?
---@return lye.Type?
function resolve.resolve(self, name, from, target)
	local path = self.lye.declarations:moduleFile(name, from)
	if not path then return nil end
	return resolve.resolvePath(self, path, target)
end

--- What the file at `path` returns, read from the kept entry or analysed. A pre-warm knows the
--- file a module is before it knows a name that reaches it, so the answer is asked for by path.
---@param self lye.Modules
---@param path string
---@param target lye.Target?
---@return lye.Type?
function resolve.resolvePath(self, path, target)
	local lye = self.lye
	local targetDigest = platform.digest(target)
	if self.requiring[path] then return nil end

	local uri = "file://" .. path
	local document = lye.server.documents:get(uri)
	local written = document and document.text
	if not written then
		written = fs.read(path)
		if not written then return nil end
	end

	local textKey = rapidhash.hex(written)
	local known = modulesPrelude.namedPreludeTypes(lye.prelude)
	local cached = self.entries[path]
	if cached and cached.textHash == textKey and cached.target == targetDigest then
		-- The module's own text is what it was; whether that answer is still the answer depends
		-- on the requires it was built from. A body edit in one of them that kept its exported
		-- type leaves this entry valid, which is the early cutoff the record buys.
		if self:requiresCurrent(cached) then
			self.hits += 1
			self.lastPath = path
			return records.touched(self, cached).type
		end
		self.bytes -= cached.bytes
		self.entries[path] = nil
		-- The entry persisted under this text is stale in the same way; do not read it back and
		-- hand out the answer this session just decided was no longer the answer.
		self.blocked[path] = true
	end

	-- A document that is open has been analysed in full, and that analysis already says what
	-- `require` of it gives back: reading it again as a module is the same work for the same
	-- answer, and a monorepo with several files of one package open pays it once per file.
	local open = lye.names[uri]
	if document and open and open.module ~= nil then
		if open.isDefinition then open.module = modulesPrelude.bindPrelude(open.module, lye.prelude) end
		self:keep(path, written, open.module, known, {
			textHash = textKey, target = targetDigest,
			requires = self:requiresOf(uri, open.requiredModules),
			declarationNames = open.declarationNames,
		})
		self.hits += 1
		self.lastPath = path
		return open.module
	end

	-- What an earlier session worked out for this module. It is read against the workspace's
	-- declarations, this package's links and the documents that were open, so the key says all
	-- three: a session that has the same ones reads the same answer, and one that does not reads
	-- nothing. The first module of a session pays for the scan it needs anyway to say so.
	lye.declarations:workspace()
	local owner = lye:packageRoot(uri)
	if owner then lye.declarations:package(owner) end
	local key = cache.key("module", textKey, lye.annotationsDigest or "",
		(lye.packageDigests or {})[owner] or "", plugin.digest(lye:plugins(uri)), targetDigest)
	-- An entry this session invalidated is still worth reading: its own record says whether the
	-- names and requires it was built from are the current ones. The block only stops a *stale*
	-- answer, and the digest below is what decides that now.
	---@type lye.ModuleEntry?
	local entry
	if not self.blocked[path] then entry = cache.load(key, known) --[[@as lye.ModuleEntry? ]] end
	-- An entry is the answer for this text only if it was written by this code version and its
	-- type hash is the hash of what it holds. An entry from before type hashes were written, one
	-- this run's serialisation names differently, or one a lost write damaged is a miss: it is
	-- re-analysed, never trusted.
	if entry and entry.key == cache.codeVersion() and entry.text == textKey
		and type(entry.typeHash) == "string" and (entry.module == false or types.isType(entry.module)) then
		local negative = entry.module == false
		local stored = entry.module
		if stored == false then stored = nil end
		local view = lye.declarations:view(uri)
		local base = lye.declarations.base and lye.declarations:base(uri) or view
		local current = type(entry.foreignNames) == "table"
			and modulesPrelude.foreignDigest(view, base, entry.foreignNames, known) or nil
		-- The entry's bytes passed their own hash, and the code version names the serialiser that
		-- wrote them, so the type read back is the type written and its hash is the one stored.
		-- Writing the graph out again only to hash it was half of a warm lookup's cost.
		local typeOk = true
		local foreignOk = entry.foreign == current
		local requiresOk = requiresModule.requiresStored(self, entry)
		if typeOk and foreignOk and requiresOk then
			-- The entry was built against its requires' answers, and a later lookup of this module
			-- checks it against what the session knows for them. A session that has not read them
			-- holds nothing to compare, and reading them only to compare a hash decodes the whole
			-- require closure — which was most of a warm lookup's cost. The entry names what each
			-- of them came to, so remember that as the witness instead: a later `requiresCurrent`
			-- compares against it, and a module that is actually read gets its own entry first.
			for _, required in pairs(entry.requires or {}) do
				if required.path and not self.entries[required.path] then
					self.trusted[required.path] = {
						textHash = required.textHash, typeHash = required.typeHash,
					}
				end
			end
			-- `false` is the answer a module that returns nothing came to: it is kept too, so a
			-- run after this one is not made to read the file again to learn nothing.
			local kept = stored
			if negative then kept = nil end
			self:keep(path, written, kept, known, {
				textHash = textKey, target = targetDigest,
				typeHash = entry.typeHash,
				key = key,
				requires = entry.requires,
				declarationNames = entry.declarationNames,
				foreignNames = entry.foreignNames,
			})
			self.hits += 1
			self.lastPath = path
			return kept
		end
	end

	self.requiring[path] = true
	timing.detail("module-miss", timing.now(), "path=%s", path)
	-- The module's own `require`s resolve within *its* package: a dependency's file is a document
	-- of that package, and what it can reach is what lde linked into that package's `target/`.
	-- A module reached through `require` is read for its type: its diagnostics belong to its own
	-- document, which is analysed on its own account when it is open.
	---@param inner string
	local function moduleAt(inner) return self:type(inner, uri, target) end
	---@param message string
	local function reportPlugin(message) lye.server:log(message, framework.LOG.warning) end
	local names = analyzer.analyze(written, lye.prelude, lye.declarations:view(uri), moduleAt,
		nil, nil, true, lye:isDefinition(uri), lye:plugins(uri), reportPlugin,
		{ uri = uri, target = target })
	self.requiring[path] = nil
	local kept = names.module
	if names.isDefinition then kept = modulesPrelude.bindPrelude(kept, lye.prelude) end
	local keptText = modulesPrelude.typeText(kept, known)
	local hash = keptText and rapidhash.hex(keptText) or nil
	local requires = self:requiresOf(uri, names.requiredModules)
	local view = lye.declarations:view(uri)
	local base = lye.declarations.base and lye.declarations:base(uri) or view
	local foreign = modulesPrelude.foreignDigest(view, base, names.foreignNames, known)
	self:keep(path, written, kept, known, {
		textHash = textKey, target = targetDigest,
		typeHash = hash,
		requires = requires,
		declarationNames = names.declarationNames,
		foreignNames = names.foreignNames,
		foreign = foreign,
		key = key,
	})
	self.misses += 1
	self.lastPath = path
	-- Kept for the sessions after this one. The graph is written as it stands: a placeholder in
	-- it is a placeholder in the answer, which is what a session that analysed the file would have
	-- had. A module that returns nothing is kept too, as `false`, and its hash is the hash of
	-- that word. A graph that cannot be written is kept in memory only.
	if hash then
		cache.save(key, {
			text = textKey,
			key = cache.codeVersion(),
			module = kept or false,
			typeHash = hash,
			requires = requires,
			declarationNames = names.declarationNames,
			foreignNames = names.foreignNames,
			foreign = foreign,
		}, known)
	end
	return kept
end

--- A document's code changed but its annotations did not: what it declares to another document
--- still stands, but a module that requires its file was read through the old text's exports and
--- is no longer valid. Only that dependency drops; a module that merely resolved one of its
--- declaration names keeps its answer.
---@param uri string
---@param self lye.Modules

return resolve
