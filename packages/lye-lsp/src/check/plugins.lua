--[[
	What a file says in a language a plugin knows, and where a module name resolves.

	The text lye reads of a file is the text a plugin lowered, and the map it leaves carries a
	finding back to the bytes a reader wrote. Loading a plugin compiles the language it reads, so
	one package's plugins are loaded once for the whole run. A module name resolves by the rule a
	package's `target/` and its `requirePaths` answer, without reading the file.
]]

local fs = require("fs")
local env = require("env")
local json = require("lye-json")
local plugin = require("lye-plugin")
local pluginSource = require("lye-plugin.source")
local Parser = require("lye-parser")
local ast = require("lye-parser.ast")
local AST_KIND = ast.KIND
local analyzerNames = require("lye-analyzer.names")
local platform = require("lye-analyzer.platform")
local config = require("lye-lsp.config")
local features = require("lye-lsp.features")
local shared = require("lye-lsp.check.shared")

local plugins = {}

--- What a run's files already answered about module resolution. A run reads a `lye.json` and asks
--- the filesystem once per `(owner, name)`: a batch resolves the same names from every file that
--- requires them, and re-reading every file's `lye.json` per name was most of the pre-pass. The
--- tables are cleared by `beginRun`, so a later run in the same process, or an editor that created
--- a module file, sees the filesystem again; before the first `beginRun` call nothing is cached and
--- every question reaches the disk exactly as it did before.
local runCwd = nil
local requirePathsByDir = {}
local candidateByKey = {}
local pathByKey = {}
local binaryByKey = {}
local seenCandidate = {}
local seenPath = {}
local seenBinary = {}

--- Begin a run: the memoized answers of the previous one are no longer the filesystem's.
--- Called by `check.files` and `check.file`; a caller that resolves modules directly — a worker
--- process, which is one run from start to exit — starts one on its first question instead.
function plugins.beginRun()
	requirePathsByDir = {}
	candidateByKey = {}
	pathByKey = {}
	binaryByKey = {}
	seenCandidate = {}
	seenPath = {}
	seenBinary = {}
	runCwd = shared.absolute(env.cwd())
end

--- A run that has not begun yet, or one whose directory changed under it, starts now.
local function ensureRun()
	local cwd = shared.absolute(env.cwd())
	if runCwd ~= cwd then plugins.beginRun() end
end

