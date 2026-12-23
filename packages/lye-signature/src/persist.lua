--[[
	The per-file signature cache.

	A content hash names the entry. The entry holds the persisted skeleton, the require edges with
	their export keys, and one structural type section plus an index into its roots. Capped results
	are written as "not computed" and are recomputed from the skeleton, never read back.
]]

local ffi = require("ffi")
local fs = require("fs")
local buffer = require("string.buffer")
local serialFormat = require("lye-types.serial.format")
local types = require("lye-types")
local skeleton = require("lye-skeleton")
local hash = require("lye-skeleton.hash")
local columns = require("lye-skeleton.columns")
local resolve = require("lye-resolve")
local query = require("lye-signature.query")
local workspace = require("lye-signature.workspace")
local parser = require("lye-parser")
local signatureState = require("lye-signature.state")

---@class lye.sig.PersistApi
local persist = {}
local MAGIC = 0x4753594C

--- Materialized skeletons shared by every workspace of this process, keyed by canonical path and
--- then by the hash of the text they were built from, so a lowered owned skeleton and a raw
--- dependency skeleton of one file can coexist and exact content always hits. Later roots and
--- chunks reuse the skeleton and recompute their type answers with their own package visibility.
---@type table<string, table<number, { contentHash: number, skeleton: lye.skeleton.Skeleton, typeNames: string[] }>>
local sharedEntries = {}

--- Files parsed from source in a workspace, encoded when it has finished preparing its closure.
---@type table<table, { path: string, index: integer, contentHash: number }[]>
local pendingShare = setmetatable({}, { __mode = "k" })
local VERSION = 36
local KERNEL = 9
local MISSING = 0xFFFFFFFF
local PACK_MAGIC = "LYPK"

