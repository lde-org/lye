--[[
	Visible class names, class field binding, and table-literal fields.

	Visibility uses skeletons only until a declaration is needed, so it does not depend on which
	file was queried first.
]]

local ffi = require("ffi")
local bit = require("bit")
local types = require("lye-types")
local columns = require("lye-skeleton.columns")
local query = require("lye-signature.query")
local context = require("lye-signature.context")
local selfTypes = require("lye-signature.self_type")
local resolve = require("lye-resolve")
local fmt = require("lye-types.format")
local Uri = require("lye-resolve.uri")

-- `fs` matches a glob against a path spelled with the platform's separator and leaves the
-- separator in the pattern as written, so `**/*.lua` matches nothing on Windows.
local LUA_GLOB = "**" .. string.sub(package.config, 1, 1) .. "*.lua"
local soft = require("lye-signature.soft")

local signatureState = require("lye-signature.state")

---@class lye.sig.ClassSetEntry
---@field file integer
---@field class integer
---@field path string

---@class lye.sig.TypeNameCacheEntry
---@field mtime number
---@field size number
---@field names string
---@field providers string

---@class lye.sig.TypeNameScanState
---@field cache table<string, lye.sig.TypeNameCacheEntry>
---@field fresh table<string, lye.sig.TypeNameCacheEntry>
---@field order string[]
---@field seen table<string, boolean>
---@field classTuples { owner: string, field: string, path: string }[]
---@field added boolean?
---@field providersAdded boolean?

---@type table<string, string>
local ownerBaseCache = {}

--- The last dotted segment of a class/method owner after stripping its marker stars. Field and
--- method scans ask for the same owners repeatedly; matching each time allocated both the
--- stripped and the extracted string.
---@param owner string?
---@return string?
local function ownerBaseOf(owner)
	if owner == nil then return nil end
	local held = ownerBaseCache[owner]
	if held ~= nil then return held end
	local plain = owner:gsub("%*+$", "")
	local base = plain:match("([^%.]+)$") or owner
	ownerBaseCache[owner] = base
	return base
end

---@class lye.sig.FieldsApi
local fields = {}

local PACK = 65536

pcall(ffi.cdef, [[
typedef struct {
	int32_t file;
	int32_t class;
	int32_t name;
	int32_t value;
	uint32_t revision;
	uint32_t epoch;
} lye_sig_field_memo_slot;
]])
local FIELD_MEMO_INITIAL = 4096
local FIELD_MEMO_MAX = 524288

---@param ws lye.sig.Workspace
---@param memo {slots: ffi.array<lye_sig_field_memo_slot>, capacity: integer, mask: integer, count: integer}
---@param file integer
---@param classIndex integer
---@param nameId integer
---@return integer? value
local function fieldMemoGet(ws, memo, file, classIndex, nameId)
	local slots = memo.slots
	local mask = memo.mask
	local index = bit.band(bit.bxor(bit.bxor(file * 65536 + classIndex, bit.lshift(nameId, 7)),
		bit.rshift(nameId, 5)), mask)
	local revision = ws.revision
	local epoch = ws.inputEpoch or 0
	-- Peel the first probe: with a sparse memo the answer is on it, so the hot path has no
	-- loop for the recorder to start in and leave, which repeatedly aborted the root trace.
	local slot = slots[index]
	if slot.file == 0 and slot.class == 0 and slot.name == 0 then return nil end
	if slot.file == file and slot.class == classIndex and slot.name == nameId then
		if slot.revision == revision and slot.epoch == epoch then return slot.value end
		return nil
	end
	index = bit.band(index + 1, mask)
	while true do
		slot = slots[index]
		if slot.file == 0 and slot.class == 0 and slot.name == 0 then return nil end
		if slot.file == file and slot.class == classIndex and slot.name == nameId then
			if slot.revision == revision and slot.epoch == epoch then return slot.value end
			return nil
		end
		index = bit.band(index + 1, mask)
	end
end

---@param memo {slots: ffi.array<lye_sig_field_memo_slot>, capacity: integer, mask: integer, count: integer}
---@param ws lye.sig.Workspace
---@return boolean
local function fieldMemoGrow(memo, ws)
	local oldSlots, oldCapacity = memo.slots, memo.capacity
	local capacity = oldCapacity * 2
	if capacity > FIELD_MEMO_MAX then return false end
	local slots = ffi.new("lye_sig_field_memo_slot[?]", capacity)
	local mask = capacity - 1
	local revision = ws.revision
	local epoch = ws.inputEpoch or 0
	local count = 0
	for oldIndex = 0, oldCapacity - 1 do
		local held = oldSlots[oldIndex]
		if (held.file ~= 0 or held.class ~= 0 or held.name ~= 0)
			and held.revision == revision and held.epoch == epoch then
			local index = bit.band(bit.bxor(bit.bxor(held.file * 65536 + held.class,
				bit.lshift(held.name, 7)), bit.rshift(held.name, 5)), mask)
			while slots[index].file ~= 0 or slots[index].class ~= 0 or slots[index].name ~= 0 do
				index = bit.band(index + 1, mask)
			end
			slots[index] = held
			count = count + 1
		end
	end
	memo.slots, memo.capacity, memo.mask, memo.count = slots, capacity, mask, count
	return true
end

---@param ws lye.sig.Workspace
---@param file integer
---@param classIndex integer
---@param nameId integer
---@param value integer
---@return nil
local function fieldMemoPut(ws, file, classIndex, nameId, value)
	local memo = ws.fieldMemo
	if memo == nil then
		memo = {
			slots = ffi.new("lye_sig_field_memo_slot[?]", FIELD_MEMO_INITIAL),
			capacity = FIELD_MEMO_INITIAL,
			mask = FIELD_MEMO_INITIAL - 1,
			count = 0,
		}
		ws.fieldMemo = memo
	end
	if (memo.count + 1) * 10 > memo.capacity * 6 then
		if memo.capacity >= FIELD_MEMO_MAX then return end
		if not fieldMemoGrow(memo, ws) then return end
	end
	local slots = memo.slots
	local mask = memo.mask
	local index = bit.band(bit.bxor(bit.bxor(file * 65536 + classIndex, bit.lshift(nameId, 7)),
		bit.rshift(nameId, 5)), mask)
	while true do
		local slot = slots[index]
		if slot.file == 0 and slot.class == 0 and slot.name == 0 then
			memo.count = memo.count + 1
			break
		end
		if slot.file == file and slot.class == classIndex and slot.name == nameId then break end
		index = bit.band(index + 1, mask)
	end
	local slot = slots[index]
	slot.file, slot.class, slot.name = file, classIndex, nameId
	slot.value, slot.revision, slot.epoch = value, ws.revision, ws.inputEpoch or 0
end

--- Whether a scanned definition file is the source the prelude's declaration was built from.
--- The packed prelude records each class's definitions-relative source path; the file path only
--- has to end at that recorded path. No module-name spelling rule is applied here.
---@param path string
---@param source string
---@return boolean
local function pathIsSource(path, source)
	if path == source then return true end
	local prefix = #path - #source
	return prefix > 0 and path:byte(prefix) == 47 and path:sub(prefix + 1) == source
end
---@param ws lye.sig.Workspace
---@param path string
---@param name string
---@return boolean
local function fromPreludeSource(ws, path, name)
	local sources = ws.prelude.declSources
	if sources == nil then return false end
	local source = sources[name]
	if source == nil then return false end
	if type(source) == "string" then return pathIsSource(path, source) end
	for index = 1, #source do
		if pathIsSource(path, source[index]) then return true end
	end
	return false
end

--- Whether a declaration's identity is its name in the workspace class set. A prelude source is
--- keyed by its declaration; every other declaring file is keyed by name. The answer is fixed at
--- declaration creation, not retried against the other key when one row is empty.
---@param ws lye.sig.Workspace
---@param path string
---@param name string
---@param declared boolean a written class declaration, not a table shape synthesized locally
---@return boolean
function fields.classNameKeyed(ws, path, name, declared)
	if not declared then return false end
	-- The definitions files are the source of the prelude being built, not workspace
	-- declaration-set members. The name prefix identifies them before declSources is loaded.
	if path:sub(1, 9) == "lye-defs:" then return false end
	if ws.prelude.declSources ~= nil then return not fromPreludeSource(ws, path, name) end
	return true
end

--- Whether a definition source writes the generic parameters the prelude declaration carries.
--- A packed declaration that dropped them cannot stand in for the source, so that source keeps
--- its own row rather than binding the prelude one.
---@param st lye.types.Store
---@param prelude integer
---@param class lye.skeleton.Class
---@return boolean
local function sameGenerics(st, prelude, class)
	local packed = st:genericsOf(prelude)
	local packedCount = packed ~= nil and #packed or 0
	local writtenCount = class.generics ~= nil and #class.generics or 0
	return packedCount == writtenCount
end

--- The prelude declaration a written class name stands for, or 0 when a workspace declaration
--- shadows it. A definition source that restates a prelude name is that declaration's source,
--- not a second type; an ordinary workspace file shadows the prelude. Both the class-id answer
--- and the field lookup use this one rule, so they cannot disagree about a name.
---@param ws lye.sig.Workspace
---@param name string
---@param sources {file: integer, class: integer, path: string}[]
---@return integer
function fields.preludeIdentity(ws, name, sources)
	local prelude = ws.prelude.decls[name]
	local preludeName = name
	if prelude == nil then
		-- A class written with a trailing marker (`file*`) is keyed in the prelude by the plain
		-- spelling (`file`) while its displayed name stays `file*`. The declaration text is the
		-- identity; the written name is how the annotation reaches it.
		local byText = ws.prelude.declByText
		if byText == nil then
			-- Rebuild the text-to-name map once per prelude: iterating in reverse makes the lowest
			-- declaration index win, matching the forward first-match scan. Names are stored, not
			-- ids, because a compaction renumbers ids while the declaration text stays the same.
			byText = {}
			for index = #ws.prelude.names, 1, -1 do
				local declaredName = ws.prelude.names[index]
				local declared = ws.prelude.decls[declaredName]
				if declared ~= nil then
					local text = ws.store:textOf(declared)
					if text ~= nil then byText[text] = declaredName end
				end
			end
			ws.prelude.declByText = byText
		end
		local declaredName = byText[name]
		if declaredName ~= nil then prelude, preludeName = ws.prelude.decls[declaredName], declaredName end
	end
	if prelude == nil then return 0 end
	for index = 1, #sources do
		local source = sources[index]
		local record = ws.files[source.file]
		if record ~= nil and not record.removed then
			if fromPreludeSource(ws, source.path, preludeName) then return prelude end
			if record.skeleton ~= nil and record.skeleton.definition == true then
				query.get(ws, query.Q_DECLS, source.file, 0)
				local class = record.skeleton.classes[source.class]
				if class == nil or not sameGenerics(ws.store, prelude, class) then return 0 end
			else
				-- An ordinary workspace file declaring the name shadows the prelude.
				return 0
			end
		end
	end
	return prelude
end

--- Report a definition source that writes fields the prelude declaration does not have. The
--- prelude row is the only identity for the name, so those fields cannot be added; a restatement
--- of fields the prelude already declares is silent. Run from the file's own declaration pass so
--- the finding does not depend on which query happened to build the class first.
---@param ws lye.sig.Workspace
---@param file integer
---@param class lye.skeleton.Class
---@return nil
function fields.reportPreludeRestatement(ws, file, class)
	signatureState.get("init").ensureTypeNames(ws)
	local prelude = ws.prelude.decls[class.name]
	if prelude == nil then return end
	local paths = ws.typeNameIndex[class.name]
	if paths ~= nil then
		for index = 1, #paths do
			local fileIndex = ws.fileByPath[paths[index]]
			local record = fileIndex and ws.files[fileIndex]
			if record ~= nil and not record.removed and record.skeleton.definition ~= true
				and not fromPreludeSource(ws, paths[index], class.name) then
				-- An ordinary workspace file shadows the prelude; the fields are that file's.
				return
			end
		end
	end
	local record = ws.files[file]
	local skeleton = record and record.skeleton
	if skeleton == nil or not sameGenerics(ws.store, prelude, class) then return end
	local def = require("lye-types.store").declDefOf(ws.store, ws.store:declOf(prelude))
	if def == false then return end
	local declared = {}
	for index = 1, #def.names do declared[def.names[index]] = true end
	for index = 1, #class.fields do
		local name = class.fields[index].name
		if not declared[name] then
			query.report(ws, file, "prelude-extension", class.start or 0, class.stop or 0,
				"cannot extend prelude class " .. fmt.code(class.name), query.Q_FILE_DIAGS, 0,
				{ { kind = "note", text = "its fields are ignored" } })
			return
		end
	end
end

