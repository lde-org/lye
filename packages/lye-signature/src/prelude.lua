--[[
	The prelude snapshot: decoded module exports, globals and declarations with no `.d.lua` read.

	The build side lives here too: lye-prelude/build.lua calls `prelude.build(defs)` during its
	package build and embeds the returned bytes in a generated module.
]]

local ffi = require("ffi")
local bit = require("bit")
local types = require("lye-types")
local buffer = require("string.buffer")
local hash = require("lye-skeleton.hash")
local columns = require("lye-skeleton.columns")
local signatureState = require("lye-signature.state")

---@class lye.sig.PreludeApi
local prelude = {}

--- Merge two function signatures written under one name (a duplicate `function unpack` in a
--- definition file, or the same function declared in two definition files). They are overloads of
--- one callable, as LuaLS reads repeated definitions; the first declaration is the primary
--- signature and later ones join its overload list. A non-function declaration replaces the name
--- as before.
---@param store lye.types.Store
---@param existing integer
---@param added integer
---@return integer
local function mergeSignatures(store, existing, added)
	local KIND = types.KIND
	if existing == 0 or existing == added then return added end
	if store:kindOf(existing) ~= KIND.fn or store:kindOf(added) ~= KIND.fn then return added end
	local params, returns = {}, {}
	for index = 1, store:vecCount(1, existing) do
		params[index] = store:vecAt(1, existing, index)
	end
	for index = 1, store:vecCount(2, existing) do
		returns[index] = store:vecAt(2, existing, index)
	end
	local overloads = {}
	for index = 1, store:vecCount(3, existing) do
		overloads[#overloads + 1] = store:vecAt(3, existing, index)
	end
	overloads[#overloads + 1] = added
	local variadic = store:hasFlag(existing, types.FLAG.VARIADIC)
	-- `genericNamesOf` returns name ids; the constructor takes a name map (or type-id list for
	-- generic reachability, a different thing). Passing the name ids through as genericOrder gave
	-- the merged row a generic name it could not resolve.
	local generics
	local nameIds = store:genericNamesOf(existing)
	if nameIds ~= nil then
		generics = {}
		for index = 1, #nameIds do
			local name = store:nameTextOf(nameIds[index])
			if name then generics[name] = true end
		end
		if next(generics) == nil then generics = nil end
	end
	return store:fn(params, #returns > 0 and returns or nil, {
		isVariadic = variadic,
		isSpread = store:hasFlag(existing, types.FLAG.SPREAD),
		method = store:hasFlag(existing, types.FLAG.METHOD),
		receiver = store:hasFlag(existing, types.FLAG.RECEIVER),
		implicitSelf = store:hasFlag(existing, types.FLAG.IMPLICIT_SELF),
		noescape = store:hasFlag(existing, types.FLAG.NOESCAPE),
		async = store:hasFlag(existing, types.FLAG.ASYNC),
		deprecated = store:hasFlag(existing, types.FLAG.DEPRECATED),
		nodiscard = store:hasFlag(existing, types.FLAG.NODISCARD),
		variadic = variadic and store:wordAt(existing, 3) or nil,
		generics = generics,
		constraints = store:constraintsOf(existing),
		consts = store:constsOf(existing),
		predicates = store:predicatesOf(existing),
		extraFlags = (store:hasFlag(existing, types.FLAG.NEVER_CANDIDATE)
			or store:hasFlag(added, types.FLAG.NEVER_CANDIDATE)) and types.FLAG.NEVER_CANDIDATE or 0,
		overloads = overloads,
	})
end

local MAGIC = "LYPR"
local VERSION = 7
local KERNEL = 6 -- `serial.format.MAGIC` is not numeric; the version lives in the section itself.

local readPointer, readAt = nil, 0
local readWord = ffi.new("uint32_t[1]")

---@return integer
local function readU32()
	assert(readPointer ~= nil, "prelude reader is not active")
	local pointer = readPointer
	local at = readAt
	ffi.copy(readWord, pointer + at, 4)
	local value = readWord[0]
	readAt = at + 4
	if value >= 2147483648 then return value - 4294967296 end
	return value
end

---@return string
local function readText()
	local length = readU32()
	local value = ffi.string((readPointer --[[@as ffi.ptr<ffi.uint8_t>]]) + readAt, length)
	readAt = readAt + length
	return value
end

---@class lye.sig.Forward
---@field callee integer the callee parameter's 1-based call argument position
---@field first integer? the first forwarded parameter's 1-based call argument position
---@field status boolean? whether the forwarded results follow a boolean status

---@class lye.sig.FunctionAnnotation
---@field forward lye.sig.Forward?
---@field moduleLoad integer? 1-based call argument position of the module-name parameter
---@field nonnil integer? 1-based call argument position of a length-measured parameter

---@class lye.sig.Prelude
---@field modules table<string, integer>
---@field globals integer
---@field fileIndex integer
---@field decls table<string, integer>
---@field names string[]
---@field moduleNames string[]
---@field params table<string, string[]> written parameter names by function name
---@field annotations table<integer, lye.sig.FunctionAnnotation> function signature metadata by type id
---@field declSources table<string, string|string[]> class name to its definitions-relative source path or paths
---@field classModules table<string, string[]> the host module each declared class is restated by, smallest name first
---@field declByText table<string, string>?
---@field key string

---@class lye.sig.PreludeData
---@field ids integer[] every decoded root, in wire order: modules, globals, declarations
---@field modules table<string, integer> module name to root index in `ids`
---@field globalsRoot integer root index in `ids`
---@field decls table<string, integer> declaration name to root index in `ids`
---@field names string[]
---@field moduleNames string[]
---@field params table<string, string[]>
---@field annotations {root: integer, forward: lye.sig.Forward?, moduleLoad: integer?, nonnil: integer?}[]
---@field declSources {name: string, source: string, module: string}[]
---@field declSourcesMap table<string, string|string[]>?
---@field classModulesMap table<string, string[]>?
---@field key string

---@param ws lye.sig.Workspace
---@return lye.FileId
local function emptyFile(ws)
	local index = (ws.fileCount + 1) --[[@as lye.FileId]]
	ws.fileCount = index
	ws.files[index] = {
		index = index,
		path = "lye-defs",
		canonicalPath = "lye-defs",
		pathName = ws.store:nameId("lye-defs"),
		tier = "dependency",
		contentHash = 0,
		typeNames = {},
		skeleton = { functions = {}, columns = { fileLocalTotal = 0 }, returnExpr = nil,
			exports = {}, tables = {}, classes = {}, aliases = {}, casts = {}, inlineCasts = {},
			requires = {}, globals = {}, cdefs = {}, captures = {},
			strings = {}, stringHashes = {}, pool = require("lye-skeleton.expr").newPool(),
			textLength = 0, hash = 0, declHash = 0, moduleHash = 0 },
		declHash = 0,
		moduleHash = 0,
		fnHash = {},
		declChangedAt = 0,
		moduleChangedAt = 0,
		fnChangedAt = {},
		fnByName = {},
		localByName = {},
		tableByName = {},
		classByName = {},
		classId = {},
		aliasId = {},
		declaredAliases = {},
	} --[[@as lye.sig.File]]
	ws.fileByPath["lye-defs"] = index
	return index
end

-- A prelude snapshot is immutable, and its types live in the global store. Decode it once per
-- process for each snapshot, then let every workspace refer to the decoded roots. The cache is
-- kept under the format version so a stale module cannot be reused after a format change.
local caches = {}

---@return table<string, lye.sig.PreludeData>
local function cacheForVersion()
	local cache = caches[VERSION]
	if cache == nil then
		cache = {}
		caches[VERSION] = cache
	end
	return cache
end

-- Every live workspace result resolves its ids through the cached holder. Compaction rewrites the
-- holder in place, so the eager maps each workspace reads must be refreshed afterwards.
---@type table<lye.sig.Prelude, lye.sig.PreludeData>
local results = setmetatable({}, { __mode = "k" })

---@param data lye.sig.PreludeData
---@return table<string, string|string[]>
local function declSourceMap(data)
	---@type table<string, string|string[]>
	local sources = {}
	for index = 1, #data.declSources do
		local record = data.declSources[index]
		local held = sources[record.name]
		if held == nil then
			sources[record.name] = record.source
		elseif type(held) == "string" then
			if held ~= record.source then sources[record.name] = { held, record.source } end
		else
			local seen = false
			for at = 1, #held do
				if held[at] == record.source then seen = true; break end
			end
			if not seen then held[#held + 1] = record.source end
		end
	end
	return sources
end

--- The host module that restates each declared class, sorted and deduplicated. A class can be
--- declared by several definition files; each names its own module, and the smallest name is the
--- deterministic first candidate.
---@param data lye.sig.PreludeData
---@return table<string, string[]>
local function classModuleMap(data)
	---@type table<string, string[]>
	local modules = {}
	---@type table<string, table<string, boolean>>
	local seen = {}
	for index = 1, #data.declSources do
		local record = data.declSources[index]
		if record.module ~= nil and record.module ~= "" then
			local list = modules[record.name]
			if list == nil then list = {}; modules[record.name] = list end
			local seenForName = seen[record.name]
			if seenForName == nil then seenForName = {}; seen[record.name] = seenForName end
			if not seenForName[record.module] then
				seenForName[record.module] = true
				list[#list + 1] = record.module
			end
		end
	end
	for _, list in pairs(modules) do table.sort(list) end
	return modules
end

---@param ids integer[]
---@param entries {root: integer, forward: lye.sig.Forward?, moduleLoad: integer?, nonnil: integer?}[]
---@return table<integer, lye.sig.FunctionAnnotation>
local function annotationMap(ids, entries)
	local annotations = {}
	for index = 1, #entries do
		local entry = entries[index]
		local id = ids[entry.root]
		if id then
			annotations[id] = { forward = entry.forward, moduleLoad = entry.moduleLoad, nonnil = entry.nonnil }
		end
	end
	return annotations
end

---@param result lye.sig.Prelude
---@param data lye.sig.PreludeData
local function refreshResult(result, data)
	local ids = data.ids
	for name, root in pairs(data.modules) do result.modules[name] = ids[root] end
	for name, root in pairs(data.decls) do result.decls[name] = ids[root] end
	result.globals = ids[data.globalsRoot] or 0
	result.annotations = annotationMap(ids, data.annotations)
	result.declSources = declSourceMap(data)
	result.classModules = classModuleMap(data)
end

--- Re-resolve every workspace's prelude maps after `types.compact` renumbered the holder.
---@return nil
function prelude.refreshAll()
	for result, data in pairs(results) do refreshResult(result, data) end
end

--- Decode one snapshot into the global store. The returned ids are a root holder: compaction
--- rewrites them in place, and every workspace resolves through them rather than copying ids.
---@param ws lye.sig.Workspace
---@param bytes string
---@return lye.sig.PreludeData
local function decodeData(ws, bytes)
	local pointer = ffi.cast("const uint8_t*", bytes)
	readPointer, readAt = pointer, 0
	assert(#bytes >= 20 and ffi.string(pointer, 4) == MAGIC,
		"lye-signature: corrupt prelude header")
	readAt = 4
	local version, kernel, moduleCount = readU32(), readU32(), readU32()
	assert(version == VERSION and kernel == KERNEL,
		"lye-signature: prelude version mismatch")
	local moduleRoots, moduleNames = {}, {}
	for _ = 1, moduleCount do
		local length = readU32()
		local name = ffi.string(pointer + readAt, length)
		readAt = readAt + length
		local root = readU32()
		moduleNames[#moduleNames + 1] = name
		moduleRoots[name] = root
	end
	local globalsRoot = readU32()
	local params = {}
	local paramCount = readU32()
	for _ = 1, paramCount do
		local key = readText()
		local nameCount = readU32()
		local names = {}
		for index = 1, nameCount do names[index] = readText() end
		params[key] = names
	end
	local declSources = {}
	local sourceCount = readU32()
	for _ = 1, sourceCount do
		local name = readText()
		local source = readText()
		local module = readText()
		declSources[#declSources + 1] = { name = name, source = source, module = module }
	end
	local annotationEntries = {}
	local annotationCount = readU32()
	for _ = 1, annotationCount do
		local root = readU32()
		local callee = readU32()
		local first = readU32()
		local status = readU32()
		local moduleLoad = readU32()
		local nonnil = readU32()
		annotationEntries[#annotationEntries + 1] = {
			root = root,
			forward = callee ~= 0 and { callee = callee, first = first ~= 0 and first or nil, status = status ~= 0 } or nil,
			moduleLoad = moduleLoad ~= 0 and moduleLoad or nil,
			nonnil = nonnil ~= 0 and nonnil or nil,
		}
	end
	local sectionLength = #bytes - readAt
	local sectionPtr = ffi.cast("const uint8_t*", pointer + readAt)
	local ids, count, declNames = ws.store:decodeRoots(sectionPtr, sectionLength)
	local declRoots = {}
	-- The map is keyed by the declared spelling, marker included: a lookup starts from the
	-- declaration's name, so `file*` is the one key and there is no bare-name fallback to try.
	---@param name string
	---@param index integer
	---@return nil
	local function noteDecl(name, index)
		if declRoots[name] == nil then declRoots[name] = index end
	end
	for index = moduleCount + 2, count do
		local id = ids[index] --[[@as integer]]
		local typeKind = ws.store:kindOf(id)
		if typeKind == types.KIND.class or typeKind == types.KIND.alias then
			local name = ws.store:textOf(id --[[@as integer]])
			if name then noteDecl(name, index) end
		end
	end
	for index = 1, #declNames do
		local name = declNames[index]
		if declRoots[name] == nil then
			-- Decoded declarations whose roots were not listed still need a visible name.
			for root = moduleCount + 2, count do
				if ws.store:textOf(ids[root] --[[@as integer]]) == name then noteDecl(name, root); break end
			end
		end
	end
	table.sort(moduleNames)
	local names = {}
	for name in pairs(declRoots) do names[#names + 1] = name end
	table.sort(names)
	readPointer = nil
	-- This is the only registration the cached data needs: compaction rewrites `ids` in place.
	-- The per-workspace `held` holder still roots the ids a workspace is using.
	types.registerHolder(ids)
	return { ids = ids, modules = moduleRoots, globalsRoot = globalsRoot, decls = declRoots,
		names = names, moduleNames = moduleNames, params = params, annotations = annotationEntries,
		declSources = declSources,
		key = "prelude:" .. VERSION .. ":" .. string.format("%013x", hash.hash52(bytes)) }
end

local queryHold
---@param ws lye.sig.Workspace
---@param bytes string?
---@return lye.sig.Prelude
function prelude.load(ws, bytes)
	assert(type(bytes) == "string" and #bytes > 0,
		"lye-signature: a prelude snapshot is required")
	local cache = cacheForVersion()
	local data = cache[bytes]
	if data == nil then
		data = decodeData(ws, bytes)
		cache[bytes] = data
	end
	local fileIndex = emptyFile(ws)
	local ids = data.ids
	local modules, decls = {}, {}
	for name, root in pairs(data.modules) do modules[name] = ids[root] end
	for name, root in pairs(data.decls) do decls[name] = ids[root] end
	-- Both maps depend only on the decoded definition list, so every workspace reading the
	-- same prelude shares them instead of rebuilding and retaining one copy per root.
	local declSources = data.declSourcesMap
	if declSources == nil then declSources = declSourceMap(data); data.declSourcesMap = declSources end
	local classModules = data.classModulesMap
	if classModules == nil then classModules = classModuleMap(data); data.classModulesMap = classModules end
	local result = { modules = modules, globals = ids[data.globalsRoot] or 0, fileIndex = fileIndex,
		decls = decls, names = data.names, moduleNames = data.moduleNames, params = data.params,
		annotations = annotationMap(ids, data.annotations),
		declSources = declSources, classModules = classModules, key = data.key } --[[@as lye.sig.Prelude]]
	results[result] = data
	local file = ws.files[fileIndex] --[[@as lye.sig.File]]
	for index = 1, #data.names do file.classByName[data.names[index]] = 0 end
	queryHold(ws, result)
	return result
end

---@param ws lye.sig.Workspace
---@param result lye.sig.Prelude
queryHold = function(ws, result)
	local query = signatureState.get("query")
	query.hold(ws, result.globals ~= 0 and result.globals or ws.store:anyType())
	for _, name in ipairs(result.moduleNames) do query.hold(ws, result.modules[name] --[[@as integer]]) end
	for _, name in ipairs(result.names) do query.hold(ws, result.decls[name] --[[@as integer]]) end
end

---@param buf string.buffer
---@param value integer
local function appendU32(buf, value)
	local pointer = ffi.cast("uint8_t*", buf:reserve(4))
	pointer[0] = bit.band(value, 0xFF)
	pointer[1] = bit.band(bit.rshift(value, 8), 0xFF)
	pointer[2] = bit.band(bit.rshift(value, 16), 0xFF)
	pointer[3] = bit.band(bit.rshift(value, 24), 0xFF)
	buf:commit(4)
end

---@param buf string.buffer
---@param value string
local function appendText(buf, value)
	appendU32(buf, #value)
	if #value > 0 then buf:put(value) end
end

--- Encode a snapshot. `modules` is `{name, root}` pairs in module-list order; `roots` holds
--- every module root, the globals root, then every class and alias root.
---@param store lye.types.Store
---@param modules {name: string, root: integer}[]
---@param globalsRoot integer
---@param roots integer[]
---@param params table<string, string[]>?
---@param declSources {name: string, source: string, module: string}[]?
---@param annotations {root: integer, forward: lye.sig.Forward?, moduleLoad: integer?, nonnil: integer?}[]?
---@return string
function prelude.encode(store, modules, globalsRoot, roots, params, declSources, annotations)
	local buf = buffer.new()
	buf:put(MAGIC)
	appendU32(buf, VERSION)
	appendU32(buf, KERNEL)
	appendU32(buf, #modules)
	for _, module in ipairs(modules) do
		appendText(buf, module.name)
		appendU32(buf, module.root)
	end
	appendU32(buf, globalsRoot)
	local keys = {}
	for key in pairs(params or {}) do keys[#keys + 1] = key end
	table.sort(keys)
	appendU32(buf, #keys)
	local paramsMap = params or {}
	for _, key in ipairs(keys) do
		appendText(buf, key)
		local names = paramsMap[key] --[[@as string[] ]]
		appendU32(buf, #names)
		for index = 1, #names do appendText(buf, names[index]) end
	end
	local sources = declSources or {}
	local sourceOrder = {}
	for index = 1, #sources do sourceOrder[index] = index end
	table.sort(sourceOrder, function(left, right)
		local a, b = sources[left] --[[@as { name: string, source: string, module: string }]], sources[right] --[[@as { name: string, source: string, module: string }]]
		if a.source ~= b.source then return a.source < b.source end
		return a.name < b.name
	end)
	appendU32(buf, #sourceOrder)
	for index = 1, #sourceOrder do
		local record = sources[sourceOrder[index]] --[[@as { name: string, source: string, module: string }]]
		appendText(buf, record.name)
		appendText(buf, record.source)
		appendText(buf, record.module or "")
	end
	local annotationList = annotations or {}
	appendU32(buf, #annotationList)
	for index = 1, #annotationList do
		local entry = annotationList[index]
		local forward = entry.forward
		appendU32(buf, entry.root)
		appendU32(buf, forward and forward.callee or 0)
		appendU32(buf, forward and forward.first or 0)
		appendU32(buf, forward and forward.status and 1 or 0)
		appendU32(buf, entry.moduleLoad or 0)
		appendU32(buf, entry.nonnil or 0)
	end
	store:encodeRoots(buf, roots, #roots)
	return buf:tostring()
end

---@param path string
local function ensureDirectory(path)
	local parent = path:match("^(.*)/[^/]+$")
	if parent and parent ~= "" then
		os.execute("mkdir -p '" .. parent:gsub("'", "'\\''") .. "'")
	end
end

-- The module list lye-defs/build.lua uses, in its order.
local MODULES = {
	"basic", "bit", "builtin", "coroutine", "debug", "ffi", "io", "jit", "jit.profile",
	"jit.util", "lde-build", "math", "os", "package", "string", "string.buffer", "table", "table.clear", "table.new", "web",
}



--- Build the snapshot from a directory of `<module>.d.lua` definitions or a lye-defs table.
--- An optional output path writes the bytes for development tooling.
---@param source string|table<string, unknown>
---@param outPath string?
---@return string
function prelude.build(source, outPath)
	signatureState.get("init") -- register every query kind on the public entry point
	local resolve = require("lye-resolve")
	local workspace = signatureState.get("workspace")
	local skeleton = require("lye-skeleton")
	local query = signatureState.get("query")
	local soft = signatureState.get("soft")
	local module = signatureState.get("module")
	local fromTable = type(source) == "table"
	local metaDir = fromTable and "/tmp" or source
	local parser = require("lye-parser")
	local doc = require("lye-doc")
	local signature = signatureState.get("init")
	local config = resolve.config(metaDir)
	local minimal = prelude.encode(types.global, {}, 1, { types.global:anyType() })
	local ws = workspace.new(config, minimal, nil)
	---@type { name: string, file: lye.sig.File, annotations: lye.doc.Annotation[] }[]
	local files = {}
	for _, name in ipairs(MODULES) do
		local text
		if fromTable then
			text = source[name]
		else
			local path = metaDir .. "/" .. name .. ".d.lua"
			local handle = assert(io.open(path, "rb"), "open " .. path)
			text = handle:read("*a")
			handle:close()
		end
		assert(type(text) == "string", "missing definition text for " .. name)
		local tree = parser.new(text):parse()
		local built = skeleton.build(text, tree)
		local file = workspace.setFile(ws, "lye-defs:" .. name, text, built, "dependency")
		files[#files + 1] = { name = name, file = file, annotations = doc.parse(text).annotations }
	end
	-- Every definition this snapshot needs is registered under `lye-defs:` above. The lazy root
	-- walk would scan `/tmp` here (the table source's meta directory), and the extra paths make a
	-- class binding answer from the wrong declaration set. Mark the index complete instead.
	signature.markTypeNamesScanned(ws)
	-- Warm every signature before any export is queried: a module export must not be the first
	-- caller that pushes an annotation frame for a definition file.
	for _, entry in ipairs(files) do
		local record = entry.file
		for fn = 1, #record.skeleton.functions do query.get(ws, query.Q_SIG, record.index, fn) end
	end
	--- The type a global declares for itself with `---@type <class>` above the assignment.
	--- Returns 0 when the name has no global here or the nearest annotation is not a type.
	---@param entry { name: string, file: lye.sig.File, annotations: lye.doc.Annotation[] }
	---@param name string
	---@return integer
	local function explicitGlobal(entry, name)
		local record = entry.file
		for _, global in ipairs(record.skeleton.globals) do
			if global.name == name then
				local declared = nil
				for _, annotation in ipairs(entry.annotations or {}) do
					if annotation.start >= global.start then break end
					declared = annotation
				end
				if declared and declared.tag == "type" then
					local written = declared.typeText or declared.type
					if written and written ~= "" then
						local resolved = signature.typeOfText(ws, record.index, written, 0,
							global.start, global.start)
						if resolved ~= 0
							and ws.store:kindOf(resolved) ~= require("lye-types").KIND.error then
							-- A class id becomes its bound shape only after Q_CLASSFIELDS ran.
							local fields = signatureState.get("fields")
							local sourceFile, classIndex = fields.sourceOf(ws, resolved, ws.store)
							if sourceFile ~= 0 then
								resolved = signatureState.get("fields").classFieldsFor(ws, sourceFile, classIndex)
							end
							return resolved
						end
					end
				end
				-- A class block directly above the assignment binds the global it describes:
				-- LuaLS meta files write `---@class mathlib` above `math = {}` without a
				-- `---@type`. The skeleton records that adjacency; no spelling fallback.
				for classIndex, class in ipairs(record.skeleton.classes) do
					if class.annotatedGlobal == name then
						return signatureState.get("fields").classFieldsFor(ws, record.index, classIndex)
					end
				end
				-- An undeclared library global (`ffi = {}` with `function ffi.new` below it) is the
				-- table the file builds for it: its field of the file's globals.
				return ws.store:fieldOf(module.exportOf(ws, record.index), name) or 0
			end
		end
		return 0
	end
	---@type integer[]
	local roots = {}
	---@type { name: string, root: integer }[]
	local modules = {}
	for _, entry in ipairs(files) do
		-- A module named for a library global is that global's declared type; every other
		-- module falls back to its exported value.
		local shared = explicitGlobal(entry, entry.name)
		local root = shared ~= 0 and shared or module.exportOf(ws, entry.file.index)
		roots[#roots + 1] = root
		modules[#modules + 1] = { name = entry.name, root = #roots }
	end
	local globals = {}
	local GLOBAL_MODULES = { basic = true, builtin = true, package = true }
	for _, entry in ipairs(files) do
		local record = entry.file
		for _, global in ipairs(record.skeleton.globals) do
			local name = global.name
			-- Resolve by the global's own `---@type` declaration only: no dotted-function scan
			-- and no `<name>lib` spelling rule invent a shape the definitions did not write.
			local resolved = explicitGlobal(entry, name)
			local held = resolved ~= 0 and resolved or soft.globalField(ws, record.index, name)
			globals[name] = globals[name] and mergeSignatures(ws.store, globals[name], held) or held
		end
		if GLOBAL_MODULES[entry.name] then
			local skeletonTable = record.skeleton
			for localIndex = 1, columns.fileLocalCount(skeletonTable) do
				globals[columns.fileLocalName(skeletonTable, localIndex)] =
					query.get(ws, query.Q_LOCAL, record.index, localIndex)
			end
			for fnIndex = 1, #record.skeleton.functions do
				local fnRecord = record.skeleton.functions[fnIndex]
				if fnRecord.parent == 0 and fnRecord.className == nil and fnRecord.name
					and not fnRecord.name:find("[.:]") and not fnRecord.name:match("^anon")
					and not fnRecord.name:match("^local:") then
					local signature = query.get(ws, query.Q_SIG, record.index, fnIndex)
					local previous = globals[fnRecord.name]
					globals[fnRecord.name] = previous and mergeSignatures(ws.store, previous, signature)
						or signature
				end
			end
		end
	end
	local globalNames = {}
	for name in pairs(globals) do globalNames[#globalNames + 1] = name end
	table.sort(globalNames)
	---@type integer[]
	local globalNameIds = {}
	---@type integer[]
	local globalTypeIds = {}
	for index = 1, #globalNames do
		globalNameIds[index] = ws.store:nameId(globalNames[index])
		globalTypeIds[index] = globals[globalNames[index]]
	end
	roots[#roots + 1] = ws.store:objectOf(#globalNames, globalNameIds, globalTypeIds)
	local globalsRoot = #roots
	-- Every declared class and alias is a root, with the binding/body the query layer built.
	local declSources = {}
	for _, entry in ipairs(files) do
		local record = entry.file
		for classIndex = 1, #record.skeleton.classes do
			local class = record.skeleton.classes[classIndex]
			declSources[#declSources + 1] = { name = class.name,
				source = "meta/" .. entry.name .. ".d.lua", module = entry.name }
			roots[#roots + 1] = signatureState.get("fields").classFieldsFor(ws, record.index, classIndex)
		end
		query.get(ws, query.Q_DECLS, record.index, 0)
		for aliasIndex = 1, #(record.skeleton.aliases or {}) do
			-- The alias row is the root: its declaration and the body its query answers are written
			-- with it, and the snapshot binds that body when it is read back.
			roots[#roots + 1] = record.aliasId[aliasIndex]
		end
	end
	-- Parameter names are display metadata, not part of a type's identity: every function type
	-- that shares a signature shares the row, so the names travel beside the roots, keyed by
	-- the function the definitions wrote.
	---@type table<string, string[]>
	local params = {}
	for _, entry in ipairs(files) do
		local record = entry.file
		for fnIndex = 1, #record.skeleton.functions do
			local fnRecord = record.skeleton.functions[fnIndex]
			local written = fnRecord.name
			local paramCount = columns.paramCount(fnRecord)
			if written and paramCount > 0 then
				local names = {}
				for index = 1, paramCount do names[index] = columns.paramName(fnRecord, index) end
				params[written] = names
			end
		end
	end
	-- Function annotations travel beside the roots: the checker queries them by the signature
	-- type id a global or module field resolves to. The signature itself is a root so the id is
	-- decoded and refreshed with compaction like every other prelude type.
	---@type {root: integer, forward: lye.sig.Forward?, moduleLoad: integer?, nonnil: integer?}[]
	local annotations = {}
	for _, entry in ipairs(files) do
		local record = entry.file
		for fnIndex = 1, #record.skeleton.functions do
			local fnRecord = record.skeleton.functions[fnIndex]
			local forwardText = columns.annotationForward(fnRecord)
			local moduleLoadName = columns.annotationModuleLoad(fnRecord)
			local nonnilName = columns.annotationNonnil(fnRecord)
			if forwardText or moduleLoadName or nonnilName then
				local signature = query.get(ws, query.Q_SIG, record.index, fnIndex)
				roots[#roots + 1] = signature
				annotations[#annotations + 1] = {
					root = #roots,
					forward = columns.resolveForward(fnRecord, forwardText),
					moduleLoad = moduleLoadName and columns.parameterPosition(fnRecord, moduleLoadName) or nil,
					nonnil = nonnilName and columns.parameterPosition(fnRecord, nonnilName) or nil,
				}
			end
		end
	end
	local bytes = prelude.encode(ws.store, modules, globalsRoot, roots, params, declSources, annotations)
	if outPath then
		ensureDirectory(outPath)
		local handle = assert(io.open(outPath, "wb"), "write " .. outPath)
		handle:write(bytes)
		handle:close()
	end
	return bytes
end

return prelude