--- The type names a skeleton declares, matching `doc.typeNames`: a class pointer marker
--- (`file*`) is not part of the name, so a cached skeleton must index the same name the
--- source walk did.
---@param skeletonTable lye.skeleton.Skeleton
---@return string[]
local function skeletonTypeNames(skeletonTable)
	local names = {}
	for _, class in ipairs(skeletonTable.classes or {}) do
		if class.name and (class.declaredBy == "annotation" or class.annotatedLocal ~= nil) then
			names[#names + 1] = class.name:gsub("%*+$", "")
		end
	end
	for _, alias in ipairs(skeletonTable.aliases or {}) do
		if alias.name then names[#names + 1] = alias.name:gsub("%*+$", "") end
	end
	return names
end

-- Scratch state for the writer and loader. Module-level so neither function creates a closure.
local writeWs, writeRoots, writeRootCount, writeCapped
local installWs, installFile, installRoots, installRootCount, installDeps

---@param id integer
---@return integer
local function addRoot(id)
	assert(writeWs and writeRoots, "persist writer is not active")
	if not id or id == 0 then return MISSING end
	-- A cycle's fixed answer is not an inferred answer: a settled component and an exhausted
	-- unit both commit the internal error placeholder, and a warm run that read it back would
	-- inherit the cut. The entry is written as capped (a deliberate cache miss) instead.
	if id == writeWs.held[writeWs.errorUnknown] then writeCapped = true; return MISSING end
	if persist.isCapped(writeWs.store, id) then writeCapped = true; return MISSING end
	if id >= 2 ^ 32 then return MISSING end
	writeRootCount = writeRootCount + 1
	writeRoots[writeRootCount] = id
	return writeRootCount - 1
end

--- A root read through `query.get`, capped when the answer came from a cycle cut. A settled
--- component leaves its members in state 3; its cut shape is not the error placeholder, so the
--- state is what identifies it.
---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey number
---@return integer
local function answerRoot(ws, kind, file, subKey)
	local id = query.get(ws, kind, file, subKey)
	local entry = query.find(ws, kind, file, subKey)
	if entry ~= nil and query.entryState(ws, entry) == 3 then
		writeCapped = true
		return MISSING
	end
	return addRoot(id)
end

---@param kind integer
---@param subKey number
---@param rootIndex integer
local function installEntry(kind, subKey, rootIndex)
	assert(installWs and installFile and installRoots and installDeps, "persist loader is not active")
	if rootIndex == MISSING or rootIndex < 0 or rootIndex >= installRootCount then return end
	local id = installRoots[rootIndex + 1]
	if not id or id == 0 then return end
	local depsList = {
		query.I_FN, installFile.index, subKey, query.I_DECLS, installFile.index, 0,
		query.I_MODULE, installFile.index, 0,
	}
	for index = 1, #installDeps do depsList[#depsList + 1] = installDeps[index] end
	query.install(installWs, kind, installFile.index, subKey, id,
		installWs.store:canonicalKey(id), depsList, #depsList / 3)
end

local newWriter = serialFormat.newWriter
local u32 = serialFormat.u32
local i32 = serialFormat.i32
local f64 = serialFormat.f64
local text = serialFormat.text
local readU32 = serialFormat.readU32
local readI32 = serialFormat.readI32
local readF64 = serialFormat.readF64
local readText = serialFormat.readText

---@param store lye.types.Store
---@param id integer
---@param seen table<integer, boolean>
---@param budget integer
---@return boolean
local function capped(store, id, seen, budget)
	if id == 0 or budget <= 0 then return false end
	if seen[id] then return false end
	seen[id] = true
	local typeKind = store:kindOf(id)
	if typeKind == types.KIND.error and store:hasFlag(id, types.FLAG.CAPPED) then return true end
	if typeKind == types.KIND.class then
		local count = store:vecCount(1, id)
		for index = 1, count do
			if capped(store, store:vecAt(1, id, index), seen, budget - 1) then return true end
		end
		return false
	end
	if typeKind == types.KIND.fn then
		for axis = 1, 3 do
			local count = store:vecCount(axis, id)
			for index = 1, count do
				if capped(store, store:vecAt(axis, id, index), seen, budget - 1) then return true end
			end
		end
		local variadic = store:dOf(id)
		if variadic ~= 0 and capped(store, variadic, seen, budget - 1) then return true end
		local constraints = store:constraintsOf(id)
		if constraints then
			for _, constraint in pairs(constraints) do
				if constraint ~= 0 and capped(store, constraint, seen, budget - 1) then return true end
			end
		end
		local predicates = store:predicatesOf(id)
		if predicates then
			for index = 1, #predicates do
				if capped(store, predicates[index].type, seen, budget - 1) then return true end
			end
		end
		return false
	end
	if typeKind == types.KIND.union or typeKind == types.KIND.intersection then
		local count = store:vecCount(1, id)
		for index = 1, count do
			if capped(store, store:vecAt(1, id, index), seen, budget - 1) then return true end
		end
		return false
	end
	if typeKind == types.KIND.object then
		local count = store:fieldCount(id)
		for index = 1, count do
			if capped(store, store:fieldTypeAt(id, index), seen, budget - 1) then return true end
		end
		local indexed = store:indexOf(id)
		if indexed then
			if indexed.keyType and capped(store, indexed.keyType, seen, budget - 1) then return true end
			if indexed.type and capped(store, indexed.type, seen, budget - 1) then return true end
		end
		return false
	end
	if typeKind == types.KIND.generic then
		local constraint = store:aOf(id)
		return constraint ~= 0 and capped(store, constraint, seen, budget - 1) or false
	end
	if typeKind == types.KIND.array or typeKind == types.KIND.length or typeKind == types.KIND.keyof then
		return capped(store, store:aOf(id), seen, budget - 1)
	end
	if typeKind == types.KIND.indexed or typeKind == types.KIND.operation
		or typeKind == types.KIND.mapped then
		if capped(store, store:aOf(id), seen, budget - 1) then return true end
		return capped(store, store:bOf(id), seen, budget - 1)
	end
	if typeKind == types.KIND.conditional then
		if capped(store, store:aOf(id), seen, budget - 1) then return true end
		if capped(store, store:bOf(id), seen, budget - 1) then return true end
		if capped(store, store:cOf(id), seen, budget - 1) then return true end
		return capped(store, store:dOf(id), seen, budget - 1)
	end
	if typeKind == types.KIND.template then
		local parts = store:templatePartsOf(id)
		for index = 1, #parts do
			local part = parts[index]
			if type(part) == "number" and capped(store, part, seen, budget - 1) then return true end
		end
		return false
	end
	if typeKind == types.KIND.alias then
		local decl = store:declOf(id)
		if decl ~= 0 then
			local body = store:declBodyOf(decl)
			if body ~= 0 and capped(store, body, seen, budget - 1) then return true end
		end
	end
	return false
end

---@param store lye.types.Store
---@param id integer
---@return boolean
function persist.isCapped(store, id)
	return capped(store, id, {}, 64)
end

--- The key a cached answer is compared by: a digest of the answer's persisted type section.
--- Encoding writes a declaration's instance-free file and name and its bound fields and parents,
--- so a class is its declaring file plus its name, and changing what the class declares changes
--- the key. Row ids, instance namespaces and allocation order are not part of it.
---@param ws lye.sig.Workspace
---@param id integer
---@return string
local function contentKey(ws, id)
	if id == nil or id == 0 then return "" end
	local buf = buffer.new()
	ws.store:encodeRoots(buf, { id }, 1)
	return string.format("%013x", hash.hash52(buf:tostring()))
end

--- The key a dependency on a module the prelude provides is cached by: the prelude snapshot's
--- own identity, never a row id from this process.
---@param ws lye.sig.Workspace
---@return string
local function preludeKey(ws)
	return ws.prelude.key
end

--- The directory name of each persisted namespace, worked out once per namespace.
---@type table<string, string>
local namespaceDirs = {}

--- Where a text's entry lives for this workspace. An entry's class rows belong to the namespace
--- of the root and target that wrote it, so a workspace of another root reading it would see
--- classes of the same name that are not its own: each namespace has a directory of its own.
---@param ws lye.sig.Workspace
---@param contentHash number
---@return string
function persist.entryPath(ws, contentHash)
	local namespace = ws.config.root .. "\0" .. ws.persistedNamespace
	local dir = namespaceDirs[namespace]
	if dir == nil then
		dir = string.format("%013x", hash.hash52(namespace))
		namespaceDirs[namespace] = dir
	end
	local bits = string.format("%013x", math.floor(contentHash))
	return assert(ws.cacheDir) .. "/" .. dir .. "/" .. bits:sub(1, 2) .. "/" .. bits .. ".sig"
end

---@param ws lye.sig.Workspace
---@param file lye.sig.File
---@return string
local function cachePath(ws, file)
	return persist.entryPath(ws, file.contentHash)
end

---@param path string
---@return nil
local function ensureDirectory(path)
	local parent = path:match("^(.*)/[^/]+$")
	if parent and parent ~= "" then fs.mkdirAll(parent) end
end

--- Write one class definition so an installed answer can define its declaration exactly as the
--- cold build did: fields, parents, index signature, generic parameter names and field metadata.
---@param writer lye.types.BinaryWriter
---@param def lye.types.DeclDef?
---@param decl integer
local function writeClassDef(writer, def, decl)
	if def == nil then u32(writer, 0); return end
	assert(writeWs, "persist writer is not active")
	u32(writer, 1)
	u32(writer, #def.names)
	for index = 1, #def.names do
		text(writer, def.names[index] or "")
		u32(writer, addRoot(def.types[index] or 0))
	end
	u32(writer, #def.parentIds)
	for index = 1, #def.parentIds do u32(writer, addRoot(def.parentIds[index])) end
	text(writer, def.index and def.index.key or "")
	u32(writer, addRoot(def.index and def.index.keyType or 0))
	u32(writer, addRoot(def.index and def.index.type or 0))
	u32(writer, def.index and def.index.total and 1 or 0)
	local params = writeWs.store:declParamsOf(decl)
	if params == false then params = nil end
	u32(writer, params and #params or 0)
	if params then for index = 1, #params do text(writer, writeWs.store:nameText(params[index]) or "") end end
	local meta = def.meta
	local metaTable = meta or {}
	local names = {}
	if meta then for name in pairs(meta) do names[#names + 1] = name end end
	table.sort(names)
	u32(writer, #names)
	for index = 1, #names do
		local name = names[index]
		local entry = metaTable[name] --[[@as { visibility: string?, const: boolean?, deprecated: boolean?, optional: boolean? }]]
		text(writer, name)
		text(writer, entry.visibility or "")
		u32(writer, entry.const and 1 or 0)
		u32(writer, entry.deprecated and 1 or 0)
		u32(writer, entry.optional and 1 or 0)
	end
end

---@param ws lye.sig.Workspace
---@param file integer
---@return boolean
local entryCurrent

-- The write-side verdict for one entry, per run: workspace → entry path → content hash. A warm
-- run asks it for every owned file and again when a dependency is persisted; the header and its
-- dependency records answer it once. A write records the new entry as current.
---@type table<lye.sig.Workspace, table<string, table<number, boolean>>>
local entryVerdicts = setmetatable({}, { __mode = "k" })

---@param ws lye.sig.Workspace
---@param path string
---@param contentHash number
---@return nil
local function markCurrent(ws, path, contentHash)
	local perWs = entryVerdicts[ws]
	if perWs == nil then perWs = {}; entryVerdicts[ws] = perWs end
	local perPath = perWs[path]
	if perPath == nil then perPath = {}; perWs[path] = perPath end
	perPath[contentHash] = true
end

---@param ws lye.sig.Workspace
---@param file integer
---@return string?
local function encodeEntry(ws, file)
	local record = ws.files[file] --[[@as lye.sig.File]]
	if not record or record.removed or not record.skeleton then return nil end
	if record.path == "lye-defs" or record.path:match("^lye%-defs:") then return nil end
	-- A module the host's callback provides is never read back from this cache: its path is
	-- virtual and `ensureFile` answers it from the callback, so an entry for it would be dead.
	local modulePaths = ws.config.modulePaths
	if modulePaths ~= nil and modulePaths[record.path] ~= nil then return nil end
	local writer = newWriter()
	local roots, rootCount = {}, 0
	writeWs = ws
	writeRoots = roots
	writeRootCount = 0
	writeCapped = false

	local count = #record.skeleton.functions
	---@type integer[]
	local sigRoots = {}
	---@type integer[]
	local returnCounts = {}
	for fn = 1, count do
		sigRoots[fn] = answerRoot(ws, query.Q_SIG, file, fn)
		local returnsEntry = query.find(ws, query.Q_RETURNS, file, fn)
		if returnsEntry then
			query.get(ws, query.Q_RETURNS, file, fn)
			returnCounts[fn] = query.entryExtraTotal(ws, returnsEntry)
		else
			returnCounts[fn] = 0
		end
	end
	local exportRoot = answerRoot(ws, query.Q_EXPORT, file, 0)
	---@type integer[]
	local classRoots = {}
	---@type { name: string, root: integer }[][]
	local classFields = {}
	---@type lye.types.DeclDef[]
	local classDefs = {}
	for index = 1, #record.skeleton.classes do
		local fieldsApi = signatureState.get("fields")
		local binding = fieldsApi.classFieldsFor(ws, file, index)
		classRoots[index] = addRoot(binding)
		-- The definition a warm load installs must be the one a cold lookup computes for this
		-- class. A `---@class` declared in several files is answered by the set's primary, so the
		-- binding is that primary's row, not the declaring source's own partially built row.
		local classRow = record.classId and record.classId[index] or 0
		if binding ~= 0 and ws.store:kindOf(binding) == require("lye-types").KIND.class then
			classRow = binding
		end
		local class = record.skeleton.classes[index]
		local declaredClass = class.declaredBy == "annotation" or class.annotatedLocal ~= nil
		if classRow ~= 0 then
			local def = require("lye-types.store").declDefOf(ws.store, ws.store:declOf(classRow))
			if def ~= false then
				-- Merging a split declaration below appends to the definition; copy it first so
				-- persisting never mutates the live store's class row.
	---@param source lye.types.DeclDef
					---@param sourceRow integer
					local function copyDef(source, sourceRow)
					local namesCopy, typesCopy, parentsCopy = {}, {}, {}
					for nameIndex = 1, #source.names do
						namesCopy[nameIndex] = source.names[nameIndex]
						-- Resolve lazy slots through the live class row: a direct copy of `source.types`
						-- writes 0 for a field the workspace had not looked up yet.
						typesCopy[nameIndex] = ws.store:fieldTypeAt(sourceRow, nameIndex)
					end
					for parentIndex = 1, #source.parentIds do
						parentsCopy[parentIndex] = source.parentIds[parentIndex]
					end
						---@type table<string, lye.types.FieldMeta>?
						local metaCopy = nil
						if source.meta ~= nil then
						metaCopy = {}
						for fieldName, entry in pairs(source.meta) do
							metaCopy[fieldName] = {
								visibility = entry.visibility, deprecated = entry.deprecated,
								const = entry.const, optional = entry.optional,
							}
						end
					end
					classDefs[index] = {
						names = namesCopy, types = typesCopy, parentIds = parentsCopy,
						index = source.index and {
							key = source.index.key, keyType = source.index.keyType,
							type = source.index.type, total = source.index.total or nil,
						} or nil,
						meta = metaCopy,
					}
				end
				copyDef(def, classRow)
			end
		end
		-- A class declared across files has one definition row. Merge the field definitions of
		-- every declaration so a warm reader sees the same members a source run does.
		if declaredClass then
			local set = fieldsApi.classSet(ws, class.name)
			for setIndex = 1, #set do
				local source = set[setIndex]
				local sourceRecord = ws.files[source.file] --[[@as lye.sig.File]]
				local sourceClass = sourceRecord and sourceRecord.skeleton.classes[source.class]
				if sourceClass ~= nil and source.file ~= file then
					local sourceRow = sourceRecord.classId and sourceRecord.classId[source.class] or 0
					local other = sourceRow ~= 0 and require("lye-types.store").declDefOf(
						ws.store, ws.store:declOf(sourceRow)) or false
					if other then
						local def = classDefs[index]
						if def == nil then
							---@type lye.types.DeclDef
							local targetDef = {
									names = {}, nameIds = {}, types = {}, parentIds = {}, index = other.index and {
										key = other.index.key, keyType = other.index.keyType,
										type = other.index.type, total = other.index.total or nil,
									} or nil,
								meta = nil,
							}
							classDefs[index] = targetDef
							for nameIndex = 1, #other.names do
								targetDef.names[nameIndex] = other.names[nameIndex]
								targetDef.types[nameIndex] = ws.store:fieldTypeAt(sourceRow, nameIndex)
							end
							for parentIndex = 1, #other.parentIds do
								targetDef.parentIds[parentIndex] = other.parentIds[parentIndex]
							end
							local otherMeta = other.meta
							if otherMeta ~= nil then
								---@type table<string, lye.types.FieldMeta>
								local targetMeta = {}
								targetDef.meta = targetMeta
								for fieldName, entry in pairs(otherMeta) do
									targetMeta[fieldName] = {
										visibility = entry.visibility, deprecated = entry.deprecated,
										const = entry.const, optional = entry.optional,
									}
								end
							end
						else
							---@type table<string, integer>
							local byName = {}
							for nameIndex = 1, #def.names do byName[def.names[nameIndex]] = nameIndex end
							for nameIndex = 1, #other.names do
								local fieldName = other.names[nameIndex]
								if byName[fieldName] == nil then
									byName[fieldName] = #def.names + 1
									def.names[#def.names + 1] = fieldName
									def.types[#def.types + 1] = ws.store:fieldTypeAt(sourceRow, nameIndex)
									if other.meta ~= nil and other.meta[fieldName] ~= nil then
										def.meta = def.meta or {}
										def.meta[fieldName] = other.meta[fieldName]
									end
								end
							end
						end
					end
				end
			end
		end
		local names, seen = {}, {}
		for _, field in ipairs(class.fields) do
			if not seen[field.name] then seen[field.name] = true; names[#names + 1] = field.name end
		end
		for _, write in ipairs(class.selfWrites) do
			if not seen[write.field] then seen[write.field] = true; names[#names + 1] = write.field end
		end
		local providerNames = fieldsApi.classProviderFields(ws, class)
		if providerNames ~= nil then
			for _, fieldName in ipairs(providerNames) do
				if not seen[fieldName] then seen[fieldName] = true; names[#names + 1] = fieldName end
			end
		end
		-- A `---@class` may be declared in several files. The packed row must carry every
		-- declaration's fields, not only this file's share, or a warm reader sees a smaller class
		-- than a source run.
		if class.declaredBy == "annotation" or class.annotatedLocal ~= nil then
			local set = fieldsApi.classSet(ws, class.name)
			for setIndex = 1, #set do
				local source = set[setIndex]
				local sourceRecord = ws.files[source.file]
				local sourceClass = sourceRecord and sourceRecord.skeleton.classes[source.class]
				if sourceClass ~= nil and source.file ~= file then
					for _, field in ipairs(sourceClass.fields) do
						if not seen[field.name] then seen[field.name] = true; names[#names + 1] = field.name end
					end
					for _, write in ipairs(sourceClass.selfWrites) do
						if not seen[write.field] then seen[write.field] = true; names[#names + 1] = write.field end
					end
				end
			end
		end
		table.sort(names)
		local fields = {}
		for nameIndex = 1, #names do
			local name = names[nameIndex]
			fields[nameIndex] = { name = name, root = answerRoot(ws, query.Q_FIELD, file,
				index * 16777216 + ws.store:nameId(name)) }
		end
		classFields[index] = fields
	end
	---@type { name: string, root: integer }[][]
	local tableRoots = {}
	for index = 1, #record.skeleton.tables do
		local tableRecord = record.skeleton.tables[index]
		local names, seen = {}, {}
		for _, name in ipairs(tableRecord.fields) do
			if not seen[name] then seen[name] = true; names[#names + 1] = name end
		end
		for _, name in ipairs(tableRecord.writes) do
			if not seen[name] then seen[name] = true; names[#names + 1] = name end
		end
		local providerNames = signatureState.get("fields").tableProviderFields(ws, file, tableRecord)
		if providerNames ~= nil then
			for _, fieldName in ipairs(providerNames) do
				if not seen[fieldName] then seen[fieldName] = true; names[#names + 1] = fieldName end
			end
		end
		table.sort(names)
		local fields = {}
		for nameIndex = 1, #names do
			local name = names[nameIndex]
			fields[nameIndex] = { name = name, root = answerRoot(ws, query.Q_TFIELD, file,
				index * 16777216 + ws.store:nameId(name)) }
		end
		tableRoots[index] = fields
	end
	---@type integer[]
	local localRoots = {}
	for index = 1, columns.fileLocalCount(record.skeleton) do
		localRoots[index] = answerRoot(ws, query.Q_LOCAL, file, index)
	end
	---@type integer[]
	local aliasRoots = {}
	for index = 1, #record.skeleton.aliases do
		aliasRoots[index] = answerRoot(ws, query.Q_ALIAS, file, index)
	end

	local deps = {}
	for index = 1, #record.skeleton.requires do
		local dependency = record.skeleton.requires[index]
		local path = resolve.module(ws.config, dependency.name, record.path)
		local exportKey, contentHash = "", 0
		if path then
			local sig = signatureState.get("init")
			local target = persist.ensureFile(ws, path)
			if target then
				contentHash = target.contentHash or 0
				local exportId = sig.exportOf(ws, target.index)
				if exportId and exportId ~= 0 then exportKey = contentKey(ws, exportId) end
			end
		elseif ws.prelude.modules[dependency.name] ~= nil then
			-- A module the snapshot provides has no file; the snapshot's version is its identity.
			exportKey = preludeKey(ws)
		end
		deps[#deps + 1] = { name = dependency.name, path = path or "", contentHash = contentHash,
			exportKey = exportKey }
	end
	rootCount = writeRootCount
	local dependencyCount = #deps

	local indexWriter = newWriter()
	u32(indexWriter, count)
	for fn = 1, count do
		u32(indexWriter, sigRoots[fn] --[[@as integer]])
		i32(indexWriter, returnCounts[fn] --[[@as integer]])
	end
	u32(indexWriter, exportRoot)
	u32(indexWriter, #record.skeleton.classes)
	for index = 1, #record.skeleton.classes do
		u32(indexWriter, classRoots[index] --[[@as integer]])
		u32(indexWriter, #(classFields[index] --[[@as { name: string, root: integer }[] ]]))
		for fieldIndex = 1, #(classFields[index] --[[@as { name: string, root: integer }[] ]]) do
			local field = (classFields[index] --[[@as { name: string, root: integer }[] ]])[fieldIndex] --[[@as { name: string, root: integer }]]
			text(indexWriter, field.name)
			u32(indexWriter, field.root)
		end
		local classRow = record.classId and record.classId[index] or 0
		writeClassDef(indexWriter, classDefs[index], classRow ~= 0 and ws.store:declOf(classRow) or 0)
	end
	u32(indexWriter, #record.skeleton.tables)
	for index = 1, #record.skeleton.tables do
		u32(indexWriter, #(tableRoots[index] --[[@as { name: string, root: integer }[] ]]))
		for fieldIndex = 1, #(tableRoots[index] --[[@as { name: string, root: integer }[] ]]) do
			local field = (tableRoots[index] --[[@as { name: string, root: integer }[] ]])[fieldIndex] --[[@as { name: string, root: integer }]]
			text(indexWriter, field.name)
			u32(indexWriter, field.root)
		end
	end
	local localCount = columns.fileLocalCount(record.skeleton)
	u32(indexWriter, localCount)
	for index = 1, localCount do u32(indexWriter, localRoots[index] --[[@as integer]]) end
	u32(indexWriter, #record.skeleton.aliases)
	for index = 1, #record.skeleton.aliases do u32(indexWriter, aliasRoots[index] --[[@as integer]]) end
	writeRoots = nil
	writeWs = nil
	local indexBytes = indexWriter.buf:tostring()
	-- Definitions added while the index was written are roots too; capture the count after them.
	rootCount = writeRootCount

	local typeBuffer = buffer.new()
	ws.store:encodeRoots(typeBuffer, roots, rootCount)
	local typeBytes = typeBuffer:tostring()

	local skeletonBytes = skeleton.encode(record.skeleton)
	local header = newWriter()
	u32(header, MAGIC)
	u32(header, VERSION)
	u32(header, KERNEL)
	u32(header, writeCapped and 1 or 0)
	f64(header, record.contentHash)
	u32(header, #skeletonBytes)
	u32(header, dependencyCount)
	u32(header, #typeBytes)
	u32(header, #indexBytes)
	writer.buf:put(header.buf:tostring())
	writer.buf:put(skeletonBytes)
	for _, dependency in ipairs(deps) do
		text(writer, dependency.name)
		text(writer, dependency.path)
		f64(writer, dependency.contentHash)
		text(writer, dependency.exportKey)
	end
	writer.buf:put(typeBytes)
	writer.buf:put(indexBytes)
	return writer.buf:tostring()
end

---@param ws lye.sig.Workspace
---@param file integer
---@return boolean
function persist.persist(ws, file)
	local record = ws.files[file]
	if not record or record.removed or not ws.cacheDir or not record.skeleton then return false end
	if record.path == "lye-defs" or record.path:match("^lye%-defs:") then return false end
	local modulePaths = ws.config.modulePaths
	if modulePaths ~= nil and modulePaths[record.path] ~= nil then return false end
	-- An unchanged file already has the answer a previous run wrote.
	if entryCurrent(ws, record) then return true end
	local bytes = encodeEntry(ws, file)
	if bytes == nil then return false end
	local path = cachePath(ws, record)
	ensureDirectory(path)
	local temporary = path .. ".tmp"
	local handle = io.open(temporary, "wb")
	if not handle then return false end
	if bytes == nil then return false end
	handle:write(bytes)
	handle:close()
	os.remove(path)
	local renamed = os.rename(temporary, path)
	if not renamed then os.remove(temporary); return false end
	markCurrent(ws, path, record.contentHash)
	return true
end

--- A cache entry's header and its dependency records, read without decoding the skeleton or the
--- type section. Validation only needs to know which answers the entry was written against.
---@class lye.sig.CacheEntry
---@field contentHash number
---@field skeletonOffset integer
---@field skeletonLength integer
---@field deps { name: string, path: string, contentHash: number, exportKey: string }[]
---@field typeOffset integer
---@field typeLength integer
---@field indexOffset integer
---@field indexLength integer
---@field capped integer

---@param bytes string
---@param expectedHash number
---@return lye.sig.CacheEntry?
local function readEntry(bytes, expectedHash)
	if #bytes < 40 then return nil end
	local pointer = ffi.cast("const uint8_t*", bytes)
	local reader = { ptr = pointer, len = #bytes, at = 0 }
	local magic = readU32(reader)
	local version = readU32(reader)
	local kernel = readU32(reader)
	local capped = readU32(reader)
	local contentHash = readF64(reader)
	local skeletonLength = readU32(reader)
	local depCount = readU32(reader)
	local typeLength = readU32(reader)
	local indexLength = readU32(reader)
	if magic ~= MAGIC or version ~= VERSION or kernel ~= KERNEL or contentHash ~= expectedHash then return nil end
	if reader.at + skeletonLength + typeLength + indexLength > #bytes then return nil end
	local skeletonOffset = reader.at
	reader.at = reader.at + skeletonLength
	local deps = {}
	for index = 1, depCount do
		local name = readText(reader)
		local depPath = readText(reader)
		local depHash = readF64(reader)
		local exportKey = readText(reader)
		deps[index] = { name = name, path = depPath, contentHash = depHash, exportKey = exportKey }
	end
	local typeOffset = reader.at
	return {
		contentHash = contentHash, skeletonOffset = skeletonOffset, skeletonLength = skeletonLength,
		deps = deps, typeOffset = typeOffset, typeLength = typeLength,
		indexOffset = typeOffset + typeLength, indexLength = indexLength, capped = capped,
	}
end

---@param ws lye.sig.Workspace
---@param path string
---@param bytes string
---@param tier lye.resolve.Tier
---@param expectedHash number
---@param types boolean? install the entry's type answers; false reads only the skeleton
---@return lye.sig.File?
local function loadCache(ws, path, bytes, tier, expectedHash, types)
	local entry = readEntry(bytes, expectedHash)
	if entry == nil then return nil end
	-- An entry holding an answer the work or nesting cap produced is not a settled answer: the
	-- same query in a fresh workspace can answer differently. Read it as a miss and recompute.
	if entry.capped ~= 0 then return nil end
	local pointer = ffi.cast("const uint8_t*", bytes)
	local skeletonBytes = ffi.string(pointer + entry.skeletonOffset, entry.skeletonLength)
	local deps = entry.deps
	local typeOffset = entry.typeOffset
	local ok, decoded = pcall(skeleton.decode, skeletonBytes)
	if not ok then return nil end
	-- `decode` is lazy: a truncated or format-mismatched payload raises when the first field is
	-- materialized, not when the proxy is made. Force one read here so a stale cache is a miss.
	local materialized, _ = pcall(function() return decoded.functions end)
	if not materialized then return nil end
	-- A cache-loaded skeleton has no text for the type-name scan, but its declared classes and
	-- aliases are still the names this path contributes to the workspace type index.
	local typeNames = skeletonTypeNames(decoded)
	local file = workspace.setFile(ws, path, nil, decoded, tier, entry.contentHash, nil, typeNames)
	-- A packed workspace is written by a check's own consolidation pass and read by a worker
	-- that computes its own type answers; only its skeleton is reused here.
	if types == false then return file end
	-- Validation and the type-section decode wait until an answer for this file is first read:
	-- a file registered here may never be asked anything.
	file.cachePayload = {
		bytes = bytes, deps = deps,
		typeOffset = typeOffset, typeLength = entry.typeLength,
		indexOffset = entry.indexOffset, indexLength = entry.indexLength,
	}
	return file
end

--- The content hash a path has now, without materializing its skeleton or its answers: a live
--- record answers with the hash it was set with, a packed entry with the hash of the stat it was
--- packed under, and any other file is read and hashed. Nil means the file is gone.
---@param ws lye.sig.Workspace
---@param path string
---@return number?
local function currentContentHash(ws, path)
	local index = ws.fileByPath[path]
	if index ~= nil then
		local record = ws.files[index]
		if record == nil or record.removed then return nil end
		if record.contentHash ~= nil and record.contentHash ~= 0 then return record.contentHash end
		if record.text ~= nil then return hash.hash52(record.text) end
		return nil
	end
	if ws.removedPaths[path] then return nil end
	local moduleName = ws.config.modulePaths and ws.config.modulePaths[path]
	if moduleName ~= nil then
		local text = ws.config.modules and ws.config.modules(moduleName)
		if text == nil then return nil end
		return hash.hash52(text)
	end
	local packed = ws.packed and ws.packed.entries[path]
	if packed ~= nil then
		local stat = ws.statOf and ws.statOf[path] or fs.stat(path)
		if stat ~= nil and stat.size == packed.size and stat.modifyTime == packed.mtime then
			return packed.contentHash
		end
	end
	local handle = io.open(path, "rb")
	if handle == nil then return nil end
	local bytes = handle:read("*a")
	handle:close()
	return hash.hash52(bytes)
end

--- The dependency records of a path's entry for this content hash, read from the pack or from the
--- entry file. Nil when the entry is not on disk: an in-tree file that never reached the cache
--- has no written answer to check, so its dependents are a miss rather than a guess.
---@param ws lye.sig.Workspace
---@param path string
---@param contentHash number
---@return lye.sig.CacheDep[]?
local function entryDependencies(ws, path, contentHash)
	local packedWs = ws.packed
	local packed = packedWs and packedWs.entries[path]
	if packed ~= nil and packedWs ~= nil and packed.contentHash == contentHash then
		local entry = readEntry(ffi.string(packedWs.pointer + packed.at, packed.len), contentHash)
		return entry and entry.deps or nil
	end
	if not ws.cacheDir then return nil end
	local handle = io.open(persist.entryPath(ws, contentHash), "rb")
	if handle == nil then return nil end
	local bytes = handle:read("*a")
	handle:close()
	local entry = readEntry(bytes, contentHash)
	return entry and entry.deps or nil
end

--- Whether a path is one of the generated definition files (`<cache>/defs/<module>.lua`), which
--- are written from the prelude and never get signature entries of their own.
---@param ws lye.sig.Workspace
---@param path string
---@return boolean
local function isDefinitionPath(ws, path)
	local cacheDir = ws.cacheDir
	if cacheDir == nil then return false end
	local root = cacheDir:match("^(.*)/signatures$")
	if root == nil then return false end
	local defs = root .. "/defs/"
	return path:sub(1, #defs) == defs
end

--- Whether an entry is still the answer its dependencies had when it was written: every recorded
--- dependency still resolves to the recorded path and its content hash still matches, and the
--- same holds for its own entry, recursively. The walk reads entry headers only; it never
--- materializes a dependency's skeleton or its export, so checking one file does not sign its
--- closure. `visiting` cuts a cycle: an SCC's entries were written against each other, so their
--- recorded hashes are what tie them together. The answer is memoized per (path, contentHash);
--- a hash key makes an edit's new content a different question.
---@param ws lye.sig.Workspace
---@param path string
---@param contentHash number
---@param visiting table<string, number>
---@return boolean
local function entryValidAt(ws, path, contentHash, visiting)
	local memo = ws.validatedEntries
	if memo == nil then memo = {}; ws.validatedEntries = memo end
	local held = memo[path]
	if held ~= nil then
		if held.hash == contentHash then return held.valid end
		memo[path] = nil
	end
	local active = visiting[path]
	if active ~= nil then return active == contentHash end
	visiting[path] = contentHash
	local deps = entryDependencies(ws, path, contentHash)
	local valid = deps ~= nil
	if valid then
		for index = 1, #deps do
			local dependency = deps[index]
			local resolved = resolve.module(ws.config, dependency.name, path)
			if resolved == nil then
				if dependency.path ~= "" then valid = false; break end
				if ws.prelude.modules[dependency.name] ~= nil then
					if dependency.exportKey ~= preludeKey(ws) then valid = false; break end
				elseif dependency.exportKey ~= "" then
					valid = false; break
				end
			elseif resolved ~= dependency.path or dependency.contentHash == 0 then
				valid = false; break
			else
				local current = currentContentHash(ws, resolved)
				if current == nil or current ~= dependency.contentHash then valid = false; break end
				if entryDependencies(ws, resolved, dependency.contentHash) ~= nil then
					if not entryValidAt(ws, resolved, dependency.contentHash, visiting) then
						valid = false; break
					end
				elseif isDefinitionPath(ws, resolved) then
					-- A definition file's answer is a function of its text (the content hash just
					-- matched) and the prelude, which is part of the cache version. It has no entry
					-- of its own; requiring one rejected every file that reaches `ffi` or `bit`.
				else
					-- A source dependency with no entry: compare the answer it gives now, exactly as
					-- the direct-dependency rule does, instead of treating the missing entry as a
					-- miss.
					local sig = signatureState.get("init")
					local target = persist.ensureFile(ws, resolved)
					if target == nil or target.removed then valid = false; break end
					if contentKey(ws, sig.exportOf(ws, target.index)) ~= dependency.exportKey then
						valid = false; break
					end
				end
			end
		end
	end
	visiting[path] = nil
	memo[path] = { hash = contentHash, valid = valid }
	return valid
end

--- Check a cache entry against the content its dependency graph has now. A direct dependency is
--- registered (so this entry's rows can depend on its export and invalidate when a later edit
--- changes it) but its entry is validated from the written header records, never by reading its
--- export: an answer this file does not read cannot be stale for it. Comparison is by content
--- digest, the invalidation source, so a dependency whose text and dependency graph are unchanged
--- keeps every dependents' entry valid.
---@param ws lye.sig.Workspace
---@param record lye.sig.File
---@param deps lye.sig.CacheDep[]
---@return boolean
local function validateCache(ws, record, deps)
	local sig = signatureState.get("init")
	for index = 1, #deps do
		local dependency = deps[index]
		local resolved = resolve.module(ws.config, dependency.name, record.path)
		if resolved == nil then
			if dependency.path ~= "" then return false end
			if ws.prelude.modules[dependency.name] ~= nil then
				if dependency.exportKey ~= preludeKey(ws) then return false end
			elseif dependency.exportKey ~= "" then
				return false
			end
		else
			if resolved ~= dependency.path then return false end
			local target = persist.ensureFile(ws, resolved)
			if target == nil or target.removed then return false end
			if target.contentHash ~= dependency.contentHash then return false end
			if target.cachePayload ~= nil or target.cacheValidated then
				-- A written entry, still pending or already installed: its own header records say
				-- whether it still answers. `cachePayload` is cleared once the entry is installed,
				-- so testing it alone treated a validated dependency as a source read and
				-- recomputed its whole export for every later dependent.
				if not entryValidAt(ws, resolved, dependency.contentHash, {}) then return false end
			else
				-- A dependency read from source has no written records; compare the answer it
				-- gives now, exactly as the previous validation did for every dependency.
				if contentKey(ws, sig.exportOf(ws, target.index)) ~= dependency.exportKey then
					return false
				end
			end
		end
	end
	return true
end

---@param handle file*
---@return string?
local function readTextFrom(handle)
	local lengthBytes = handle:read(4)
	if not lengthBytes or #lengthBytes < 4 then return nil end
	local reader = { ptr = ffi.cast("const uint8_t*", lengthBytes), len = 4, at = 0 }
	local length = readU32(reader)
	if length > 1048576 then return nil end
	if length == 0 then return "" end
	local value = handle:read(length)
	if not value or #value < length then return nil end
	return value
end

--- An entry's fixed header and dependency records, without its skeleton or type section. The
--- dependency records sit after the skeleton bytes, so the file is seeked past them.
---@class lye.sig.CurrentEntry
---@field capped integer
---@field deps { name: string, path: string, contentHash: number, exportKey: string }[]

---@param handle file*
---@param expectedHash number
---@return lye.sig.CurrentEntry?
local function readEntryHeader(handle, expectedHash)
	local header = handle:read(40)
	if not header or #header < 40 then return nil end
	local reader = { ptr = ffi.cast("const uint8_t*", header), len = 40, at = 0 }
	local magic = readU32(reader)
	local version = readU32(reader)
	local kernel = readU32(reader)
	local capped = readU32(reader)
	local contentHash = readF64(reader)
	local skeletonLength = readU32(reader)
	local depCount = readU32(reader)
	local typeLength = readU32(reader)
	local indexLength = readU32(reader)
	if magic ~= MAGIC or version ~= VERSION or kernel ~= KERNEL
		or contentHash ~= expectedHash or depCount > 1048576 then
		return nil
	end
	local size = handle:seek("end")
	local depsAt = 40 + skeletonLength
	if size == nil or depsAt > size then return nil end
	handle:seek("set", depsAt)
	local deps = {}
	for index = 1, depCount do
		local name = readTextFrom(handle)
		local path = name and readTextFrom(handle) or nil
		local hashBytes = path and handle:read(8) or nil
		if not name or not path or not hashBytes or #hashBytes < 8 then return nil end
		local hashReader = { ptr = ffi.cast("const uint8_t*", hashBytes), len = 8, at = 0 }
		local depHash = readF64(hashReader)
		local exportKey = readTextFrom(handle)
		if not exportKey then return nil end
		deps[index] = { name = name, path = path, contentHash = depHash, exportKey = exportKey }
	end
	local depsEnd = handle:seek("cur")
	if depsEnd == nil or depsEnd + typeLength + indexLength > size then return nil end
	return { capped = capped, deps = deps }
end

--- Whether a previous run's entry for this text still answers it: header, content hash and
--- every dependency record match, and the type section was not capped. Only the header and the
--- dependency records are read, and per-run verdicts are remembered per entry path and content
--- hash: a warm run asks the same question for owned files and dependencies again.
---@param ws lye.sig.Workspace
---@param record lye.sig.File
---@return boolean
function entryCurrent(ws, record)
	local path = cachePath(ws, record)
	local perWs = entryVerdicts[ws]
	if perWs == nil then perWs = {}; entryVerdicts[ws] = perWs end
	local perPath = perWs[path]
	if perPath == nil then perPath = {}; perWs[path] = perPath end
	local held = perPath[record.contentHash]
	if held ~= nil then return held end
	local verdict = false
	local handle = io.open(path, "rb")
	if handle then
		local entry = readEntryHeader(handle, record.contentHash)
		handle:close()
		if entry ~= nil and entry.capped == 0 then
			verdict = validateCache(ws, record, entry.deps)
		end
	end
	perPath[record.contentHash] = verdict
	return verdict
end

---@param ws lye.sig.Workspace
---@param record lye.sig.File
---@param payload lye.sig.CachePayload
local function installPayload(ws, record, payload)
	if not validateCache(ws, record, payload.deps) then return false end
	local pointer = ffi.cast("const uint8_t*", payload.bytes)
	local roots, rootCount = ws.store:decodeRoots(
		ffi.cast("const uint8_t*", pointer + payload.typeOffset), payload.typeLength,
		ws.persistedNamespace, ws.instanceSuffix)
	-- `addRoot` writes `MISSING` for an id no section carries; the reader's signed bit ops see
	-- that as -1, so both spellings and an out-of-range index mean "no type" here.
	---@param index integer
	---@return integer
	local function rootValue(index)
		if index == MISSING or index < 0 or index >= rootCount then return 0 end
		return roots[index + 1] or 0
	end
	local indexPointer = pointer + payload.indexOffset
	local indexReader = { ptr = indexPointer, len = payload.indexLength, at = 0 }
	local fnCount = readU32(indexReader)
	local depTriples = {}
	for index = 1, #payload.deps do
		local targetIndex = ws.fileByPath[resolve.canonical(payload.deps[index].path, ws.config)]
		if targetIndex then
			depTriples[#depTriples + 1] = query.Q_EXPORT
			depTriples[#depTriples + 1] = targetIndex
			depTriples[#depTriples + 1] = 0
		end
	end
	installWs = ws
	installFile = record
	installRoots = roots
	installRootCount = rootCount
	installDeps = depTriples
		for fn = 1, fnCount do
			local sigRoot = readU32(indexReader)
			local returnCount = readI32(indexReader)
			local signature = rootValue(sigRoot)
			installEntry(query.Q_SIG, fn, sigRoot)
			if signature ~= 0 then
				local values = ws.store:vecCount(2, signature)
				local returnEntry = query.entry(ws, query.Q_RETURNS, record.index, fn)
				query.setEntryState(ws, returnEntry, 2)
				query.setEntryVerifiedAt(ws, returnEntry, ws.revision)
				query.setEntryChangedAt(ws, returnEntry, ws.revision)
				query.setEntryFixedCount(ws, returnEntry, values)
				query.setEntryTail(ws, returnEntry, 0, 0)
				local first = values > 0 and ws.store:vecAt(2, signature, 1) or 0
				local held = first ~= 0 and query.hold(ws, first) or 0
				query.setEntryValue(ws, returnEntry, held)
				local returnKey = first ~= 0 and ws.store:canonicalKey(first) or 0
					query.setEntryKey(ws, returnEntry, returnKey --[[@as number]])
				local extra = {}
				for position = 2, values do
					extra[position - 1] = query.hold(ws, ws.store:vecAt(2, signature, position))
				end
				query.setEntryExtra(ws, returnEntry, returnCount, extra)
				query.setEntryDepCount(ws, returnEntry, 0)
				query.addDependency(ws, returnEntry, query.I_FN, record.index, fn)
				query.addDependency(ws, returnEntry, query.I_DECLS, record.index, 0)
				query.addDependency(ws, returnEntry, query.I_MODULE, record.index, 0)
			end
		end
		local exportRoot = readU32(indexReader)
		if not ws.recomputePackedExports then installEntry(query.Q_EXPORT, 0, exportRoot) end
		local classCount = readU32(indexReader)
		for classIndex = 1, classCount do
			local bindRoot = readU32(indexReader)
			local fieldCount = readU32(indexReader)
			for _ = 1, fieldCount do
				local name = readText(indexReader)
				local fieldRoot = readU32(indexReader)
				installEntry(query.Q_FIELD, classIndex * 16777216 + ws.store:nameId(name), fieldRoot)
			end
			-- An owned class's definition is what its query computes, so the entry carries that
			-- definition: installing the answer defines the declaration before it is readable.
			local hasDef = readU32(indexReader)
			local fields, parents, indexSignature, params, meta
			if hasDef ~= 0 then
				local defFieldCount = readU32(indexReader)
				fields = {}
				for _ = 1, defFieldCount do
					local name = readText(indexReader)
					local root = readU32(indexReader)
					fields[name] = rootValue(root)
				end
				local parentCount = readU32(indexReader)
				parents = {}
				for position = 1, parentCount do
					local root = readU32(indexReader)
					parents[position] = rootValue(root)
				end
				local key = readText(indexReader)
				local keyRoot = readU32(indexReader)
				local valueRoot = readU32(indexReader)
				local total = readU32(indexReader) ~= 0
				if key ~= "" or valueRoot ~= 0 then
					indexSignature = {
						key = key,
						keyType = rootValue(keyRoot) ~= 0 and rootValue(keyRoot) or nil,
						type = rootValue(valueRoot),
						total = total or nil,
					}
				end
				local paramCount = readU32(indexReader)
				if paramCount > 0 then
					params = {}
					for position = 1, paramCount do params[position] = readText(indexReader) end
				end
				local metaCount = readU32(indexReader)
				if metaCount > 0 then
					meta = {}
					for _ = 1, metaCount do
						local name = readText(indexReader)
						local visibility = readText(indexReader)
						local const = readU32(indexReader) ~= 0
						local deprecated = readU32(indexReader) ~= 0
						local optional = readU32(indexReader) ~= 0
						meta[name] = { visibility = visibility ~= "" and visibility or nil,
							const = const or nil, deprecated = deprecated or nil,
							optional = optional or nil }
					end
				end
				if bindRoot ~= MISSING and bindRoot < rootCount then
					local classId = rootValue(bindRoot)
					if classId ~= 0 then
						ws.store:defineClass(classId, fields, parents, indexSignature, params, meta,
							ws.instance)
						ws.store:markLazyFields(classId, ws, record.index, classIndex)
					end
				end
			end
			installEntry(query.Q_CLASSFIELDS, classIndex, bindRoot)
		end
		local tableCount = readU32(indexReader)
		for tableIndex = 1, tableCount do
			local fieldCount = readU32(indexReader)
			for _ = 1, fieldCount do
				local name = readText(indexReader)
				local fieldRoot = readU32(indexReader)
				installEntry(query.Q_TFIELD, tableIndex * 16777216 + ws.store:nameId(name), fieldRoot)
			end
		end
		local localCount = readU32(indexReader)
		for localIndex = 1, localCount do
			local localRoot = readU32(indexReader)
			installEntry(query.Q_LOCAL, localIndex, localRoot)
		end
		local aliasCount = readU32(indexReader)
		for aliasIndex = 1, aliasCount do
			local aliasRoot = readU32(indexReader)
			installEntry(query.Q_ALIAS, aliasIndex, aliasRoot)
		end
	installWs = nil
	installFile = nil
	installRoots = nil
	installRootCount = nil
	installDeps = nil
	return true
end

--- Install one file's cached answers on first use. The caller is a query read, so a rejected
--- entry is a miss that computes from the decoded skeleton, never a stale answer.
---@param ws lye.sig.Workspace
---@param record lye.sig.File
local function installCache(ws, record)
	local payload = record.cachePayload
	if payload == nil or payload.installing then return end
	payload.installing = true
	local ok, valid = query.protect(installPayload, ws, record, payload)
	record.cachePayload = nil
	record.cacheValidated = ok and valid == true or false
	if not ok then
		-- A truncated type or index section: forget whatever the partial walk installed and let
		-- the queries compute from the skeleton, as a cache miss does.
		installWs = nil
		installFile = nil
		installRoots = nil
		installRootCount = nil
		installDeps = nil
		query.dropFile(ws, record.index)
	end
end

--- Read the one packed workspace cache, if present, and index its entries. A caller that already
--- holds the pack in memory — a shared block a check worker reads — passes its pointer and length;
--- the bytes are not copied and `keep` holds the memory alive for the workspace.
---@param ws lye.sig.Workspace
---@param stats table<string, fs.Stat>?
---@param pointer ffi.ptr<ffi.uint8_t>? the pack's first byte
---@param length integer? pack length in bytes
---@param keep unknown? a reference the workspace holds while it reads the pointer
---@return boolean
function persist.loadPacked(ws, stats, pointer, length, keep)
	local bytes
	local total
	if pointer ~= nil then
		pointer = ffi.cast("const uint8_t*", pointer)
		total = length or 0
		if total < 20 or ffi.string(pointer, 4) ~= PACK_MAGIC then return false end
	else
		if not ws.cacheDir then return false end
		local handle = io.open(ws.cacheDir .. "/workspace.pack", "rb")
		if not handle then return false end
		bytes = handle:read("*a")
		handle:close()
		total = #bytes
		if total < 20 or bytes:sub(1, 4) ~= PACK_MAGIC then return false end
		pointer = ffi.cast("const uint8_t*", bytes)
	end
	local reader = { ptr = pointer, len = total, at = 4 }
	local count = readU32(reader)
	---@type table<string, lye.sig.PackedEntry>
	local entries = {}
	for _ = 1, count do
		local path = readText(reader)
		local mtime = readF64(reader)
		local size = readF64(reader)
		local contentHash = readF64(reader)
		local at = readU32(reader)
		local len = readU32(reader)
		local exportAt = readU32(reader)
		local exportLen = readU32(reader)
		local exportEmpty = readU32(reader)
		local classCount = readU32(reader)
		---@type string[]
		local classes = {}
		for index = 1, classCount do classes[index] = readText(reader):gsub("%*+$", "") end
		local aliasCount = readU32(reader)
		---@type string[]
		local aliases = {}
		for index = 1, aliasCount do aliases[index] = readText(reader):gsub("%*+$", "") end
		entries[path] = { mtime = mtime, size = size, contentHash = contentHash,
			at = at, len = len, exportAt = exportAt, exportLen = exportLen, exportEmpty = exportEmpty,
			classes = classes, aliases = aliases }
	end
	---@type table<string, string[]>
	local typeNames = {}
	for path, entry in pairs(entries) do
		for _, name in ipairs(entry.classes) do
			local list = typeNames[name]
			if not list then list = {}; typeNames[name] = list end
			list[#list + 1] = path
		end
		for _, name in ipairs(entry.aliases) do
			local list = typeNames[name]
			if not list then list = {}; typeNames[name] = list end
			list[#list + 1] = path
		end
	end
	for _, list in pairs(typeNames) do table.sort(list) end
	ws.packed = { bytes = bytes, pointer = pointer, length = total, keep = keep,
		entries = entries, typeNames = typeNames }
	signatureState.get("workspace").seedTypeNames(ws, typeNames)
	if stats then ws.statOf = stats end
	return true
end

--- Register a packed entry as a lazy file: startup builds only the index; the first query
--- decodes the skeleton and type sections.
---@param ws lye.sig.Workspace
---@param path string
---@param packed lye.sig.PackedEntry
---@param contentHash number
---@return lye.sig.File
local function registerPacked(ws, path, packed, contentHash)
	local skeleton = require("lye-skeleton")
	local expr = require("lye-skeleton.expr")
	local empty = {
		functions = {}, columns = { fileLocalTotal = 0 }, tables = {}, classes = {}, aliases = {},
		casts = {}, inlineCasts = {},
		requires = {}, globals = {}, cdefs = {}, captures = {}, exports = {}, strings = {},
		stringHashes = {}, pool = expr.newPool(), textLength = 0,
		hash = 0, declHash = 0, moduleHash = 0,
	} --[[@as lye.skeleton.Skeleton]]
	-- The tier decides what a finding may say about a write (`classDataWrite` trusts an owned
	-- class's data writes), so an entry must load at the tier its source has, not as a dependency.
	local file = signatureState.get("workspace").setFile(ws, path, nil, empty,
		persist.loadedTier(ws, path), contentHash)
	-- The placeholder skeleton declares nothing; the entry's own names are what the type index
	-- answers with until the real skeleton is materialized.
	local names = {}
	for _, name in ipairs(packed.classes or {}) do names[#names + 1] = name end
	for _, name in ipairs(packed.aliases or {}) do names[#names + 1] = name end
	file.typeNames = names
	file.pendingPacked = packed
	file.packedPlaceholder = true
	return file
end

--- Decode only the cached module export for a lazy packed file.
---@param ws lye.sig.Workspace
---@param file integer
---@return nil
function persist.materializeExport(ws, file)
	if ws.recomputePackedExports then return end
	local record = ws.files[file]
	local packed = record and record.pendingPacked
	if not packed then return end
	local exportId
	if packed.exportEmpty == 1 then
		exportId = ws.store:object({})
	elseif packed.exportLen ~= 0 then
		local packedWs = assert(ws.packed)
		local bytes = ffi.string(packedWs.pointer + packed.exportAt, packed.exportLen)
		local roots, rootCount = ws.store:decodeRoots(ffi.cast("const uint8_t*", bytes), #bytes,
			ws.persistedNamespace, ws.instanceSuffix)
		if rootCount > 0 then exportId = roots[1] end
	end
	if exportId and exportId ~= 0 then
		local entry = query.entry(ws, query.Q_EXPORT, file, 0)
		query.setEntryValue(ws, entry, query.hold(ws, exportId))
		query.setEntryKey(ws, entry, ws.store:canonicalKey(exportId) --[[@as number]])
		query.setEntryState(ws, entry, 2)
		query.setEntryVerifiedAt(ws, entry, ws.revision)
		query.setEntryChangedAt(ws, entry, ws.revision)
		query.setEntryDepCount(ws, entry, 0)
	end
end

---@param ws lye.sig.Workspace
---@param file integer
---@return lye.sig.File?
function persist.materialize(ws, file)
	local record = ws.files[file] --[[@as lye.sig.File]]
	local packed = record and record.pendingPacked
	if not packed or record.loadingPacked then return end
	record.loadingPacked = true
	local clearable = record --[[@as { pendingPacked: lye.sig.PackedEntry | nil }]]
	clearable.pendingPacked = nil
	local path, tier = record.path, record.tier
	local packedWs = assert(ws.packed)
	local bytes = ffi.string(packedWs.pointer + packed.at, packed.len)
	local loaded = loadCache(ws, path, bytes, tier, packed.contentHash, ws.packedSkeletonOnly ~= true)
	if loaded ~= nil then
		query.get(ws, query.Q_DECLS, loaded.index, 0)
		if ws.deferPackedAliases then
			ws.deferredAliasFiles = ws.deferredAliasFiles or {}
			ws.deferredAliasFiles[#ws.deferredAliasFiles + 1] = loaded.index
			return loaded
		end
		require("lye-types.store")
		for aliasIndex = 1, #loaded.skeleton.aliases do
			local aliasId = loaded.aliasId and loaded.aliasId[aliasIndex]
			if aliasId and aliasId ~= 0 then
				local body = query.get(ws, query.Q_ALIAS, loaded.index, aliasIndex)
				local decl = ws.store:declOf(aliasId)
				if body and body ~= 0 and decl ~= 0 then
					require("lye-types.store").bindBody(ws.store, decl, body, nil)
				end
			end
		end
		return loaded
	end
	-- A rejected entry is a cache miss, not an empty file. Rebuild the source before any query
	-- can read a signature from the placeholder skeleton.
	local handle = io.open(path, "rb")
	if handle == nil then return ws.files[file] end
	local text = handle:read("*a")
	handle:close()
	local tree = parser.new(text):parse()
	local built = skeleton.build(text, tree)
	return workspace.setFile(ws, path, text, built, tier, hash.hash52(text), true)
end

--- Pack every file's cache bytes into one workspace cache file. The entries are read from the
--- workspace's cache directory; the pack goes to `packDir` when one is named, so a run can keep
--- its entries in a shared cache and its pack in a directory of its own.
---@param ws lye.sig.Workspace
---@param entryFor fun(record: lye.sig.File): string?
---@return string?
local function packBytesWith(ws, entryFor)
	-- Encode or read every entry before any export answer is taken: encoding an entry can load
	-- its required modules, and the packed exports must be the answers after that whole layer exists.
	---@type { record: lye.sig.File, bytes: string }[]
	local encoded = {}
	for index = 1, ws.fileCount do
		local record = ws.files[index]
		if record and not record.removed and record.path and record.path ~= "lye-defs"
			and not record.path:match("^lye%-defs:") then
			local bytes = entryFor(record)
			if bytes then encoded[#encoded + 1] = { record = record, bytes = bytes } end
		end
	end
	local exports = buffer.new()
	---@type { path: string, bytes: string, mtime: number, size: integer, contentHash: number, at: integer, len: integer, exportAt: integer, exportLen: integer, exportEmpty: integer, classes: string[], aliases: string[] }[]
	local paths = {}
	local count, exportOffset = 0, 0
	for _, held in ipairs(encoded) do
		local record, bytes = held.record, held.bytes
		local stat = fs.stat(record.path)
		if stat then
			local exportBytes = ""
			local exportEmpty = 0
			local exportId = signatureState.get("query").get(ws, signatureState.get("query").Q_EXPORT,
				record.index, 0)
			if exportId and exportId ~= 0 then
				if ws.store:fieldCount(exportId) == 0 then
					exportEmpty = 1
				else
					local out = buffer.new()
					ws.store:encodeRoots(out, { exportId }, 1)
					exportBytes = out:tostring()
				end
			end
			local classNames = record.typeNames or {}
			paths[#paths + 1] = { path = record.path, bytes = bytes,
				mtime = stat.modifyTime, size = stat.size, contentHash = record.contentHash,
				exportAt = exportOffset, exportLen = #exportBytes, exportEmpty = exportEmpty,
				classes = classNames, aliases = {} }
			exports:put(exportBytes)
			exportOffset = exportOffset + #exportBytes
			count = count + 1
		end
	end
	local body = buffer.new()
	local bodyOffset = 0
	for _, entry in ipairs(paths) do
		entry.at = bodyOffset
		entry.len = #entry.bytes
		body:put(entry.bytes)
		bodyOffset = bodyOffset + #entry.bytes
	end
	---@return string
	local function headerBytes()
		local header = newWriter()
		u32(header, count)
		for _, entry in ipairs(paths) do
			text(header, entry.path)
			f64(header, entry.mtime)
			f64(header, entry.size)
			f64(header, entry.contentHash)
			u32(header, entry.at)
			u32(header, entry.len)
			u32(header, entry.exportAt)
			u32(header, entry.exportLen)
			u32(header, entry.exportEmpty)
			u32(header, #entry.classes)
			for _, name in ipairs(entry.classes) do text(header, name) end
			u32(header, #entry.aliases)
			for _, name in ipairs(entry.aliases) do text(header, name) end
		end
		return header.buf:tostring()
	end
	local probe = headerBytes()
	local bodyBase = 4 + #probe
	local prefix = bodyBase + #body
	for _, entry in ipairs(paths) do
		entry.at = bodyBase + entry.at
		entry.exportAt = prefix + entry.exportAt
	end
	local header = { buf = buffer.new() }
	header.buf:put(headerBytes())
	local output = buffer.new()
	output:put(PACK_MAGIC)
	output:put(header.buf:tostring())
	output:put(body:tostring())
	output:put(exports:tostring())
	return output:tostring()
end

--- Bind the aliases whose packed files were materialized while the workspace still expected
--- more files. A worker preloads the whole slice and dependency closure before running any alias
--- answer, so an alias body that names a declaration in another file resolves cleanly.
---@param ws lye.sig.Workspace
---@return nil
function persist.bindDeferredAliases(ws)
	ws.deferPackedAliases = nil
	local files = ws.deferredAliasFiles
	ws.deferredAliasFiles = nil
	if files == nil then return end
	require("lye-types.store")
	for index = 1, #files do
		local fileIndex = files[index]
		local record = ws.files[fileIndex]
		if record ~= nil and record.skeleton ~= nil then
			query.get(ws, query.Q_DECLS, fileIndex, 0)
			for aliasIndex = 1, #record.skeleton.aliases do
				local aliasId = record.aliasId and record.aliasId[aliasIndex]
				if aliasId and aliasId ~= 0 then
					local body = query.get(ws, query.Q_ALIAS, fileIndex, aliasIndex)
					local decl = ws.store:declOf(aliasId)
					if body and body ~= 0 and decl ~= 0 then
						require("lye-types.store").bindBody(ws.store, decl, body, nil)
					end
				end
			end
		end
	end
end

--- Pack every file's cache bytes into one workspace cache file. The entries are read from the
--- workspace's cache directory; the pack goes to `packDir` when one is named, so a run can keep
--- its entries in a shared cache and its pack in a directory of its own.
---@param ws lye.sig.Workspace
---@param packDir string?
---@return boolean
function persist.packCache(ws, packDir)
	local target = packDir or ws.cacheDir
	if not target then return false end
	local bytes = packBytesWith(ws, function(record)
		local handle = io.open(cachePath(ws, record), "rb")
		if not handle then return nil end
		local entryBytes = handle:read("*a")
		handle:close()
		return entryBytes
	end)
	ensureDirectory(target .. "/workspace.pack")
	local temporary = target .. "/workspace.pack.tmp"
	local handle = io.open(temporary, "wb")
	if not handle then return false end
	if bytes == nil then return false end
	handle:write(bytes)
	handle:close()
	os.remove(target .. "/workspace.pack")
	return os.rename(temporary, target .. "/workspace.pack") ~= nil
end

--- Write the next file an idle pass owes the cache. One file per call: a full signature
--- computation costs milliseconds and must not run as one unbounded pass.
---@param ws lye.sig.Workspace
---@return boolean didWork
function persist.persistStep(ws)
	query.checkCleanBoundary("persistStep")
	local queue = ws.unpersisted
	if queue == nil or #queue == 0 then return false end
	local index = table.remove(queue, 1)
	if ws.unpersistedSet ~= nil then ws.unpersistedSet[index] = nil end
	local record = ws.files[index]
	if record ~= nil and not record.removed then persist.persist(ws, index) end
	return true
end

---@param ws lye.sig.Workspace
---@param path string canonical
---@return lye.resolve.Tier
function persist.loadedTier(ws, path)
	return resolve.classify(ws.config, path).tier == "owned" and "owned" or "dependency"
end

---@param path string
---@param contentHash number
---@return { contentHash: number, skeleton: lye.skeleton.Skeleton, typeNames: string[] }?
local function sharedEntry(path, contentHash)
	local values = sharedEntries[path]
	return values ~= nil and values[contentHash] or nil
end

---@param path string
---@param contentHash number
---@param skeletonTable lye.skeleton.Skeleton
---@return nil
local function rememberEntry(path, contentHash, skeletonTable)
	local values = sharedEntries[path]
	if values == nil then values = {}; sharedEntries[path] = values end
	if values[contentHash] ~= nil then return end
	local typeNames = skeletonTypeNames(skeletonTable)
	values[contentHash] = {
		contentHash = contentHash, skeleton = skeletonTable, typeNames = typeNames,
	}
end

--- A source skeleton another workspace already built from the same bytes, when one exists.
---@param path string
---@param text string
---@return lye.skeleton.Skeleton?
---@return string[]?
function persist.sharedSkeleton(path, text)
	local contentHash = hash.hash52(text)
	local entry = sharedEntry(path, contentHash)
	if entry ~= nil then return entry.skeleton, entry.typeNames end
	return nil, nil
end

--- Record a skeleton built from source so later dependency and chunk workspaces can reuse it.
---@param path string
---@param text string
---@param skeletonTable lye.skeleton.Skeleton
---@return nil
function persist.rememberShared(path, text, skeletonTable)
	rememberEntry(path, hash.hash52(text), skeletonTable)
end

---@param ws lye.sig.Workspace
---@param path string
---@return lye.sig.File?
function persist.ensureFile(ws, path)
	local canonical = resolve.canonical(path, ws.config)
	if ws.removedPaths[canonical] then return nil end
	local existing = ws.fileByPath[canonical] or ws.fileByPath[path]
	if existing then
		local record = ws.files[existing]
		if record and not record.removed then
			if record.pendingPacked then
				if not ws.recomputePackedExports then persist.materializeExport(ws, existing) end
				persist.materialize(ws, existing)
			end
			return ws.files[existing]
		end
	end
	local moduleName = ws.config.modulePaths and ws.config.modulePaths[canonical]
	if moduleName ~= nil then
		local text = ws.config.modules and ws.config.modules(moduleName)
		if text == nil then return nil end
		local contentHash = hash.hash52(text)
		local shared = sharedEntry(canonical, contentHash)
		local built
		if shared ~= nil then
			built = shared.skeleton
		else
			local tree = parser.new(text):parse()
			built = skeleton.build(text, tree)
			rememberEntry(canonical, contentHash, built)
		end
		return workspace.setFile(ws, canonical, text, built, "dependency", nil, true)
	end
	local packed = ws.packed and ws.packed.entries[canonical]
	if packed then
		local stat = ws.statOf and ws.statOf[canonical] or fs.stat(canonical)
		if stat and stat.size == packed.size and stat.modifyTime == packed.mtime then
			local record = registerPacked(ws, canonical, packed, packed.contentHash)
			if not ws.recomputePackedExports then persist.materializeExport(ws, record.index) end
			persist.materialize(ws, record.index)
			return ws.files[record.index]
		end
	end
	local handle = io.open(canonical, "rb")
	if not handle then return nil end
	local text = handle:read("*a")
	handle:close()
	local contentHash = hash.hash52(text)
	-- A shared in-memory entry for this exact text is the same precomputed skeleton and type
	-- section a cache read would give, without touching disk or re-parsing the source.
	local shared = sharedEntry(canonical, contentHash)
	if shared ~= nil then
		return workspace.setFile(ws, canonical, nil, shared.skeleton,
			persist.loadedTier(ws, canonical), contentHash, nil, shared.typeNames)
	end
	-- A written entry is validated and installed outside any signature query. Installing it
	-- lazily from inside a query made validation's type encoding re-enter the active class field
	-- computation and leave a cycle cut in the memo. Inside a query, read the source instead.
	if ws.cacheDir and query.frameDepth() == 0 then
		local cacheFile = persist.entryPath(ws, contentHash)
		local cacheHandle = io.open(cacheFile, "rb")
		if cacheHandle then
			local bytes = cacheHandle:read("*a")
			cacheHandle:close()
			local loaded = loadCache(ws, canonical, bytes, persist.loadedTier(ws, canonical),
				contentHash, true)
			if loaded then
				if loaded.cachePayload ~= nil then installCache(ws, loaded) end
				return loaded
			end
		end
	end
	local tree = parser.new(text):parse()
	local built = skeleton.build(text, tree)
	local file = workspace.setFile(ws, canonical, text, built, persist.loadedTier(ws, canonical),
		contentHash, true)
	if query.frameDepth() == 0 then
		local list = pendingShare[ws]
		if list == nil then list = {}; pendingShare[ws] = list end
		list[#list + 1] = { path = canonical, index = file.index, contentHash = contentHash }
	end
	return file
end

--- Encode the dependency skeletons parsed from source in a workspace into the shared layer, so
--- every later root workspace decodes their signatures instead of parsing them again.
---@param ws lye.sig.Workspace
---@return nil
function persist.shareEntries(ws)
	local list = pendingShare[ws]
	pendingShare[ws] = nil
	if list == nil then return end
	for index = 1, #list do
		local item = list[index]
		local record = ws.files[item.index]
		if record ~= nil and not record.removed and record.path == item.path
			and record.contentHash == item.contentHash then
			local skeletonTable = record.skeleton
			rememberEntry(item.path, item.contentHash, skeletonTable)
		end
	end
end

query.setCacheInstaller(installCache)

return persist
