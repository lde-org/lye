--[[
	Signature memo keys survive global compaction.

	`types.compact` renumbers the global name table: a name id held by a query memo key (or by a
	recorded dependency) becomes a different name or no name at all. A `Q_MODULE` key is a name id;
	`Q_FIELD`/`Q_TFIELD` keys are `index * 16777216 + nameId`. Recomputing after the renumber then
	reads `nameText(staleId)` as `nil` (module resolution concatenates it) or resolves the wrong
	module.

	The engine brackets `types.compact` with `beginNames`/`finishNames`: every name-bearing key is
	translated back to its text before the table moves, then re-interned afterwards. An entry whose
	text is already gone is dropped, and a dependency whose text is gone invalidates its owner so
	the owner's dependency list is rebuilt on its next compute.

	This module only rekeys memo tables and dependency triples. It never computes a query or
	changes a type value.
]]

local query = require("lye-signature.query")

---@class lye.sig.CompactApi
local compact = {}

local MODULE_KIND = query.Q_MODULE
local FIELD_KIND = query.Q_FIELD
local TFIELD_KIND = query.Q_TFIELD
local LEARNED_KIND = query.Q_LEARNED
local CLASSID_KIND = query.Q_CLASSID
local CLASSFIELDS_KIND = query.Q_CLASSFIELDS
local SELFFIELD_KIND = query.Q_SELFFIELD
local FIELD_SCALE = 16777216

