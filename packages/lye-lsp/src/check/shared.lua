--[[
	What every phase of a check shares: the definitions prepared once, the names an interface may
	use, the counters a run reports, and the tables one analysis fills for the next.

	The tables are the run's own memory, not an API: a phase reads the field it needs and writes
	what it worked out. They are fields of one module rather than locals because a phase is a
	module of its own now, and reassigning a field is how a run says that what an earlier run in
	this process held no longer applies.
]]

local types = require("lye-doc.type")
local analyzer = require("lye-analyzer")
local fs = require("fs")
local rapidhash = require("rapidhash")
local env = require("env")
local timing = require("lye-lsp.timing")

local shared = {}

--- What lye reads of a document no plugin lowered: the text itself, and a map that moves nothing.
--- A shared one, since it holds no state: a check reads every file of a package through this.
shared.IDENTITY = require("lye-plugin.source").lower("", {})

--- Whether a file is a definition file: `.d.lua` describes a library the way a `---@meta` file
--- does, so a check holds it to its annotations rather than to bodies it does not have.
---@param path string
function shared.isDefinitionPath(path)
	return path:match("%.d%.lua$") ~= nil
end

--- The LuaJIT definitions, prepared once, so a headless check sees the same standard library an
--- editor session does. Built when something needs it rather than when this module loads: the
--- batch's files are read and sharded before any analysis runs, and the definitions are the one
--- large piece of preparation that does not touch them — a run that starts its workers first
--- builds it while they parse.
---@type lye.analyzer.Prelude?
local preludeTable

--- The definitions prepared for every analysis of this run, built on the first ask.
function shared.prelude()
	local held = preludeTable
	if held then return held end
	local started = timing.now()
	held = analyzer.prelude(require("lye-defs"))
	preludeTable = held
	timing.detail("prelude", started)
	return held
end

--- The definitions' own types, by a name an entry can say them with. A module's answer holds them
--- — `ffi.cdecl` is a function the definitions declared — and a run that reads that answer back
--- has to reach the very handles the definitions built, because a signature is looked up by the
--- type it was built for. Built once, from the maps the definitions are already keyed by.
---@type { names: table<unknown, string>, tables: table<string, unknown> }?
local preludeTypes

--- The names the batch's declarations are serialized under, built before `classes.declare` runs.
--- A worker reads them against its own prepared prelude, so both sides must name the same handles:
--- the definitions' classes, evolved fields, aliases and returns, and nothing `classes.declare`
--- adds to the prelude afterwards. `built` is left out on purpose: those rows are reached through
--- the batch's declarations and are written as graphs, which is what keeps both sides' name sets
--- identical whatever the batch contained.
---@type { names: table<unknown, string>, tables: table<string, unknown> }?
local declarationTypes

---@return { names: table<unknown, string>, tables: table<string, unknown> }
function shared.declarationNames()
	local held = declarationTypes
	if held then return held end
	local prepared = shared.prelude()
	-- One handle may be reached under several names — every `---@return any` is the same handle —
	-- and `pairs` has no order. The smallest spelling is the one taken, so two states that build
	-- the same definitions choose the same name for the same handle.
	local chosen = {} ---@type table<unknown, string>
	---@param value unknown
	---@param name string
	local function choose(value, name)
		if not types.isType(value) then return end
		local previous = chosen[value]
		if previous == nil or name < previous then chosen[value] = name end
	end
	for name, class in pairs(prepared.classes or {}) do
		---@cast name string
		choose(class, "class:" .. name)
	end
	for className, fields in pairs(prepared.evolved or {}) do
		---@cast className string
		---@cast fields table<string, unknown>
		for field, value in pairs(fields) do
			---@cast field string
			choose(value, "field:" .. className .. "." .. field)
		end
	end
	for name, alias in pairs(prepared.aliases) do
		---@cast name string
		choose(alias, "alias:" .. name)
	end
	for name, value in pairs(prepared.returns) do
		---@cast name string
		choose(value, "return:" .. name)
	end
	local names, tables = {}, {}
	for value, name in pairs(chosen) do
		names[value] = name
		tables[name] = value
	end
	declarationTypes = { names = names, tables = tables }
	return declarationTypes
end

--- The shape the analyzer's prepared prelude adds to `lye.analyzer.Prelude`.
---@class lye.check.Prelude
---@field evolved table<string, table<string, unknown>>?
---@field built table<string, unknown>?
---@field aliases table<string, string>
---@field returns table<string, lye.Type>