--- The registered files of a class's declaration set, without loading a path the index holds
--- but the session never opened.
---@param ws lye.sig.Workspace
---@param name string
---@return {file: integer, class: integer, path: string}[]
function fields.registeredSources(ws, name)
	signatureState.get("init").ensureTypeNames(ws)
	local out = {}
	local paths = ws.typeNameIndex[name]
	if paths == nil then return out end
	for index = 1, #paths do
		local path = paths[index]
		local fileIndex = ws.fileByPath[path]
		local record = fileIndex and ws.files[fileIndex]
		local classIndex = record ~= nil and not record.removed and record.classByName
			and record.classByName[name] or nil
		if fileIndex ~= nil and classIndex ~= nil then
			out[#out + 1] = { file = fileIndex, class = classIndex, path = path }
		end
	end
	return out
end

--- Register one declaring file of a class row. A class name declared in several files has one
--- declaration, so its sources are a *set*, ordered by canonical path: the primary source is the
--- same in every load order, and field lookup consults every member.
---@param ws lye.sig.Workspace
---@param id integer
---@param packed integer file * PACK + classIndex
---@param derived boolean? a generic application reusing a declaration already in its name's set
---@return nil
function fields.addClassSource(ws, id, packed, derived)
	local sources = ws.classSources
	if not sources then sources = {}; ws.classSources = sources end
	---@type integer[]
	local list = fields.sourcesOf(ws, id) or {}
	sources = ws.classSources
	sources[id] = list
	-- The set is a set: an already-present source changes nothing, so nothing is stamped.
	for index = 1, #list do
		if list[index] == packed then return end
	end
	local fileIndex = math.floor(packed / PACK)
	local path = ws.files[fileIndex] and ws.files[fileIndex].path or ""
	local at = #list + 1
	while at > 1 do
		local held = list[at - 1] --[[@as integer]]
		local heldFile = math.floor(held / PACK)
		local heldPath = ws.files[heldFile] and ws.files[heldFile].path or ""
		if heldPath <= path then break end
		list[at] = held
		at = at - 1
	end
	list[at] = packed
	ws.classSourceIds[#ws.classSourceIds + 1] = id
	ws.classSourceValues[#ws.classSourceValues + 1] = packed
	sources.__built = #ws.classSourceIds
	ws.classSource[id] = nil
	-- The class-set dependency is per name. A new declaring file is a new revision of that
	-- input even when it arrived through discovery/materialisation rather than setFile; stamp it
	-- ahead of the current revision so a binding verified in this revision still revalidates.
	if not derived then
		local className = ws.store:textOf(id)
		if className ~= nil then
			local nameId = ws.store:nameId(className)
			query.setInput(ws, query.I_CLASSSET, 0, nameId, ws.revision + 1)
		end
		-- A new declaration of this name can shadow what an earlier lookup found; the caches are
		-- rebuilt lazily by the next class lookup. A generic application reuses an existing
		-- declaration's source, so declaration lookup answers do not move.
		ws.requireClosures = nil
		ws.classDeclCache = nil
	end
end

--- Every declaring file of a class row, smallest canonical path first. A row restored after
--- compaction rebuilds the set from the registered parallel arrays: all new parallel entries
--- are folded into the cached lists in one pass, not scanned once per class lookup.
---@param ws lye.sig.Workspace
---@param id integer
---@return integer[]? packed sources
function fields.sourcesOf(ws, id)
	local sources = ws.classSources
	if not sources then sources = {}; ws.classSources = sources end
	local built = sources.__built or 0
	local count = #ws.classSourceIds
	if built ~= count then
		if built > count then
			sources = {}
			ws.classSources = sources
			built = 0
		end
		local ids, values = ws.classSourceIds, ws.classSourceValues
		for index = built + 1, count do
			local sourceId = ids[index]
			local list = sources[sourceId]
			if list == nil then list = {}; sources[sourceId] = list end
			local value = values[index] --[[@as integer]]
			local valueFile = math.floor(value / PACK)
			local valuePath = ws.files[valueFile] and ws.files[valueFile].path or ""
			local at = #list + 1
			while at > 1 do
				local held = list[at - 1] --[[@as integer]]
				local heldFile = math.floor(held / PACK)
				local heldPath = ws.files[heldFile] and ws.files[heldFile].path or ""
				if heldPath <= valuePath then break end
				list[at] = held
				at = at - 1
			end
			list[at] = value
		end
	end
	sources.__built = count
	return sources[id]
end

--- The source declarations of a class name, in sorted canonical-path order: the class
--- declaration set. Build copies under `target/` are excluded by resolve.classify; exactly the
--- authored source files are materialized, in order, through ensureFile. The recorded I_CLASSSET
--- input (and the coarse I_TYPENAME input) make the set a query dependency.
---@param ws lye.sig.Workspace
---@param name string
---@return {file: integer, class: integer, path: string}[]
function fields.classSet(ws, name)
	return fields.classSetById(ws, ws.store:nameId(name), name)
end

---@param ws lye.sig.Workspace
---@param nameId integer
---@param name string?
---@return {file: integer, class: integer, path: string}[]
function fields.classSetById(ws, nameId, name)
	if name == nil then name = ws.store:nameText(nameId) end
	if name == nil then return {} end
	local cache = ws.classSetCache
	local held = cache and cache[nameId]
	local epochs = ws.inputEpochs
	if held ~= nil and held.resolve == (epochs and epochs[query.I_RESOLVE] or 0)
		and held.typeName == (epochs and epochs[query.I_TYPENAME] or 0)
		and held.classSet == ((ws.classSetInputs and ws.classSetInputs[nameId]) or 0) then
		query.dependClassSet(ws, nameId)
		return held.set
	end
	signatureState.get("init").ensureTypeNames(ws)
	-- Resolution too: whether a declaring file exists is an input of the set, and a file loaded
	-- after this answer (a later require) changes it.
	query.dependClassSet(ws, nameId)
	if cache == nil then cache = {}; ws.classSetCache = cache end
	local index = ws.typeNameIndex[name]
	---@type table<string, { path: string, source: boolean }>
	local selected = {}
	---@type string[]
	local order = {}
	if index ~= nil then
		local resolve = require("lye-resolve")
		-- One declaration per identity: an authored source file, or the copied module when the
		-- source is not part of this workspace (a dependency's definitions). Copies of the same
		-- module through several `target/` trees collapse to one representative.
		for pathIndex = 1, #index do
			local path = index[pathIndex]
			if not Uri.isAbsolute(path) then
				path = (ws.config.root == "/" and "/" or ws.config.root .. "/") .. path
			end
			path = resolve.canonical(path, ws.config)
			local source = resolve.sourceOfCopy(ws.config, path)
			if source ~= nil then path = source end
			local classified = resolve.classify(ws.config, path)
			local identity = classified.kind == "source" and ("source:" .. path)
				or ("copy:" .. tostring(classified.owner) .. "/" .. tostring(classified.module))
			local held = selected[identity]
			if held == nil then
				selected[identity] = { path = path, source = classified.kind == "source" }
				order[#order + 1] = identity
			elseif classified.kind == "source" and not held.source then
				held.path, held.source = path, true
			end
		end
	end
	---@type string[]
	local paths = {}
	for identityIndex = 1, #order do
		local entry = selected[order[identityIndex]]
		if entry ~= nil then paths[#paths + 1] = entry.path end
	end
	table.sort(paths)
	local persistApi = signatureState.get("persist")
	---@type lye.sig.ClassSetEntry[]
	local out = {}
	for pathIndex = 1, #paths do
		local path = paths[pathIndex]
		local fileIndex = ws.fileByPath[path]
		if fileIndex == nil and ws.removedPaths[path] == nil then
			local loaded = persistApi.ensureFile(ws, path)
			fileIndex = loaded and loaded.index or nil
		end
		local record = fileIndex ~= nil and ws.files[fileIndex] or nil
		if record ~= nil and not record.removed then
			if record.skeleton == nil then persistApi.materialize(ws, fileIndex); record = ws.files[fileIndex] end
			local classIndex = record.skeleton and record.classByName and record.classByName[name]
			if fileIndex ~= nil and classIndex ~= nil and not fromPreludeSource(ws, path, name) then
				out[#out + 1] = { file = fileIndex, class = classIndex, path = path }
			end
		end
	end
	epochs = ws.inputEpochs
	local resolveEpoch = epochs and epochs[query.I_RESOLVE] or 0
	local typeNameEpoch = epochs and epochs[query.I_TYPENAME] or 0
	local classSetEpoch = (ws.classSetInputs and ws.classSetInputs[nameId]) or 0
	cache[nameId] = {
		resolve = math.floor(resolveEpoch),
		typeName = math.floor(typeNameEpoch),
		classSet = math.floor(classSetEpoch),
		set = out,
	}
	return out
end

--- The host modules that restate a prelude class, as the snapshot recorded them, smallest name
--- first. A workspace class of the same spelling is never routed through the prelude: the answer
--- is only for the prelude's own declaration.
---@param ws lye.sig.Workspace
---@param name string
---@param id integer
---@return string[]
local function preludeModulesOf(ws, name, id)
	if ws.prelude == nil or ws.prelude.decls[name] ~= id then return {} end
	return ws.prelude.classModules and ws.prelude.classModules[name] or {}
end

--- The primary declaring file of a class row: the member of its source set with the smallest
--- canonical path. Callers that need one file (a binding, a skeleton record) use this; field
--- lookup uses every member. A row whose set has not been registered yet (a packed class read
--- before its declaring file was materialized) resolves the declaration through the workspace
--- name index, and a prelude class through the definition module that restates it, so the answer
--- never depends on materialization order.
---@param ws lye.sig.Workspace
---@param id integer
---@param store lye.types.Store the store that owns `id`; a body check passes its file-local store
---@return integer fileIndex
---@return integer classIndex
function fields.sourceOf(ws, id, store)
	local list = fields.sourcesOf(ws, id)
	local packed = list and list[1]
	if packed ~= nil then
		local fileIndex = math.floor(packed / PACK)
		local classIndex = packed - fileIndex * PACK
		local record = ws.files[fileIndex]
		local class = record and record.skeleton and record.skeleton.classes[classIndex]
		-- A synthesized class (`local C = {}` plus methods) belongs to that file alone, so its
		-- own declaring set is the identity even when a workspace `---@class C` has the spelling.
		-- A written declaration is name-keyed: its canonical member is the set's primary. A
		-- packed pair whose class is gone (a renumbered skeleton) is not an answer.
		if class ~= nil then
			local declared = class.declaredBy == "annotation" or class.annotatedLocal ~= nil
			if not declared then return fileIndex, classIndex end
		end
	end
	if store:kindOf(id) == types.KIND.class then
		local name = store:textOf(id)
		if name ~= nil then
			local set = fields.classSet(ws, name)
			if set[1] == nil then
				-- A prelude class is declared by a definition source, not by a workspace file.
				-- Materialize the host module that restates it: its skeleton registers the class
				-- source under the prelude declaration, and the rule then reads the same record
				-- a session that had already loaded the module reads. The snapshot names the
				-- candidates; the smallest resolved path is tried first, so the answer does not
				-- depend on which module a session happened to load.
				local paths = {}
				for _, moduleName in ipairs(preludeModulesOf(ws, name, id)) do
					local path = resolve.module(ws.config, moduleName)
					if path ~= nil then paths[#paths + 1] = path end
				end
				table.sort(paths)
				for pathIndex = 1, #paths do
					signatureState.get("persist").ensureFile(ws, paths[pathIndex])
					set = fields.classSet(ws, name)
					if set[1] ~= nil then break end
				end
			end
			if set[1] ~= nil then return set[1].file, set[1].class end
		end
	end
	if packed ~= nil then
		local fileIndex = math.floor(packed / PACK)
		local classIndex = packed - fileIndex * PACK
		local record = ws.files[fileIndex]
		local class = record and record.skeleton and record.skeleton.classes[classIndex]
		if class ~= nil then return fileIndex, classIndex end
	end
	return 0, 0
end

---@param ws lye.sig.Workspace
---@param id integer
---@param store lye.types.Store the store that owns `id`
---@return integer
function fields.bindForId(ws, id, store)
	local fileIndex, classIndex = fields.sourceOf(ws, id, store)
	if fileIndex == 0 then return id end
	return fields.classFieldsFor(ws, fileIndex, classIndex)
end


--- Build a table type with its fields in name order. A prelude encodes its type graph, so an
--- object built from a `pairs` walk would differ between two runs of the generator.
---@param store lye.types.Store
---@param values table<string, integer>
---@param index { key: string, keyType: integer?, type: integer }?
---@param flags integer?
---@return integer
local function objectFields(store, values, index, flags)
	---@type string[]
	local names = {}
	for name in pairs(values) do names[#names + 1] = name end
	table.sort(names)
	---@type integer[]
	local nameIds = {}
	---@type integer[]
	local typeIds = {}
	for position = 1, #names do
		nameIds[position] = store:nameId(names[position])
		typeIds[position] = values[names[position]] --[[@as integer]]
	end
	return store:objectOf(#names, nameIds, typeIds, index, flags)
end

---@param file lye.sig.File
---@param name string
---@return integer
local function localDeclaration(file, name)
	local classIndex = file.classByName and (file.classByName[name]
		or file.classByName[name .. "*"] or (name:sub(-1) == "*" and file.classByName[name:sub(1, -2)]) or nil)
	if classIndex then return file.classId[classIndex] or 0 end
	local aliasIndex = file.declaredAliases and file.declaredAliases[name]
	if aliasIndex then return file.aliasId[aliasIndex] or 0 end
	return 0
end

---@param ws lye.sig.Workspace
---@param file integer
---@param name string
---@return integer
local function duplicateOwner(ws, file, name)
	local list = ws.typeIndex[name]
	if not list or #list == 0 then return 0 end
	local chosenPath, chosen = nil, 0
	for index = 1, #list do
		local candidate = ws.files[list[index]]
		if candidate and not candidate.removed and (not chosenPath or candidate.path < chosenPath) then
			chosenPath, chosen = candidate.path, list[index]
		end
	end
	-- v2 folds a name declared in several files into one type; the declarations augment each
	-- other instead of producing a duplicate report.
	return chosen
end

---@param list string[]
---@param path string
---@return boolean added whether the path was not already listed
local function insertPath(list, path)
	for at = 1, #list do
		if list[at] == path then return false end
		if list[at] > path then
			table.insert(list, at, path)
			return true
		end
	end
	list[#list + 1] = path
	return true
end

--- Provider tuples are cached as text: `\2` separates parts, `\1` separates tuples. Names,
--- paths and fields cannot contain either byte.
local TUPLE_SEP, PART_SEP = "\1", "\2"

--- The provider scan runs over a reusable byte arena instead of copying the whole file for each
--- comment and string pass. The buffer holds comment-blanked text first (strings survive so
--- `local x = require("m")` keeps its module name), then strings are blanked in place.
local providerBuffer, providerPtr, providerCapacity = nil, nil, 0
---@type integer[]
local providerRanges = {}
---@type table<integer, string>
local providerCloseCache = {}

---@param size integer
---@return ffi.ptr<ffi.uint8_t>
local function providerArena(size)
	if providerPtr ~= nil and size <= providerCapacity then return providerPtr end
	local cap = providerCapacity > 0 and providerCapacity or 4096
	while cap < size do cap = cap * 2 end
	providerBuffer = ffi.new("uint8_t[?]", cap + 1)
	providerPtr = ffi.cast("uint8_t*", providerBuffer)
	providerCapacity = cap
	return providerPtr
end

---@param raw string
---@return ffi.ptr<ffi.uint8_t> buffer
---@return integer length
local function providerComments(raw)
	local length = #raw
	local buf = providerArena(length)
	local rangeCount = 0
	local search = 1
	while true do
		local open = raw:find("%-%-%[", search)
		if open == nil then break end
		local at = open + 3
		while at <= length and raw:byte(at) == 61 do at = at + 1 end
		if at <= length and raw:byte(at) == 91 then
			local equals = at - open - 3
			local close = providerCloseCache[equals]
			if close == nil then
				close = "]" .. string.rep("=", equals) .. "]"
				providerCloseCache[equals] = close
			end
			local found = raw:find(close --[[@as string]], at + 1, true)
			if found ~= nil then
				rangeCount = rangeCount + 1
				providerRanges[rangeCount * 2 - 1] = open
				providerRanges[rangeCount * 2] = found + #close - 1
				search = found + #close
			else
				search = open + 1
			end
		else
			search = open + 1
		end
	end
	local bytes = ffi.cast("const uint8_t*", raw)
	local write, last = 0, 1
	for index = 1, rangeCount do
		local start = providerRanges[index * 2 - 1] --[[@as integer]]
		local stop = providerRanges[index * 2] --[[@as integer]]
		if start > last then
			local count = start - last
			ffi.copy(buf + write, bytes + (last - 1), count)
			write = write + count
		end
		buf[write] = 32
		write = write + 1
		last = stop + 1
	end
	if last <= length then
		local count = length - last + 1
		ffi.copy(buf + write, bytes + (last - 1), count)
		write = write + count
	end
	-- Blank line comments in place over the block-blanked buffer.
	local read, out = 0, 0
	while read < write do
		if buf[read] == 45 and read + 1 < write and buf[read + 1] == 45 then
			buf[out] = 32
			out = out + 1
			read = read + 2
			while read < write and buf[read] ~= 10 do read = read + 1 end
		else
			buf[out] = buf[read]
			out = out + 1
			read = read + 1
		end
	end
	return buf, out
end

---@param buf ffi.ptr<ffi.uint8_t>
---@param length integer
---@return integer
local function providerLongBrackets(buf, length)
	local read, write = 0, 0
	while read < length do
		if buf[read] == 91 then
			local probe = read + 1
			while probe < length and buf[probe] == 61 do probe = probe + 1 end
			if probe < length and buf[probe] == 91 then
				local equals = probe - read - 1
				local at = probe + 1
				local close = -1
				while at < length do
					if buf[at] == 93 then
						local match = at + 1 + equals < length
						if match then
							for offset = 0, equals - 1 do
								if buf[at + 1 + offset] ~= 61 then match = false; break end
							end
						end
						if match and buf[at + 1 + equals] == 93 then close = at; break end
					end
					at = at + 1
				end
				if close >= 0 then
					buf[write] = 32
					write = write + 1
					read = close + equals + 2
				else
					buf[write] = buf[read]
					write = write + 1
					read = read + 1
				end
			else
				buf[write] = buf[read]
				write = write + 1
				read = read + 1
			end
		else
			buf[write] = buf[read]
			write = write + 1
			read = read + 1
		end
	end
	return write
end

---@param buf ffi.ptr<ffi.uint8_t>
---@param length integer
---@param quote integer
---@return integer
local function providerQuotes(buf, length, quote)
	local read, write = 0, 0
	while read < length do
		local byte = buf[read]
		if byte == quote then
			local at = read + 1
			while at < length and buf[at] ~= quote and buf[at] ~= 10 do at = at + 1 end
			if at < length and buf[at] == quote then
				buf[write] = quote
				buf[write + 1] = quote
				write = write + 2
				read = at + 1
			else
				buf[write] = byte
				write = write + 1
				read = read + 1
			end
		else
			buf[write] = byte
			write = write + 1
			read = read + 1
		end
	end
	return write
end

--- The cross-file writes a text names: `local X = require("m")` and `local X = Y.f.g` aliases,
--- then `X.f.field = ...`, `X["field"] = ...` and `function X:m`/`function X.m` statements. A
--- module tuple names the exported table the write lands on; a class tuple names the owner's
--- whole written spelling, which the index keeps only when the name is a declared class. The
--- walk never parses: a fused or malformed text simply yields the tuples its lines spell.
---@param text string
---@param declared table<string, boolean>? the class/alias names this text declares
---@return {module: string, path: string, field: string}[] modules
---@return {owner: string, field: string}[] classes
function fields.providerTuplesOfText(text, declared)
	---@type { module: string, path: string, field: string }[]
	local modules = {}
	---@type { owner: string, field: string }[]
	local classes = {}
	---@type table<string, { module: string, path: string }>
	local aliases = {}
	---@type table<string, boolean>
	local localNames = {}
	local raw = text or ""
	local buf, commentLength = providerComments(raw)
	local at = 0
	while at < commentLength do
		local newline = at
		while newline < commentLength and buf[newline] ~= 10 do newline = newline + 1 end
		local lineEnd = newline - 1
		local first = at
		while first <= lineEnd do
			local byte = buf[first]
			if byte == 32 or byte == 9 or byte == 11 or byte == 12 or byte == 13 then
				first = first + 1
			else
				break
			end
		end
		if first + 4 <= lineEnd
			and buf[first] == 108 and buf[first + 1] == 111
			and buf[first + 2] == 99 and buf[first + 3] == 97
			and buf[first + 4] == 108 then
			local line = ffi.string(buf + at, lineEnd - at + 1)
			local declaredLocal = line:match("^%s*local%s+([%a_][%w_]*)")
			if declaredLocal and declaredLocal ~= "function" then localNames[declaredLocal] = true end
			local name, module = line:match("^%s*local%s+([%a_][%w_]*)%s*=%s*require%s*%(%s*['\"]([^'\"]+)['\"]")
			if name then
				aliases[name] = { module = module, path = "" }
			else
				local aliasName, rhs = line:match("^%s*local%s+([%a_][%w_]*)%s*=%s*([%a_][%w_%.]*)%s*$")
				local root = aliasName and rhs:match("^([%a_][%w_]*)")
				local held = root and aliases[root]
				if aliasName and held then
					local rest = rhs:sub(#root + 1):gsub("^%.", "")
					local path = held.path
					if rest ~= "" then
						local tail = rest:gsub("%.", "\0")
						path = path == "" and tail or (path .. "\0" .. tail)
					end
					aliases[aliasName] = { module = held.module, path = path }
				end
			end
		end
		at = newline < commentLength and newline + 1 or commentLength
	end
	local bodyLength = providerLongBrackets(buf, commentLength)
	bodyLength = providerQuotes(buf, bodyLength, 34)
	bodyLength = providerQuotes(buf, bodyLength, 39)
	---@type table<string, boolean>
	local seenModule = {}
	---@type table<string, boolean>
	local seenClass = {}
	---@param owner string
	---@param field string
	local function emit(owner, field)
		local root = owner:match("^([%a_][%w_]*)")
		local alias = root and aliases[root]
		if alias then
			local path = alias.path
			local rest = owner:sub(#root + 1):gsub("^%.", ""):gsub("%.", "\0")
			if rest ~= "" then path = path == "" and rest or (path .. "\0" .. rest) end
			local key = alias.module .. PART_SEP .. path .. PART_SEP .. field
			if not seenModule[key] then
				seenModule[key] = true
				modules[#modules + 1] = { module = alias.module, path = path, field = field }
			end
		end
		-- A class owner is a name this file declares, or a global path. A file-local table
		-- (`---@class env.raw.posix` / `local env = {}` / `function env.set`) is not the class
		-- named `env` elsewhere, so its member writes must not attach to that class.
		local isLocalRoot = alias == nil and localNames[root] == true
		local classOwner = (declared ~= nil and declared[owner])
			or (alias == nil and not isLocalRoot)
		if classOwner then
			local key = owner .. PART_SEP .. field
			if not seenClass[key] then
				seenClass[key] = true
				classes[#classes + 1] = { owner = owner, field = field }
			end
		end
	end
	at = 0
	while at < bodyLength do
		local newline = at
		while newline < bodyLength and buf[newline] ~= 10 do newline = newline + 1 end
		local lineEnd = newline - 1
		local first = at
		while first <= lineEnd do
			local byte = buf[first]
			if byte == 32 or byte == 9 or byte == 11 or byte == 12 or byte == 13 then
				first = first + 1
			else
				break
			end
		end
		if first <= lineEnd then
			local owner, field
			if first + 7 <= lineEnd
				and buf[first] == 102 and buf[first + 1] == 117
				and buf[first + 2] == 110 and buf[first + 3] == 99
				and buf[first + 4] == 116 and buf[first + 5] == 105
				and buf[first + 6] == 111 and buf[first + 7] == 110 then
				local line = ffi.string(buf + at, lineEnd - at + 1)
				owner, field = line:match("^%s*function%s+([%a_][%w_%.]*)%s*[%.:]%s*([%a_][%w_]*)%s*%(")
			end
			if not owner then
				local byte = buf[first]
				local identifier = (byte >= 65 and byte <= 90) or (byte >= 97 and byte <= 122) or byte == 95
				if identifier then
					local equals = -1
					local scan = at
					while scan <= lineEnd do
						if buf[scan] == 61 then equals = scan; break end
						scan = scan + 1
					end
					if equals >= 0 then
						local line = ffi.string(buf + at, lineEnd - at + 1)
						owner, field = line:match("^%s*([%a_][%w_%.]*)%s*%.%s*([%a_][%w_]*)%s*=%s*")
						if not owner then
							owner, field = line:match("^%s*([%a_][%w_%.]*)%s*%[%s*['\"]([^'\"]+)['\"]%s*%]%s*=%s*")
						end
					end
				end
			end
			if owner and field then emit(owner, field) end
		end
		at = newline < bodyLength and newline + 1 or bodyLength
	end
	return modules, classes
end

---@param modules {module: string, path: string, field: string}[]
---@param classes {owner: string, field: string}[]
---@return string
local function serializeProviders(modules, classes)
	local out = {}
	for index = 1, #modules do
		local tuple = modules[index]
		out[#out + 1] = table.concat({ "m", tuple.module, tuple.path, tuple.field }, PART_SEP)
	end
	for index = 1, #classes do
		local tuple = classes[index]
		out[#out + 1] = table.concat({ "c", tuple.owner, tuple.field }, PART_SEP)
	end
	return table.concat(out, TUPLE_SEP)
end

--- Decode a cached provider text: return its module tuples and append its class tuples.
---@param text string
---@param path string
---@param later { owner: string, field: string, path: string }[]?
---@return { module: string, path: string, field: string }[]
local function providerTuples(text, path, later)
	local modules = {}
	local at = 1
	local empty = "[^" .. PART_SEP .. "]*"
	while at <= #text do
		local stop = text:find(TUPLE_SEP, at, true)
		local item = text:sub(at, stop and stop - 1 or #text)
		local kind, rest = item:match("^([mc])" .. PART_SEP .. "(.*)$")
		if kind == "m" and type(rest) == "string" then
			local module, modulePath, field = rest:match("^(" .. empty .. ")" .. PART_SEP .. "(" .. empty .. ")"
				.. PART_SEP .. "(.*)$")
			if type(module) == "string" and type(modulePath) == "string" and type(field) == "string" then
				modules[#modules + 1] = { module = module, path = modulePath, field = field }
			end
		elseif kind == "c" and type(rest) == "string" and later ~= nil then
			local owner, field = rest:match("^(" .. empty .. ")" .. PART_SEP .. "(.*)$")
			if type(owner) == "string" and type(field) == "string" then
				later[#later + 1] = { owner = owner, field = field, path = path }
			end
		end
		if not stop then break end
		at = stop + 1
	end
	return modules
end

--- Resolved provider module paths, keyed by the workspace root, writer and module name. The
--- answer names paths only, so every chunk of one run (and every forked shard) reuses it instead
--- of resolving the same requires again for each fresh workspace.
--- What one file's text contributed, keyed by canonical path and validated by (mtime, size).
--- The answer holds no type id: the same text names the same classes and writes in every
--- workspace of this process, so a chunked check or forked shard does not rescan every
--- dependency tree once per chunk. A changed file fails the stat check and is read again.
---@type table<string, { mtime: number, size: number, names: string, providers: string }>
local textScanCache = {}

---@type table<string, string|false>
local providerTargets = {}

---@param ws lye.sig.Workspace
---@param tuple {module: string, path: string, field: string}
---@param path string
---@return boolean added
local function addModuleProvider(ws, tuple, path)
	local resolve = require("lye-resolve")
	local key = ws.config.root .. "\0" .. path .. "\0" .. tuple.module
	local target = providerTargets[key]
	if target == nil then
		local resolved = resolve.module(ws.config, tuple.module, path)
		if not resolved then
			providerTargets[key] = false
			return false
		end
		target = resolve.canonical(resolved, ws.config)
		-- A copy under `target/` is a build artifact of its source; the module record a reader
		-- holds is the source, so the provider key is the source path too.
		local source = resolve.sourceOfCopy(ws.config, target)
		if source ~= nil then target = resolve.canonical(source, ws.config) end
		providerTargets[key] = target
	elseif target == false then
		return false
	end
	local providers = ws.importProviders
	if providers == nil then providers = {}; ws.importProviders = providers end
	local heldPath = providers[target]
	---@type table<string, table<string, string[]>>
	local byPath = heldPath or {}
	if heldPath == nil then providers[target] = byPath end
	local heldField = byPath[tuple.path]
	---@type table<string, string[]>
	local byField = heldField or {}
	if heldField == nil then byPath[tuple.path] = byField end
	local heldList = byField[tuple.field]
	---@type string[]
	local list = heldList or {}
	if heldList == nil then byField[tuple.field] = list end
	return insertPath(list, path)
end

---@param ws lye.sig.Workspace
---@param owner string
---@param field string
---@param path string
---@return boolean added
local function addClassProvider(ws, owner, field, path)
	local providers = ws.classProviders
	if providers == nil then providers = {}; ws.classProviders = providers end
	local heldField = providers[owner]
	---@type table<string, string[]>
	local byField = heldField or {}
	if heldField == nil then providers[owner] = byField end
	local heldList = byField[field]
	---@type string[]
	local list = heldList or {}
	if heldList == nil then byField[field] = list end
	return insertPath(list, path)
end

--- Remove every provider entry naming `path`, so a save or delete leaves the lists it was on.
---@param ws lye.sig.Workspace
---@param path string
---@return boolean removed
local function removeProviderPath(ws, path)
	local removed = false
	---@param lists table<string, string[]>
	local function pruneLists(lists)
		for field, list in pairs(lists) do
			for at = #list, 1, -1 do
				if list[at] == path then table.remove(list, at); removed = true end
			end
			if #list == 0 then lists[field] = nil end
		end
	end
	local importProviders = ws.importProviders
	if importProviders ~= nil then
		for target, byPath in pairs(importProviders) do
			for exportPath, byField in pairs(byPath) do
				pruneLists(byField)
				if next(byField) == nil then byPath[exportPath] = nil end
			end
			if next(byPath) == nil then importProviders[target] = nil end
		end
	end
	local classProviders = ws.classProviders
	if classProviders ~= nil then
		for owner, byField in pairs(classProviders) do
			pruneLists(byField)
			if next(byField) == nil then classProviders[owner] = nil end
		end
	end
	return removed
end

--- Index one file's cached provider text. Module tuples are resolved now; class tuples are held
--- until the walk has seen every declared name, because the class may be declared in a file the
--- walk has not reached yet.
---@param ws lye.sig.Workspace
---@param state lye.sig.TypeNameScanState
---@param path string
---@param text string
---@param later {owner: string, field: string, path: string}[]? collect class tuples here
---@return boolean added
local function indexProviderText(ws, state, path, text, later)
	local added = false
	local modules = providerTuples(text, path, later)
	for index = 1, #modules do
		local tuple = modules[index]
		if addModuleProvider(ws, tuple, path) then added = true end
	end
	return added
end

--- The writer files the module-aware index names for one member, or nil when it names none. A
--- workspace that never asked for a class name has not walked its project yet; the answer must
--- not depend on which files an earlier query happened to load.
---@param ws lye.sig.Workspace
---@param modulePath string canonical path of the exporting module
---@param exportPath string the write's `\0`-joined path inside the module
---@param field string
---@return string[]?
function fields.importWriters(ws, modulePath, exportPath, field)
	if ws.importProviders == nil then fields.discoverTypeNames(ws) end
	local byPath = ws.importProviders and ws.importProviders[modulePath]
	local byField = byPath and byPath[exportPath]
	return byField and byField[field]
end

--- Load the writer files a provider lookup names, and say whether any file was newly loaded.
--- Only the exact files the index names are parsed; their real `importWrites` decide whether
--- they are providers, so a text false positive cannot invent a member.
---@param ws lye.sig.Workspace
---@param paths string[]
---@return boolean loaded
function fields.loadWriterFiles(ws, paths)
	local persistApi = signatureState.get("persist")
	local loaded = false
	ws.providerLoadDepth = (ws.providerLoadDepth or 0) + 1
	for index = 1, #paths do
		local path = paths[index]
		local fileIndex = ws.fileByPath[path]
		local held = fileIndex and ws.files[fileIndex]
		if (held == nil or held.removed) and ws.removedPaths[path] == nil then
			local ok = query.protect(persistApi.ensureFile, ws, path)
			if ok then loaded = true end
		end
	end
	ws.providerLoadDepth = ws.providerLoadDepth - 1
	return loaded
end

---@type table<string, boolean>
local SKIP_DIRECTORY = {
	[".git"] = true,
	--- lye/lde build and cache output, never project source.
	[".lye"] = true,
	target = true,
	[".scratch"] = true,
	node_modules = true,
}

---@param name string
---@return boolean
local function skipDirectory(name)
	return SKIP_DIRECTORY[name] == true
end


--- The project cache directory the packed signatures already use, or nil when this workspace
--- keeps no cache. The walk's file is named after the root, so two projects sharing a directory
--- do not read each other's paths.
---@param cacheDir string?
---@param root string
---@return string?
local function cachePathFor(cacheDir, root)
	if not cacheDir then return nil end
	local hash = 2166136261
	for index = 1, #root do hash = (hash * 16777619 + root:byte(index)) % 4294967296 end
	return string.format("%s/typenames4-%08x.cache", cacheDir, hash)
end


---@param path string
---@return table<string, { mtime: number, size: number, names: string, providers: string }>
local function readNameCache(path)
	local cache = {}
	local handle = io.open(path, "rb")
	if not handle then return cache end
	for line in handle:lines() do
		local mtime, size, file, names, providers =
			line:match("^(%-?%d+)\t(%-?%d+)\t([^\t]+)\t([^\t]*)\t(.*)$")
		if file then
			cache[file] = { mtime = tonumber(mtime) or 0, size = tonumber(size) or 0,
				names = names, providers = providers }
		end
	end
	handle:close()
	return cache
end

---@param path string
---@param cache table<string, { mtime: number, size: number, names: string, providers: string }>
---@param order string[]
---@return nil
local function writeNameCache(path, cache, order)
	local temporary = os.tmpname()
	local handle = io.open(temporary, "wb")
	if not handle then return end
	for index = 1, #order do
		local file = order[index]
		local entry = cache[file]
		if entry then
			handle:write(string.format("%d\t%d\t%s\t%s\t%s\n", entry.mtime, entry.size, file,
				entry.names, entry.providers or ""))
		end
	end
	handle:close()
	os.rename(temporary, path)
end

--- Record one discovered file: reuse its cached names when (path, mtime, size) still match,
--- otherwise read the whole file. The whole file matters: a `---@class` after the 64 KiB a
--- truncated read saw made the name visible only when some other file happened to require the
--- declaring file first. A registered file is walked too, so the index is the same whatever
--- order the session registered its files in; its skeleton contribution is identical and
--- `rebuildTypeIndex` drops the discovered path when the file is live.
---@param ws lye.sig.Workspace
---@param state lye.sig.TypeNameScanState
---@param rawPath string
---@return nil
local function processDiscoveredFile(ws, state, rawPath)
	local fs = require("fs")
	local resolver = require("lye-resolve")
	-- The walk yields the platform's separator; every path lye keys a file by is written with `/`.
	local path = resolver.canonical((rawPath:gsub("\\", "/")), ws.config)
	-- A copy of the workspace's own package is a build artifact of its source. Index the source
	-- under its own path, so a class set never pulls the stale copy into the workspace.
	local source = resolver.sourceOfCopy(ws.config, path)
	if source ~= nil then path = source end
	if resolver.excluded(ws.config, path) then return end
	if state.seen[path] then return end
	state.seen[path] = true
	if ws.removedPaths[path] ~= nil then return end
	local stat = fs.stat(path)
	if not stat then return end
	local held = state.cache[path]
	local scan = held
	if not (scan and scan.mtime == stat.modifyTime and scan.size == stat.size) then
		scan = textScanCache[path]
		if not (scan and scan.mtime == stat.modifyTime and scan.size == stat.size) then scan = nil end
	end
	local names, providers
	if scan then
		names, providers = scan.names, scan.providers
	else
		local handle = io.open(path, "rb")
		if not handle then return end
		local text = handle:read("*a")
		handle:close()
		local nameList = fields.typeNamesOfText(text)
		local declared = {}
		for index = 1, #nameList do declared[nameList[index]] = true end
		names = table.concat(nameList, ",")
		local modules, classes = fields.providerTuplesOfText(text, declared)
		providers = serializeProviders(modules, classes)
		textScanCache[path] = { mtime = stat.modifyTime, size = stat.size,
			names = names, providers = providers }
	end
	state.fresh[path] = { mtime = stat.modifyTime, size = stat.size, names = names, providers = providers }
	state.order[#state.order + 1] = path
	if names ~= "" then
		local at = 1
		while at <= #names do
			local comma = names:find(",", at, true)
			local name = names:sub(at, comma and comma - 1 or #names)
			if name ~= "" then
				local list = ws.typeNameIndex[name]
				if not list then list = {}; ws.typeNameIndex[name] = list end
				if insertPath(list, path) then state.added = true end
			end
			if not comma then break end
			at = comma + 1
		end
	end
	-- The writes this file makes through an imported table, and the class members it defines, are
	-- the cross-file half of a member lookup. Only exact (module/path/field) or (class/field)
	-- keys are recorded, so a later lookup loads this file only when it really writes that member.
	if providers ~= nil and providers ~= "" then
		if indexProviderText(ws, state, path, providers, state.classTuples) then
			state.providersAdded = true
		end
	end
end

--- Find the class and alias names the workspace's roots hold in files no skeleton registered.
--- The walk is uncapped: a per-file cache keyed by (path, mtime, size) in the project's cache
--- directory means only files whose stat changed are read. Every workspace walks its roots again:
--- a snapshot shared between workspaces hid a file another workspace wrote after the scan, so a
--- class declared in a freshly linked dependency never entered the set. The filesystem root is
--- not a project root and is skipped.
---@param ws lye.sig.Workspace
---@return nil
function fields.discoverTypeNames(ws)
	if ws.typeNameIndexScanned or ws.private then return end
	ws.typeNameIndexScanned = true
	if ws.importProviders == nil then ws.importProviders = {} end
	if ws.classProviders == nil then ws.classProviders = {} end
	-- Only a query that ran before the walk can hold an answer the walk changes. A workspace
	-- whose first read is this scan has no memo to invalidate, and stamping it would make later
	-- closure work look stale for no answer's sake.
	local hadClassBindings = query.hasKindEntries(ws, query.Q_CLASSID)
		or query.hasKindEntries(ws, query.I_CLASSSET)
	local fs = require("fs")
	local configRoot = ws.config.root
	if type(configRoot) ~= "string" or configRoot == "" or configRoot == "/" then return end
	-- Discovery is an index over a project, not a filesystem crawler. A root with no lde.json or
	-- lye.json is not a project: inspect only the root's own package files and `src/` tree, never
	-- its arbitrary subdirectories. This is what keeps a scratch root such as `/tmp` from reading
	-- every unrelated tree below it. The filesystem root, `/tmp` itself and the home directory
	-- are never project roots, even when a manifest happens to be dropped in one.
	local home = os.getenv("HOME")
	local manifest = fs.exists(configRoot .. "/lde.json") or fs.exists(configRoot .. "/lye.json")
	local blocked = configRoot == "/" or configRoot == "/tmp"
		or (type(home) == "string" and home ~= "" and configRoot == home)
	if blocked then return end
	local cacheFile = cachePathFor(ws.cacheDir, configRoot)
	local cache = cacheFile and readNameCache(cacheFile) or {}
	---@type lye.sig.TypeNameScanState
	local state = { cache = cache, fresh = {}, order = {}, seen = {}, classTuples = {} }
	local seenRoot = {}
	-- A configured project walks its own tree and the library roots its lye.json names. Without
	-- a manifest only the root's top-level package is a real input; `*.lua` cannot cross a slash.
	local roots = { configRoot }
	if manifest then
		for _, root in ipairs(ws.config.libraryRoots or {}) do roots[#roots + 1] = root end
	end
	for rootIndex = 1, #roots do
		local root = roots[rootIndex]
		if type(root) == "string" and root ~= "/" and root ~= ""
			and not seenRoot[root] and fs.isdir(root) then
			seenRoot[root] = true
			if manifest then
				-- A symlink may point anywhere, including out of the project. The root walk never
				-- leaves the real directory tree; generated `target/` trees are skipped. A manifest
				-- project may still expose its package link table as direct `target/*.lua` files
				-- (and `target/<package>/*.lua`), so index that declared layer and never descend
				-- into the generated trees below it.
				for path in fs.scan(root, LUA_GLOB, {
					absolute = true, followSymlinks = false, ignore = skipDirectory,
				}) do
					processDiscoveredFile(ws, state, path)
				end
				local target = root .. "/target"
				local entries = fs.isdir(target) and fs.readdir(target) or nil
				if entries then
					---@param path string
					local function addLink(path)
						local targetStat = fs.stat(path)
						if targetStat and targetStat.type == "file" then
							processDiscoveredFile(ws, state, path)
						end
					end
					for entry in entries do
						local name = entry.name
						if not skipDirectory(name) then
							local path = target .. "/" .. name
							if name:sub(-4) == ".lua" then
								addLink(path)
							else
								local stat = fs.stat(path)
								if stat and stat.type == "dir" then
									local link = fs.lstat(path)
									if link and link.type == "symlink" then
										-- A linked dependency's `target/<package>` points at its
										-- own source tree: index every Lua file there. The source
										-- layout is the dependency's, so classes live in nested
										-- `types/` trees (hood-core, for example), not only beside
										-- `init.lua`. A scan does not descend a symlinked root with
										-- `followSymlinks = false`, so the linked tree is walked at
										-- its canonical path; the link path is tried too, because a
										-- platform may return the entries from either spellling.
										local real = require("lye-resolve").canonical(path, ws.config)
										if real ~= path then
											for childPath in fs.scan(real, LUA_GLOB, {
												absolute = true, followSymlinks = false, ignore = skipDirectory,
											}) do
												processDiscoveredFile(ws, state, childPath)
											end
										end
										for childPath in fs.scan(path, LUA_GLOB, {
											absolute = true, followSymlinks = false, ignore = skipDirectory,
										}) do
											processDiscoveredFile(ws, state, childPath)
										end
									else
										local resolver = require("lye-resolve")
										-- A real directory under `target/` is either a generated copy
										-- of this package (its files map back to source) or a copied
										-- dependency whose nested modules hold classes no require of
										-- the batch happened to load yet. Walk a directory only when
										-- its package name resolves from this workspace; an arbitrary
										-- generated tree (`target/nested/...`) is not a package.
										local ownerFile = root .. "/lye.json"
										if resolver.module(ws.config, name, ownerFile) ~= nil then
											for childPath in fs.scan(path, LUA_GLOB, {
												absolute = true, followSymlinks = false, ignore = skipDirectory,
											}) do
												processDiscoveredFile(ws, state, childPath)
											end
										else
											-- A generated copy is an artifact of the workspace's own
											-- source: one level of its Lua files is the declared layer,
											-- and nothing deeper is read.
											local inner = fs.readdir(path)
											if inner then
												for child in inner do
													local childName = child.name
													if childName:sub(-4) == ".lua" and not skipDirectory(childName) then
														addLink(path .. "/" .. childName)
													end
												end
											end
										end
									end
								end
							end
						end
					end
				end
			else
				-- No manifest: only the root's own top-level package is an input. That is the
				-- files directly in the root plus its `src/` tree; unrelated sibling directories
				-- are never read. `fs.scan` matches the absolute path, so the root's own files
				-- are read once; a symlink entry is not a file and is never followed.
				local entries = fs.readdir(root)
				if entries then
					for entry in entries do
						local name = entry.name
						if name:sub(-4) == ".lua" and not skipDirectory(name) then
							local path = root .. "/" .. name
							local stat = fs.lstat(path)
							if stat and stat.type == "file" then
								processDiscoveredFile(ws, state, path)
							end
						end
					end
				end
				local source = root .. "/src"
				if fs.isdir(source) then
					for path in fs.scan(source, LUA_GLOB, {
						absolute = true, followSymlinks = false, ignore = skipDirectory,
					}) do
						processDiscoveredFile(ws, state, path)
					end
				end
		end
	end
	end
	table.sort(state.order)
	-- A class tuple is kept only when its owner is a declared class, and the declaration may be
	-- in a file the walk reached after the write. Resolve them once every name is known.
	for index = 1, #state.classTuples do
		local tuple = state.classTuples[index]
		if ws.typeNameIndex[tuple.owner] ~= nil then
			if addClassProvider(ws, tuple.owner, tuple.field, tuple.path) then
				state.providersAdded = true
			end
		end
	end
	if cacheFile then
		pcall(fs.mkdirAll, cacheFile:match("^(.*)/") or ".")
		writeNameCache(cacheFile, state.fresh, state.order)
	end
	-- A query answered before this scan could not see the names or writers the walk just added.
	-- Stamp the scan input ahead of the workspace revision so those answers recompute; a memoized
	-- Q_CLASSID from a warm cache is the case that would otherwise stay missing.
	if (state.added or state.providersAdded) and hadClassBindings then
		local revision = ws.revision + 1
		query.setInput(ws, query.I_TYPENAME, 0, 0, revision)
		query.invalidateInputKind(ws, query.I_CLASSSET, revision)
	end
	if state.providersAdded then
		-- A member write from another file is an input of every lookup that consults the index.
		query.setInput(ws, query.I_IMPORT, 0, 0, ws.revision + 1)
	end
end

--- The names a path contributes to the type-name index, by the one text rule. A registered
--- file answers from the list stored when its text was live; an unregistered one is read from
--- disk. `nil` means the file is gone.
---@param ws lye.sig.Workspace
---@param path string
---@return table<string, boolean>?
local function pathTypeNames(ws, path)
	local fileIndex = ws.fileByPath[path]
	local record = fileIndex and ws.files[fileIndex]
	if record ~= nil and record.skeleton ~= nil and record.typeNames ~= nil then
		local names = {}
		for index = 1, #record.typeNames do names[record.typeNames[index]] = true end
		return names
	end
	local handle = io.open(path, "rb")
	if not handle then return nil end
	local text = handle:read("*a")
	handle:close()
	local names = {}
	for _, name in ipairs(fields.typeNamesOfText(text)) do names[name] = true end
	return names
end

--- Re-index the paths a watcher event touched, without walking the root again. Paths are
--- canonicalized and mapped to the source of a `target/` copy, as the discovery walk does. A path
--- leaves every list it no longer belongs to and joins the lists of the names its text declares.
--- Only a name whose declaring set actually moved is stamped, once for the whole batch, so a save
--- that changes no declaration leaves memoized class answers valid.
---@param ws lye.sig.Workspace
---@param paths string[]
---@return nil
function fields.reindexPaths(ws, paths)
	local index = ws.typeNameIndex
	if index == nil then return end
	local resolve = require("lye-resolve")
	-- One pass over the index builds the path -> names map, so the batch costs O(index + paths),
	-- not O(paths * names).
	---@type table<string, table<string, boolean>>
	local byPath = {}
	for name, list in pairs(index) do
		for at = 1, #list do
			local path = list[at]
			local held = byPath[path]
			if held == nil then held = {}; byPath[path] = held end
			held[name] = true
		end
	end
	---@type table<string, boolean>?
	local changed = nil
	local providersMoved = false
	---@param name string
	local function mark(name)
		if changed == nil then changed = {} end
		changed[name] = true
	end
	---@param path string
	---@param fresh table<string, boolean>
	local function reindexProviders(path, fresh)
		if ws.importProviders == nil then return end
		if removeProviderPath(ws, path) then providersMoved = true end
		if ws.removedPaths[path] ~= nil then return end
		local handle = io.open(path, "rb")
		if not handle then return end
		local text = handle:read("*a")
		handle:close()
		local modules, classes = fields.providerTuplesOfText(text, fresh)
		for index = 1, #modules do
			if addModuleProvider(ws, modules[index], path) then providersMoved = true end
		end
		for index = 1, #classes do
			local tuple = classes[index]
			if ws.typeNameIndex[tuple.owner] ~= nil
				and addClassProvider(ws, tuple.owner, tuple.field, path) then
				providersMoved = true
			end
		end
	end
	for pathIndex = 1, #paths do
		local path = resolve.canonical(paths[pathIndex], ws.config)
		-- A copy under a package's `target/` is an artifact of its source; discovery indexes the
		-- source path, so the watcher's reindex does too.
		path = resolve.sourceOfCopy(ws.config, path) or path
		local old = byPath[path]
		-- A file removed from the workspace contributes nothing, but its old names must leave.
		local fresh = ws.removedPaths[path] == nil and (pathTypeNames(ws, path) or {}) or {}
		if old ~= nil then
			for name in pairs(old) do
				local list = index[name]
				if list ~= nil then
					for at = #list, 1, -1 do
						if list[at] == path then table.remove(list, at) end
					end
					if #list == 0 then index[name] = nil end
				end
			end
		end
		for name in pairs(fresh) do
			local list = index[name]
			if list == nil then list = {}; index[name] = list end
			insertPath(list, path)
			if old == nil or not old[name] then mark(name) end
		end
		if old ~= nil then
			for name in pairs(old) do
				if not fresh[name] then mark(name) end
			end
		end
		byPath[path] = fresh
		reindexProviders(path, fresh)
	end
	if changed == nil and not providersMoved then return end
	local revision = ws.revision + 1
	if changed ~= nil then
		query.setInput(ws, query.I_TYPENAME, 0, 0, revision)
		for name in pairs(changed) do
			query.setInput(ws, query.I_CLASSSET, 0, ws.store:nameId(name), revision)
		end
	end
	if providersMoved then
		-- A save that adds or removes a cross-file write changes which files a member lookup must
		-- parse, even when no declaration moved.
		query.setInput(ws, query.I_IMPORT, 0, 0, revision)
	end
end

--- The type names a text declares, read the way the skeleton reads them: only the comments are
--- lexed, so a `---@class` line inside a long string or a block comment's code sample is not a
--- declaration. This is the one rule the discovery walk, `setFile` and the watcher's reindex use;
--- a file's `typeNames` is this list, computed once while its text is live.
---@param text string
---@return string[]
function fields.typeNamesOfText(text)
	-- Most files declare no class, interface, alias or enum; the comment lexer only has to run
	-- when the markers are present, and their absence is exact.
	if not text:find("@class", 1, true) and not text:find("@interface", 1, true)
		and not text:find("@alias", 1, true) and not text:find("@opaque", 1, true)
		and not text:find("@enum", 1, true) then return {} end
	local doc = require("lye-doc")
	local ok, names = pcall(doc.typeNames, text)
	if not ok or names == nil then return {} end
	return names
end


---@param ws lye.sig.Workspace
---@param file integer
---@param name string
---@return integer
local function classOfRaw(ws, file, name)
	signatureState.get("init").ensureTypeNames(ws)
	local record = ws.files[file]
	if not record or record.removed then return 0 end
	query.get(ws, query.I_TYPENAME, 0, 0)
	query.get(ws, query.Q_DECLS, file, 0)
	local identity = query.get(ws, query.Q_CLASSID, 0, ws.store:nameId(name))
	if identity ~= 0 then return identity end
	local ownClassIndex = record.classByName and (record.classByName[name]
		or record.classByName[name .. "*"]
		or (name:sub(-1) == "*" and record.classByName[name:sub(1, -2)]) or nil)
	if ownClassIndex and not record.classId[ownClassIndex] then
		local class = record.skeleton.classes[ownClassIndex]
		if class then
				local declared = class.declaredBy == "annotation" or class.annotatedLocal ~= nil
				local classFile = declared and ws.classNamespace
					or (ws.classNamespace .. ":" .. signatureState.get("workspace").declPath(ws, record.path))
			class.classNameKeyed = fields.classNameKeyed(ws, record.path, class.name, declared)
			local id = ws.store:classType(class.name, {}, nil, nil, classFile, nil, class.interface == true)
			record.classId[ownClassIndex] = id
			local source = file * 65536 + ownClassIndex
			ws.classSource[id] = source
			ws.classSourceIds[#ws.classSourceIds + 1] = id
			ws.classSourceValues[#ws.classSourceValues + 1] = source
		end
	end
	local own = localDeclaration(record, name)
	if own ~= 0 then
		duplicateOwner(ws, file, name)
		return own
	end

	-- A declaration found through a closure is remembered as its declaring file. Loading a file
	-- can register a declaration and drop the cache, so the table is attached again after the
	-- closure is built.
	---@type table<integer, table<string, integer>>?
	local declCache = ws.classDeclCache
	local byName = declCache and declCache[file]
	if byName ~= nil then
		local known = byName[name]
		if known ~= nil then
			local target = ws.files[known]
			local declared = target ~= nil and not target.removed and localDeclaration(target, name) or 0
			if declared ~= 0 then return declared end
			byName[name] = nil
		end
	end
	local revision = ws.revision
	---@type table<integer, lye.sig.RequireClosure>?
	local closures = ws.requireClosures
	if closures == nil then closures = {}; ws.requireClosures = closures end
	local closure = closures[file]
	if closure == nil or closure.revision ~= revision or closure.fileCount ~= ws.fileCount then
		closure = {
			revision = revision, fileCount = ws.fileCount,
			frontier = { file }, visited = { [file] = true },
			ordered = {}, levelCount = 0, done = false,
		}
		closures[file] = closure
	end
	local module = signatureState.get("module")
	local scanned = 0
	while true do
		while scanned < #closure.ordered do
			local target = ws.files[closure.ordered[scanned + 1]]
			scanned = scanned + 1
			if target ~= nil and not target.removed then
				local declared = localDeclaration(target, name)
				if declared == 0 then
					query.get(ws, query.Q_DECLS, target.index, 0)
					declared = localDeclaration(target, name)
				end
				if declared ~= 0 then
					closure.revision, closure.fileCount = ws.revision, ws.fileCount
					local heldClosures = ws.requireClosures
					if heldClosures == nil then heldClosures = {}; ws.requireClosures = heldClosures end
					heldClosures[file] = closure
					local heldCache = ws.classDeclCache
					if heldCache == nil then heldCache = {}; ws.classDeclCache = heldCache end
					local row = heldCache[file]
					if row == nil then row = {}; heldCache[file] = row end
					row[name] = target.index
					return declared
				end
			end
		end
		if closure.done or closure.levelCount >= 256 then break end
		local frontier = closure.frontier
		---@type integer[]
		local nextList = {}
		local nextCount = 0
		for index = 1, #frontier do
			local frontierIndex = frontier[index]
			local current = frontierIndex ~= nil and ws.files[frontierIndex] or nil
			if current and not current.removed then
				for _, require in ipairs(current.skeleton.requires) do
					local target = module.requiredFile(ws, current.index, require.name)
					if target and not closure.visited[target.index] then
						closure.visited[target.index] = true
						nextCount = nextCount + 1
						nextList[nextCount] = target.index
					end
				end
			end
		end
		for position = 2, nextCount do
			local value = nextList[position]
			if value ~= nil then
				local valueFile = ws.files[value]
				local valuePath = valueFile and valueFile.path or ""
				local at = position - 1
				while at >= 1 do
					local other = nextList[at]
					local otherFile = other ~= nil and ws.files[other] or nil
					if other == nil or otherFile == nil or otherFile.path <= valuePath then break end
					nextList[at + 1] = other
					at = at - 1
				end
				nextList[at + 1] = value
			end
		end
		closure.levelCount = closure.levelCount + nextCount
		for index = 1, nextCount do closure.ordered[#closure.ordered + 1] = nextList[index] end
		closure.frontier = nextList
		if nextCount == 0 then closure.done = true end
	end
	closure.revision, closure.fileCount = ws.revision, ws.fileCount
	local heldClosures = ws.requireClosures
	if heldClosures == nil then heldClosures = {}; ws.requireClosures = heldClosures end
	heldClosures[file] = closure
	if ws.classDeclCache == nil then ws.classDeclCache = {} end

	-- A prelude declaration is the language's own name. The rule is shared with the class-id
	-- answer, so the two cannot disagree about whether a name is the prelude's.
	local prelude = fields.preludeIdentity(ws, name, fields.registeredSources(ws, name))
	if prelude ~= 0 then return prelude end

	-- Every owned file that declares the name, from the index patched when files are set. The
	-- lowest canonical path wins; its losers already carry the duplicate report above.
	local paths = ws.typeNameIndex[name]
	if paths then
		local persistApi = signatureState.get("persist")
		for index = 1, #paths do
			local path = paths[index]
			local fileIndex = ws.fileByPath[path]
			if fileIndex == nil then
				local loaded = persistApi.ensureFile(ws, path)
				fileIndex = loaded and loaded.index or nil
			end
			local target = fileIndex and ws.files[fileIndex]
			if target and not target.removed then
				query.get(ws, query.Q_DECLS, fileIndex, 0)
				local declared = localDeclaration(target, name)
				if declared ~= 0 then return declared end
			end
		end
	end
	local owner = duplicateOwner(ws, file, name)
	if owner ~= 0 then
		local target = ws.files[owner]
		if target ~= nil then
			query.get(ws, query.Q_DECLS, owner, 0)
			local declared = localDeclaration(target, name)
			if declared ~= 0 then return declared end
			return declared
		end
	end
	for index = 1, #ws.prelude.names do
		local declared = ws.prelude.names[index]
		if declared == name then
			local id = ws.prelude.decls[name]
			if id ~= nil then return id end
		end
	end
	-- A prelude class written with a marker (`---@class handle*`) is reached by its plain name
	-- too, exactly as a workspace class is.
	local stripped = name:gsub("%*+$", "")
	local starred = stripped .. "*"
	for index = 1, #ws.prelude.names do
		local declared = ws.prelude.names[index]
		if declared == starred or (stripped ~= name and declared:gsub("%*+$", "") == stripped) then
			local id = ws.prelude.decls[declared]
			if id ~= nil then return id end
		end
	end
	return 0
end

--- The type id a written name names. An interface also has its declared members bound before the
--- answer escapes: fitting is structural, so a caller holding only the id must still see the
--- members the interface promises.
---@param ws lye.sig.Workspace
---@param file integer
---@param name string
---@return integer
function fields.classOf(ws, file, name)
	local id = classOfRaw(ws, file, name)
	if id == 0 then return 0 end
	local bound = fields.bindInterface(ws, id)
	-- A name declared in several files answers through the declaration set's primary. The
	-- declaration the lookup happened to reach first is not the union, so return the bound row.
	return bound or id
end

--- The fields answer for one file's class declaration. Declared names use the name-keyed set;
--- a synthesized local class uses its (file, declaration) identity outside I_CLASSSET.
---@param ws lye.sig.Workspace
---@param file integer
---@param classIndex integer
---@return integer
function fields.classFieldsFor(ws, file, classIndex)
	local record = ws.files[file]
	if record == nil then return ws.held[ws.errorUnknown] --[[@as integer]] end
	local class = record.skeleton.classes[classIndex]
	if class == nil then return ws.held[ws.errorUnknown] --[[@as integer]] end
	if class.classNameKeyed == nil then
		local declared = class.declaredBy == "annotation" or class.annotatedLocal ~= nil
		class.classNameKeyed = fields.classNameKeyed(ws, record.path, class.name, declared)
	end
	local named = class.classNameKeyed
	local keyFile, keyClass, keyName = file, classIndex, 0
	if named then
		keyFile, keyClass, keyName = 0, 0, ws.store:nameId(class.name)
	end
	local contextual = query.hasContext(ws)
	if not contextual and ws.fieldMemo ~= nil then
		local cached = fieldMemoGet(ws, ws.fieldMemo, keyFile, keyClass, keyName)
		if cached ~= nil then
			if cached == 0 then return ws.store:errorType() end
			return cached
		end
	end
	local binding
	if named then
		binding = query.get(ws, query.Q_CLASSFIELDS, 0, keyName)
	else
		binding = query.get(ws, query.Q_CLASSFIELDS, file, classIndex)
	end
	if not contextual then fieldMemoPut(ws, keyFile, keyClass, keyName, binding) end
	-- An unresolved declaration set is not the absence of the class: answer the class's unknown
	-- binding so a reader never mistakes the id 0 for a type.
	if binding == 0 then return ws.store:errorType() end
	return binding
end

--- Bind an interface's declared fields on first use as a type. A class type id alone carries no
--- definition, and structural fitting needs the interface's member list even when no code reads a
--- member of the interface.
---@param ws lye.sig.Workspace
---@param id integer
---@return integer? bound the declaration set's primary class type, when it has one
function fields.bindInterface(ws, id)
	if ws.store:kindOf(id) ~= types.KIND.class
		or not ws.store:hasFlag(id, types.FLAG.INTERFACE) then return nil end
	local sourceFile, sourceClass = fields.sourceOf(ws, id, ws.store)
	if sourceFile == 0 or sourceClass == 0 then return nil end
	local annotate = signatureState.get("annotate")
	if annotate.isBinding(ws, sourceFile, sourceClass) then return nil end
	-- A name with several declaring files is one interface: build the union's primary row first.
	-- The declaration-keyed fallback below covers the window before the type-name scan has reached
	-- this name, when the set does not exist yet.
	local name = ws.store:textOf(id)
	if name ~= nil then
		local set = fields.classSet(ws, name)
		if #set > 0 then
			for index = 1, #set do query.get(ws, query.Q_DECLS, set[index].file, 0) end
			local binding = query.get(ws, query.Q_CLASSFIELDS, 0, ws.store:nameId(name))
			if binding ~= 0 and ws.store:kindOf(binding) == types.KIND.class then return binding end
		end
	end
	query.get(ws, query.Q_DECLS, sourceFile, 0)
	local binding = query.get(ws, query.Q_CLASSFIELDS, sourceFile, sourceClass)
	if binding ~= 0 and ws.store:kindOf(binding) == types.KIND.class then return binding end
	return nil
end


--- The type id of a class declared in this file, interning the workspace class row on first use.
---@param ws lye.sig.Workspace
---@param file integer
---@param recordFile lye.sig.File
---@param classIndex integer
---@return integer
local function localClassId(ws, file, recordFile, classIndex)
	local class = recordFile.skeleton.classes[classIndex]
	if class == nil then return 0 end
	if not recordFile.classId[classIndex] then
			local declared = class.declaredBy == "annotation" or class.annotatedLocal ~= nil
			local classFile = declared and ws.classNamespace
				or (ws.classNamespace .. ":" .. signatureState.get("workspace").declPath(ws, recordFile.path))
		class.classNameKeyed = fields.classNameKeyed(ws, recordFile.path, class.name, declared)
		local id = ws.store:classType(class.name, {}, nil, nil, classFile, nil, class.interface == true)
		recordFile.classId[classIndex] = id
		local source = file * 65536 + classIndex
		ws.classSource[id] = source
		ws.classSourceIds[#ws.classSourceIds + 1] = id
		ws.classSourceValues[#ws.classSourceValues + 1] = source
	end
	return recordFile.classId[classIndex]
end

---@param ws lye.sig.Workspace
---@param file integer
---@param record lye.skeleton.Function
---@return integer
function fields.receiverOf(ws, file, record)
	local className = record.className
	if not className then return 0 end
	local recordFile = ws.files[file]
	if recordFile == nil or recordFile.removed then return 0 end
	local declaredIndex = recordFile.classByName[className]
		or recordFile.classByName[className .. "*"]
		or (className:sub(-1) == "*" and recordFile.classByName[className:sub(1, -2)] or nil)
	local declared = declaredIndex and recordFile.skeleton.classes[declaredIndex] or nil
	-- A `---@class` block above a local inside the method's enclosing function gives that
	-- function-local table the class, even when the class name is not dotted and the local's
	-- summary value is just its initializer table.
	if declaredIndex ~= nil and declared ~= nil and declared.annotatedStart ~= nil then
		local parentFn = record.parent or 0
		local parentRecord = parentFn ~= 0 and recordFile.skeleton.functions[parentFn] or nil
		if parentRecord ~= nil and declared.annotatedStart >= parentRecord.start
			and declared.annotatedStart <= parentRecord.stop then
			return localClassId(ws, file, recordFile, declaredIndex)
		end
	end
	-- A written declaration is a name in the workspace's class set, and a prelude-source or
	-- prelude-definition restatement resolves to the prelude row. Parsing the written name in
	-- an `@overload fun(self: file*)` goes through that canonical row, so the method's receiver
	-- has to use it too rather than the file-local class copy that has the same display name.
	if declared ~= nil and declared.declaredBy == "annotation" then
		local canonical = fields.classOf(ws, file, declared.name)
		if canonical ~= 0 then return canonical end
	end
	-- A receiver that is a local or table of this file is that value. A `---@class` of the same
	-- spelling in another file names a different value in a different scope, so it must not
	-- become this method's receiver. Only a dotted or global owner is looked up by workspace name.
	local base = className:match("^[%a_][%w_]*")
	local own = base ~= nil and not className:find("%.", 1, true)
		and (recordFile.localByName[base] ~= nil or recordFile.tableByName[base] ~= nil)
	-- A method written on a local inside a function (`local app = ...; function app:init()`) is
	-- owned by that function, not the file: its declaration is in the enclosing body's local
	-- columns. The local's declared type (including an inline cast) is the receiver.
	if base ~= nil and not className:find("%.", 1, true)
		and recordFile.localByName[base] == nil and recordFile.tableByName[base] == nil then
		local parentFn = record.parent or 0
		local parentRecord = parentFn ~= 0 and recordFile.skeleton.functions[parentFn] or nil
		if parentRecord ~= nil then
			for index = 1, columns.localCount(parentRecord) do
				if columns.localName(parentRecord, index) == base then
					local soft = signatureState.get("soft")
					local id = soft.localSummaryType(ws, file, parentFn, index)
					if id ~= 0 then return id end
				end
			end
		end
	end
	if own then
		local classIndex = recordFile.classByName[className]
			or recordFile.classByName[className .. "*"]
			or (className:sub(-1) == "*" and recordFile.classByName[className:sub(1, -2)] or nil)
		if classIndex == nil then
			local short = className:match("([^%.]+)$")
			classIndex = short and (recordFile.classByName[short]
				or recordFile.classByName[short .. "*"] or nil) or nil
		end
		if classIndex ~= nil then
			local id = localClassId(ws, file, recordFile, classIndex)
			if id ~= 0 then return id end
		end
		return 0
	end
	return fields.classOf(ws, file, className)
end

---@param ws lye.sig.Workspace
---@param file integer
---@param classIndex integer
---@param name string
---@param nameId integer?
---@return integer
function fields.fieldTypeOfClass(ws, file, classIndex, name, nameId)
	return query.get(ws, query.Q_FIELD, file,
		classIndex * 16777216 + (nameId or ws.store:nameId(name)))
end

---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number
---@return integer
--- Record the function body an expression belongs to. A self-write lives in a body, and only
--- the body input carries the hash that makes an edit to it invalidate this query.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer?
local function touchBody(ws, file, fn)
	if fn and fn ~= 0 then query.get(ws, query.I_FN, file, fn) end
end

--- The function that defines `name` as a member of `class`, bound by the owner's recorded
--- declaration identity. A per-skeleton map is built once; no function name is matched on a
--- lookup. Only a written `---@class` name is a type name and may be used as its owner key.
---@param record lye.sig.File
---@param class lye.skeleton.Class
---@param name string
---@return integer
local function classMethodIndex(record, class, name)
	local map
	if class.annotatedLocal then
		map = record.methodsByOwnerLocal and record.methodsByOwnerLocal[class.annotatedLocal]
	elseif class.ownerLocal then
		map = record.methodsByOwnerLocal and record.methodsByOwnerLocal[class.ownerLocal]
	elseif class.annotatedGlobal then
		map = record.methodsByOwnerGlobal and record.methodsByOwnerGlobal[class.annotatedGlobal]
	elseif class.ownerGlobal then
		map = record.methodsByOwnerGlobal and record.methodsByOwnerGlobal[class.ownerGlobal]
	end
	if map == nil then
		map = record.methodsByClassName and record.methodsByClassName[class.name]
	end
	if map == nil then return 0 end
	return map[name] or 0
end

--- The declaration of the function that defines `name` as a member of class `id`, as
--- `(file, fn)`, or nil when no function statement defines it. A class name can be declared in
--- several files and a function member is identified by the class and the member name, never by
--- an interned type id: two structurally identical callables share an id but are different
--- declarations. Sources are the class's declaration set (ordered by canonical path) and
--- parents are visited in declaration order, so the answer depends on the declarations only.
---@param ws lye.sig.Workspace
---@param id integer
---@param name string
---@param store lye.types.Store
---@param level integer
---@return integer? file
---@return integer? fn
local function findFieldFunction(ws, id, name, store, level)
	if id == 0 or id == nil or level > 8 then return nil end
	local sources = fields.sourcesOf(ws, id)
	if sources ~= nil then
		for index = 1, #sources do
			local packed = sources[index]
			local file = math.floor(packed / PACK)
			local classIndex = packed - file * PACK
		local record = ws.files[file]
		local class = record and record.skeleton.classes[classIndex]
		if record ~= nil and class ~= nil and class.name == store:textOf(id) then
			local fn = classMethodIndex(record, class, name)
				if fn ~= 0 then return file, fn end
			end
		end
	end
	local def = store:classDef(id)
	if def ~= nil then
		for index = 1, #def.parentIds do
			local file, fn = findFieldFunction(ws, def.parentIds[index], name, store, level + 1)
			if file ~= nil then return file, fn end
		end
	end
	return nil
end

---@param ws lye.sig.Workspace
---@param id integer
---@param name string
---@param store lye.types.Store
---@return integer? file
---@return integer? fn
function fields.fieldFunctionOfId(ws, id, name, store)
	return findFieldFunction(ws, id, name, store, 0)
end

--- Mark a callable as one a `:` declaration wrote: its first parameter is the receiver, so a
--- dot call passes that receiver explicitly. The flag is the signature layer's method-ness; the
--- checker uses it for the call's arity (a method call through the stored value does not owe
--- parameters the writer did not pass).
---@param ws lye.sig.Workspace
---@param id integer
---@return integer
local function asMethod(ws, id)
	if id == nil or id == 0 then return 0 end
	return ws.store:withFlag(id, types.FLAG.METHOD)
end

--- The member type a dotted function definition gives its class. A `---@type fun(...)` above
--- the function is the declared callable; otherwise the signature the annotations build is.
---@param ws lye.sig.Workspace
---@param file integer
---@param record lye.skeleton.Function
---@param methodIndex integer
---@return integer
local function methodType(ws, file, record, methodIndex)
	local written = record and columns.annotationTypeText(record)
	if written and written ~= "" then
		local parsed = context.parseQuiet(written, record.start, record.stop)
		if parsed ~= nil and parsed ~= 0 and ws.store:kindOf(parsed) == types.KIND.fn then
			return parsed
		end
	end
	local id = query.get(ws, query.Q_SIG, file, methodIndex)
	if id == nil then id = 0 end
	if id ~= 0 and record and record.isMethod then id = asMethod(ws, id) end
	return id
end



--- Field names other files write into a table at its export path, from the module-aware index.
---@param ws lye.sig.Workspace
---@param file integer
---@param tableRecord lye.skeleton.Table
---@return string[]?
function fields.tableProviderFields(ws, file, tableRecord)
	local exportPath = tableRecord and tableRecord.exportPath
	if exportPath == nil then return nil end
	if ws.importProviders == nil then fields.discoverTypeNames(ws) end
	local record = ws.files[file]
	local byPath = record and ws.importProviders and ws.importProviders[record.canonicalPath]
	local byField = byPath and byPath[exportPath]
	if byField == nil then return nil end
	query.get(ws, query.I_IMPORT, 0, 0)
	local names = {}
	for name in pairs(byField) do names[#names + 1] = name end
	table.sort(names)
	return names
end

--- Field names other files define on a class by its declared name (`function C:m`).
---@param ws lye.sig.Workspace
---@param class lye.skeleton.Class
---@return string[]?
function fields.classProviderFields(ws, class)
	if ws.classProviders == nil then fields.discoverTypeNames(ws) end
	local byField = ws.classProviders and ws.classProviders[class.name]
	if byField == nil then return nil end
	query.get(ws, query.I_IMPORT, 0, 0)
	local names = {}
	for name in pairs(byField) do names[#names + 1] = name end
	table.sort(names)
	return names
end

--- The type a member definition in another file gives `name`, or 0. Only the writer files the
--- class-name index names are loaded; the function record is then matched by the same owner rule
--- the class's own file uses.
---@param ws lye.sig.Workspace
---@param class lye.skeleton.Class
---@param name string
---@return integer
local function providerFieldValue(ws, class, name)
	if ws.classProviders == nil then fields.discoverTypeNames(ws) end
	local byField = ws.classProviders and ws.classProviders[class.name]
	local writers = byField and byField[name]
	if writers == nil or #writers == 0 then return 0 end
	query.get(ws, query.I_IMPORT, 0, 0)
	fields.loadWriterFiles(ws, writers)
	local classPlain = class.name:gsub("%*+$", "")
	for index = 1, #writers do
		local writerPath = writers[index]
		local writerIndex = writerPath ~= nil and ws.fileByPath[writerPath] or nil
		local writerRecord = writerIndex ~= nil and ws.files[writerIndex] or nil
		local skeletonTable = writerRecord and writerRecord.skeleton
		if skeletonTable ~= nil then
			for fn = 1, #skeletonTable.functions do
				local methodRecord = skeletonTable.functions[fn]
				if methodRecord ~= nil then
					local owner = methodRecord.className
					local fieldName = methodRecord.name and methodRecord.name:match("[.:]([^%.:]+)$")
					if fieldName == name then
						local matched = false
						if owner ~= nil then
							-- A cross-file provider names the class by its declared name; a local
							-- spelling with the same short name belongs to another class.
							local ownerPlain = owner:gsub("%*+$", "")
							matched = ownerPlain == classPlain
						end
						if not matched and methodRecord.name ~= nil then
							local written = methodRecord.name:match("^(.*)[%.:][^%.:]+$")
							matched = written == classPlain or written == class.name
						end
						if matched and writerIndex ~= nil then
							return methodType(ws, writerIndex, methodRecord, fn)
						end
					end
				end
			end
		end
	end
	return 0
end

---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number
---@return integer
local function computeField(ws, file, subKey)
	query.get(ws, query.Q_DECLS, file, 0)
	local classIndex = math.floor(subKey / 16777216)
	-- The class's self-written fields are part of this answer: a name only they give is a field
	-- of the class, and a body edit that renames the write removes it.
	query.get(ws, query.I_LEARNED, file, classIndex)
	local name = ws.store:nameText(subKey - classIndex * 16777216)
	local record = ws.files[file]
	if record == nil then return 0 end
	local class = record.skeleton.classes[classIndex]
	if class == nil then return 0 end
	local start = 0
	context.pushFrame(ws, file)
	local classGenerics = class.generics
	for index = 1, #classGenerics do
		local generic = classGenerics[index]
		local constraint = 0
		if generic.constraintText then constraint = context.parseQuiet(generic.constraintText) or 0 end
		context.addGeneric(ws.store:nameId(generic.name),
			ws.store:genericParam(generic.name, constraint ~= 0 and constraint or nil, generic.pack))
	end
	-- A function-typed field may spell its receiver as `Self`: the class's name is the
	-- constraint, and the parsed callable carries Self as its own generic below.
	local classType = selfTypes.constraintClass(ws, file, nil, classIndex, class)
	if classType == 0 then classType = fields.classOf(ws, file, class.name) end
	local implicitSelf = selfTypes.addScope(ws, classType)
	-- A dotted function statement (`function M.b`) is a table write, not a class field the
	-- parser declared. A `---@type fun(...)` above it is still the member's contract.
	local directMethod = classMethodIndex(record, class, name)
	if directMethod ~= 0 then
		local methodRecord = record.skeleton.functions[directMethod]
		local writtenType = methodRecord and columns.annotationTypeText(methodRecord)
		if writtenType and writtenType ~= "" then
			local declared = methodType(ws, file, methodRecord, directMethod)
			if declared ~= 0 then context.popFrame(); return declared end
		end
	end
	for index = 1, #class.fields do
		local field = class.fields[index]
		if field.name == name then
			local id = context.parseQuiet(field.type, start, start)
			if id ~= nil and selfTypes.mentions(field.type) then
				id = selfTypes.wrap(ws.store, id, implicitSelf)
			end
			if id ~= nil then
				local methodIndex = classMethodIndex(record, class, name)
				-- A `function Class:name` definition implements the declared field. An inferred
				-- (unannotated) body does not replace the field contract; an annotated method is
				-- itself a declaration and refines the field when its signature is assignable to
				-- the written type.
				if methodIndex ~= 0 then
					local methodRecord = record.skeleton.functions[methodIndex]
					local annotated = methodRecord ~= nil and (columns.annotationReturnCount(methodRecord) > 0
						or columns.annotationParamCount(methodRecord) > 0
						or (columns.annotationTypeText(methodRecord) or "") ~= "")
					local present = ws.store:excludeType(id, ws.store:nilType())
					if present == nil then present = id end
					if present ~= 0 then id = present end
					if annotated then
						local methodSignature = methodType(ws, file, methodRecord, methodIndex)
						-- The method body can re-enter this field query (it writes `self.count`,
						-- whose field belongs to this class): the cycle guard then answers `error`
						-- or an unsettled `unknown`, not a written signature. That is not a
						-- mismatch; keep the declared field contract.
						local signatureKind = methodSignature ~= 0 and ws.store:kindOf(methodSignature) or 0
						local classId = record.classId and record.classId[classIndex] or 0
						if signatureKind == types.KIND.error or signatureKind == types.KIND.unknown then
							context.popFrame()
							return present
						end
						-- A plain table's field has no class id to strip a receiver against. Its
						-- synthetic class rows can also resolve a same-named field of another
						-- declaration; the body's callable is the value the table actually holds.
						if classId == 0 and methodSignature ~= 0 then
							context.popFrame()
							return methodSignature
						end
						-- A non-callable field cannot be refined by a method signature. The
						-- skeleton can attach a dotted function to a class it does not own
						-- (`features.deps` beside a `---@class Def`), so comparing the two would
						-- report a mismatch on the class's own unrelated field. Keep the field.
						if ws.store:kindOf(id) ~= types.KIND.fn then
							context.popFrame()
							return id
						end
						-- A method signature carries its receiver; the field type is the value a
						-- caller sees, so compare the callable part after removing `self`.
						local callable = methodSignature
						if methodSignature ~= 0 and classId ~= 0 then
							callable = ws.store:stripReceiver(methodSignature, classId)
						end
						-- A declared callback may spell its receiver (`fun(self: C, …)`) or not;
						-- compare like with like and keep every argument the field requires.
						local fieldType = classId ~= 0 and ws.store:stripReceiver(id, classId) or id
						local fieldParams = ws.store:vecCount(1, fieldType)
						local methodParams = callable ~= 0 and ws.store:vecCount(1, callable) or 0
						if methodSignature ~= 0 and methodParams >= fieldParams
							and ws.store:isAssignable(callable, fieldType) then
							context.popFrame()
							return methodSignature
						end
						query.report(ws, file, "type", start, start,
							"method " .. fmt.code(name) .. " does not match its field type: "
								.. fmt.mismatch(fmt.type(ws.store, fieldType), fmt.type(ws.store, callable)),
							query.Q_FIELD, classIndex * 16777216 + ws.store:nameId(name))
					end
				elseif field.optional then
					id = ws.store:union({ id, ws.store:nilType() }, #({ id, ws.store:nilType() }))
				end
				context.popFrame()
				return id
			end
			query.report(ws, file, "invalid-annotation", start, start,
				"invalid type " .. fmt.code(field.type) .. " in `@field`",
				query.Q_FIELD, classIndex * 16777216 + ws.store:nameId(name))
		end
	end

	local localName = class.name:match("([^%.]+)$")
	local hasOwn = false
	for index = 1, #class.fields do
		if class.fields[index].name == name then hasOwn = true; break end
	end
	if not hasOwn then
		for index = 1, #class.selfWrites do
			if class.selfWrites[index].field == name then hasOwn = true; break end
		end
	end
	local classTable = record.tableByName[class.name] or record.tableByName[localName]
	-- The local a `---@class` block links to is the class table whatever name it was declared
	-- under; its syntactic writes (`C.f = …`) are the class's fields.
	if class.annotatedLocal then
		local skeletonTable = record.skeleton
		local annotatedLocal = class.annotatedLocal
		if annotatedLocal <= columns.fileLocalCount(skeletonTable) then
			local annotatedTable = record.tableByName[columns.fileLocalName(skeletonTable, annotatedLocal)]
			if annotatedTable then classTable = annotatedTable end
		end
	end
	local function inheritedField()
		for index = 1, #class.parents do
			local parent = context.parseQuiet(class.parents[index], start, start)
			-- A class's interface parent is a requirement, not inheritance: a member the class does
			-- not declare itself does not become readable through the interface. An interface (or a
			-- later implementation of an interface's own parent) does inherit its parents' members.
			if parent and (class.interface or not ws.store:hasFlag(parent, types.FLAG.INTERFACE)) then
				local sourceFile, sourceClass = fields.sourceOf(ws, parent, ws.store)
				local inherited
				if sourceFile ~= 0 then
					inherited = query.get(ws, query.Q_FIELD, sourceFile, sourceClass * 16777216 + ws.store:nameId(name))
				else
					inherited = ws.store:fieldOf(parent, name) or 0
				end
				if inherited ~= 0 then return fields.instanceField(ws, parent, inherited, ws.store) end
			end
		end
		return 0
	end
	local methodIndex = classMethodIndex(record, class, name)
	if methodIndex ~= 0 then
		local methodRecord = record.skeleton.functions[methodIndex]
		if methodRecord ~= nil then
			context.popFrame()
			return methodType(ws, file, methodRecord, methodIndex)
		end
	end
	if classTable and not hasOwn then
		-- A table literal implementing a class or interface writes the members its parent
		-- declares. The declared inherited type is the contract; the literal's own inferred
		-- signature must not shadow it before contextual typing reads the field.
		local inherited = inheritedField()
		if inherited ~= 0 then context.popFrame(); return inherited end
		ws.classTableLookup = true
		local fromTable = fields.tableFieldOf(ws, file, classTable, name)
		ws.classTableLookup = nil
		if fromTable ~= 0 then
			context.popFrame()
			return fromTable
		end
	end
	-- An instance whose metatable's `__index` is a table carries that table's functions as its
	-- methods (`local st ---@type Store` + `setmetatable(st, { __index = Methods })`).
	if class.methodTable then
		local fromTable = fields.tableFieldOf(ws, file, class.methodTable, name)
		if fromTable ~= 0 then
			context.popFrame()
			return fromTable
		end
	end
	-- A member another file defines with the class's own name (`function C:m`): load exactly the
	-- writers the discovery index names and answer from their function declaration.
	local fromProvider = providerFieldValue(ws, class, name)
	if fromProvider ~= 0 then
		context.popFrame()
		return fromProvider
	end
	local classId = record.classId[classIndex]
	local extra = classId and ws.classExtraFields and ws.classExtraFields[classId]
	if extra and extra[name] then
		context.popFrame()
		return extra[name]
	end
	local members, sawNil, written = {}, false, false
	local soft = signatureState.get("soft")
	local exprKinds = require("lye-skeleton.expr").EXPR
	local finalKinds = {
		[exprKinds.trueLiteral] = true, [exprKinds.falseLiteral] = true,
		[exprKinds.numberLiteral] = true, [exprKinds.stringLiteral] = true,
		[exprKinds.table] = true, [exprKinds.functionLiteral] = true,
	}
	local hasFinalWrite = false
	for index = 1, #class.selfWrites do
		local write = class.selfWrites[index]
		if write.field == name and write.expr and finalKinds[soft.exprKind(ws, file, write.expr, 1)] then
			hasFinalWrite = true
			break
		end
	end
	for index = 1, #class.selfWrites do
		local write = class.selfWrites[index]
		if write.field == name then
			written = true
			local expr = write.expr
			if expr and soft.exprKind(ws, file, expr, 1) == exprKinds.nilLiteral then
				sawNil = true
			elseif not hasFinalWrite or (expr and finalKinds[soft.exprKind(ws, file, expr, 1)]) then
				touchBody(ws, file, write.functionIndex)
				members[#members + 1] = soft.eval(ws, file, write.functionIndex, expr)
			end
		end
	end
	if written then
		-- A field with at least one concrete write has a final shape even when another write
		-- refers back through an unresolvable field: keep the concrete members.
		local cycleId = ws.held[ws.errorCycle]
		local hasFinal = false
		for index = 1, #members do
			if members[index] ~= cycleId and ws.store:kindOf(members[index]) ~= types.KIND.error then
				hasFinal = true
				break
			end
		end
		if hasFinal then
			local kept = {}
			for index = 1, #members do
				if members[index] ~= cycleId then kept[#kept + 1] = members[index] end
			end
			members = kept
		end
		local constructor = false
		for index = 1, #class.constructorIndex do
			for writeIndex = 1, #class.selfWrites do
				local write = class.selfWrites[writeIndex]
				if write.field == name and write.functionIndex == class.constructorIndex[index] then constructor = true end
			end
		end
		-- A `---@class` declares its field as there or not; a class the code builds from a
		-- plain local has no declaration to promise that. Its definite writes are the field,
		-- and adding nil for a field only some method writes reported every read of a
		-- prototype-initialized field (`self.count = self.count + 1`) as maybe-nil.
		local declaredClass = class.declaredBy == "annotation" or class.annotatedLocal ~= nil
		if sawNil or (not constructor and declaredClass) then
			if #members == 0 then
				context.popFrame()
				return ws.store:nilType()
			end
			members[#members + 1] = ws.store:nilType()
		end
		context.popFrame()
		return ws.store:widenLiterals(ws.store:union(members, #(members)))
	end

	local inherited = inheritedField()
	if inherited ~= 0 then context.popFrame(); return inherited end
	-- A member no loaded declaration or write gives may be given by a file the discovery index
	-- has not loaded: the negative answer is an input of the import-write index.
	query.get(ws, query.I_IMPORT, 0, 0)
	context.popFrame()
	return 0
end

query.register(query.Q_FIELD, computeField, true)

---@param ws lye.sig.Workspace
---@param file integer
---@param classIndex integer
---@param name string
---@return integer
-- A class name declared in several files is one declaration with a *set* of declaring files
-- (v2 folds same-named declarations into one type, and the declarations augment each other). A
-- field's type is therefore the union of what every declaring file gives it, which is
-- order-independent by construction: the union does not care which declaration was read first.
---@type table<integer, boolean>
local merging = {}

---@param ws lye.sig.Workspace
---@param file integer
---@param classIndex integer
---@param name string
---@return integer
local function mergedField(ws, file, classIndex, name)
	local record = ws.files[file]
	local class = record and record.skeleton.classes[classIndex]
	if not class then return 0 end
	local className = class.name
	local guard = ws.store:nameId(className)
	local fieldId = ws.store:nameId(name)
	local single = fields.fieldTypeOfClass(ws, file, classIndex, name, fieldId)
	if merging[guard] then return single end
	local set = fields.classSetById(ws, guard, className)
	if #set < 2 then
		if single ~= 0 then return single end
		return fields.learnedFieldOf(ws, file, classIndex, name)
	end
	merging[guard] = true
	-- The primary source's declaration wins. Later files contribute only fields the primary does
	-- not declare; if every source synthesizes the field, their answers are unioned.
	local declared, synthesized, count = 0, {}, 0
	for index = 1, #set do
		local source = set[index]
		local sourceRecord = ws.files[source.file]
		local sourceClass = sourceRecord and sourceRecord.skeleton.classes[source.class]
		-- A source row is only a witness for the class it names. A packed pair left over from a
		-- renumbered skeleton can point at another class, and its field would answer this one.
		if sourceClass ~= nil and sourceClass.name == className then
			local annotated = false
			for fieldIndex = 1, #sourceClass.fields do
				if sourceClass.fields[fieldIndex].name == name then annotated = true; break end
			end
			local value = query.get(ws, query.Q_FIELD, source.file,
				source.class * 16777216 + fieldId)
			if value ~= 0 then
				if annotated and declared == 0 then declared = value end
				if not annotated then count = count + 1; synthesized[count] = value end
			end
		end
	end
	merging[guard] = nil
	if declared ~= 0 then return declared end
	if count == 0 then return fields.learnedFieldOf(ws, file, classIndex, name) end
	if count == 1 then return assert(synthesized[1]) end
	return ws.store:union(synthesized, count)
end

--- A field of a class application: `Box<T>` read as `Box<2>` holds its written arguments where the
--- declaration names its parameters, so a method's `---@return T` is the instance's argument.
---@param ws lye.sig.Workspace
---@param base integer the class application the field is read from
---@param id integer the field's type as the declaration writes it
---@param store lye.types.Store the store `base` was read through
---@return integer
function fields.instanceField(ws, base, id, store)
	if id == 0 then return id end
	local declaration = store:declOf(base)
	local params = declaration ~= 0 and store:declParamsOf(declaration) or nil
	if not params or #params == 0 then return id end
	local argCount = store:vecCount(1, base)
	local sourceFile, classIndex = fields.sourceOf(ws, base, store)
	local record = sourceFile ~= 0 and ws.files[sourceFile] or nil
	local classRecord = record and record.skeleton and record.skeleton.classes[classIndex] or nil
	local genericRecords = classRecord and classRecord.generics or nil
	local bindings
	for index = 1, #params do
		local argument = index <= argCount and store:vecAt(1, base, index) or 0
		if argument == 0 and genericRecords ~= nil and genericRecords[index] ~= nil then
			local generic = genericRecords[index]
			local text = generic.defaultText or generic.constraintText
			if text ~= nil and text ~= "" then
				argument = signatureState.get("init").parseTypeTextQuiet(ws, sourceFile, text, 0) or 0
			end
		end
		-- An unconstrained parameter with no default stays the written generic: substituting
		-- `unknown` for it made a bare `Registration` reject a concrete Service value.
		if argument ~= 0 then
			bindings = bindings or {}
			bindings[store:nameText(params[index])] = argument
		end
	end
	if not bindings then return id end
	return store:substitute(id, bindings)
end

--- A class member read through a declaration index. `file` and `classIndex` name a class in a
--- skeleton; the answer comes from the whole declaration set of that class name, never from a
--- numeric type id whose meaning compaction can change.
---@param ws lye.sig.Workspace
---@param file integer
---@param class integer
---@param name string
---@return integer
function fields.fieldOf(ws, file, class, name)
	-- A declaration index answers through its file; anything else is a class type id. The index
	-- is checked first so a small id that happens to name a row cannot be read as another class's
	-- index after compaction renumbers it.
	local record = ws.files[file]
	if record and not record.removed and class >= 1 and class <= #record.skeleton.classes then
		local contextual = query.hasContext(ws)
		local nameId
		if not contextual and ws.fieldMemo ~= nil then
			nameId = ws.store:nameId(name)
			local cached = fieldMemoGet(ws, ws.fieldMemo, file, class, nameId)
			if cached ~= nil then return cached end
		end
		local value = mergedField(ws, file, class, name)
		if not contextual then
			local kind = value ~= 0 and ws.store:kindOf(value) or 0
			if kind ~= types.KIND.error and kind ~= types.KIND.unknown then
				nameId = nameId or ws.store:nameId(name)
				fieldMemoPut(ws, file, class, nameId, value)
			end
		end
		return value
	end
	return fields.fieldOfId(ws, file, class, name)
end

--- The answer a lazy class row's unresolved field slot gets: the field read through the
--- declaration set, as an eager binding would have stored it.
---@param ws lye.sig.Workspace
---@param file integer
---@param class integer
---@param name string
---@return integer
local function resolveLazyField(ws, file, class, name)
	local id = fields.fieldOf(ws, file, class, name)
	if id ~= 0 then return id end
	return ws.store:anyType()
end

require("lye-types.store").setFieldResolver(
	resolveLazyField --[[@as fun(owner: table<unknown, unknown>, file: integer, class: integer, name: string): integer]])

--- A class member read through a class type id. The id is resolved to its declaration first; an
--- unregistered id answers from the store's own shape.
---@param ws lye.sig.Workspace
---@param file integer?
---@param classId integer
---@param name string
---@return integer
function fields.fieldOfId(ws, file, classId, name)
	-- The prelude snapshot's own binding is authoritative: a definition source that restates
	-- the name cannot answer fields the prelude declares, and its own restated fields are
	-- ignored (the identity is the prelude declaration).
	if ws.store:kindOf(classId) == types.KIND.class
		and not require("lye-types.store").declIsOwned(ws.store, ws.store:declOf(classId)) then
		local held = ws.store:fieldOf(classId, name)
		if held then return held end
	end
	local sourceFile, sourceClass = fields.sourceOf(ws, classId, ws.store)
	if sourceFile ~= 0 then return fields.fieldOf(ws, sourceFile, sourceClass, name) end
	local found = ws.store:fieldOf(classId, name)
	if found then return found end
	local className = ws.store:kindOf(classId) == types.KIND.class
		and ws.store:textOf(classId) or nil
	if className and (className == "ffi.namespace" or className:match("^ffi%.namespace%*?$")) then
		return signatureState.get("ffi").namespaceField(ws, 0, name)
	end
	return 0
end

--- Values written to `name` from other files through a value imported from this module:
--- `Methods.union = union` in `build.lua` lands on the exported `store.Methods` table. The
--- workspace indexes those writes by (module, field path), so the merge is a lookup.
---@param ws lye.sig.Workspace
---@param file integer
---@param tableIndex integer
---@param name string
---@return integer[]?
local function importedMembers(ws, file, tableIndex, name)
	query.get(ws, query.I_IMPORT, 0, 0)
	local record = ws.files[file]
	if record == nil then return nil end
	local paths = record.exportPaths
	local path = paths and paths[tableIndex]
	if path == nil then return nil end
	local recordPath = record.canonicalPath
	---@return {file: integer, owner: integer, expr: integer}[]?
	local function collected()
		local byPath = ws.importWrites[recordPath]
		local byField = byPath and byPath[path]
		return byField and byField[name]
	end
	local list = collected()
	if list == nil or #list == 0 then
		-- A writer the session has not loaded: the index names the exact file that writes this
		-- (module, export path, field), so only that file is parsed. Its real import writes decide
		-- whether it is a provider; a text false positive cannot invent a member.
		local writers = fields.importWriters(ws, recordPath, path, name)
		if writers ~= nil and #writers > 0 then
			if fields.loadWriterFiles(ws, writers) then list = collected() end
		end
	end
	if not list or #list == 0 then return nil end
	local soft = signatureState.get("soft")
	local members = {}
	for index = 1, #list do
		local id = soft.eval(ws, list[index].file, list[index].owner, list[index].expr)
		if id ~= 0 then members[#members + 1] = id end
	end
	return #members > 0 and members or nil
end

---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number
---@return integer
-- Whether some other file writes into the table at this export path (or a table nested in it).
-- Nested constructors nothing extends keep their structural shape.
---@param ws lye.sig.Workspace
---@param record lye.sig.File
---@param path string
---@return boolean
local function exportedExtension(ws, record, path)
	query.get(ws, query.I_IMPORT, 0, 0)
	local byPath = ws.importWrites[record.canonicalPath]
	if byPath == nil then return false end
	for written in pairs(byPath) do
		if written == path or written:sub(1, #path + 1) == path .. "\0" then return true end
	end
	return false
end

---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number
---@return integer
local function computeTableField(ws, file, subKey)
	query.get(ws, query.I_MODULE, file, 0)
	query.get(ws, query.I_CLASSFIELDS, 0, 0)
	local tableIndex = math.floor(subKey / 16777216)
	local name = ws.store:nameText(subKey - tableIndex * 16777216)
	local record = ws.files[file]
	if record == nil then return 0 end
	local tableRecord = record.skeleton.tables[tableIndex]
	if not tableRecord then return 0 end
	-- A table constructor nested at a constant key inside the module's export value
	-- (`utils.stdmt = { Set = { … } }`) is a table at that path: the field names it, and writes
	-- from other files keyed by that path (`set.lua`'s `Set.values = …`) merge into it. Only a
	-- path some other file writes to is promoted, here or deeper: a nested constructor nothing
	-- extends keeps the structural shape it had, so its closed field set does not start rejecting
	-- values built elsewhere.
	local exportPath = tableRecord.exportPath
	if exportPath ~= nil and record.exportPathIndex ~= nil then
		local childPath = exportPath == "" and name or (exportPath .. "\0" .. name)
		local childIndex = record.exportPathIndex[childPath]
		if childIndex ~= nil then
			local child = record.skeleton.tables[childIndex]
			if child ~= nil and child.exportPath == childPath and exportedExtension(ws, record, childPath) then
				return fields.tableShapeOf(ws, file, childIndex)
			end
		end
	end
	local enumFields = tableRecord.enumWriteFields and tableRecord.enumWriteFields[name]
	if enumFields ~= nil then
		-- The field holds an `---@enum` table: its members are the enum's literal values.
		local fields = {}
		for field, literal in pairs(enumFields) do
			local held
			local number, suffix = require("lye-lexer.number").parse(literal)
			if number ~= nil then
				held = ws.store:numberLiteral(number, literal)
			elseif suffix ~= nil then
				held = signatureState.get("init").typeOfText(ws, file, "ffi.cnum*")
			else
				local text = literal:match('^"(.*)"$') or literal:match("^'(.*)'$")
				if text ~= nil then held = ws.store:stringLiteral(text) end
			end
			if held ~= nil then fields[field] = held end
		end
		if next(fields) ~= nil then return objectFields(ws.store, fields) end
	end
	if name == "__index" then
		query.get(ws, query.Q_DECLS, file, 0)
		local localName = tableRecord.name:match("([^%.]+)$")
		for classIndex = 1, #record.skeleton.classes do
			local class = record.skeleton.classes[classIndex]
			local className = class.name:match("([^%.]+)$")
			if (class.name == tableRecord.name or className == localName) and record.classId[classIndex] then
				return record.classId[classIndex]
			end
		end
	end
	local soft = signatureState.get("soft")
	local exprFn = tableRecord.functionIndex or 0
	-- Only a table a `---@class` block describes carries a class's field optionality rule:
	-- a conditional write on a plain module table is ordinary data, not a class promise.
	local classTable = false
	local skeletonTable = record.skeleton
	local localCount = columns.fileLocalCount(skeletonTable)
	for classIndex = 1, #skeletonTable.classes do
		local annotated = skeletonTable.classes[classIndex].annotatedLocal
		if annotated and annotated <= localCount
			and columns.fileLocalName(skeletonTable, annotated) == tableRecord.name then
			classTable = true
			break
		end
	end
	local members, sawNil = {}, false
	local learnedOnly = false
	-- A field holding a function (literal or a reference to one) has exactly one signature
	-- answer: Q_SIG of that function. Building a function type from the body here would bypass
	-- the cast/return inference path and create a second, order-dependent signature.
	for index = 1, #tableRecord.fields do
		if tableRecord.fields[index] == name then
			local expr = tableRecord.fieldExprs and tableRecord.fieldExprs[index]
			if expr then
				local fn = soft.referenceFunction(ws, file, exprFn, expr)
				if fn ~= 0 then return fn end
			end
		end
	end
	for index = 1, #tableRecord.writes do
		if tableRecord.writes[index] == name then
			local expr = tableRecord.writeExprs and tableRecord.writeExprs[index]
			if expr then
				local fn = soft.referenceFunction(ws, file, exprFn, expr)
				if fn ~= 0 then return fn end
			end
		end
	end
	for index = 1, #tableRecord.fields do
		if tableRecord.fields[index] == name then
			local expr = tableRecord.fieldExprs and tableRecord.fieldExprs[index]
			if expr then
				if soft.exprKind(ws, file, expr, 1) == require("lye-skeleton.expr").EXPR.nilLiteral then sawNil = true
				else members[#members + 1] = soft.eval(ws, file, exprFn, expr) end
			end
		end
	end
	for index = 1, #tableRecord.writes do
		if tableRecord.writes[index] == name then
			learnedOnly = tableRecord.writeLearned and tableRecord.writeLearned[index] or false
			if (tableRecord.writeNil and tableRecord.writeNil[index])
				or (classTable and tableRecord.writeConditional and tableRecord.writeConditional[index]) then
				sawNil = true
			end
			local expr = tableRecord.writeExprs[index]
			local writtenType = tableRecord.writeTypes and tableRecord.writeTypes[index]
			if writtenType and writtenType ~= "" then
				local parsed = signatureState.get("context").parseFileText(ws, file, writtenType)
				if parsed then members[#members + 1] = parsed end
			elseif expr then
				if soft.exprKind(ws, file, expr, 1) == require("lye-skeleton.expr").EXPR.nilLiteral then sawNil = true
				else members[#members + 1] = soft.eval(ws, file, exprFn, expr) end
			end
		end
	end
	local imported = importedMembers(ws, file, tableIndex, name)
	if imported then
		for index = 1, #imported do members[#members + 1] = imported[index] end
	end
	-- A method written on the module table is a Q_SIG callable with its predicate side data.
	-- If the write pass produced a plain function type, the signature is the canonical value:
	-- rebuilding it here would drop `---@return value is T` predicates.
	do
		local tableBase = tableRecord.name:match("([^%.]+)$") or tableRecord.name
		local skel = record.skeleton
		local methods = skel.methodOwnerIndex
		if methods == nil then
			-- Index every method once per skeleton: the full owner spelling and its marker-free
			-- base both key the short name. Iterating in reverse keeps the lowest function index,
			-- which is the first match the linear scan returned.
			---@type lye.skeleton.MethodOwnerIndex
			local built = { byOwner = {}, byBase = {} }
			for fnIndex = #skel.functions, 1, -1 do
				local fnRecord = skel.functions[fnIndex]
				if fnRecord ~= nil then
					local owner = fnRecord.className
					local short = fnRecord.name and fnRecord.name:match("[.:]([^.:]+)$")
					if owner and short then
						local ownerBase = ownerBaseOf(owner)
						local heldOwner = built.byOwner[owner]
						---@type table<string, integer>
						local byOwner = heldOwner or {}
						if heldOwner == nil then built.byOwner[owner] = byOwner end
						byOwner[short] = fnIndex
						if ownerBase ~= nil then
							local heldBase = built.byBase[ownerBase]
							---@type table<string, integer>
							local byBase = heldBase or {}
							if heldBase == nil then built.byBase[ownerBase] = byBase end
							byBase[short] = fnIndex
						end
					end
				end
			end
			methods = built
			skel.methodOwnerIndex = methods
		end
		local byOwnerHit = methods.byOwner[tableRecord.name]
		local byBaseHit = methods.byBase[tableBase]
		local ownerIndex = byOwnerHit and byOwnerHit[name]
		local baseIndex = byBaseHit and byBaseHit[name]
		local hit = ownerIndex or baseIndex
		if ownerIndex and baseIndex and baseIndex < ownerIndex then hit = baseIndex end
		if hit ~= nil then return query.get(ws, query.Q_SIG, file, hit) end
	end
	if #members == 0 then
		if sawNil then return ws.store:nilType() end
		local localName = tableRecord.name:match("([^%.]+)$")
		for classIndex = 1, #record.skeleton.classes do
			local class = record.skeleton.classes[classIndex]
			local className = class.name:match("([^%.]+)$")
			if class.name == tableRecord.name or className == localName then
				local found, sawWriteNil = {}, false
				for writeIndex = 1, #class.selfWrites do
					local write = class.selfWrites[writeIndex]
					if write.field == name then
						if write.expr and soft.exprKind(ws, file, write.expr, 1) == require("lye-skeleton.expr").EXPR.nilLiteral then
							sawWriteNil = true
						elseif write.expr then
							touchBody(ws, file, write.functionIndex)
							found[#found + 1] = soft.eval(ws, file, write.functionIndex, write.expr)
						end
					end
				end
				if #found > 0 then
					found[#found + 1] = ws.store:nilType()
					return ws.store:widenLiterals(ws.store:union(found, #(found)))
				elseif sawWriteNil then return ws.store:nilType() end
			end
		end
		local tableBase = tableRecord.name:match("([^%.]+)$") or tableRecord.name
		for fnIndex = 1, #record.skeleton.functions do
			local fnRecord = record.skeleton.functions[fnIndex]
			local owner = fnRecord.className
			local ownerBase = ownerBaseOf(owner)
			if owner and fnRecord.name and (owner == tableRecord.name or ownerBase == tableBase) then
				local last = fnRecord.name:match("[.:]([^.:]+)$")
				if last == name then return query.get(ws, query.Q_SIG, file, fnIndex) end
			end
		end
		return 0
	end
	if sawNil and #members == 0 then return ws.store:nilType() end
	if sawNil then members[#members + 1] = ws.store:nilType() end
	-- A learned field is not a declared one: a value built before the write (an alias, or a
	-- table a closure wrote later) may not have it, so the read is optional. A direct write in
	-- the table's declaring scope stays definite.
	if learnedOnly and #members > 0 then
		members[#members + 1] = ws.store:nilType()
	end
	local joined = ws.store:union(members, #(members))
	-- An `---@enum` table's members are its literal values: the enum annotation's union names
	-- them, and widening them to `number` loses the keys the enum is used to index.
	if tableRecord.enum ~= nil or (tableRecord.enumWriteFields and tableRecord.enumWriteFields[name]) then
		return joined
	end
	return ws.store:widenLiterals(joined)
end

query.register(query.Q_TFIELD, computeTableField, true)

---@param ws lye.sig.Workspace
---@param file integer
---@param tableIndex integer
---@param name string
---@return integer
function fields.tableFieldOf(ws, file, tableIndex, name)
	return query.get(ws, query.Q_TFIELD, file, tableIndex * 16777216 + ws.store:nameId(name))
end
--- The shape a table record describes: its literal fields and its syntactic writes, sorted and
--- definite. Used for a constructor local whose fields were written in its own scope.
---@param ws lye.sig.Workspace
---@param file integer
---@param tableIndex integer
---@return integer
function fields.tableShapeOf(ws, file, tableIndex)
	local record = ws.files[file]
	local tableRecord = record and record.skeleton and record.skeleton.tables[tableIndex]
	if not tableRecord then return 0 end
	local names, seen = {}, {}
	for _, name in ipairs(tableRecord.fields) do
		if name ~= "__index" and not seen[name] then seen[name] = true; names[#names + 1] = name end
	end
	for _, name in ipairs(tableRecord.writes) do
		if name ~= "__index" and not seen[name] then seen[name] = true; names[#names + 1] = name end
	end
	if #names == 0 then return 0 end
	-- A shape is interned by field order when the prelude is encoded; run the generator twice and
	-- the same fields must serialize the same way, so the names are ordered before the object.
	local shape = {}
	for index = 1, #names do
		local id = fields.tableFieldOf(ws, file, tableIndex, names[index])
		if id ~= 0 then shape[names[index]] = id end
	end
	-- Fields other files write into this exported table (`set.lua`'s `Set.values = …`): the
	-- record is the table at its export path, so its shape carries them. Their values are `any`
	-- here: evaluating a writer's expression while the target's export is computed would make
	-- the two modules' exports depend on each other (`Set.union`'s body reads `Set`).
	if tableRecord.exportPath ~= nil and record.exportPathIndex ~= nil then
		query.get(ws, query.I_IMPORT, 0, 0)
		local byPath = ws.importWrites[record.canonicalPath]
		local byField = byPath and byPath[tableRecord.exportPath]
		if byField ~= nil then
			for name in pairs(byField) do
				if name ~= "__index" and shape[name] == nil then
					shape[name] = ws.store:anyType()
				end
			end
		end
	end
	if next(shape) == nil then return 0 end
	return objectFields(ws.store, shape)
end





-- Learned fields: a class's own values may carry fields its declarations do not promise. The
-- skeleton records every `base.name = value` through a function-local base in the writing
-- function's slice; `Q_LEARNED` soft-evaluates the bases of a class's declaring files and joins
-- the values of the writes whose base is the class. The answer is a query of the sources alone,
-- so no check order can change what a read sees.

--- Scratch pair for joining two values; `store:union` never re-enters a query.
local learnedPair = {}

---@param constructors integer[]
---@param fn integer
---@return boolean
local function isConstructor(constructors, fn)
	for index = 1, #constructors do
		if constructors[index] == fn then return true end
	end
	return false
end

--- Whether a written type starts with the class's name. The text is compared by spelling, not
--- parsed: this classification is read from the skeleton and must not resolve fields itself.
---@param text string?
---@param className string
---@return boolean
local function typeTextNamesClass(text, className)
	if type(text) ~= "string" then return false end
	local written = text:match("^%s*([%w_%.:%-]+)")
	if written == nil then return false end
	local short = className:match("([^%.]+)$") or className
	return written == className or written == short
end

--- Whether an expression in `root` names the class table a class record was built on.
---@param ws lye.sig.Workspace
---@param file integer
---@param root integer
---@param node integer
---@param classLocal integer?
---@param className string
---@return boolean
local function expressionNamesClassTable(ws, file, root, node, classLocal, className)
	local kind = soft.exprKind(ws, file, root, node)
	if kind == soft.EXPR.name then
		local ref = soft.exprRef(ws, file, root, node)
		if ref == soft.REF.moduleLocal then
			return classLocal ~= nil and soft.exprRefIndex(ws, file, root, node) == classLocal
		elseif ref == soft.REF.global then
			return typeTextNamesClass(soft.exprText(ws, file, root, node), className)
		end
		return false
	end
	if kind == soft.EXPR.setmetatable then
		-- `setmetatable({...}, C)`: the metatable names the class table. A setmetatable node
		-- keeps its two arguments as children, not as a call list.
		local second = soft.exprChild(ws, file, root, node, "b")
		return second ~= 0 and expressionNamesClassTable(ws, file, root, second, classLocal, className)
	end
	return false
end

--- The written annotation a base name carries, from a module local, a function local or a
--- parameter. Skeleton columns only; no query is entered.
---@param ws lye.sig.Workspace
---@param file integer
---@param fn integer
---@param ref integer
---@param refIndex integer
---@param refFunc integer
---@return string?
local function baseAnnotation(ws, file, fn, ref, refIndex, refFunc)
	local record = ws.files[file]
	if record == nil then return nil end
	local skeleton = record.skeleton
	if ref == soft.REF.moduleLocal then
		if refIndex >= 1 and refIndex <= columns.fileLocalCount(skeleton) then
			return columns.fileLocalAnnotation(skeleton, refIndex)
		end
		return nil
	end
	local declaring = refFunc ~= 0 and refFunc or fn
	local record = skeleton.functions[declaring]
	if record == nil then return nil end
	if ref == soft.REF.functionLocal then
		if refIndex >= 1 and refIndex <= columns.localCount(record) then
			return columns.localAnnotation(record, refIndex)
		end
		return nil
	end
	if ref == soft.REF.param then
		if refIndex >= 1 and refIndex <= columns.paramCount(record) then
			return columns.paramTypeText(record, refIndex)
		end
	end
	return nil
end

--- Whether the base of one write is the class `className` from the writer's skeleton alone.
--- A method receiver, a class table local, a constructor local built from that table, and a
--- `---@type`/`---@param` naming the class are all content facts. An unclassified base returns
--- false; the caller may still try the soft evaluator outside the class's own component.
---@param ws lye.sig.Workspace
---@param source integer
---@param fn integer
---@param root integer
---@param sourceClassIndex integer
---@param className string
---@return boolean
local function baseIsClass(ws, source, fn, root, sourceClassIndex, className)
	local record = ws.files[source]
	if record == nil then return false end
	local skeleton = record.skeleton
	local class = skeleton.classes[sourceClassIndex]
	local fnRecord = skeleton.functions[fn]
	if class == nil or fnRecord == nil then return false end
	local kind = soft.exprKind(ws, source, root, 1)
	if kind ~= soft.EXPR.name then
		return false
	end
	local ref = soft.exprRef(ws, source, root, 1)
	local text = soft.exprText(ws, source, root, 1)
	if ref == soft.REF.self or (ref == soft.REF.param and text == "self") then
		local classLocal = class.annotatedLocal or class.ownerLocal
		local owner = columns.ownerLocal(fnRecord)
		if fnRecord.isMethod and classLocal ~= nil and owner ~= 0 and owner == classLocal then
			return true
		end
		return fnRecord.className ~= nil and typeTextNamesClass(fnRecord.className, className)
	end
	local refIndex = soft.exprRefIndex(ws, source, root, 1)
	local refFunc = soft.exprRefFunc(ws, source, root, 1)
	local annotated = baseAnnotation(ws, source, fn, ref, refIndex, refFunc)
	if typeTextNamesClass(annotated, className) then return true end
	local classLocal = class.annotatedLocal or class.ownerLocal
	if ref == soft.REF.moduleLocal and classLocal ~= nil and refIndex == classLocal then
		return true
	end
	if ref == soft.REF.global and typeTextNamesClass(text, className) then return true end
	if ref == soft.REF.functionLocal then
		local declaring = refFunc ~= 0 and refFunc or fn
		local record = skeleton.functions[declaring]
		if record ~= nil and refIndex >= 1 and refIndex <= columns.localCount(record) then
			local init = columns.localInit(record, refIndex)
			if init ~= nil then
				local kindAtInit = soft.exprKind(ws, source, init, 1)
				if kindAtInit == soft.EXPR.name and expressionNamesClassTable(ws, source, init, 1, classLocal, className) then
					return true
				end
				if kindAtInit == soft.EXPR.setmetatable then
					local second = soft.exprChild(ws, source, init, 1, "b")
					if second ~= 0 and expressionNamesClassTable(ws, source, init, second, classLocal, className) then
						return true
					end
				end
			end
		end
	end
	return false
end

--- Join the values one file's candidate writes of `name` give the class `target`/`targetClass`.
---@param ws lye.sig.Workspace
---@param target integer canonical declaring file of the class
---@param targetClass integer canonical class index
---@param name string
---@param source integer file whose writes are read
---@param sourceClass integer the class's index in `source`, whose constructors write definitely
---@param joined integer value joined so far, 0 when none
---@param optional boolean whether a write outside a constructor was joined
---@return integer joined
---@return boolean optional
local function joinLearnedWrites(ws, target, targetClass, name, source, sourceClass, joined, optional)
	query.get(ws, query.I_LEARNED, source, 0)
	-- The self-written field names themselves: a body edit that renames one moves the class's
	-- learned input, and this answer (which names exist) must recompute with it.
	query.get(ws, query.I_LEARNED, source, sourceClass)
	local sourceRecord = ws.files[source]
	if sourceRecord == nil then return joined, optional end
	local skeleton = sourceRecord.skeleton
	local strings = skeleton.strings
	local functions = skeleton.functions
	local sourceClassRecord = skeleton.classes[sourceClass]
	if sourceClassRecord == nil then return joined, optional end
	local constructors = sourceClassRecord.constructorIndex
	local store = ws.store
	local targetRecord = ws.files[target]
	local targetClassRecord = targetRecord and targetRecord.skeleton.classes[targetClass] or nil
	if targetClassRecord == nil then return joined, optional end
	local className = targetClassRecord.name
	for fn = 1, #functions do
		local fnRecord = functions[fn]
		if fnRecord ~= nil then
			for at = 1, columns.fieldWriteCount(fnRecord) do
				if strings[columns.fieldWriteName(fnRecord, at)] == name then
					local baseRoot = columns.fieldWriteBase(fnRecord, at)
					local classified = baseIsClass(ws, source, fn, baseRoot, sourceClass, className)
					if classified then
						local value
						local typeText = columns.fieldWriteType(fnRecord, at)
						if typeText then
							value = context.parseFileText(ws, source, typeText, fnRecord.start, fnRecord.start)
								or store:unknownType()
						else
							value = soft.eval(ws, source, fn, columns.fieldWriteValue(fnRecord, at))
						end
						if store:kindOf(value) ~= types.KIND["nil"] then
							value = store:widenLiterals(value)
							if joined == 0 then
								joined = value
							else
								learnedPair[1], learnedPair[2] = joined, value
								joined = store:union(learnedPair, 2)
							end
							if not isConstructor(constructors, fn) then optional = true end
						end
					else
						-- An unclassified base keeps the old soft evaluator, but only outside the
						-- class field component the current reader is in. Evaluating a base inside
						-- that component can observe a cut cycle and drop a write in one query order;
						-- skipping it is deterministic for every process.
						local strata = signatureState.get("strata")
						local built = strata.current(ws)
						local readerComponent = query.readerComponent()
						local insideClass = false
						if built ~= nil and readerComponent ~= 0 then
							local component = strata.componentOf(built, query.Q_FIELD, target,
								targetClass * PACK + ws.store:nameId(name))
							insideClass = component ~= 0 and component == readerComponent
						end
						if not insideClass then
							local base = soft.eval(ws, source, fn, baseRoot)
							base = store:nonNil(base) or base
							if store:kindOf(base) == types.KIND.class then
								local baseFile, baseClass = fields.sourceOf(ws, base, store)
								if baseFile == target and baseClass == targetClass then
									local value
									local typeText = columns.fieldWriteType(fnRecord, at)
									if typeText then
										value = context.parseFileText(ws, source, typeText, fnRecord.start, fnRecord.start)
											or store:unknownType()
									else
										value = soft.eval(ws, source, fn, columns.fieldWriteValue(fnRecord, at))
									end
									if store:kindOf(value) ~= types.KIND["nil"] then
										value = store:widenLiterals(value)
										if joined == 0 then
											joined = value
										else
											learnedPair[1], learnedPair[2] = joined, value
											joined = store:union(learnedPair, 2)
										end
										if not isConstructor(constructors, fn) then optional = true end
									end
								end
							end
						end
					end
				end
			end
		end
	end
	return joined, optional
end

--- `Q_LEARNED`: the learned type of one field of a canonical class (the declaration `sourceOf`
--- names). A name-keyed class reads every declaring file of its set, in set order; a synthesized
--- class reads its own file. A write outside one of the class's constructors may run after a
--- value is built, so the field is optional unless every write is a constructor's. A class whose
--- `__newindex` is a function computes writes, so it does not learn.
---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number class index * 2^24 + field name id
---@return integer
local function computeLearned(ws, file, subKey)
	local classIndex = math.floor(subKey / 16777216)
	local name = ws.store:nameText(subKey - classIndex * 16777216)
	local record = ws.files[file]
	local class = record and record.skeleton.classes[classIndex]
	if name == nil or record == nil or class == nil then return 0 end
	local newindex = fields.fieldOf(ws, file, classIndex, "__newindex")
	if newindex ~= 0 and ws.store:kindOf(newindex) == types.KIND.fn then return 0 end
	local joined, optional = 0, false
	local set = (class.declaredBy == "annotation" or class.annotatedLocal ~= nil)
		and fields.classSet(ws, class.name) or nil
	if set ~= nil and #set > 0 then
		for index = 1, #set do
			local source = set[index]
			local repeated = false
			if source ~= nil then
				for earlier = 1, index - 1 do
					local earlierSource = set[earlier]
					if earlierSource ~= nil and earlierSource.file == source.file then repeated = true; break end
				end
				if not repeated then
					joined, optional = joinLearnedWrites(ws, file, classIndex, name, source.file,
						source.class, joined, optional)
				end
			end
		end
	else
		joined, optional = joinLearnedWrites(ws, file, classIndex, name, file, classIndex, joined, optional)
	end
	if joined == 0 or not optional then return joined end
	learnedPair[1], learnedPair[2] = joined, ws.store:nilType()
	return ws.store:union(learnedPair, 2)
end

query.register(query.Q_LEARNED, computeLearned, true)

--- The learned type of a field no declaration of the class gives, 0 when none. `file` and
--- `classIndex` name any declaration of the class; the query is keyed by the canonical one.
--- A metamethod name is never learned.
---@param ws lye.sig.Workspace
---@param file integer
---@param classIndex integer
---@param name string
---@return integer
function fields.learnedFieldOf(ws, file, classIndex, name)
	if name:byte(1) == 95 and name:byte(2) == 95 then return 0 end
	local record = ws.files[file]
	if record == nil then return 0 end
	local class = record.skeleton.classes[classIndex]
	if class == nil then return 0 end
	if class.declaredBy == "annotation" or class.annotatedLocal ~= nil then
		local primary = fields.classSet(ws, class.name)[1]
		if primary ~= nil then file, classIndex = primary.file, primary.class end
	end
	return query.get(ws, query.Q_LEARNED, file, classIndex * 16777216 + ws.store:nameId(name))
end

--- The field names a class presents to iteration (`pairs`, display, persistence): the declared
--- shape plus the fields it learns from its table and its own writes, and its methods. The
--- kernel row keeps the declared shape only, so an iteration consumer asks here and resolves
--- each name through Q_FIELD.
---@param ws lye.sig.Workspace
---@param file integer
---@param classIndex integer
---@return string[]
function fields.classFieldNames(ws, file, classIndex)
	local record = ws.files[file]
	if record == nil then return {} end
	local skeleton = record.skeleton
	local class = skeleton.classes[classIndex]
	if class == nil then return {} end
	local names, seen = {}, {}
	---@param name string
	local function add(name)
		if name and name ~= "" and not seen[name] then
			seen[name] = true
			names[#names + 1] = name
		end
	end
	for index = 1, #class.fields do add(class.fields[index].name) end
	for index = 1, #class.selfWrites do add(class.selfWrites[index].field) end
	local localName = class.name:match("([^%.]+)$")
	local tableIndex = record.tableByName[class.name] or record.tableByName[localName]
	if class.annotatedLocal then
		local annotatedLocal = class.annotatedLocal
		if annotatedLocal <= columns.fileLocalCount(skeleton) then
			local annotatedTable = record.tableByName[columns.fileLocalName(skeleton, annotatedLocal)]
			if annotatedTable then tableIndex = annotatedTable end
		end
	end
	if tableIndex then
		local tableRecord = skeleton.tables[tableIndex]
		if tableRecord then
			for index = 1, #tableRecord.fields do add(tableRecord.fields[index]) end
			for index = 1, #tableRecord.writes do add(tableRecord.writes[index]) end
		end
	end
	local classPlain = class.name:gsub("%*+$", "")
	local classBase = classPlain:match("([^%.]+)$") or classPlain
	local classRoot = classBase:gsub("lib$", "")
	for index = 1, #skeleton.functions do
		local fnRecord = skeleton.functions[index]
		if fnRecord ~= nil then
			local owner = fnRecord.className
			if owner and fnRecord.name then
				local ownerPlain = owner:gsub("%*+$", "")
				local ownerBase = ownerPlain:match("([^%.]+)$") or ownerPlain
				local ownerRoot = ownerBase:gsub("lib$", "")
				if ownerPlain == classPlain or ownerBase == classBase
					or ownerRoot == classRoot or ownerPlain == classRoot then
					local shortName = fnRecord.name:match("[.:]([^.:]+)$")
					if shortName ~= nil then add(shortName) end
				end
			end
		end
	end
	-- A candidate write of this file names a learned field when the class answers for it.
	local strings = skeleton.strings
	for fn = 1, #skeleton.functions do
		local fnRecord = skeleton.functions[fn]
		if fnRecord ~= nil then
			for at = 1, columns.fieldWriteCount(fnRecord) do
				local name = strings[columns.fieldWriteName(fnRecord, at)]
				if name ~= nil and name ~= "" and not seen[name]
					and fields.fieldOf(ws, file, classIndex, name) ~= 0 then
					add(name)
				end
			end
		end
	end
	table.sort(names)
	return names
end


return fields