--- Kinds whose key is, or embeds, a global name id. `Q_CLASSFIELDS` is keyed by name only for
--- its file-0 form (the declaration set's name); its per-file form is keyed by class index.
---@type table<integer, boolean>
local NAME_KEY_KINDS = {
	[MODULE_KIND] = true,
	[FIELD_KIND] = true,
	[TFIELD_KIND] = true,
	[LEARNED_KIND] = true,
	[CLASSID_KIND] = true,
	[CLASSFIELDS_KIND] = true,
	[SELFFIELD_KIND] = true,
}

-- Snapshot state for the compactions in flight, one per workspace. The engine begins every live
-- workspace before `types.compact` renumbers the names and finishes each one after it, so a
-- single shared snapshot would mix workspaces: a kind one workspace never queried has no memo
-- table in another, and rebuilding that key would index nil. A kernel error propagates and
-- leaves the tree unusable anyway, so no recovery path is kept for a missing finish.
---@class lye.sig.NameSnapshot
---@field kind integer[]
---@field file integer[]
---@field entry lye.sig.Entry[]
---@field index integer[]
---@field text string[]
---@field count integer
---@field depEntry lye.sig.Entry[]
---@field depAt integer[]
---@field depKind integer[]
---@field depFile integer[]
---@field depIndex integer[]
---@field depText string[]
---@field depCount integer

---@type table<lye.sig.Workspace, lye.sig.NameSnapshot>
local snapshots = {}

---@return lye.sig.NameSnapshot
local function newSnapshot()
	return {
		kind = {}, file = {}, entry = {}, index = {}, text = {}, count = 0,
		depEntry = {}, depAt = {}, depKind = {}, depFile = {}, depIndex = {}, depText = {},
		depCount = 0,
	}
end

---@param subKey integer
---@return integer index, integer nameId
local function splitFieldKey(subKey)
	local index = math.floor(subKey / FIELD_SCALE)
	return index, subKey - index * FIELD_SCALE
end

--- Whether a memo key of `kind` in `file` carries a global name id.
---@param kind integer
---@param file integer
---@return boolean
local function nameKeyed(kind, file)
	if kind == FIELD_KIND or kind == TFIELD_KIND or kind == LEARNED_KIND or kind == MODULE_KIND
		or kind == CLASSID_KIND or kind == SELFFIELD_KIND then
		return true
	end
	return kind == CLASSFIELDS_KIND and file == 0
end

--- The name text a key carries, or nil when the kind holds no name. A composite key also
--- returns its stable skeleton index.
---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey integer
---@return string? text
---@return integer? index
local function nameOf(ws, kind, file, subKey)
	if kind == MODULE_KIND or kind == CLASSID_KIND or kind == SELFFIELD_KIND then
		return ws.store:nameText(subKey)
	end
	if kind == CLASSFIELDS_KIND then
		if file ~= 0 then return nil end
		return ws.store:nameText(subKey)
	end
	if kind == FIELD_KIND or kind == TFIELD_KIND or kind == LEARNED_KIND then
		local index, nameId = splitFieldKey(subKey)
		return ws.store:nameText(nameId), index
	end
	return nil
end

---@param ws lye.sig.Workspace
---@param kind integer
---@param index integer
---@param text string
---@return integer
local function keyOf(ws, kind, index, text)
	local nameId = ws.store:nameId(text)
	if kind == MODULE_KIND or kind == CLASSID_KIND or kind == CLASSFIELDS_KIND
		or kind == SELFFIELD_KIND then
		return nameId
	end
	return index * FIELD_SCALE + nameId
end

--- Whether a recorded body dependency key carries a global name id. The engine's body records
--- keep the queries a check read; they live outside the memo, so the engine brackets their
--- entries with these helpers around the same `types.compact`.
---@param kind integer
---@param file integer
---@return boolean
function compact.isBodyNameKind(kind, file)
	return NAME_KEY_KINDS[kind] ~= nil and nameKeyed(kind, file)
end

--- The text a recorded body dependency names, before the table is renumbered.
---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param subKey integer
---@return string? text
---@return integer? index
function compact.bodyNameOf(ws, kind, file, subKey)
	return nameOf(ws, kind, file, subKey)
end

--- The key naming `text` for the same body dependency after the renumber.
---@param ws lye.sig.Workspace
---@param kind integer
---@param index integer
---@param text string
---@return integer
function compact.bodyKeyOf(ws, kind, index, text)
	return keyOf(ws, kind, index, text)
end

--- A dependency whose name is already gone cannot be validated; the owner must recompute and
--- record its dependencies again under the new name ids.
---@param ws lye.sig.Workspace
---@param entry lye.sig.Entry
---@return nil
local function invalidate(ws, entry)
	query.setEntryState(ws, entry, 0)
	query.setEntryVerifiedAt(ws, entry, 0)
	query.setEntryDepCount(ws, entry, 0)
	query.setEntryValue(ws, entry, 0)
	query.setEntryKey(ws, entry, 0)
end

--- Record every name-bearing memo key and dependency before the table is renumbered.
---@param ws lye.sig.Workspace
---@return nil
function compact.beginNames(ws)
	local snap = newSnapshot()
	snapshots[ws] = snap
	query.walkEntries(ws, function(kind, file, subKey, entry)
		if not NAME_KEY_KINDS[kind] then return end
		local text, index = nameOf(ws, kind, file, subKey)
		if text ~= nil then
			snap.count = snap.count + 1
			snap.kind[snap.count] = kind
			snap.file[snap.count] = file
			snap.entry[snap.count] = entry
			snap.index[snap.count] = index or 0
			snap.text[snap.count] = text
		end
	end)
	query.walkEntries(ws, function(kind, file, subKey, entry)
		local count = query.entryDepCount(ws, entry)
		for at = 0, count - 1 do
			local depKind, depFile, depSub = query.entryDependency(ws, entry, at)
			if NAME_KEY_KINDS[depKind] and nameKeyed(depKind, depFile) then
				local text, index = nameOf(ws, depKind, depFile, depSub)
				if text ~= nil then
					snap.depCount = snap.depCount + 1
					snap.depEntry[snap.depCount] = entry
					snap.depAt[snap.depCount] = at
					snap.depKind[snap.depCount] = depKind
					snap.depFile[snap.depCount] = depFile
					snap.depIndex[snap.depCount] = index or 0
					snap.depText[snap.depCount] = text
				else
					invalidate(ws, entry)
				end
			end
		end
	end)
end

-- The kernel's explicit check option, so tests fail on a workspace table that compaction does not
-- know about instead of answering from another row.
local TEST_SETUP = package.loaded["lye-lexer.testing.setup"]
local CHECK = TEST_SETUP ~= nil and (TEST_SETUP --[[@as { checkIds: boolean? }]]).checkIds == true

--- Workspace fields that hold global type or declaration ids outside the memo. `clear` fields
--- only cache an answer the next read rebuilds from the compacted store; the rest are rekeyed or
--- remapped through the maps `types.compact` returns. `classSourceIds`, `held` and the per-file
--- `classId`/`aliasId` arrays are registered holders the kernel rewrites in place.
---@type table<string, boolean>
local TYPE_ID_FIELDS = {
	classSource = true, classSources = true, classExtraFields = true,
	returnRowsByFunction = true, returnRowTypes = true, protectedRows = true, statusRows = true,
	checkCallMethods = true, ffiMetatype = true, ffiLoaded = true,
	declIds = true, held = true, heldHolder = true, holders = true, classSourceIds = true,
	errorCycle = true, errorUnknown = true, errorCapped = true, implicitAny = true,
	-- Component fixed-point answers keyed by unit; the entries are type ids. The cache is
	-- rebuilt when the strata epoch moves, so the compaction assertion only needs to know it is
	-- not a plain id-free index.
	unitState = true,
}

--- Workspace fields that hold no id in the global row or declaration space: file indexes, name
--- texts, revisions, configuration and lazily built indexes over them. A new field must be added
--- here or to `TYPE_ID_FIELDS`; the checked-mode assertion below enforces that.
---@type table<string, boolean>
local ID_FREE_FIELDS = {
	config = true, store = true, instance = true, instanceSuffix = true,
	persistedNamespace = true, classNamespace = true, cacheDir = true, revision = true,
	files = true, fileCount = true, fileByPath = true, typeIndex = true, typeNameIndex = true,
	importProviders = true, classProviders = true,
	providerLoadDepth = true, deferredImports = true, deferredRecomputeDepth = true,
	typeNameIndexScanned = true, ffiParsed = true, ffiNamespaces = true, ffiDeclared = true, ffiReports = true, ffiReported = true, ffiFindingSet = true, cdefIndex = true, prelude = true,
	diagnostics = true, memo = true, importWrites = true, removedPaths = true, inputEpoch = true,
	inputEpochs = true,
	classSourceValues = true, softWork = true, recorded = true,
	recordSeen = true, requireClosures = true, classDeclCache = true, private = true, diagVersion = true, diagVersionByFile = true,
	classTableLookup = true, statOf = true,
	frozen = true, ffiClosures = true, ffiWorkspaceCdefs = true,
	lintTextCache = true, packed = true, ffiDisabled = true, memoRows = true,
	unpersisted = true, unpersistedSet = true, packedSkeletonOnly = true,
	-- Derived declaration query keys; compaction renumbers decl and name ids, so the whole
	-- cache is dropped and rebuilt on the next read.
	classQueryKeys = true,
	-- File-index order for strata node ids; file indices and paths are not renamed by compaction.
	strataOrder = true, strataOrderCount = true,
}

--- Workspace fields a compaction drops outright. Their entries are keyed by name or type ids the
--- kernel renumbers; the next read rebuilds them. A new name-keyed cache must be listed here
--- (and cleared in `remapTypeCaches`/`finishNames`) instead of being called id-free.
---@type table<string, boolean>
local DROPPED_ON_COMPACT = {
	-- The static strata graph is keyed by `Q_FIELD`/`Q_TFIELD` node keys (classIndex * 2^24 +
	-- nameId). Compaction renumbers names, so every key it holds names another field; the graph
	-- is rebuilt from the compacted skeletons on the next query.
	strata = true, strataGraph = true,
	-- A generic application's re-entrancy guard, keyed by the base and argument type ids the
	-- substitution is interning. Compaction renumbers those ids, and no application is in flight
	-- across one, so the set is dropped and the next parse starts empty.
	activeGenericApplications = true,
	-- Parsed generic-parameter defaults are type ids keyed by file and function signature;
	-- compaction renumbers the ids, so the cache is dropped and rebuilt on the next read.
	genericDefaultsCache = true,
	-- Class-set entries carry interned name ids; name compaction renumbers ids, so the cache
	-- and its per-name input epochs are dropped and rebuilt on the next read.
	classSetCache = true, classSetInputs = true,
	-- Dense merged-field rows key field names by interned name id and hold global type ids
	-- as values, both renumbered by compaction.
	fieldMemo = true,
	-- What each class binding said when last built, keyed by class id and holding canonical keys;
	-- after a renumber the next rebuild of a class reports it changed, which is only conservative.
	classPrints = true,
}

---@param ws lye.sig.Workspace
---@return nil
local function checkRegistered(ws)
	for name in pairs(ws) do
		if not TYPE_ID_FIELDS[name] and not ID_FREE_FIELDS[name] and not DROPPED_ON_COMPACT[name] then
			error("signature compaction: workspace field " .. tostring(name) ..
				" is neither a type-id holder, declared id-free, nor dropped on compaction", 0)
		end
	end
end

--- Remap the declaration ids a workspace owns after the kernel renumbered declarations. Entries
--- whose declaration was collected are dropped; the owning rows no longer name them either.
---@param ws lye.sig.Workspace
---@param declMap table<integer, integer>
local function remapDeclIds(ws, declMap)
	local ids = ws.declIds
	local kept = 0
	for index = 1, #ids do
		local mapped = declMap[ids[index]]
		if mapped ~= nil then
			kept = kept + 1
			ids[kept] = mapped
		end
	end
	for index = kept + 1, #ids do ids[index] = nil end
end

--- Type-id caches outside the memo. Their keys and members are global row ids that
--- `types.compact` renumbers, so leaving them behind makes a lookup for one class answer with
--- another class's fields. Sources and rows are cheap to rebuild lazily; the entry tables are
--- rekeyed through the returned row map.
---@param ws lye.sig.Workspace
---@param rowMap table<integer, integer>?
---@param declMap table<integer, integer>?
local function remapTypeCaches(ws, rowMap, declMap)
	-- Name-to-id and file-to-id maps are rebuilt lazily; a stale id in either would name another
	-- class after the renumber.
	ws.ffiMetatype = {}
	ws.ffiLoaded = {}
	ws.classQueryKeys = {}
	ws.classSetCache = nil
	ws.classSetInputs = {}
	ws.fieldMemo = nil
	ws.classSource = {}
	ws.classSources = {}
	ws.returnRowTypes = nil
	ws.protectedRows = nil
	ws.statusRows = nil
	ws.checkCallMethods = nil
	ws.genericDefaultsCache = nil
	ws.classPrints = nil
	if rowMap ~= nil then
		local extraFields = ws.classExtraFields
		if extraFields ~= nil then
			ws.classExtraFields = {}
			for id, fields in pairs(extraFields) do
				local newId = rowMap[id]
				if newId then
					local mapped = {}
					for name, fieldId in pairs(fields) do
						local newField = rowMap[fieldId] or 0
						if newField ~= 0 then mapped[name] = newField end
					end
					ws.classExtraFields[newId] = mapped
				end
			end
		end
		local rowsByFunction = ws.returnRowsByFunction
		if rowsByFunction ~= nil then
			for _, byFn in pairs(rowsByFunction) do
				for fn, rows in pairs(byFn) do
					-- The rows are not a registered holder, so a member the kernel collected has
					-- no new id. A set with one is no longer an answer: it is dropped and the next
					-- read computes it again, where a zero would be read as a type id.
					local intact = true
					if rows then
						for rowIndex = 1, #rows do
							local row = rows[rowIndex]
							for position = 1, #row do
								local mapped = rowMap[row[position]  ]
								if mapped == nil then intact = false end
								row[position] = mapped or 0
							end
						end
					end
					if intact then byFn[fn --[[@as integer]] ] = rows else byFn[fn --[[@as integer]] ] = nil end
				end
			end
		end
		if declMap ~= nil then remapDeclIds(ws, declMap) end
	end
	if CHECK then checkRegistered(ws) end
end

--- Rebuild every name-bearing memo key and dependency from the text captured before compaction.
---@param ws lye.sig.Workspace
---@param rowMap table<integer, integer>?
---@param declMap table<integer, integer>?
---@return nil
function compact.finishNames(ws, rowMap, declMap)
	local snap = snapshots[ws]
	if snap == nil then return end
	snapshots[ws] = nil
	local snapIndex = {}
	for index = 1, snap.count do snapIndex[snap.entry[index]] = index end
	local rekey = {}
	query.walkEntries(ws, function(kind, file, subKey, entry)
		if not NAME_KEY_KINDS[kind] then return end
		local at = snapIndex[entry]
		local nextSubKey = nil
		if at ~= nil and snap.text[at] ~= nil then
			nextSubKey = keyOf(ws, kind, snap.index[at] --[[@as integer]], snap.text[at] --[[@as string]])
		end
		rekey[#rekey + 1] = {
			kind = kind, file = file, subKey = subKey, entry = entry, nextSubKey = nextSubKey,
		}
	end)
	for index = 1, #rekey do
		local held = rekey[index]
		query.memoRemove(ws, held.kind, held.file, held.subKey)
	end
	for index = 1, #rekey do
		local held = rekey[index]
		if held.nextSubKey ~= nil then
			query.memoPut(ws, held.kind, held.file, held.nextSubKey, held.entry)
		end
	end
	for index = 1, snap.depCount do
		local entry, at = snap.depEntry[index] --[[@as lye.sig.Entry]], snap.depAt[index] --[[@as integer]]
		query.setEntryDependencySub(ws, entry, at,
			keyOf(ws, snap.depKind[index] --[[@as integer]], snap.depIndex[index] --[[@as integer]], snap.depText[index] --[[@as string]]))
	end
	remapTypeCaches(ws, rowMap, declMap)
	-- The graph's node keys carry pre-compaction name ids. Drop it; the next query rebuilds it
	-- from the compacted skeletons.
	ws.strata, ws.strataGraph = nil, nil
	ws.activeGenericApplications = nil
end

return compact