function shared.namedPreludeTypes()
	if preludeTypes then return preludeTypes end
	local prepared = shared.prelude()
	-- One handle can be reached under several names, and `pairs` has no order. The smallest
	-- spelling wins, so every state that builds the same definitions names a handle the same way;
	-- that is what lets two states write and read one interface as the same bytes.
	local chosen = {} ---@type table<unknown, string>
	---@param held unknown
	---@param name string
	local function choose(held, name)
		if not types.isType(held) then return end
		local previous = chosen[held]
		if previous == nil or name < previous then chosen[held] = name end
	end
	-- A class the definitions declare is reached by identity from every reader of a module's
	-- answer: a farm's declared class is the definitions' class object, and an entry that wrote it
	-- as a copy would hand back a class no signature was built for.
	for name, class in pairs(prepared.classes or {}) do
		---@cast name string
		choose(class, "class:" .. name)
	end
	-- A field's type is what a signature is looked up by, so it needs its name most: `evolved` is
	-- where the definitions' methods were put as they were declared.
	for className, fields in pairs(prepared.evolved or {}) do
		---@cast className string
		---@cast fields table<string, unknown>
		for field, held in pairs(fields) do
			---@cast field string
			choose(held, "field:" .. className .. "." .. field)
		end
	end
	for name, alias in pairs(prepared.aliases) do
		---@cast name string
		choose(alias, "alias:" .. name)
	end
	for name, held in pairs(prepared.returns) do
		---@cast name string
		choose(held, "return:" .. name)
	end
	for text, held in pairs(prepared.built or {}) do
		---@cast text string
		choose(held, "built:" .. text)
	end
	local names, tables = {}, {}
	for value, name in pairs(chosen) do
		names[value] = name
		tables[name] = value
	end
	preludeTypes = { names = names, tables = tables }
	return preludeTypes
end

--- What this process has done so far: a warm run is one whose `analyses` did not grow and whose
--- module answers came back from the cache. Counters only; nothing is decided by them.
---@class lye.check.Stats
---@field analyses integer full analyses of a checked file, and module-only analyses
---@field interfaces { hits: integer, loaded: integer, misses: integer, stored: integer }
---@field documents { parsed: integer, loaded: integer } the batch's annotations, parsed here and
--- read from the persisted index
---@field schedule { units: integer, forked: integer, inProcess: boolean, computations: table<string, integer>, duplicates: integer }

---@type lye.check.Stats
shared.stats = {
	analyses = 0,
	interfaces = { hits = 0, loaded = 0, misses = 0, stored = 0 },
	documents = { parsed = 0, loaded = 0 },
	schedule = { units = 0, forked = 0, inProcess = true, computations = {}, duplicates = 0 },
}

--- The analysis keys worked out since the last question. A worker reports them with the unit it
--- ran, so the process that started it can say whether any interface was worked out twice.
shared.computedSince = {} ---@type string[]

--- The debug view's own tables: which worker worked each key out, and where each key lives. They
--- are filled only when `LYE_SCHEDULE=1`; a normal run never writes to them.
shared.isScheduleDebug = os.getenv("LYE_SCHEDULE") == "1"
shared.scheduleComputedBy = {} ---@type table<string, table<string, boolean>>
shared.scheduleComputedPath = {} ---@type table<string, string>

