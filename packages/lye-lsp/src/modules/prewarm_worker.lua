--[[
	One thread's side of the cold pre-warm.

	The session serialises the declaration views and the `require` edges of a document's closure
	into one shared block; each worker reads that block into its own arena, prepares the
	definitions, and answers a unit at a time by resolving the unit's module files through the very
	code the session would run. A unit is a strongly connected group of the require graph, so a
	cycle is read in one state with the order the session's walk reached it in.

	What this state works out is written to the module cache, which is the only thing that crosses
	back: the records are answers the session's own resolution would have made, keyed and
	validated the way it validates its own.
]]

local ffi = require("ffi")
local modulesPrelude = require("lye-lsp.modules.prelude")

local worker = {}

-- The session this state works units with, made by the setup job.
local session

---@class lye.prewarm.Handle
---@field join fun(self: lye.prewarm.Handle): unknown
---@field done fun(self: lye.prewarm.Handle): boolean

---@class lye.prewarm.Setup
---@field address string
---@field length integer
---@field cacheRoot string
---@field cacheVersion string?
---@field cacheEnabled boolean

---@class lye.prewarm.Unit
---@field id integer
---@field members { id: string, path: string }[]

---@class lye.prewarm.Graph
---@field views table<string, table<string, boolean|lye.Type>>
---@field bases table<string, table<string, boolean|lye.Type>>
---@field edges table<string, table<string, boolean|string>>
---@field rootsOf table<string, string>
---@field packageDigests table<string, string>
---@field annotationsDigest string
---@field target lye.Target?
---@field units lye.prewarm.Unit[]

---@param uri string
local function pathOf(uri)
	return (uri:gsub("^file://", ""))
end

--- The declarations a worker reads each module against: the flattened views the session handed
--- it, and the require edges it already resolved. Everything here is an answer copied into this
--- state's arena; nothing is read from the session.
---@param graph lye.prewarm.Graph
---@return table<string, unknown>
local function declarationsOf(graph)
	local empty = {}
	local declarations = { open = {} }
	---@param uri string
		local function rootOf(uri)
		return graph.rootsOf[pathOf(uri)] or ""
	end
	---@param _ unknown
	---@param uri string
		function declarations.view(_, uri)
		return graph.views[rootOf(uri)] or empty
	end
	---@param _ unknown
	---@param uri string
		function declarations.base(_, uri)
		return graph.bases[rootOf(uri)] or empty
	end
	---@param _ unknown
	---@param name string
	---@param from string?
	---@return string?
	function declarations.moduleFile(_, name, from)
		local byName = from and graph.edges[pathOf(from)] or nil
		local found = byName and byName[name] or nil
		if type(found) ~= "string" then return nil end
		return found
	end
	--- The cache key asks for what a module was read against; the keys the session named are
	--- already in the payload, so these have nothing to rebuild.
	function declarations.workspace() end
	function declarations.package() end
	return declarations
end

--- The `lye` facade `lye-lsp.modules` reads: the definitions, the declaration views, and the
--- digests and plugin list a record is keyed by.
---@param graph lye.prewarm.Graph
---@param prelude lye.analyzer.Prelude
---@return lye.ModuleHost
local function facadeOf(graph, prelude)
	local plugin = require("lye-plugin")
	local requireCompletion = require("lye-plugin-require")
	local function report() end
	-- The plugins this workspace loads: none of its own (the pre-warm is only asked for a
	-- workspace that names none), and the ones lye ships, which `plugin.load` turns on.
	local specs = plugin.load({}, nil, function() return nil end, report)
	table.insert(specs, 1, plugin.spec(requireCompletion, "lye-plugin-require", report))
	local facade = {
		prelude = prelude,
		names = {},
		declarations = declarationsOf(graph),
		server = {
			documents = { get = function() return nil end },
			log = function() end,
		},
		annotationsDigest = graph.annotationsDigest,
		packageDigests = graph.packageDigests,
	}
	---@param _ unknown
	---@param uri string
	---@return string?
	function facade.packageRoot(_, uri)
		return graph.rootsOf[pathOf(uri)]
	end
	---@param _ unknown
	---@param uri string
		function facade.isDefinition(_, uri)
		return pathOf(uri):match("%.d%.lua$") ~= nil
	end
	---@param _ unknown
	---@return lye.plugin.Spec[]
	function facade.plugins(_)
		return specs
	end
	return facade
end

--- Read the session's declarations into this state and make the module cache that will answer
--- units from it.
---@param payload lye.prewarm.Setup
local function setup(payload)
	local cache = require("lye-lsp.cache")
	cache.setRoot(payload.cacheRoot)
	cache.setEnabled(payload.cacheEnabled == true)
	if payload.cacheVersion then cache.setVersion(payload.cacheVersion) end

	local threading = require("threading")
	local block = threading.sharedFromAddress(payload.address)
	local bytes = ffi.string(ffi.cast("const char*", block:ptr()), payload.length)
	block:release()

	local analyzer = require("lye-analyzer")
	local prelude = analyzer.prelude(require("lye-defs"))
	local known = modulesPrelude.namedPreludeTypes(prelude)
	local serial = require("lye-doc.serial")
	local graph = serial.read(bytes, known)
	if type(graph) ~= "table" then return { ready = false } end
	---@cast graph lye.prewarm.Graph
	local Modules = require("lye-lsp.modules")
	-- The closure is a working set this state holds whole; a budget that evicted a dependency
	-- mid-closure would make a record name a text hash without the answer it stood for.
	local modules = Modules.new(facadeOf(graph, prelude), { maxBytes = 128 * 1024 * 1024 })
	session = { modules = modules, units = graph.units, target = graph.target }
	return { ready = true }
end

--- Work one unit: every module file its members name, read the way the session reads a module.
--- The plan hands a unit out only once its dependencies' answers are written, so a resolution
--- here finds them in the run's cache instead of working them out again.
---@param unitId integer
local function runUnit(unitId)
	local unit = session and session.units[unitId]
	if not unit then return { ok = false } end
	for _, member in ipairs(unit.members) do
		session.modules:typeAt(member.path, session.target)
	end
	return { ok = true }
end

--- The pool's entry point: a setup job when `unitId` is -1, a unit otherwise.
---@param payload lye.prewarm.Setup|false
---@param unitId integer
function worker.run(payload, unitId)
	if unitId == -1 then
		---@cast payload lye.prewarm.Setup
		return setup(payload)
	end
	return runUnit(unitId)
end

return worker
