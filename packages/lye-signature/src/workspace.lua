--[[
	Workspace and File records, registration and input hashes.

	A file index is never reused in a session. Replacing a file keeps its index and only moves the
	input revisions whose hashes changed, which is what early cutoff reads.
]]

local bit = require("bit")
local types = require("lye-types")
local hash = require("lye-skeleton.hash")
local expr = require("lye-skeleton.expr")
local columns = require("lye-skeleton.columns")
local resolve = require("lye-resolve")
local Uri = require("lye-resolve.uri")
local query = require("lye-signature.query")
local EMPTY_TYPES = {}
local prelude = require("lye-signature.prelude")
local signatureState = require("lye-signature.state")
-- Per-file lookup maps are populated once while the record is built and only read after; empty
-- ones share one table instead of leaving a fresh table per file for the whole run.
local EMPTY_MAP = EMPTY_TYPES

---@class lye.sig.WorkspaceApi
local workspace = {}

---@param parts string[]
---@param label string
---@param value string|number|nil
local function addPart(parts, label, value)
	if value ~= nil then
		parts[#parts + 1] = label
		parts[#parts + 1] = tostring(value)
	end
end

---@param parts string[]
---@param skeletonTable lye.skeleton.Skeleton
---@param label string
---@param root integer?
local function addRoot(parts, skeletonTable, label, root)
	if root and root ~= 0 then
		local state = { stringHashes = skeletonTable.stringHashes } --[[@as lye.skeleton.State]]
		addPart(parts, label, expr.hashRoots(state, skeletonTable.pool, { root }, 1))
	end
end

--- The input hash `Q_LEARNED` reads: every function's candidate field writes, and the body of
--- each function owning one together with its enclosing bodies, whose locals type the bases.
---@param skeletonTable lye.skeleton.Skeleton
---@return number
local function learnInputHash(skeletonTable)
	local functions = skeletonTable.functions
	local lo, hi = 0, 0
	for index = 1, #functions do
		local record = functions[index]
		if record.fieldWriteCount > 0 then
			local written = record.fieldWritesHash
			lo = bit.bxor(bit.rol(lo, 5), bit.tobit(written % 4294967296))
			hi = bit.bxor(bit.rol(hi, 7), bit.tobit(math.floor(written / 4294967296) + index))
			local at = index
			while at ~= 0 do
				local held = functions[at] --[[@as lye.skeleton.Function]]
				local body = held.bodyHash
				lo = bit.bxor(bit.rol(lo, 5), bit.tobit(body % 4294967296))
				hi = bit.bxor(bit.rol(hi, 7), bit.tobit(math.floor(body / 4294967296)))
				at = held.parent
			end
		end
	end
	return (lo % 67108864) * 67108864 + hi % 67108864
end

--- The module input hash the skeleton's `moduleHash` promises: locals, tables, exports,
--- captures and the module return, without any function body.
---@param skeletonTable lye.skeleton.Skeleton
---@return number
local function moduleInputHash(skeletonTable)
	local parts = { "module" }
	for index = 1, columns.fileLocalCount(skeletonTable) do
		addPart(parts, "ln", columns.fileLocalName(skeletonTable, index))
		addPart(parts, "lv", columns.fileLocalValueKind(skeletonTable, index))
		addPart(parts, "lr", columns.fileLocalRequireName(skeletonTable, index))
		addPart(parts, "la", columns.fileLocalAnnotation(skeletonTable, index))
		addPart(parts, "lc", columns.fileLocalClass(skeletonTable, index))
		addPart(parts, "lw", columns.fileLocalWrites(skeletonTable, index))
		addRoot(parts, skeletonTable, "li", columns.fileLocalInit(skeletonTable, index))
		local writeCount = columns.fileLocalWriteCount(skeletonTable, index)
		for writeIndex = 1, writeCount do
			addRoot(parts, skeletonTable, "lx",
				columns.fileLocalWriteExpr(skeletonTable, index, writeIndex))
		end
	end
	for _, record in ipairs(skeletonTable.tables) do
		addPart(parts, "tn", record.name)
		for index = 1, #record.fields do
			addPart(parts, "tf", record.fields[index])
			addRoot(parts, skeletonTable, "tfe", record.fieldExprs[index])
		end
		for index = 1, #record.writes do
			addPart(parts, "tw", record.writes[index])
			addRoot(parts, skeletonTable, "twe", record.writeExprs[index])
		end
	end
	for _, record in ipairs(skeletonTable.exports) do
		addPart(parts, "eb", record.base)
		addPart(parts, "ef", record.field)
		addPart(parts, "ev", record.valueKind)
		addPart(parts, "ei", record.functionIndex)
		addRoot(parts, skeletonTable, "ee", record.expr)
	end
	for _, record in ipairs(skeletonTable.requires) do addPart(parts, "rq", record.name) end
	for _, record in ipairs(skeletonTable.globals) do addPart(parts, "gl", record.name) end
	for _, record in ipairs(skeletonTable.captures) do
		addPart(parts, "cn", record.name)
		for _, root in ipairs(record.writes) do addRoot(parts, skeletonTable, "cw", root) end
	end
	for _, record in ipairs(skeletonTable.importWrites or {}) do
		addPart(parts, "im", record.module)
		addPart(parts, "ip", record.path)
		addPart(parts, "if", record.field)
		addPart(parts, "io", record.owner)
		addRoot(parts, skeletonTable, "ie", record.expr)
	end
	if skeletonTable.returnExpr then
		addPart(parts, "rk", skeletonTable.returnExpr.kind)
		addRoot(parts, skeletonTable, "rr", skeletonTable.returnExpr.expr)
	end
	return hash.hash52(table.concat(parts, "\0"))
end

-- Workspace instances are process-unique: two live workspaces over the same root must not share a
-- declaration binding, or the last one to bind decides what both answer.
local instanceCounter = 0

---@return integer
local function nextInstance()
	instanceCounter = instanceCounter + 1
	return instanceCounter
end

--- A per-file class declaration key is relative to the workspace root, so the same file under
--- two absolute roots mints the same declaration identity and hash.
---@param ws lye.sig.Workspace
---@param path string
---@return string
function workspace.declPath(ws, path)
	local root = ws.config.root
	if path == root then return "." end
	local prefix = root
	if root:sub(-1) ~= "/" then prefix = root .. "/" end
	if path:sub(1, #prefix) == prefix then return path:sub(#prefix + 1) end
	return path
end

--- The canonical file path a workspace-relative declaration key names.
---@param ws lye.sig.Workspace
---@param path string
---@return string
function workspace.declFullPath(ws, path)
	if path == "." then return ws.config.root end
	if Uri.isAbsolute(path) then return path end
	local root = ws.config.root
	if root:sub(-1) == "/" then return root .. path end
	return root .. "/" .. path
end

---@param config lye.resolve.Config
---@param preludeBytes string?
---@param cacheDir string?
---@return lye.sig.Workspace
function workspace.new(config, preludeBytes, cacheDir)
	assert(type(config) == "table" and type(config.root) == "string",
		"workspace.new expects a resolve config")
	-- Classes merge across files of one workspace but not across projects. The persisted namespace
	-- is independent of the absolute root path: declaration hashes and union member order must be
	-- the same for the same bytes at any checkout location. The instance suffix keeps live
	-- declarations of separate workspaces apart; cache paths keep the root separately.
	local instance = nextInstance()
	-- The target decides which platform arms are folded away, so two analyses of one root under
	-- different targets must not share a persisted signature cache.
	local targetDigest = require("lye-doc.platform").digest((config --[[@as { platformTarget: lye.Target? }]]).platformTarget)
	local persistedNamespace = "@lye-sig-workspace:" .. targetDigest
	local ws = {
		config = config,
		store = types.global,
		instance = instance,
		instanceSuffix = "#" .. instance,
		persistedNamespace = persistedNamespace,
		classNamespace = persistedNamespace .. "#" .. instance,
		cacheDir = cacheDir,
		revision = 0,
		files = {},
		fileCount = 0,
		fileByPath = {},
		typeIndex = {},
		typeNameIndex = {},
		typeNameIndexScanned = false,
		ffiParsed = {},
		ffiNamespaces = {},
		ffiDeclared = {},
		ffiReports = {},
		ffiReported = {},
		ffiFindingSet = {},
		cdefIndex = nil,
		ffiLoaded = {},
		ffiMetatype = {},
		classExtraFields = {},
		prelude = nil,
		diagnostics = {},
		memo = nil,
		importWrites = {},
		held = {},
		inputEpoch = 0,
		inputEpochs = {},
		classSetInputs = {},
		classSource = {},
		classSources = {},
		classSourceIds = {},
		classSourceValues = {},
		declIds = {},
		removedPaths = {},
		-- Every array of ids this workspace hands the kernel. A registered holder is a GC root in
		-- the global store, so a dropped workspace has to give each of them back.
		holders = {},
	} --[[@as lye.sig.Workspace]]
	ws.heldHolder = types.registerHolder(ws.held)
	ws.holders[#ws.holders + 1] = ws.heldHolder
	ws.holders[#ws.holders + 1] = types.registerHolder(ws.classSourceIds)
	ws.errorCycle = query.hold(ws, ws.store:errorType())
	ws.errorUnknown = query.hold(ws, ws.store:errorType())
	ws.errorCapped = query.hold(ws, ws.store:cappedError())
	ws.implicitAny = query.hold(ws, ws.store:implicitAny())
	ws.prelude = prelude.load(ws, preludeBytes)
	-- The aliases this workspace declares answer their bodies through its queries.
	signatureState.get("annotate").ownDecls(ws)
	return ws
end

---@param file lye.sig.File
local function fillNameMaps(file)
	local skeleton = file.skeleton
	---@type table<string, integer>, table<string, integer>, table<string, integer>, table<string, integer>
	local functions, locals, tables, classes = {}, {}, {}, {}
	---@type table<integer, integer>, table<string, integer>, table<integer, integer>
	local fnByStart, fnByOwnerGlobal, startToLocal = {}, {}, {}
	---@type table<integer, table<string, integer>>, table<string, table<string, integer>>, table<integer, table<string, integer>>, table<string, table<string, integer>>
	local byOwnerLocal, byOwnerGlobal, byTable, byClassName = {}, {}, {}, {}
	for index = 1, #skeleton.functions do
		local record = skeleton.functions[index]
		if record.id and not functions[record.id] then functions[record.id] = index end
		if record.name and not functions[record.name] then functions[record.name] = index end
		if record.start and record.start ~= 0 then fnByStart[record.start] = index end
		local ownerLocal = record.ownerLocal
		local ownerGlobal = record.ownerGlobal
		if ownerGlobal and not fnByOwnerGlobal[ownerGlobal] then fnByOwnerGlobal[ownerGlobal] = index end
		local fieldName = record.name and record.name:match("[.:]([^.:]+)$") or nil
		if fieldName and record.className then
			local classMap = byClassName[record.className]
			if classMap == nil then classMap = {}; byClassName[record.className] = classMap end
			if not classMap[fieldName] then classMap[fieldName] = index end
		end
		if fieldName and ownerLocal then
			local map = byOwnerLocal[ownerLocal]
			if map == nil then map = {}; byOwnerLocal[ownerLocal] = map end
			if not map[fieldName] then map[fieldName] = index end
			local tableIndex = columns.fileLocalTable(skeleton, ownerLocal) or 0
			if tableIndex ~= 0 then
				local tableMap = byTable[tableIndex]
				if tableMap == nil then tableMap = {}; byTable[tableIndex] = tableMap end
				if not tableMap[fieldName] then tableMap[fieldName] = index end
			end
		elseif fieldName and ownerGlobal then
			local map = byOwnerGlobal[ownerGlobal]
			if map == nil then map = {}; byOwnerGlobal[ownerGlobal] = map end
			if not map[fieldName] then map[fieldName] = index end
		end
	end
	for index = 1, columns.fileLocalCount(skeleton) do
		local name = columns.fileLocalName(skeleton, index)
		if not locals[name] then locals[name] = index end
		local localStart = columns.fileLocalStart(skeleton, index)
		if localStart ~= 0 then startToLocal[localStart] = index end
	end
	for index = 1, #skeleton.tables do
		local record = skeleton.tables[index]
		if not tables[record.name] then tables[record.name] = index end
	end
	for index = 1, #skeleton.classes do
		local record = skeleton.classes[index]
		if not classes[record.name] then classes[record.name] = index end
	end
	file.fnByName = next(functions) and functions or EMPTY_MAP
	file.fnByStart = next(fnByStart) and fnByStart or EMPTY_MAP
	file.fnByOwnerGlobal = next(fnByOwnerGlobal) and fnByOwnerGlobal or EMPTY_MAP
	file.startToLocal = next(startToLocal) and startToLocal or EMPTY_MAP
	file.methodsByOwnerLocal = next(byOwnerLocal) and byOwnerLocal or EMPTY_MAP
	file.methodsByOwnerGlobal = next(byOwnerGlobal) and byOwnerGlobal or EMPTY_MAP
	file.methodsByTable = next(byTable) and byTable or EMPTY_MAP
	file.methodsByClassName = next(byClassName) and byClassName or EMPTY_MAP
	file.localByName = next(locals) and locals or EMPTY_MAP
	file.tableByName = next(tables) and tables or EMPTY_MAP
	file.classByName = next(classes) and classes or EMPTY_MAP
end

---@param ws lye.sig.Workspace
--- Whether a class record is a written declaration rather than a table growing methods from a
--- plain local. Only written declarations share a workspace-wide name.
---@param class lye.skeleton.Class
---@return boolean
local function declaredClass(class)
	return class.declaredBy == "annotation" or class.annotatedLocal ~= nil
end

--- The type names a text declares, by the one rule the discovery walk and the watcher's reindex
--- use. Kept on the record, so the name index never has to read a skeleton to rebuild itself.
--- A file whose text is not live (a packed placeholder) takes its list from the cache entry.
---@param text string?
---@return string[]?
local function typeNamesOfText(text)
	if text == nil then return nil end
	return signatureState.get("fields").typeNamesOfText(text)
end

---@param list string[]
---@param path string
---@return nil
local function insertPath(list, path)
	for at = 1, #list do
		if list[at] == path then return end
		if list[at] > path then
			table.insert(list, at, path)
			return
		end
	end
	list[#list + 1] = path
end

---@param ws lye.sig.Workspace
---@param list integer[]
---@param index integer
---@return nil
local function insertFile(ws, list, index)
	local path = (ws.files[index] --[[@as lye.sig.File]]).path
	for at = 1, #list do
		if list[at] == index then return end
		local held = ws.files[list[at]]
		if held and held.path > path then
			table.insert(list, at, index)
			return
		end
	end
	list[#list + 1] = index
end

--- The skeleton's declared class and alias names, without reading any other file. Every name
--- maps to a path-sorted list, so the lowest canonical path is the winner.
---@param ws lye.sig.Workspace
---@param file lye.sig.File
---@return nil
local function indexTypeNames(ws, file)
	local names = file.typeNames
	if names == nil then return end
	for index = 1, #names do
		local list = ws.typeNameIndex[names[index]]
		if not list then list = {}; ws.typeNameIndex[names[index]] = list end
		insertPath(list, file.path)
	end
end

---@param ws lye.sig.Workspace
local function rebuildTypeIndex(ws)
	-- A returning or edited file can give a declaration a key again.
	ws.classQueryKeys = {}
	---@type table<string, integer[]>
	local index = {}
	---@type table<string, string[]>
	local names = {}
	if ws.packed and ws.packed.typeNames then
		for name, paths in pairs(ws.packed.typeNames) do
			local list = names[name]
			if not list then list = {}; names[name] = list end
			for pathIndex = 1, #paths do insertPath(list, paths[pathIndex]) end
		end
	end
	-- Declarations found by the one-time discovery walk describe files no skeleton holds yet.
	-- Keep them across a rebuild (a body edit still re-indexes the file's own names below), but
	-- drop paths removed since. A registered file may still be a packed dependency without a
	-- skeleton: dropping its name here would lose the duplicate source until something asks to
	-- materialize it, which is exactly the state a reopen has to preserve.
	local previous = ws.typeNameIndex
	for name, paths in pairs(previous) do
		for pathIndex = 1, #paths do
			local path = paths[pathIndex]
			-- A registered file's contribution is exactly its current text's, rebuilt below.
			-- Carrying its previous paths would keep a class name the edit removed, so a lookup
			-- warm would answer a type a cold analysis no longer has.
			local registered = ws.fileByPath[path]
			local live = registered and ws.files[registered]
			if ws.removedPaths[path] == nil and live == nil then
				local list = names[name]
				if not list then list = {}; names[name] = list end
				insertPath(list, path)
			end
		end
	end
	for fileIndex = 1, #ws.files do
		local file = ws.files[fileIndex]
		local declared = file and not file.removed and file.typeNames or nil
		if declared ~= nil then
			for at = 1, #declared do
				local name = declared[at]
				local list = index[name]
				if not list then list = {}; index[name] = list end
				list[#list + 1] = fileIndex
				local paths = names[name]
				if not paths then paths = {}; names[name] = paths end
				insertPath(paths, file.path)
			end
		end
	end
	for _, list in pairs(index) do
		for at = 2, #list do
			local value = list[at]
			local path = (ws.files[value] --[[@as lye.sig.File]]).path
			local position = at - 1
			while position >= 1 and (ws.files[list[position]] --[[@as lye.sig.File]]).path > path do
				list[position + 1] = list[position]
				position = position - 1
			end
			list[position + 1] = value
		end
	end
	ws.typeIndex = index
	ws.typeNameIndex = names
end

---@param ws lye.sig.Workspace
---@param file lye.sig.File
local function indexFileTypes(ws, file)
	local index = ws.typeIndex
	for _, class in ipairs(file.skeleton.classes) do
		if declaredClass(class) then
			local list = index[class.name]
			if not list then list = {}; index[class.name] = list end
			insertFile(ws, list, file.index)
		end
	end
	for _, alias in ipairs(file.skeleton.aliases or {}) do
		local list = index[alias.name]
		if not list then list = {}; index[alias.name] = list end
		insertFile(ws, list, file.index)
	end
	indexTypeNames(ws, file)
end

--- Fold the persisted cache's names into the eager index. Paths stay sorted; a name the
--- skeletons already declared keeps both paths, lowest first.
---@param ws lye.sig.Workspace
---@param typeNames table<string, string[]>
---@return nil
function workspace.seedTypeNames(ws, typeNames)
	ws.classQueryKeys = {}
	for name, paths in pairs(typeNames) do
		local list = ws.typeNameIndex[name]
		if not list then list = {}; ws.typeNameIndex[name] = list end
		for index = 1, #paths do insertPath(list, paths[index]) end
	end
end

--- Whether an edit leaves the file's require list as it was. The closure walk reads it to
--- decide which file declares a class first, so any change here moves the answer.
---@param old lye.skeleton.Require[]?
---@param new lye.skeleton.Require[]
---@return boolean
local function sameRequires(old, new)
	if old == nil or #old ~= #new then return false end
	for index = 1, #old do
		if (old[index] ).name ~= (new[index] --[[@as lye.skeleton.Require]]).name then return false end
	end
	return true
end

--- Stamp the class-set input only for the names whose declaring set this file moved: a name the
--- text stopped declaring lost a member, one it started declaring gained one. A declaration edit
--- that keeps its names leaves every other class binding valid.
---@param ws lye.sig.Workspace
---@param oldNames string[]?
---@param newNames string[]?
---@return nil
local function stampTypeNameSetChange(ws, oldNames, newNames)
	local before, after = {}, {}
	if oldNames ~= nil then
		for index = 1, #oldNames do before[oldNames[index]] = true end
	end
	if newNames ~= nil then
		for index = 1, #newNames do after[newNames[index]] = true end
	end
	local revision = ws.revision
	for name in pairs(before) do
		if not after[name] then query.setInput(ws, query.I_CLASSSET, 0, ws.store:nameId(name), revision) end
	end
	for name in pairs(after) do
		if not before[name] then query.setInput(ws, query.I_CLASSSET, 0, ws.store:nameId(name), revision) end
	end
end

--- What a declared class's definition is made of, per class name: its own annotation (fields,
--- generics, parents, index, the local it binds) and the functions bound to it as methods, which
--- is what the declaration hash folds for it. Two texts that give a class the same key give it the
--- same binding. The table writes a class gathers are not declarations; the learned-field input
--- follows those.
---@param skeleton lye.skeleton.Skeleton
---@return table<string, string>
local function classDeclKeys(skeleton)
	---@type table<string, string[]>
	local parts = {}
	---@param name string
	---@return string[]
	local function partsOf(name)
		local list = parts[name]
		if list == nil then
			list = {}
			parts[name] = list
		end
		return list
	end
	for _, class in ipairs(skeleton.classes) do
		local list = partsOf(class.name)
		list[#list + 1] = class.declaredBy or ""
		list[#list + 1] = class.interface and "interface" or ""
		local annotated = class.annotatedLocal
		list[#list + 1] = annotated ~= nil and (columns.fileLocalName(skeleton, annotated) or "") or ""
		for _, field in ipairs(class.fields) do
			list[#list + 1] = field.name
			list[#list + 1] = field.type or ""
			list[#list + 1] = field.optional and "?" or ""
			list[#list + 1] = field.visibility or ""
			list[#list + 1] = field.const and "const" or ""
			list[#list + 1] = field.deprecated and "deprecated" or ""
		end
		for _, generic in ipairs(class.generics) do
			list[#list + 1] = generic.name
			list[#list + 1] = generic.constraintText or ""
			list[#list + 1] = generic.pack and "..." or ""
		end
		for _, parent in ipairs(class.parents) do list[#list + 1] = parent end
		if class.index then
			list[#list + 1] = class.index.keyText
			list[#list + 1] = class.index.valueText
			list[#list + 1] = class.index.total and "!" or ""
		end
	end
	for _, record in ipairs(skeleton.functions) do
		local className = record.className
		if className ~= nil then
			local list = partsOf(className)
			list[#list + 1] = record.name or ""
			list[#list + 1] = record.isMethod and "m" or "f"
			list[#list + 1] = tostring(record.sigHash or 0)
			list[#list + 1] = tostring(record.returnsHash or 0)
		end
	end
	local keys = {}
	for name, list in pairs(parts) do keys[name] = table.concat(list, "\0") end
	return keys
end

--- Whether two scanned name lists hold the same names: the discovery walk's list is what the name
--- index is built from, so it decides as much as the skeleton's declarations do.
---@param before string[]?
---@param after string[]?
---@return boolean
local function sameNameList(before, after)
	if before == nil or after == nil then return before == after end
	if #before ~= #after then return false end
	local held = {}
	for index = 1, #before do held[before[index]] = true end
	for index = 1, #after do
		if not held[after[index]] then return false end
	end
	return true
end

---@param ws lye.sig.Workspace
---@param file lye.sig.File
---@param old lye.sig.File?
local function updateInputs(ws, file, old)
	local revision = ws.revision
	local declChanged = not old or old.declHash ~= file.declHash
	local moduleChanged = not old or old.moduleHash ~= file.moduleHash
	if not old then
		-- A new file can become the target of a require that previously resolved to nothing.
		query.setInput(ws, query.I_RESOLVE, 0, 0, revision)
	elseif not sameRequires(old.skeleton.requires, file.skeleton.requires) then
		-- A require added, removed or reordered changes the closure order a class lookup walks.
		-- The memoized answer recorded I_RESOLVE; without this bump it keeps the old declarer.
		query.setInput(ws, query.I_RESOLVE, 0, 0, revision)
	end
	if not old or not sameRequires(old.skeleton.requires, file.skeleton.requires) then
		-- The remembered declaring file was found in the old closure. The new file or require
		-- list may put another declarer first, so the next lookup must walk the closure again.
		ws.classDeclCache = nil
	end
	if declChanged then
		query.setInput(ws, query.I_DECLS, file.index, 0, revision)
		query.setInput(ws, query.I_GLOBALS, 0, 0, revision)
		-- The declaration answer is the constant 1, so a declaration edit cannot invalidate its
		-- readers through its key: the class and field rows a body reads are computed from it.
		-- Stamp the answer changed, or a field the new text no longer declares stays in the
		-- memoized class row every later read consults.
		if old ~= nil then query.markChanged(ws, query.Q_DECLS, file.index, 0) end
	end
	if moduleChanged then query.setInput(ws, query.I_MODULE, file.index, 0, revision) end
	if not old or old.learnHash ~= file.learnHash then
		query.setInput(ws, query.I_LEARNED, file.index, 0, revision)
	end
	if declChanged then file.declChangedAt = revision else file.declChangedAt = old.declChangedAt end
	if moduleChanged then file.moduleChangedAt = revision else file.moduleChangedAt = old.moduleChangedAt end
	local count = #file.skeleton.functions
	local fnChangedAt = count > 0 and {} or EMPTY_MAP
	file.fnChangedAt = fnChangedAt
	local functionChanged = false
	for fn = 1, count do
		local held = old and old.fnHash[fn]
		if not held or held ~= file.fnHash[fn] then
			query.setInput(ws, query.I_FN, file.index, fn, revision)
			fnChangedAt[fn] = revision
			functionChanged = true
		else
			fnChangedAt[fn] = old.fnChangedAt[fn]
		end
	end
end

---@param ws lye.sig.Workspace
---@param file lye.sig.File
local function initialise(ws, file)
	local skeleton = file.skeleton
	file.pathName = ws.store:nameId(file.path)
	file.contentHash = file.contentHash or 0
	file.declHash = skeleton.declHash or skeleton.hash or 0
	file.learnedHash = skeleton.learnedHash or 0
	file.classLearned = {}
	for index = 1, #skeleton.classes do
		file.classLearned[index] = skeleton.classes[index].learnedHash or 0
	end
	file.moduleHash = moduleInputHash(skeleton)
	file.learnHash = learnInputHash(skeleton)
	local fnHash = #skeleton.functions > 0 and {} or EMPTY_MAP
	file.fnHash = fnHash
	for index = 1, #skeleton.functions do
		local record = skeleton.functions[index]
		-- A function's body annotations are part of what its signature item parses: an in-body
		-- `---@type`/`---@cast` can name an unknown type, and that finding is anchored to the
		-- function. Only the annotation digest moves the item; a plain body edit leaves the
		-- signature query verified.
		local signatureHash = (record.sigHash * 2 + (record.returnsHash or 0)) % 2 ^ 52
		fnHash[index] = (signatureHash * 2 + (record.annotationHash or 0)) % 2 ^ 52
	end
	file.declChangedAt = 0
	file.moduleChangedAt = 0
	file.fnChangedAt = EMPTY_MAP
	file.classId = {}
	file.aliasId = {}
	local aliases = #(skeleton.aliases or {}) > 0 and {} or EMPTY_MAP
	file.declaredAliases = aliases
	for index = 1, #(skeleton.aliases or {}) do aliases[skeleton.aliases[index].name] = index end
	fillNameMaps(file)
end

---@param ws lye.sig.Workspace
---@param file lye.sig.File
local function unindexImports(ws, file)
	local entries = file.importEntries
	if not entries then return end
	for index = 1, #entries do
		local entry = entries[index]
		local byPath = ws.importWrites[entry.target]
		local byField = byPath and byPath[entry.path]
		local list = byField and byField[entry.field]
		if list then
			for at = #list, 1, -1 do
				if list[at] == entry.entry then table.remove(list, at) end
			end
			if #list == 0 then byField[entry.field] = nil end
			if next(byField) == nil then byPath[entry.path] = nil end
			if next(byPath) == nil then ws.importWrites[entry.target] = nil end
		end
	end
	file.importEntries = nil
end

---@param ws lye.sig.Workspace
---@param file lye.sig.File
local function indexImports(ws, file)
	unindexImports(ws, file)
	local skeleton = file.skeleton
	local writes = skeleton.importWrites
	if not writes or #writes == 0 then return end
	local entries = {}
	for index = 1, #writes do
		local write = writes[index]
		local resolved = resolve.module(ws.config, write.module, file.path)
		if resolved then
			local target = resolve.canonical(resolved, ws.config)
			local byPath = ws.importWrites[target]
			if not byPath then byPath = {}; ws.importWrites[target] = byPath end
			local byField = byPath[write.path]
			if not byField then byField = {}; byPath[write.path] = byField end
			local list = byField[write.field]
			if not list then list = {}; byField[write.field] = list end
			local entry = { file = file.index, owner = write.owner or 0, expr = write.expr }
			list[#list + 1] = entry
			entries[#entries + 1] = {
				target = target, path = write.path, field = write.field, entry = entry,
			}
		end
	end
	file.importEntries = entries
end


---@param ws lye.sig.Workspace
---@param file lye.sig.File
local function indexExportPaths(ws, file)
	local paths, byPath = {}, {}
	local tables = file.skeleton.tables
	for index = 1, #tables do
		local path = tables[index].exportPath
		if path ~= nil then
			paths[index] = path
			byPath[path] = index
		end
	end
	file.exportPaths = next(paths) and paths or EMPTY_MAP
	file.exportPathIndex = next(byPath) and byPath or EMPTY_MAP
end

--- Whether two skeletons declare the same class and alias names, in the same order.
---@param before lye.skeleton.Skeleton
---@param after lye.skeleton.Skeleton
---@return boolean
local function sameTypeNames(before, after)
	local beforeClasses, afterClasses = before.classes, after.classes
	if #beforeClasses ~= #afterClasses then return false end
	for index = 1, #beforeClasses do
		local beforeClass, afterClass = beforeClasses[index], afterClasses[index]
		if beforeClass == nil or afterClass == nil then return false end
		if beforeClass.name ~= afterClass.name then return false end
		-- Only a declared class is indexed by its name, so a class that becomes or stops being
		-- one moves the index as much as a renamed one.
		if declaredClass(beforeClass) ~= declaredClass(afterClass) then return false end
	end
	local beforeAliases, afterAliases = before.aliases or EMPTY_TYPES, after.aliases or EMPTY_TYPES
	if #beforeAliases ~= #afterAliases then return false end
	for index = 1, #beforeAliases do
		if (beforeAliases[index] ).name ~= (afterAliases[index] --[[@as lye.skeleton.Alias]]).name then return false end
	end
	return true
end

--- Keep the registered class sources of a file only where the new skeleton still names the same
--- class at that index, and re-register the sources whose class id survived. A faulted reopen
--- renumbers classes; a packed `(file, classIndex)` pair left from the old skeleton would answer
--- for a different class (or none), so it is removed and its name's class-set input bumped.
---@param ws lye.sig.Workspace
---@param file lye.sig.File
---@param old lye.sig.File?
---@return nil
local function reconcileClassSources(ws, file, old)
	local ids, values = ws.classSourceIds, ws.classSourceValues
	local kept, changed = 0, nil
	for index = 1, #values do
		local packed = values[index]
		local packedFile = math.floor(packed / 65536)
		local classIndex = packed - packedFile * 65536
		local keep = true
		if packedFile == file.index then
			-- A packed record registered before its skeleton was decoded carries no class rows:
			-- no packed pair can be proved current for it, so the new skeleton re-registers.
			local oldClasses = old and old.skeleton and old.skeleton.classes or nil
			local newClasses = file.skeleton and file.skeleton.classes or nil
			local oldClass = oldClasses and oldClasses[classIndex] or nil
			local newClass = newClasses and newClasses[classIndex] or nil
			keep = oldClass ~= nil and newClass ~= nil and oldClass.name == newClass.name
		end
		if keep then
			kept = kept + 1
			ids[kept] = ids[index]
			values[kept] = values[index]
		else
			changed = changed or {}
			changed[#changed + 1] = ids[index]
		end
	end
	for index = kept + 1, #ids do ids[index] = nil; values[index] = nil end
	if changed ~= nil then
		ws.classSources = {}
		ws.classSource = {}
		for index = 1, #changed do
			local name = ws.store:textOf(changed[index])
			if name ~= nil then
				query.setInput(ws, query.I_CLASSSET, 0, ws.store:nameId(name), ws.revision + 1)
			end
		end
	end
	-- A class id the file already holds answers for the new skeleton's index too. A file whose
	-- declarations changed has no ids yet: its declaration pass registers them.
	local fields = signatureState.get("fields")
	for classIndex = 1, #file.skeleton.classes do
		local id = file.classId and file.classId[classIndex]
		if id ~= nil then fields.addClassSource(ws, id, file.index * 65536 + classIndex) end
	end
end

---@param ws lye.sig.Workspace
---@param path string
---@param text string?
---@param skeleton lye.skeleton.Skeleton
---@param tier lye.resolve.Tier
---@param contentHash number?
---@param loaded boolean? read for its declarations only: no editor or check holds it, so its text goes
---@param typeNames string[]? type names the caller proved the new text still declares
---@return lye.sig.File
function workspace.setFile(ws, path, text, skeleton, tier, contentHash, loaded, typeNames)
	assert(type(path) == "string" and path ~= "", "workspace.setFile expects a path")
	assert(type(skeleton) == "table", "workspace.setFile expects a skeleton")
	local pseudo = path:match("^lye%-defs:")
	local canonical = pseudo and path or resolve.canonical(path, ws.config)
	local existingIndex = ws.fileByPath[canonical]
	if not existingIndex then
		-- A close keeps the removed record so dependents observe the module gone. Reopening the
		-- same path takes its slot back instead of allocating a new one: every dependent's cached
		-- file index stays valid, and the inputs bumped by the removal are what makes the new
		-- declarations recompute.
		local removedIndex = ws.removedPaths[canonical]
		if removedIndex ~= nil then existingIndex = removedIndex end
	end
	local old = existingIndex and ws.files[existingIndex] or nil
	if old and old.removed then old = nil end
	if old then unindexImports(ws, old) end
	ws.revision = ws.revision + 1
	ws.classQueryKeys = {}
	if existingIndex then
		-- The file-level written-type item answers for the current text. A new text version
		-- invalidates it; the per-function items record their own body/annotation inputs.
		local query = signatureState.get("query")
		local entry = query.find(ws, query.Q_FILE_DIAGS, existingIndex, 0)
		if entry then query.clearEntryDiagnostics(ws, entry) end
	end
	local fileIndex
	if existingIndex then
		fileIndex = existingIndex
	else
		fileIndex = (ws.fileCount + 1) --[[@as lye.FileId]]
	end
	local file = {
		index = fileIndex,
		path = canonical,
		canonicalPath = canonical,
		text = text,
		tier = tier,
		contentHash = contentHash or (text and hash.hash52(text) or 0),
		skeleton = skeleton,
		store = ws.store,
		-- A rebuilt file has no written entry: any payload and verdict belonged to the old text.
		cachePayload = nil,
		cacheValidated = nil,
	} --[[@as lye.sig.File]]
	if not existingIndex then
		ws.fileCount = ws.fileCount + 1
		ws.files[file.index] = file
	else
		ws.files[existingIndex] = file
	end
	ws.fileByPath[canonical] = file.index
	ws.removedPaths[canonical] = nil
	initialise(ws, file)
	-- After `initialise`: the pass is what settles a class's declaration form, and the name index
	-- must see the classes it kept.
	file.typeNames = typeNames or typeNamesOfText(text)
	-- Which bodies are blank is a fact soft inference reads for every file, whether or not its
	-- text is kept. Capture it at registration, while the text is live, so an owned file and a
	-- dependency answer the same question the same way.
	if text ~= nil then
		local functions = skeleton.functions
		for fn = 1, #functions do
			local record = functions[fn]
			if record.bodyStop >= record.bodyStart then
				local at = string.find(text, "%S", record.bodyStart)
				if at == nil or at > record.bodyStop then
					file.blankBodies = file.blankBodies or {}
					file.blankBodies[fn] = true
				end
			end
		end
	end
	-- A file nobody holds open is read after registration for its cdef spans too; take them now,
	-- while the text is live, and let the full source go at the end of this function.
	local dropText = loaded == true or tier == "dependency"
	if dropText and text ~= nil then
		if skeleton.cdefs ~= nil and #skeleton.cdefs > 0 then
			local blocks = {}
			for index = 1, #skeleton.cdefs do
				blocks[index] = text:sub(skeleton.cdefs[index].start, skeleton.cdefs[index].stop)
			end
			file.cdefBlocks = blocks
		end
	end
	-- The declaration memo is keyed by file index and is reused when a body edit leaves the
	-- declarations alone; the class and alias rows behind it must be reused with it. A fresh
	-- empty map here would leave every alias of the file unresolved until the memo happened to
	-- recompute, which a body edit does not make happen. The declaration hash is part of that
	-- guard: a class that keeps its name but loses a field still changes it, and reusing the type
	-- ids and the query rows then would keep the field the new text no longer declares.
	-- The workspace's name index holds names only. A declaration edit that keeps every name (a
	-- module local added, a field type changed) leaves it alone, and with it every memoized
	-- lookup of a type by name: bumping it re-ran every retained body in the file.
	local sameNames = old ~= nil and sameTypeNames(old.skeleton, skeleton)
		and sameNameList(old.typeNames, file.typeNames)
	local sameTypes = sameNames and old.declHash == file.declHash
	if sameTypes then
		file.classId, file.aliasId = old.classId, old.aliasId
		-- A body edit leaves the declarations alone (declHash unchanged), so the class and alias
		-- query rows `prepareBody` binds are still the ones behind the reused ids. Carrying the
		-- flag keeps a keystroke from re-running the whole declaration/class binding pass; a
		-- declaration or class change bumps declHash and pays it again.
		if old.bodyPrepared and old.declHash == file.declHash then file.bodyPrepared = true end
	end
	-- A reopen can renumber a file's classes (a faulted tree recovers them in another order).
	-- Sources packed for the old skeleton must not answer for the new one. A body edit keeps the
	-- names and their order, so no packed pair can be stale and the scan is skipped.
	if old ~= nil and not sameTypes then reconcileClassSources(ws, file, old) end
	-- A cdef block's meaning depends on its own text and on every other block's declared names.
	-- A body edit leaves both alone, so it only moves the cached findings' spans; a literal edit
	-- that declares the same names invalidates this file; a changed declared set invalidates the
	-- workspace's cdef parses and the published findings of the files that have blocks.
	local cdefChange = signatureState.get("ffi").cdefChange(ws, old, file)
	if cdefChange ~= "same" and ws.ffiLoaded ~= nil then ws.ffiLoaded = {} end
	if (old ~= nil and old.skeleton ~= nil and #(old.skeleton.cdefs or {}) > 0)
		or (file.skeleton ~= nil and #(file.skeleton.cdefs or {}) > 0) then
		query.setInput(ws, query.I_CDEF, file.index, 0, ws.revision)
		-- The engine's file record has no content hash of its own; the cdef cache keys its last
		-- reported findings by this per-text stamp.
		file.cdefStamp = ws.revision
	end
	indexExportPaths(ws, file)
	indexImports(ws, file)
	if (old and old.importEntries) or #(file.skeleton.importWrites or {}) > 0 then
		if (ws.providerLoadDepth or 0) > 0 then
			-- A provider writer is being materialized inside a field computation. Stamping the
			-- input now invalidates the computation that asked for it; defer the stamp until the
			-- outermost query finishes. The caller re-reads the index, so its own answer is right.
			ws.deferredImports = true
		else
			query.setInput(ws, query.I_IMPORT, 0, 0, ws.revision)
		end
	end
	updateInputs(ws, file, old)
	if old ~= nil and old.learnedHash ~= file.learnedHash then
		-- Self-written fields are not declarations: a body edit that adds, renames or removes one
		-- keeps the declaration hash, the type ids and every checkpoint. Only the classes whose
		-- written set moved are rebound, on their own learned input; a retained check that read
		-- one of those bindings rechecks on the changed answer.
		for classIndex = 1, #skeleton.classes do
			local learned = skeleton.classes[classIndex].learnedHash or 0
			local previous = old.classLearned and old.classLearned[classIndex]
			if previous ~= nil and previous ~= learned then
				query.setInput(ws, query.I_LEARNED, file.index, classIndex, ws.revision)
				local class = skeleton.classes[classIndex]
				if class.declaredBy == "annotation" or class.annotatedLocal ~= nil then
					query.markChanged(ws, query.Q_CLASSFIELDS, 0, ws.store:nameId(class.name))
				else
					query.markChanged(ws, query.Q_CLASSFIELDS, file.index, classIndex)
				end
			end
		end
	end
	if not sameNames and old ~= nil then
		-- An edited declaration can drop or move a name, so the workspace-wide index is rebuilt.
		rebuildTypeIndex(ws)
	else
		-- A new file only adds names: folding them in costs its own declarations, not every file's.
		indexFileTypes(ws, file)
	end
	if not sameNames then
		-- A name that appears, moves or disappears changes the workspace-wide type index; any
		-- memoized lookup that used it must recompute, and duplicate hints describe the old map.
		query.setInput(ws, query.I_TYPENAME, 0, 0, ws.revision)
		stampTypeNameSetChange(ws, old and old.typeNames, file.typeNames)
	end
	if old ~= nil and old.declHash ~= file.declHash then
		-- A declaration edit can change what a class definition means (a field, a method, a table
		-- write) while the class's type id, and so every reader's dependency key, stays the same.
		-- Stamp the class binding changed, in both key spaces, for every class whose definition
		-- differs between the texts, so a retained check that read it runs again; the binding
		-- itself rebuilds on the class-set input this declaration change invalidated above. A
		-- declaration elsewhere (a module local, an alias) leaves a class's readers alone: marking
		-- every class re-ran every body of the file on any top-level edit.
		local before = classDeclKeys(old.skeleton)
		local after = classDeclKeys(skeleton)
		---@param record lye.sig.File
		---@param keys table<string, string>
		---@param other table<string, string>
		local function markClasses(record, keys, other)
			local classes = record.skeleton.classes
			for classIndex = 1, #classes do
				local class = classes[classIndex]
				if class.declaredBy == "annotation" or class.annotatedLocal ~= nil then
					if keys[class.name] ~= other[class.name] then
						query.markChanged(ws, query.Q_CLASSFIELDS, 0, ws.store:nameId(class.name))
					end
				else
					-- A class the program built from a table is defined by that table's writes,
					-- which this key does not follow.
					query.markChanged(ws, query.Q_CLASSFIELDS, file.index, classIndex)
				end
			end
		end
		markClasses(old, before, after)
		markClasses(file, after, before)
		-- A packed entry's dependency on a required module is its export answer. A class field
		-- edit keeps the exported class id (and so the export key) while changing what readers
		-- of that module may read, so mark the export changed as well.
		query.markChanged(ws, query.Q_EXPORT, file.index, 0)
	end
	if dropText then file.text = nil end
	-- A dependency a check built from source is an answer the next session can read back. The
	-- idle pass writes it one file at a time; a file loaded from a cache already has its entry.
	if loaded == true and text ~= nil and ws.cacheDir ~= nil then
		local queued = ws.unpersistedSet
		if queued == nil then queued = {}; ws.unpersistedSet = queued end
		if not queued[file.index] then
			queued[file.index] = true
			local list = ws.unpersisted
			if list == nil then list = {}; ws.unpersisted = list end
			list[#list + 1] = file.index
		end
	end
	return file
end

---@param ws lye.sig.Workspace
---@param path string
---@return lye.sig.File?
function workspace.getFile(ws, path)
	local pseudo = path:match("^lye%-defs:")
	local canonical = pseudo and path or resolve.canonical(path, ws.config)
	local index = ws.fileByPath[canonical]
	if not index then return nil end
	local file = ws.files[index]
	if not file or file.removed then return nil end
	return file
end

---@param ws lye.sig.Workspace
---@param path string
---@return nil
function workspace.removeFile(ws, path)
	local file = workspace.getFile(ws, path)
	if not file then return end
	ws.revision = ws.revision + 1
	ws.classQueryKeys = {}
	unindexImports(ws, file)
	file.removed = true
	-- A cdef parse is per text. A removed file's parse must not answer a reopen at the same index;
	-- its declared names leave the workspace index, which may change other files' findings.
	local ffiModule = signatureState.get("ffi")
	if not ffiModule.removePath(ws, file.path) then ffiModule.forgetFile(ws, file.index) end
	ws.fileByPath[file.path] = nil
	ws.removedPaths[file.path] = file.index
	-- Keep the index and skeleton: dependents need to observe that the module went away.
	query.setInput(ws, query.I_DECLS, file.index, 0, ws.revision)
	query.setInput(ws, query.I_MODULE, file.index, 0, ws.revision)
	query.setInput(ws, query.I_GLOBALS, 0, 0, ws.revision)
	query.dropFile(ws, file.index)
	if file.store and file.store ~= ws.store then file.store:drop() end
	rebuildTypeIndex(ws)
	query.setInput(ws, query.I_TYPENAME, 0, 0, ws.revision)
	stampTypeNameSetChange(ws, file.typeNames, nil)
	-- Per-file caches that are keyed by this file's index, or that name its functions, stop
	-- being answers for the text once it is removed: a reopen at the same path would find its
	-- old rows and treat them as the new file's inference.
	if ws.returnRowsByFunction ~= nil then ws.returnRowsByFunction[file.index] = nil end
	-- Checker-side caches on the signature workspace are keyed by type ids, not by file; an
	-- answer computed for the removed text must not be served to the reopened one.
	ws.returnRowTypes = nil
	ws.checkCallMethods = nil
	-- The class-source set is per declaring file: a removed file's rows are no longer witnesses
	-- for its class, or a reopen of the same path would report every class as declared twice.
	-- The parallel arrays are the holder compaction rewrites; compact them in place.
	local pack = 65536
	local ids, values = ws.classSourceIds, ws.classSourceValues
	local kept = 0
	for index = 1, #values do
		if math.floor(values[index] / pack) ~= file.index then
			kept = kept + 1
			ids[kept] = ids[index]
			values[kept] = values[index]
		end
	end
	for index = kept + 1, #ids do ids[index] = nil; values[index] = nil end
	ws.classSource = {}
	ws.classSources = {}
end

---@param ws lye.sig.Workspace
---@return nil
function workspace.invalidateResolution(ws)
	ws.revision = ws.revision + 1
	for index = 1, ws.fileCount do
		local file = ws.files[index]
		if file and not file.removed then indexImports(ws, file) end
	end
	query.setInput(ws, query.I_IMPORT, 0, 0, ws.revision)
	query.setInput(ws, query.I_RESOLVE, 0, 0, ws.revision)
end

return workspace