---@param key string
---@param path string?
function shared.recordComputed(key, path)
	shared.computedSince[#shared.computedSince + 1] = key
	if shared.isScheduleDebug and path and not shared.scheduleComputedPath[key] then
		shared.scheduleComputedPath[key] = path
	end
end

function shared.takeComputed()
	local held = shared.computedSince
	shared.computedSince = {}
	return held
end

---@param keys string[]
---@param worker string?
function shared.noteComputed(keys, worker)
	for _, key in ipairs(keys) do
		local count = (shared.stats.schedule.computations[key] or 0) + 1
		shared.stats.schedule.computations[key] = count
		if count == 2 then shared.stats.schedule.duplicates += 1 end
		if shared.isScheduleDebug then
			local workers = shared.scheduleComputedBy[key]
			if not workers then
				workers = {}
				shared.scheduleComputedBy[key] = workers
			end
			workers[worker or "main"] = true
		end
	end
end

-- What each piece of text came to, by its own text. lde links or copies one file into every
-- package's `target/`, so a run of the check meets the same module under many names — the source
-- and the link beside it, and the link in each package that depends on it. Analysing each name
-- again reports its errors once per name and pays for it once per name, which is most of the bill
-- on a package-heavy project. The key is the text rather than the path because the text is what an
-- analysis is about; rapidhash reads a megabyte in well under a millisecond, and the same file is
-- asked for a dozen times here.
shared.analysesByText = {} ---@type table<string, lye.analyzer.Result>
--- A module-only analysis has its diagnostics suppressed. If the same text is later checked as a
--- file, it must be analysed in full; reusing the module answer would silently lose its findings.
shared.moduleOnlyByText = {} ---@type table<string, boolean>
--- A require cycle asks for a module whose analysis is still in progress. A mutable placeholder
--- is promoted to the module's real interface when that analysis finishes, so the caller's
--- `require` value settles instead of staying unknown.
shared.cyclePlaceholders = {} ---@type table<string, lye.Type>
--- The analyses that met a cycle since the run last looked: what they exported may hold the
--- placeholder's unknown, so the unit reads them again once its members have settled.
shared.analysisConsumers = {} ---@type table<string, boolean>
--- What each analysis read, by its key: which modules it took the interface of. A unit reads a
--- member whose answer changed again, and the members that read it, and this is how those are
--- found.
shared.readsByText = {} ---@type table<string, table<string, boolean>>
shared.docsByText = {} ---@type table<string, lye.doc.File|false>
--- The interfaces this run wrote from the typing phase, by analysis key: a unit publishes a
--- member's answer as soon as it is final, and the save after the analysis has nothing left to do.
shared.publishedInterfaces = {} ---@type table<string, boolean>
--- The unit running in this process, and the answer it wants when a member's interface is in hand.
--- Nil outside a unit; nil too for a unit whose members are settled together, because a require
--- cycle's interface is not final until every member is.
---@type fun(key: string)?
shared.notePublished = nil
-- What a text's plugins declare, by the key it is analysed under, and the methods it declares, by
-- its own text. The pre-pass works both out for every file of the batch, and a linked module is
-- usually that same text under a second path: the farm reads what is already in hand rather than
-- asking the plugins about the same bytes again.
shared.declarationsByKey = {} ---@type table<string, lye.doc.File[]>
shared.methodsByText = {} ---@type table<string, lye.WorkspaceMethod[]>

-- What a module came to for a `require`, by its text: a module-only analysis, which is a different
-- thing from `analysesByText` — that one carries the diagnostics of a file being checked, and a
-- file reached as a dependency first must not be handed those away as its answer. An answer that
-- is still the answer is also kept between runs, under a key that says what it was read against.
shared.interfacesByText = {} ---@type table<string, { type: lye.Type? }>

--- Drop what each analysis read. A unit's reads answer for its own passes only.
function shared.resetReads()
	shared.readsByText = {}
end

--- What an analysis read, or nil when this run has not read it yet.
---@param key string
---@return table<string, boolean>?
function shared.readsOf(key)
	return shared.readsByText[key]
end

--- The key a piece of source is cached under.
---@param source string
function shared.textKey(source)
	return rapidhash.hex(source)
end

--- The text of a file, or nil when it cannot be read — a missing file and a directory alike.
---@param path string
function shared.readSource(path)
	return fs.read(path)
end

--- A path as the file system wants it. The walks take a real path and hand back the paths under
--- it, so a run started in a directory has to say where that directory is before walking it.
---@param path string
function shared.absolute(path)
	if path:sub(1, 1) == "/" or path:match("^%a:[/\\]") then return path end
	local cwd = assert(env.cwd())
	local cleaned = path:gsub("/+$", "")
	if cleaned == "" or cleaned == "." then return cwd end
	return cwd .. "/" .. (cleaned:gsub("^%./", ""))
end

--- The package a file belongs to: the nearest `lde.json` above it, which is what says where its
--- modules were built. A path named relatively is read from the run's own directory, so it is made
--- whole first — `src/x.lua` has a package above it that the walk over its own spelling never
--- reaches.
---@param path string
function shared.packageOf(path)
	local at = shared.absolute(path) ---@type string?
	while at and at ~= "" and at ~= "/" do
		if fs.exists(at .. "/lde.json") then return at end
		at = at:match("^(.*)/[^/]+$")
	end
end

--- The directory a file's `require` names resolve in when it belongs to no lde package: the
--- nearest `lye.json` above it, and the file's own directory when there is none. A project
--- without an `lde.json` is still a project, and its search paths are what its own requires mean.
---@param path string
function shared.moduleRoot(path)
	local at = shared.absolute(path) ---@type string?
	local first
	while at and at ~= "" and at ~= "/" do
		if fs.isdir(at) then
			first = first or at
			if fs.exists(at .. "/lde.json") or fs.exists(at .. "/lye.json") then return at end
		end
		at = at:match("^(.*)/[^/]+$")
	end
	return first
end

--- The directory every path of a batch is under: a run with no workspace root named checks the
--- files it was handed, and the index for that batch is keyed by the smallest tree that holds it.
---@param paths string[]
function shared.commonRoot(paths)
	local common
	for _, path in ipairs(paths) do
		local at = shared.absolute(path)
		if not fs.isdir(at) then at = at:match("^(.*)/[^/]+$") or at end
		if common == nil then
			common = at
		else
			while common ~= "" and common ~= "/" do
				if at == common or at:sub(1, #common + 1) == common .. "/" then break end
				common = common:match("^(.*)/[^/]+$")
			end
		end
	end
	if common == "" then return "/" end
	if not common then return nil end
	return common
end

--- Directories that never hold source to check: a build output and a fetched dependency tree.
--- Anything whose name begins with a dot is refused too — version control, editor state, and the
--- like — because walking those is most of the cost on a project that has been built.
shared.SKIPPED = { ["target"] = true, ["node_modules"] = true }

---@param name string
function shared.ignored(name)
	return shared.SKIPPED[name] or name:sub(1, 1) == "."
end

return shared