--- The `requirePaths` a directory's `lye.json` names, each resolved the way `package.path`
--- resolves one: an absolute pattern is left alone, a relative one is read from the directory
--- that declared it. The same rule `Lye:requirePaths` follows.
---@param dir string
---@return string[]
local function requirePathsOf(dir)
	local held = requirePathsByDir[dir]
	if held then return held end
	local out = {}
	local written = shared.readSource(dir .. "/lye.json")
	if type(written) ~= "string" then
		requirePathsByDir[dir] = out
		return out
	end
	local ok, config = pcall(json.decode, written)
	if not ok or type(config) ~= "table" then
		requirePathsByDir[dir] = out
		return out
	end
	local patterns = config.requirePaths
	if type(patterns) ~= "table" then
		requirePathsByDir[dir] = out
		return out
	end
	for _, pattern in ipairs(patterns) do
		if type(pattern) == "string" and pattern ~= "" then
			out[#out + 1] = pattern:sub(1, 1) == "/" and pattern or (dir .. "/" .. pattern)
		end
	end
	requirePathsByDir[dir] = out
	return out
end

--- The name an lde package writes in its `lde.json`, when the package is one.
local packageNameCache = {} ---@type table<string, string|false>
---@param owner string?
---@return string?
function plugins.packageNameOf(owner)
	if not owner then return nil end
	local held = packageNameCache[owner]
	if held ~= nil then return held or nil end
	local written = shared.readSource(owner .. "/lde.json")
	local name
	if type(written) == "string" then
		local ok, config = pcall(json.decode, written)
		if ok and type(config) == "table" then
			local fields = config
			if type(fields.name) == "string" then name = fields.name end
		end
	end
	packageNameCache[owner] = name or false
	return name
end

--- Whether a `require` names a C library lde installed beside the Lua modules: a `.so`, `.dll`
--- or `.dylib` under the package's `target/`. Those have no source to read, but the module exists.
---@param owner string
---@param name string
---@return boolean
local function binaryModuleAt(owner, name)
	-- A dependency a feature flag disabled has no modules, C libraries included.
	if features.disabledDependency(owner, name, shared.absolute(env.cwd())) then return false end
	local base = shared.absolute(owner)
	local tail = name:gsub("%.", "/")
	for _, suffix in ipairs({ ".so", ".dll", ".dylib" }) do
		if fs.exists(base .. "/target/" .. tail .. suffix) then return true end
	end
	return false
end

---@param owner string
---@param name string
---@return boolean
function plugins.binaryModulePath(owner, name)
	ensureRun()
	local key = owner .. "\0" .. name
	if seenBinary[key] then return binaryByKey[key] end
	local found = binaryModuleAt(owner, name)
	seenBinary[key] = true
	binaryByKey[key] = found
	return found
end

--- The file a module name resolves to inside a package's `target/`, without reading it: lde
--- links every module a package can reach under that directory, so one rule answers a dependency
--- and a sibling alike. A name a feature flag disabled, or one that only names an inactive
--- module, is not found even when the file is there.
local moduleAt, candidateAt

---@param owner string
---@param name string
---@return string? path
function plugins.modulePath(owner, name)
	ensureRun()
	local key = owner .. "\0" .. name
	if seenPath[key] then return pathByKey[key] end
	local found = moduleAt(owner, name)
	seenPath[key] = true
	pathByKey[key] = found
	return found
end

--- The answer `modulePath` gives before its memo: the candidate, then the feature flags.
---@param owner string
---@param name string
---@return string? path
function moduleAt(owner, name)
	local found = plugins.modulePathCandidate(owner, name)
	if not found then return nil end
	local workspaceRoot = shared.absolute(env.cwd())
	if features.disabledDependency(owner, name, workspaceRoot) then return nil end
	if features.isInactiveFile(found, workspaceRoot) then return nil end
	return found
end

--- Where a module name resolves, before the feature flags are asked whether it is there. A build
--- drops an excluded module, but an editor reads the checkout, so the file can exist and still
--- not be part of the program.
---@param owner string
---@param name string
---@return string? path
function plugins.modulePathCandidate(owner, name)
	ensureRun()
	local key = owner .. "\0" .. name
	if seenCandidate[key] then return candidateByKey[key] end
	local found = candidateAt(owner, name)
	seenCandidate[key] = true
	candidateByKey[key] = found
	return found
end

--- The filesystem walk `modulePathCandidate` does once per run and name.
---@param owner string
---@param name string
---@return string? path
function candidateAt(owner, name)
	local base = shared.absolute(owner)
	local tail = (name:gsub("%.", "/"))
	-- A project that named its search paths wins: they are what its own `require` reads, and a
	-- root `lye.json` (a workspace of packages, say) describes the same tree from above.
	local roots = { base } ---@type string[]
	local cwd = shared.absolute(env.cwd())
	if cwd ~= base then roots[#roots + 1] = cwd end
	for _, dir in ipairs(roots) do
		for _, pattern in ipairs(requirePathsOf(dir)) do
			local candidate = pattern:gsub("%?", function() return tail end)
			if fs.exists(candidate) then return candidate end
		end
	end
	-- The directory a name is resolved from, and the run's own directory. Both are roots a
	-- `require` in this project may mean: a project without an `lde.json` is checked from where
	-- it sits, and a dev dependency's file is linked under the run's `target/`. The report of a
	-- module that cannot be typed already looks in both.
	for _, dir in ipairs(roots) do
		local candidates = {
			dir .. "/target/" .. tail .. ".lua",
			dir .. "/target/" .. tail .. "/init.lua",
			-- A package's own tests are Lua modules too, and `require("tests.lib.client")`
			-- names the file as it sits in the checkout — the run copies them under target/
			-- only when it runs the tests, which a check does not do.
			dir .. "/" .. tail .. ".lua",
			dir .. "/" .. tail .. "/init.lua",
		}
		for _, candidate in ipairs(candidates) do
			---@cast candidate string
			if fs.exists(candidate) then return candidate end
		end
	end
end

--- The reason a module name is not found, when a feature flag is why: the flags that would turn
--- it on.
---@param owner string? the requiring package
---@param name string
---@return string? message
function plugins.unavailableMessage(owner, name)
	local reason = features.unavailableMessage(owner, name, shared.absolute(env.cwd()))
	if reason then return reason end
	if not owner then return nil end
	local found = plugins.modulePathCandidate(owner, name)
	if not found then return nil end
	local flags = features.inactiveFileFlags(found, shared.absolute(env.cwd()))
	if not flags then return nil end
	return features.message(name, flags)
end

--- Whether a source file is an inactive module of its package: no flag claiming it is active for
--- the target, so the file is not part of the program and nothing is reported from it.
---@param path string
---@return boolean
function plugins.isInactiveFile(path)
	return features.isInactiveFile(path, shared.absolute(env.cwd()))
end

--- The plugins each package asked for, by its root — or by the run's own directory when a file
--- belongs to no package. Loading a plugin compiles the language it reads, so one package's
--- plugins are loaded once for the whole run.
local pluginsByPackage = {} ---@type table<string, lye.plugin.Spec[]>

--- The plugins a package asked for, loaded once per package: `lye.json` beside the package and in
--- the directory the run was started in, the package's answer winning — the way an editor session
--- reads them, so that a file is checked in whatever language its package said it is written in.
--- A plugin named rather than pathed is a module the package installed, which is one lde linked
--- into its `target/`: the same place a `require` finds. A plugin that cannot be loaded goes to the
--- run's error stream, because that is a fault of the run rather than of the file being checked.
---@param path string
function plugins.pluginsFor(path)
	local owner = shared.packageOf(path)
	local key = owner or ""
	local held = pluginsByPackage[key]
	if held then return held end

	local entries, seen = {}, {}
	---@param dir string
	local function read(dir)
		if seen[dir] then return end
		seen[dir] = true
		local written = shared.readSource(dir .. "/lye.json")
		if type(written) ~= "string" then return end
		local ok, config = pcall(json.decode, written)
		if not ok or type(config) ~= "table" or type(config.plugins) ~= "table" then return end
		for _, entry in ipairs(config.plugins) do
			if type(entry) == "string" and entry ~= "" then
				local named = entry:sub(1, 1) ~= "!" and entry:sub(1, 1) ~= "/"
				and (entry:sub(1, 1) == "." or entry:sub(-4) == ".lua")
				entries[#entries + 1] = named and (shared.absolute(dir .. "/" .. entry:gsub("^%./", ""))) or entry
			end
		end
	end
	if owner then read(shared.absolute(owner)) end
	read(shared.absolute(env.cwd()))

	---@param name string
	local function moduleAt(name) return plugins.modulePath(owner or env.cwd(), name) end
	---@param message string
	local function reportPlugin(message) io.stderr:write("check: " .. message .. "\n") end
	local specs = plugin.load(entries, owner and shared.absolute(owner) or shared.absolute(env.cwd()),
		moduleAt, reportPlugin)
	pluginsByPackage[key] = specs
	return specs
end

--- The platform a file's comparisons are read against: its package's `lye.json` and the
--- workspace's, in the order the diagnostic policy is read in. The file's own project answers even
--- when the run was started elsewhere, which is what a batch of several trees needs.
---@param path string
---@param workspaceRoot string? the root the workspace's `lye.json` is read from; the run's directory
---	when the caller has none of its own
---@return lye.Target?
function plugins.targetOf(path, workspaceRoot)
	local dir = shared.packageOf(path) or shared.moduleRoot(path)
	local settings = config.forPath(dir, workspaceRoot or shared.absolute(env.cwd()))
	return settings and settings.target or nil
end

--- What the feature flags open for a file's package: part of the key a pre-pass and an analysis
--- are kept under, because an answer read with a dependency enabled is a different answer.
---@param path string
---@return string
function plugins.featureKey(path)
	return features.digest(shared.packageOf(path), shared.absolute(env.cwd()))
end

--- The key an analysis is kept under: what lye reads of the file, the plugins that read it, and
--- the platform its comparisons are read against. The ffi plugin is what gives a cdef block its
--- types, so a workspace that turned it off must not read the answer from when it was on; two
--- targets leave different branches active, so they are different answers too.
---@param path string
---@param written string
---@param workspaceRoot string? the root the feature flags are read against; the run's directory
---	when a caller has none of its own. A store names its root so a record does not depend on
---	where the process that wrote it was started.
function plugins.analysisKey(path, written, workspaceRoot)
	local owner = shared.packageOf(path)
	local root = workspaceRoot or shared.absolute(env.cwd())
	return shared.textKey(written .. "\0" .. plugin.digest(plugins.pluginsFor(path))
		.. "\0" .. platform.digest(plugins.targetOf(path, root))
		.. "\0" .. features.digest(owner, root))
end

--- The types a file's plugins declare, for the batch's shared namespace. A type a plugin
--- contributes is a type of the workspace, exactly like a `---@class` the file wrote: `VkBuffer`
--- in one file is the `VkBuffer` another file's header declared. The file's own analysis reads
--- the same contribution; this is what makes it visible to every other file in the run.
---@param path string
---@param written string
---@param annotations lye.doc.File
---@param tokens lye.lexer.Tokens? the text's tokens, when the pre-pass already read them
---@return lye.doc.File[]
function plugins.pluginDeclarations(path, written, annotations, tokens)
	local specs = plugins.pluginsFor(path) --[[@as lye.plugin.Spec[] ]]
	local hasTypes = false
	for _, spec in ipairs(specs) do
		if spec.types then hasTypes = true break end
	end
	if not hasTypes then return {} end
	-- The tree is built only when a plugin reads it: the ffi plugin asks for it only in a file that
	-- mentions `ffi`, and parsing every file of the batch up front was most of a warm run's time.
	-- The tokens are handed over when the caller has them, so a plugin can rule a file out without
	-- the tree at all.
	---@type lye.Tree|false|nil
	local tree
	local context = {
		uri = "file://" .. shared.absolute(path),
		source = written,
		text = written,
		annotations = annotations,
		tokens = tokens,
	}
	---@param node lye.Node
	function context.callName(node)
		local held = context.parsed
		if not held then return nil end
		return analyzerNames.callName(held, node:index())
	end
	setmetatable(context, {
		__index = function(_, key)
			if key ~= "parsed" then return nil end
			if tree == nil then
				local ok, held = pcall(function() return Parser.new(written):parse() end)
				tree = ok and held or false
			end
			return tree or nil
		end,
	})
	---@cast context lye.plugin.TypeContext
	return plugin.declarations(specs, context, function() end)
end

--- What lye reads of a file: the text itself, lowered when the package it belongs to asked for a
--- plugin that knows its language. The map is what carries a finding back to the file it was found
--- in, so a report says where a reader would look for it.
---
--- Kept by the file and the text, because a run asks twice: once for the batch it builds and once
--- for each file it checks, and a plugin that compiles a language is not something to do twice for
--- one unchanged file.
---@type table<string, { text: string, map: lye.plugin.Map }>
local loweredBySource = {}

--- The key a lowering is remembered under in this process: the name it was read by, the text, and
--- the plugins that read it.
---@param path string
---@param source string
---@param digest string
local function loweringKey(path, source, digest)
	return path .. "\0" .. shared.textKey(source) .. "\0" .. digest
end

---@param path string
---@param source string
---@return string text
---@return lye.plugin.Map map
function plugins.lowered(path, source)
	local specs = plugins.pluginsFor(path)
	if #specs == 0 then return source, shared.IDENTITY end
	local digest = plugin.digest(specs)
	local cacheKey = loweringKey(path, source, digest)
	local held = loweredBySource[cacheKey]
	if held then return held.text, held.map end
	local context = { uri = path, source = source, text = source, root = shared.packageOf(path) }
	local map = plugin.lower(specs, context, function(message)
		io.stderr:write("check: " .. message .. "\n")
	end)
	loweredBySource[cacheKey] = { text = map.text, map = map }
	return map.text, map
end

--- Remember a lowering a previous run's entry rebuilt, so a check of the same text does not run
--- the plugin again for one unchanged file.
---@param path string
---@param source string
---@param digest string
---@param written string
---@param map lye.plugin.Map
function plugins.rememberLowering(path, source, digest, written, map)
	loweredBySource[loweringKey(path, source, digest)] = { text = written, map = map }
end

--- The stages a lowering went through, as the edits each one wrote, or nil when no stage changed
--- the text. A map holds methods and is not written to the cache; the edits are what make it, and
--- `pluginSource.lower` over them makes the same map again.
---@param map lye.plugin.Map
function plugins.loweringStages(map)
	---@type lye.plugin.Map[]
	local stages = (map --[[@as lye.plugin.Chain ]]).maps or { map }
	local isLowered = false
	for _, stage in ipairs(stages) do
		if #stage.edits > 0 then isLowered = true end
	end
	if not isLowered then return nil end
	local edits = {}
	for index, stage in ipairs(stages) do edits[index] = stage.edits end
	return edits
end

--- The text a lowering reads and the map that carries a finding back, from the stages an earlier
--- run wrote. Nil when they do not rebuild exactly what they claim, which makes the entry a miss
--- rather than a wrong answer.
---@param source string
---@param stages lye.plugin.Edit[][]?
---@return string? written
---@return lye.plugin.Map? map
function plugins.rebuildLowering(source, stages)
	if not stages then return source, shared.IDENTITY end
	local maps, text = {}, source
	for _, edits in ipairs(stages) do
		local isOk, loweredText = pcall(pluginSource.lower, text, edits)
		if not isOk or type(loweredText) ~= "table" then return nil end
		---@cast loweredText lye.plugin.Map
		maps[#maps + 1] = loweredText
		text = loweredText.text
	end
	if #maps == 0 then return source, shared.IDENTITY end
	return text, pluginSource.chain(maps)
end

--- The text of a module the definitions ship, when `name` is one. A definition file that returns
--- a value is a module `require` may name: `ffi`, `jit`, `string.buffer`, and the test harness.
---@type table<string, string|false>
local builtinModules = {}
---@param name string
function plugins.builtinModule(name)
	local held = builtinModules[name]
	if held ~= nil then return held or nil end
	local sources = require("lye-defs")
	local source = sources[name]
	if type(source) ~= "string" then
		builtinModules[name] = false
		return nil
	end
	local parsed = Parser.new(source):parse()
	for at = 1, parsed:topLevelCount() do
		local child = parsed:topLevelAt(at)
		if parsed:kind(child) == AST_KIND.returnStmt then
			builtinModules[name] = source
			return source
		end
	end
	builtinModules[name] = false
end

return plugins
