--[[
	Static strata for inferred queries, keyed per query key.

	The memo is order-independent only if an inferred query cannot read another inferred query in
	its own static component at runtime. Every inferred key (`Q_SIG`, `Q_RETURNS`, `Q_LOCAL`,
	`Q_TFIELD`, `Q_FIELD`) is a node of a graph built from skeletons alone. A read inside the
	reader's component answers the target's declaration-only value (when the declaration is
	complete) or `unknown`; every other read takes the dynamic path unchanged. Component values
	then depend only on input revisions, declaration-only answers and lower components, so they do
	not depend on evaluation order, laziness or memo state.

	The graph over-approximates on purpose (a name is resolved in its own file, a require is
	resolved syntactically, any call counts as an edge). An extra edge can only merge components,
	which loses precision, never order independence. `Q_EXPORT`/`Q_MODULE` are views computed on
	demand and have no node.
]]

local bit = require("bit")
local resolve = require("lye-resolve")
local exprKinds = require("lye-skeleton.expr")
local columns = require("lye-skeleton.columns")
local exprRead = require("lye-signature.expr_read")

local kindAt, childAt, textAt, listAt = exprRead.kindAt, exprRead.childAt, exprRead.textAt, exprRead.listAt
local requiredNameAt = exprRead.requiredNameAt

local EXPR = exprKinds.EXPR
local REF = exprKinds.REF

-- Query kind ids; these are the signature layer's public constants. Spelled here so this module
-- can load before query.lua finishes loading it from the top.
local Q_SIG, Q_RETURNS, Q_FIELD, Q_TFIELD, Q_LOCAL = 2, 3, 6, 7, 8

---@class lye.sig.StrataApi
local strata = {}
local EMPTY_MAP = {}

-- A component's class bits: mutual function recursion and class fields.
local MUTUAL, CLASS_FIELD = 1, 2
strata.MUTUAL, strata.CLASS_FIELD = MUTUAL, CLASS_FIELD

-- Field and class query keys pack `index * FIELD_SHIFT + nameId`; the same packing names graph
-- nodes so a key maps to a node with one arithmetic step.
local FIELD_SHIFT = 16777216
local MAX_WALK = 6
local LOCAL_WALK_STRIDE = 1048576

--- The static graph over query keys. Node fields are parallel FFI columns read at `node - 1`;
--- adjacency is a growable target pool with a per-node slice, so a rebuild of one file's nodes
--- resets counts without rebuilding the Lua tables the graph used to hold.
---@class lye.sig.StrataFileEntry
---@field index integer
---@field last string?
---@field class lye.skeleton.Class?

---@class lye.sig.StrataFileIndex
---@field methodByOwner table<string, lye.sig.StrataFileEntry[]>
---@field methodByBase table<string, lye.sig.StrataFileEntry[]>
---@field methodByRoot table<string, lye.sig.StrataFileEntry[]>
---@field classByTable table<string, lye.sig.StrataFileEntry[]>
---@field classByAnnotatedLocal table<integer, lye.sig.StrataFileEntry[]>

---@class lye.sig.StrataGraph
---@field kind ffi.array<ffi.uint8_t> query kind per node
---@field file ffi.array<ffi.uint32_t> file index per node
---@field sub ffi.array<ffi.double> query sub-key per node
---@field edgeStart ffi.array<ffi.uint32_t> adjacency slice start per node
---@field edgeCount ffi.array<ffi.uint32_t> adjacency slice length per node
---@field edgeCapacity ffi.array<ffi.uint32_t> adjacency slice capacity per node
---@field edgeTarget ffi.array<ffi.uint32_t> target node per edge slot
---@field edgeUsed integer adjacency pool slots in use
---@field edgePoolCapacity integer adjacency pool slots allocated
---@field freeEdgeStart integer[] released adjacency slice starts
---@field freeEdgeCapacity integer[] released adjacency slice capacities
---@field freeEdgeCount integer
---@field nodeCapacity integer node slots allocated
---@field index table<integer, table<integer, table<number, integer>>>
---@field count integer
---@field built ffi.array<ffi.uint8_t> 1 once the node's edges were derived
---@field walking table<integer, boolean>
---@field edgeHash table<integer, integer>
---@field fileHash table<integer, number>
---@field methodIndex table<integer, unknown>
---@field fileIndex table<integer, lye.sig.StrataFileIndex>

---@class lye.sig.StrataBuild
---@field revision integer
---@field epoch integer
---@field flags ffi.array<ffi.uint8_t>
---@field sizes ffi.array<ffi.uint32_t>
---@field classCounts table<integer, integer>
---@field complete table<integer, table<integer, table<number, boolean>>>
---@field count integer
---@field componentOfNode ffi.array<ffi.uint32_t>
---@field graph lye.sig.StrataGraph
---@field cyclic table<integer, boolean>?
---@field structural table<integer, boolean>?

---@class lye.sig.StrataStats
---@field nodes integer
---@field edges integer
---@field components integer
---@field histogram table<string, integer>
---@field classCounts table<integer, integer>
---@field multi { id: integer, size: integer, flags: integer, anchor: string?, members: string[] }[]

local ffi = require("ffi")
local signatureState = require("lye-signature.state")
---@type table<string, ffi.ctype<ffi.dynamic*>>
local NODE_ARRAYS = {}
---@type table<string, ffi.ctype<ffi.dynamic*>>
local EDGE_ARRAYS = {}

---@overload fun(count: integer, element: "uint8_t", cache: table<string, ffi.ctype<ffi.dynamic*>>): ffi.array<ffi.uint8_t>
---@overload fun(count: integer, element: "uint32_t", cache: table<string, ffi.ctype<ffi.dynamic*>>): ffi.array<ffi.uint32_t>
---@overload fun(count: integer, element: "double", cache: table<string, ffi.ctype<ffi.dynamic*>>): ffi.array<ffi.double>
---@param count integer
---@param element string
---@param cache table<string, ffi.ctype<ffi.dynamic*>>
---@return ffi.array<unknown>
local function allocate(count, element, cache)
	local arrayType = cache[element]
	if arrayType == nil then
		arrayType = ffi.typeof(element .. "[?]")
		cache[element] = arrayType
	end
	return ffi.new(arrayType, count) --[[@as ffi.array<unknown>]]
end

---@param graph lye.sig.StrataGraph
---@param needed integer
local function ensureNodes(graph, needed)
	if needed <= graph.nodeCapacity then return end
	local capacity = graph.nodeCapacity > 0 and graph.nodeCapacity + math.floor(graph.nodeCapacity / 2) or 256
	while capacity < needed do capacity = capacity + math.floor(capacity / 2) end
	local old = graph.nodeCapacity
	local kind = allocate(capacity, "uint8_t", NODE_ARRAYS)
	local file = allocate(capacity, "uint32_t", NODE_ARRAYS)
	local sub = allocate(capacity, "double", NODE_ARRAYS)
	local edgeStart = allocate(capacity, "uint32_t", NODE_ARRAYS)
	local edgeCount = allocate(capacity, "uint32_t", NODE_ARRAYS)
	local edgeCapacity = allocate(capacity, "uint32_t", NODE_ARRAYS)
	local built = allocate(capacity, "uint8_t", NODE_ARRAYS)
	if old > 0 then
		ffi.copy(kind, graph.kind, old)
		ffi.copy(file, graph.file, old * 4)
		ffi.copy(sub, graph.sub, old * 8)
		ffi.copy(edgeStart, graph.edgeStart, old * 4)
		ffi.copy(edgeCount, graph.edgeCount, old * 4)
		ffi.copy(edgeCapacity, graph.edgeCapacity, old * 4)
		ffi.copy(built, graph.built, old)
	end
	graph.kind, graph.file, graph.sub = kind, file, sub
	graph.edgeStart, graph.edgeCount, graph.edgeCapacity = edgeStart, edgeCount, edgeCapacity
	graph.built = built
	graph.nodeCapacity = capacity
end

---@param graph lye.sig.StrataGraph
---@param needed integer
local function ensureEdgePool(graph, needed)
	if needed <= graph.edgePoolCapacity then return end
	local capacity = graph.edgePoolCapacity > 0
		and graph.edgePoolCapacity + math.floor(graph.edgePoolCapacity / 2) or 1024
	while capacity < needed do capacity = capacity + math.floor(capacity / 2) end
	local fresh = allocate(capacity, "uint32_t", EDGE_ARRAYS)
	if graph.edgePoolCapacity > 0 then
		ffi.copy(fresh, graph.edgeTarget, graph.edgePoolCapacity * 4)
	end
	graph.edgeTarget = fresh
	graph.edgePoolCapacity = capacity
end

---@param graph lye.sig.StrataGraph
---@param needed integer
---@return integer start
---@return integer capacity
local function takeEdgeSlice(graph, needed)
	local low = graph.freeEdgeCount - 32
	if low < 1 then low = 1 end
	for index = graph.freeEdgeCount, low, -1 do
		if graph.freeEdgeCapacity[index] >= needed then
			local start, capacity = graph.freeEdgeStart[index] --[[@as integer]], graph.freeEdgeCapacity[index] --[[@as integer]]
			local last = graph.freeEdgeCount
			graph.freeEdgeStart[index] = graph.freeEdgeStart[last]
			graph.freeEdgeCapacity[index] = graph.freeEdgeCapacity[last]
			graph.freeEdgeStart[last] = nil
			graph.freeEdgeCapacity[last] = nil
			graph.freeEdgeCount = last - 1
			return start, capacity
		end
	end
	local start = graph.edgeUsed
	graph.edgeUsed = start + needed
	ensureEdgePool(graph, graph.edgeUsed)
	return start, needed
end

---@param graph lye.sig.StrataGraph
---@param node integer
---@param needed integer
local function growEdges(graph, node, needed)
	local slot = node - 1
	local count = graph.edgeCount[slot]
	local capacity = graph.edgeCapacity[slot]
	local wanted = capacity > 0 and capacity + math.floor(capacity / 2) or 2
	if wanted < needed then wanted = needed end
	local oldStart = graph.edgeStart[slot]
	if capacity > 0 then
		graph.freeEdgeCount = graph.freeEdgeCount + 1
		graph.freeEdgeStart[graph.freeEdgeCount] = oldStart
		graph.freeEdgeCapacity[graph.freeEdgeCount] = capacity
	end
	local start, taken = takeEdgeSlice(graph, wanted)
	for index = 0, count - 1 do graph.edgeTarget[start + index] = graph.edgeTarget[oldStart + index] end
	graph.edgeStart[slot] = start
	graph.edgeCapacity[slot] = taken
end

---@param graph lye.sig.StrataGraph
---@param kind integer
---@param file integer
---@param sub number
---@return integer
local function addNode(graph, kind, file, sub)
	local byKind = graph.index[kind]
	if not byKind then byKind = {}; graph.index[kind] = byKind end
	local byFile = byKind[file]
	if not byFile then byFile = {}; byKind[file] = byFile end
	local id = byFile[sub]
	if id then return id end
	id = graph.count + 1
	graph.count = id
	ensureNodes(graph, id)
	local slot = id - 1
	graph.kind[slot] = kind
	graph.file[slot] = file
	graph.sub[slot] = sub
	graph.edgeStart[slot] = 0
	graph.edgeCount[slot] = 0
	graph.edgeCapacity[slot] = 0
	byFile[sub] = id
	return id
end

---@param graph lye.sig.StrataGraph
---@param from integer
---@param to integer
local function addEdge(graph, from, to)
	if from == 0 or to == 0 then return end
	local slot = from - 1
	local count = graph.edgeCount[slot]
	if count >= graph.edgeCapacity[slot] then growEdges(graph, from, count + 1) end
	local at = graph.edgeStart[slot]
	if count > 0 and graph.edgeTarget[at + count - 1] == to then return end
	graph.edgeTarget[at + count] = to
	graph.edgeCount[slot] = count + 1
end

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param kind integer
---@param file integer
---@param sub number
---@return integer
local function nodeOf(ws, graph, kind, file, sub)
	if file == 0 or file > ws.fileCount then return 0 end
	return addNode(graph, kind, file, sub)
end

---@param pool lye.skeleton.ExprPool
---@param index integer
---@param label string
---@return integer
local function poolIndex(pool, index, label)
	return index
end

---@param pool lye.skeleton.ExprPool
---@param root integer
---@param node integer
---@param label string
---@return integer
local function poolSlot(pool, root, node, label)
	return root + node - 1
end


---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@return integer
local function refAt(skeleton, root, node)
	local ref = skeleton.pool.ref[poolSlot(skeleton.pool, root, node, "ref")]
	return ref ~= 0 and ref or REF.global
end

---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@return integer
local function refIndexAt(skeleton, root, node)
	return skeleton.pool.refIndex[poolSlot(skeleton.pool, root, node, "refIndex")]
end

--- The function that declares the parameter a `REF.param` names.
---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param node integer
---@return integer
local function refFuncAt(skeleton, root, node)
	return skeleton.pool.refFunc[poolSlot(skeleton.pool, root, node, "refFunc")]
end

--- The file a required module's source resolves to, without materializing it: graph building is
--- not allowed to add files or change the workspace's revision.
---@param ws lye.sig.Workspace
---@param file integer
---@param requireName string
---@return integer
local function targetOf(ws, file, requireName)
	local record = ws.files[file]
	if not record then return 0 end
	local path = resolve.module(ws.config, requireName, record.path)
	if not path then return 0 end
	local canonical = resolve.canonical(path, ws.config)
	return ws.fileByPath[canonical] or 0
end

--- What a target module's return expression exports, read once per record: a table local, a
--- `require(...)` chain, or neither. The records that build edges for other files read this, not
--- the file's skeleton: a body edit in one file then never rebuilds its neighbours' skeletons.
---@param ws lye.sig.Workspace
---@param target integer
---@param record lye.sig.File
---@return lye.sig.ExportFacts
local function exportFactsOf(ws, target, record)
	local held = record.exportFacts
	if held ~= nil then return held end
	local facts = {
		kind = "none", localName = nil, localIndex = 0, requireName = nil,
		tableIndex = 0, tableName = nil, fields = {}, writes = {},
	}
	local skeleton = record.skeleton
	if skeleton ~= nil then
		local returned = skeleton.returnExpr
		local root = returned and returned.expr
		if root ~= nil and root ~= 0 then
			local rootKind = kindAt(skeleton, root, 1)
			if rootKind == EXPR.name then
				facts.kind = "name"
				local name = textAt(skeleton, root, 1)
				if name ~= nil then
					facts.localName = name
					facts.tableIndex = record.tableByName[name] or 0
					facts.localIndex = record.localByName[name] or 0
				end
			elseif rootKind == EXPR.call then
				facts.kind = "call"
				facts.requireName = requiredNameAt(ws, target, skeleton, root, 1)
			end
			local tableIndex = facts.tableIndex
			if tableIndex ~= 0 then
				local tableRecord = skeleton.tables[tableIndex]
				if tableRecord ~= nil then
					facts.tableName = tableRecord.name
					for index = 1, #tableRecord.fields do facts.fields[index] = tableRecord.fields[index] end
					for index = 1, #tableRecord.writes do facts.writes[index] = tableRecord.writes[index] end
				end
			end
		end
	end
	record.exportFacts = facts
	return facts
end

--- The table a target module exports as its value, when it returns a named table local.
---@param ws lye.sig.Workspace
---@param target integer
---@return integer
local function targetTable(ws, target)
	local record = ws.files[target]
	if not record then return 0 end
	return exportFactsOf(ws, target, record).tableIndex
end

--- The class record a class name names in one file, trying the short name and library suffixes.
---@param record lye.sig.File
---@param className string
---@return integer
local function classIndexIn(record, className)
	local classes = record.classByName
	if not classes then return 0 end
	local found = classes[className]
	if found then return found end
	local short = className:match("([^%.]+)$")
	if short then
		found = classes[short]
		if found then return found end
		if short:sub(-1) == "*" then
			found = classes[short:sub(1, -2)]
			if found then return found end
		else
			found = classes[short .. "*"]
			if found then return found end
		end
	end
	return 0
end

---@param record lye.sig.File
---@param class lye.skeleton.Class
---@return integer
local function classTableIndex(record, class)
	local localName = class.name:match("([^%.]+)$")
	local tableIndex = record.tableByName[class.name] or record.tableByName[localName] or 0
	if class.annotatedLocal and class.tableIndex ~= nil then tableIndex = class.tableIndex end
	return tableIndex
end

---@class lye.sig.StrataTarget
---@field file integer
---@field class integer

--- The declaring files of a class name, worked out from skeletons only. A missing prelude class
--- contributes no edge: declarations are read without the strata rule.
---@param ws lye.sig.Workspace
---@param record lye.sig.File
---@param text string
---@return lye.sig.StrataTarget[]
local function classTargets(ws, record, text)
	local name = text:gsub("%s*<.*$", ""):gsub("^%s+", ""):gsub("%s+$", "")
	local out = {}
	local own = classIndexIn(record, name)
	if own ~= 0 then out[#out + 1] = { file = record.index, class = own } end
	local files = ws.typeIndex and ws.typeIndex[name]
	if files then
		for index = 1, #files do
			if files[index] ~= record.index then
				local other = ws.files[files[index]]
				local found = other and classIndexIn(other, name) or 0
				if found ~= 0 then out[#out + 1] = { file = (other --[[@as lye.sig.File]]).index, class = found } end
			end
		end
	end
	return out
end

--- Whether the base of a field read resolves to one field key: a table local, a require'd table
--- module, or a class. `self.f` resolves to the enclosing method's class.
---@param ws lye.sig.Workspace
---@param file integer
---@param skeleton lye.skeleton.Skeleton
---@param root integer
---@param base integer
---@param fn integer
---@return integer targetFile
---@return integer targetTable
---@return integer targetClass
local function fieldBase(ws, file, skeleton, root, base, fn)
	if base == 0 then return 0, 0, 0 end
	local record = ws.files[file]
	if not record then return 0, 0, 0 end
	local kind = kindAt(skeleton, root, base)
	if kind == EXPR.name then
		if refAt(skeleton, root, base) == REF.self then
			local fnRecord = fn ~= 0 and skeleton.functions[fn] or nil
			local className = fnRecord and fnRecord.className
			if className then
				local classIndex = classIndexIn(record, className)
				if classIndex ~= 0 then return file, 0, classIndex end
			end
			return 0, 0, 0
		end
		local text = textAt(skeleton, root, base)
		if not text then return 0, 0, 0 end
		local tableIndex = record.tableByName[text]
		if tableIndex then return file, tableIndex, 0 end
		local requireName = requiredNameAt(ws, file, skeleton, root, base)
		if requireName then
			local target = targetOf(ws, file, requireName)
			local targetIndex = target ~= 0 and targetTable(ws, target) or 0
			if targetIndex ~= 0 then return target, targetIndex, 0 end
			return 0, 0, 0
		end
		local classIndex = classIndexIn(record, text)
		if classIndex ~= 0 then return file, 0, classIndex end
		-- A value declared with a class annotation (`---@param other R`, `local x ---@type R`)
		-- reads the class's fields even though the name is not the class itself.
		local annotation
		local refKind = refAt(skeleton, root, base)
		local refIndex = refIndexAt(skeleton, root, base)
		if refKind == REF.moduleLocal then
			if refIndex >= 1 and refIndex <= columns.fileLocalCount(skeleton) then
				annotation = columns.fileLocalAnnotation(skeleton, refIndex)
			end
		elseif refKind == REF.functionLocal then
			local declaring = refFuncAt(skeleton, root, base)
			local fnRecord = (declaring ~= 0 and skeleton.functions[declaring])
				or (fn ~= 0 and skeleton.functions[fn] or nil)
			local summaryCount = fnRecord and columns.localCount(fnRecord) or 0
			if summaryCount > 0 and refIndex >= 1 and refIndex <= summaryCount then
				annotation = columns.localAnnotation(fnRecord --[[@as lye.skeleton.Function]], refIndex)
			end
		elseif refKind == REF.param then
			local declaring = refFuncAt(skeleton, root, base)
			local fnRecord = declaring ~= 0 and skeleton.functions[declaring]
				or (fn ~= 0 and skeleton.functions[fn] or nil)
			if fnRecord and refIndex >= 1 and refIndex <= columns.paramCount(fnRecord) then
				annotation = columns.paramTypeText(fnRecord, refIndex)
			end
		end
		if annotation and annotation ~= "" then
			local className = annotation:match("([%a_][%w_%.]*)")
			if className then
				local annotated = classIndexIn(record, className)
				if annotated ~= 0 then return file, 0, annotated end
			end
		end
		return 0, 0, 0
	end
	local requireName = requiredNameAt(ws, file, skeleton, root, base)
	if requireName then
		local target = targetOf(ws, file, requireName)
		local targetIndex = target ~= 0 and targetTable(ws, target) or 0
		if targetIndex ~= 0 then return target, targetIndex, 0 end
	end
	return 0, 0, 0
end

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param file integer
---@param from integer
---@param targetFile integer
---@param targetTable integer
---@param targetClass integer
---@param name string
---@return boolean
local function addFieldRead(ws, graph, file, from, targetFile, targetTable, targetClass, name)
	local nameId = ws.store:nameId(name)
	if targetTable ~= 0 then
		addEdge(graph, from, nodeOf(ws, graph, Q_TFIELD, targetFile, targetTable * FIELD_SHIFT + nameId))
		return true
	end
	if targetClass ~= 0 then
		addEdge(graph, from, nodeOf(ws, graph, Q_FIELD, targetFile, targetClass * FIELD_SHIFT + nameId))
		return true
	end
	return false
end

---@generic K
---@param map table<K, lye.sig.StrataFileEntry[]>
---@param key K?
---@param entry lye.sig.StrataFileEntry
local function pushEntry(map, key, entry)
	if key == nil then return end
	if type(key) == "string" and key == "" then return end
	local list = map[key]
	if not list then list = {}; map[key] = list end
	list[#list + 1] = entry
end

--- Per-file edge index: functions grouped by the class keys the field lookups test, and classes
--- by the table names/annotated locals they back. Built once per file and build, so a field read
--- does not scan every function and class of the file.
---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param file integer
---@return lye.sig.StrataFileIndex
local function fileIndex(ws, graph, file)
	local cached = graph.fileIndex and graph.fileIndex[file]
	if cached then return cached end
	local record = ws.files[file]
	local index = record and record.edgeIndex
	if index == nil then
		index = {
			methodByOwner = {}, methodByBase = {}, methodByRoot = {},
			classByTable = {}, classByAnnotatedLocal = {},
		}
		local skeleton = record and record.skeleton
		if skeleton ~= nil then
			for position = 1, #skeleton.functions do
				local fnRecord = skeleton.functions[position]
				if fnRecord.className and fnRecord.name then
					local owner = fnRecord.className
					local plain = owner:gsub("%*+$", "")
					local base = plain:match("([^%.]+)$") or plain
					local root = base:gsub("lib$", "")
					local entry = { index = position, last = fnRecord.name:match("[^.:]+$") }
					pushEntry(index.methodByOwner, owner, entry)
					if plain ~= owner then pushEntry(index.methodByOwner, plain, entry) end
					pushEntry(index.methodByBase, base, entry)
					pushEntry(index.methodByRoot, root, entry)
				end
			end
			for classIndex = 1, #skeleton.classes do
				local class = skeleton.classes[classIndex]
				local base = class.name:match("([^%.]+)$") or class.name
				local entry = { index = classIndex, class = class }
				pushEntry(index.classByTable, class.name, entry)
				if base ~= class.name then pushEntry(index.classByTable, base, entry) end
				if class.annotatedLocal then
					pushEntry(index.classByAnnotatedLocal, class.annotatedLocal, entry)
					-- The table the annotation backs is resolved now, while the skeleton is in hand:
					-- the export edge of a module that returns it must not read this file again.
					if class.tableIndex == nil then
						local annotated = class.annotatedLocal
						if annotated and annotated <= columns.fileLocalCount(skeleton) then
							class.tableIndex =
								record.tableByName[columns.fileLocalName(skeleton, annotated)] or 0
						end
					end
				end
			end
		end
		if next(index.methodByOwner) == nil then index.methodByOwner = EMPTY_MAP end
		if next(index.methodByBase) == nil then index.methodByBase = EMPTY_MAP end
		if next(index.methodByRoot) == nil then index.methodByRoot = EMPTY_MAP end
		if next(index.classByTable) == nil then index.classByTable = EMPTY_MAP end
		if next(index.classByAnnotatedLocal) == nil then index.classByAnnotatedLocal = EMPTY_MAP end
		if record ~= nil then record.edgeIndex = index end
	end
	graph.fileIndex = graph.fileIndex or {}
	graph.fileIndex[file] = index
	return index
end

-- The export view a `require` value reads: every per-key node behind the target's returned
-- value, never a module node. A table module contributes its fields, its methods and the class
-- fields of a class that backs it; a module that returns another `require` resolves through it.
---@param seen table<lye.sig.StrataFileEntry, boolean>
---@param classes lye.sig.StrataFileEntry[]
---@param entry lye.sig.StrataFileEntry?
local function addClassEntry(seen, classes, entry)
	if entry and not seen[entry] then seen[entry] = true; classes[#classes + 1] = entry end
end

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param from integer
---@param target integer
---@param depth integer
local function addExportEdges(ws, graph, from, target, depth)
	if from == 0 or target == 0 or depth > MAX_WALK then return end
	local record = ws.files[target]
	if not record or record.removed then return end
	local facts = exportFactsOf(ws, target, record)
	local tableIndex = facts.tableIndex
	if tableIndex == 0 then
		-- `return require("other")`: the export is that module's export.
		if facts.kind == "call" and facts.requireName ~= nil then
			addExportEdges(ws, graph, from, targetOf(ws, target, facts.requireName), depth + 1)
		end
		return
	end
	local localIndex = facts.localIndex
	if localIndex ~= 0 then
		addEdge(graph, from, nodeOf(ws, graph, Q_LOCAL, target, localIndex))
	end
	for index = 1, #facts.fields do
		addEdge(graph, from, nodeOf(ws, graph, Q_TFIELD, target,
			tableIndex * FIELD_SHIFT + ws.store:nameId(facts.fields[index])))
	end
	for index = 1, #facts.writes do
		addEdge(graph, from, nodeOf(ws, graph, Q_TFIELD, target,
			tableIndex * FIELD_SHIFT + ws.store:nameId(facts.writes[index])))
	end
	local maps = fileIndex(ws, graph, target)
	local methods = facts.tableName ~= nil and maps.methodByOwner[facts.tableName] or nil
	if methods then
		for index = 1, #methods do
			addEdge(graph, from, nodeOf(ws, graph, Q_SIG, target, methods[index].index))
		end
	end
	-- `module.tableType` reads the class binding when the returned table has a class of the same
	-- name, or when the `---@class` block annotates the returned local.
	local classSeen, classes = {}, {}
	if facts.tableName ~= nil then
		for _, entry in ipairs(maps.classByTable[facts.tableName] or {}) do addClassEntry(classSeen, classes, entry) end
		local tableBase = facts.tableName:match("([^%.]+)$") or facts.tableName
		if tableBase ~= facts.tableName then
			for _, entry in ipairs(maps.classByTable[tableBase] or {}) do addClassEntry(classSeen, classes, entry) end
		end
	end
	if localIndex ~= 0 then
		for _, entry in ipairs(maps.classByAnnotatedLocal[localIndex] or {}) do addClassEntry(classSeen, classes, entry) end
	end
	for classEntry = 1, #classes do
		local entry = classes[classEntry]
		local class = entry.class
		if class ~= nil then
			local classIndex = entry.index
			local seen = {}
			for field = 1, #class.fields do
				local fieldName = class.fields[field].name
				if not seen[fieldName] then
					seen[fieldName] = true
					addEdge(graph, from, nodeOf(ws, graph, Q_FIELD, target,
						classIndex * FIELD_SHIFT + ws.store:nameId(fieldName)))
				end
			end
			for write = 1, #class.selfWrites do
				local fieldName = class.selfWrites[write].field
				if not seen[fieldName] then
					seen[fieldName] = true
					addEdge(graph, from, nodeOf(ws, graph, Q_FIELD, target,
						classIndex * FIELD_SHIFT + ws.store:nameId(fieldName)))
				end
			end
			local classMethods = maps.methodByOwner[class.name]
			if classMethods then
				for method = 1, #classMethods do
					local fieldName = classMethods[method].last
					if fieldName and not seen[fieldName] then
						seen[fieldName] = true
						addEdge(graph, from, nodeOf(ws, graph, Q_FIELD, target,
							classIndex * FIELD_SHIFT + ws.store:nameId(fieldName)))
					end
				end
			end
		end
	end
end

-- Walk one function-local summary's value. Function-local locals are not query keys; their
-- initializers and writes evaluate inside the enclosing query, so their edges belong to it.
local walkLocal

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param file integer
---@param from integer
---@param root integer
---@param fn integer
---@param depth integer
local function walk(ws, graph, file, from, root, fn, depth)
	if from == 0 or root == 0 or depth > MAX_WALK then return end
	local record = ws.files[file]
	if not record or record.removed or not record.skeleton then return end
	local skeleton = record.skeleton
	local count = skeleton.pool.rootCount[poolIndex(skeleton.pool, root, "rootCount")]
	if not count then return end

	-- A field read through a table local or a require'd table module depends on that one field,
	-- not on the base value: mark its base so the base's own local edge is not added.
	local skip
	for node = 1, count do
		local nodeKind = kindAt(skeleton, root, node)
		if nodeKind == EXPR.field or nodeKind == EXPR.index or nodeKind == EXPR.methodCall then
			local base = childAt(skeleton, root, node, "a")
			local name
			if nodeKind == EXPR.index then
				local key = childAt(skeleton, root, node, "b")
				if key ~= 0 and kindAt(skeleton, root, key) == EXPR.stringLiteral then
					name = textAt(skeleton, root, key)
				end
			else
				name = textAt(skeleton, root, node)
			end
			if name and base ~= 0 then
				local targetFile, targetTable, targetClass = fieldBase(ws, file, skeleton, root, base, fn)
				if targetFile ~= 0 and (targetTable ~= 0 or targetClass ~= 0) then
					if not skip then skip = {} end
					skip[base] = true
				end
			end
		end
	end

	for node = 1, count do
		local nodeKind = kindAt(skeleton, root, node)
		if nodeKind == EXPR.field or nodeKind == EXPR.index then
			local base = childAt(skeleton, root, node, "a")
			local name
			if nodeKind == EXPR.index then
				local key = childAt(skeleton, root, node, "b")
				if key ~= 0 and kindAt(skeleton, root, key) == EXPR.stringLiteral then
					name = textAt(skeleton, root, key)
				end
			else
				name = textAt(skeleton, root, node)
			end
			if name and base ~= 0 then
				local targetFile, targetTable, targetClass = fieldBase(ws, file, skeleton, root, base, fn)
				if targetFile ~= 0 then
					addFieldRead(ws, graph, file, from, targetFile, targetTable, targetClass, name)
				end
			end
		elseif nodeKind == EXPR.methodCall then
			local base = childAt(skeleton, root, node, "a")
			local name = textAt(skeleton, root, node)
			if name and base ~= 0 then
				local targetFile, targetTable, targetClass = fieldBase(ws, file, skeleton, root, base, fn)
				if targetFile ~= 0 then
					addFieldRead(ws, graph, file, from, targetFile, targetTable, targetClass, name)
				end
			end
		elseif nodeKind == EXPR.call then
			local callee = childAt(skeleton, root, node, "a")
			if callee ~= 0 then
				local calleeKind = kindAt(skeleton, root, callee)
				if calleeKind == EXPR.name then
					local text = textAt(skeleton, root, callee)
					if text == "require" then
						local first = listAt(skeleton, root, node, 1)
						if first ~= 0 and kindAt(skeleton, root, first) == EXPR.stringLiteral then
							local requireName = textAt(skeleton, root, first)
							if requireName then
								addExportEdges(ws, graph, from, targetOf(ws, file, requireName), 0)
							end
						end
					elseif text then
						local refKind = refAt(skeleton, root, callee)
						local refIndex = refIndexAt(skeleton, root, callee)
						if refKind == REF.moduleLocal then
							if refIndex >= 1 and refIndex <= columns.fileLocalCount(skeleton) then
								local fnIndex = columns.fileLocalFunction(skeleton, refIndex)
								if fnIndex and fnIndex ~= 0 then
									addEdge(graph, from, nodeOf(ws, graph, Q_RETURNS, file, fnIndex))
								else
									walkLocal(ws, graph, file, from, fn, refIndex, depth + 1)
								end
							end
						elseif refKind == REF.functionLocal then
							walkLocal(ws, graph, file, from, fn, refIndex, depth + 1)
						end
						local fnIndex = record.fnByOwnerGlobal and record.fnByOwnerGlobal[text]
						if fnIndex then
							addEdge(graph, from, nodeOf(ws, graph, Q_RETURNS, file, fnIndex))
							local fnRecord = skeleton.functions[fnIndex]
							if fnRecord and columns.annotationReturnCount(fnRecord) > 0 then
								addEdge(graph, from, nodeOf(ws, graph, Q_SIG, file, fnIndex))
							end
						end
					end
				elseif calleeKind == EXPR.field then
					local base = childAt(skeleton, root, callee, "a")
					local name = textAt(skeleton, root, callee)
					if name and base ~= 0 and kindAt(skeleton, root, base) == EXPR.name then
						local baseName = textAt(skeleton, root, base)
						local resolved = false
						for _, export in ipairs(skeleton.exports) do
							if export.base == baseName and export.field == name and export.functionIndex then
								addEdge(graph, from, nodeOf(ws, graph, Q_RETURNS, file, export.functionIndex))
								resolved = true
								break
							end
						end
						if not resolved and baseName then
							for _, tableRecord in ipairs(skeleton.tables) do
								if tableRecord.name == baseName then
									for index = 1, #tableRecord.writes do
										if tableRecord.writes[index] == name then
											local writeRoot = tableRecord.writeExprs[index]
											if writeRoot and kindAt(skeleton, writeRoot, 1) == EXPR.functionLiteral then
												local fnIndex = skeleton.pool.a[poolIndex(skeleton.pool, writeRoot, "a")]
												addEdge(graph, from, nodeOf(ws, graph, Q_RETURNS, file, fnIndex))
												resolved = true
											end
										end
									end
								end
							end
						end
						if not resolved then
							local targetFile, targetTable, targetClass = fieldBase(ws, file, skeleton, root, base, fn)
							if targetFile ~= 0 then
								addFieldRead(ws, graph, file, from, targetFile, targetTable, targetClass, name)
							end
						end
					end
				elseif calleeKind == EXPR.functionLiteral then
					local fnIndex = skeleton.pool.a[poolSlot(skeleton.pool, root, callee, "a")]
					if fnIndex and fnIndex ~= 0 then
						addEdge(graph, from, nodeOf(ws, graph, Q_SIG, file, fnIndex))
					end
				end
			end
		elseif nodeKind == EXPR.functionLiteral then
			local fnIndex = skeleton.pool.a[poolSlot(skeleton.pool, root, node, "a")]
			if fnIndex and fnIndex ~= 0 then
				addEdge(graph, from, nodeOf(ws, graph, Q_SIG, file, fnIndex))
			end
		elseif nodeKind == EXPR.name and not (skip and skip[node]) then
			local refKind = refAt(skeleton, root, node)
			local refIndex = refIndexAt(skeleton, root, node)
			if refKind == REF.moduleLocal then
				addEdge(graph, from, nodeOf(ws, graph, Q_LOCAL, file, refIndex))
			elseif refKind == REF.functionLocal then
				walkLocal(ws, graph, file, from, fn, refIndex, depth + 1)
			end
		end
	end
end

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param file integer
---@param from integer
---@param fn integer
---@param localIndex integer
---@param depth integer
walkLocal = function(ws, graph, file, from, fn, localIndex, depth)
	if from == 0 or fn == 0 or localIndex == 0 or depth > MAX_WALK then return end
	local record = ws.files[file]
	local skeleton = record and record.skeleton
	local fnRecord = skeleton and skeleton.functions[fn]
	local summaryCount = fnRecord and columns.localCount(fnRecord) or 0
	if localIndex < 1 or localIndex > summaryCount then return end
	local key = file * LOCAL_WALK_STRIDE + fn * 4096 + localIndex
	if graph.walking[key] then return end
	graph.walking[key] = true
	fnRecord = fnRecord --[[@as lye.skeleton.Function]]
	local init = columns.localInit(fnRecord, localIndex)
	if init then walk(ws, graph, file, from, init, fn, depth) end
	local writeCount = columns.localWriteCount(fnRecord, localIndex)
	for index = 1, writeCount do
		walk(ws, graph, file, from, columns.localWriteExpr(fnRecord, localIndex, index), fn, depth)
	end
	graph.walking[key] = nil
end

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param file integer
---@param id integer
local function buildSignatureEdges(ws, graph, file, id)
	local record = ws.files[file] --[[@as lye.sig.File]]
	local skeleton = record.skeleton
	local sub = graph.sub[id - 1]
	local fnRecord = skeleton.functions[sub]
	if not fnRecord then return end
	if columns.annotationReturnCount(fnRecord) == 0 then
		addEdge(graph, id, nodeOf(ws, graph, Q_RETURNS, file, sub))
	end
	-- An inherited signature reads the field a method implements, wherever that field was
	-- declared: its parameter types, its return contract, and the check of written overrides.
	if fnRecord.className and fnRecord.name then
		local classIndex = classIndexIn(record, fnRecord.className)
		local class = classIndex ~= 0 and skeleton.classes[classIndex] or nil
		local methodName = fnRecord.name:match("[.:]([^.:]+)$") or fnRecord.name
		if class then
			for index = 1, #class.parents do
				local targets = classTargets(ws, record, class.parents[index])
				for target = 1, #targets do
					local entry = targets[target]
					addEdge(graph, id, nodeOf(ws, graph, Q_FIELD, entry.file,
						entry.class * FIELD_SHIFT + ws.store:nameId(methodName)))
				end
			end
		end
	end
end

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param file integer
---@param id integer
local function buildReturnsEdges(ws, graph, file, id)
	local record = ws.files[file] --[[@as lye.sig.File]]
	local skeleton = record.skeleton
	local fnRecord = skeleton.functions[graph.sub[id - 1]]
	if not fnRecord then return end
	local statementCount = columns.returnCount(fnRecord)
	for statementIndex = 1, statementCount do
		local valueCount = columns.returnValueCount(fnRecord, statementIndex)
		for value = 1, valueCount do
			local root = columns.returnValueExpr(fnRecord, statementIndex, value)
			if root ~= 0 then walk(ws, graph, file, id, root, graph.sub[id - 1], 0) end
		end
	end
end

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param file integer
---@param from integer
---@param name string
---@param seen table<table, boolean>
---@param entry { index: integer, last: string? }?
local function addTableMethodEntry(ws, graph, file, from, name, seen, entry)
	if entry and entry.last == name and not seen[entry] then
		seen[entry] = true
		addEdge(graph, from, nodeOf(ws, graph, Q_SIG, file, entry.index))
	end
end

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param file integer
---@param from integer
---@param name string
---@param skeleton lye.skeleton.Skeleton
---@param seen table<table, boolean>
---@param entry { index: integer }?
local function addTableClassEntry(ws, graph, file, from, name, skeleton, seen, entry)
	if not entry or seen[entry] then return end
	seen[entry] = true
	local class = skeleton.classes[entry.index]
	if not class then return end
	for index = 1, #class.selfWrites do
		local write = class.selfWrites[index]
		if write.field == name and write.expr and write.expr ~= 0 then
			walk(ws, graph, file, from, write.expr, write.functionIndex or 0, 0)
		end
	end
end

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param file integer
---@param tableIndex integer
---@param name string
---@param from integer
local function addTableFieldEdges(ws, graph, file, tableIndex, name, from)
	local record = ws.files[file] --[[@as lye.sig.File]]
	local skeleton = record.skeleton
	local tableRecord = skeleton.tables[tableIndex]
	if not tableRecord then return end
	-- A table field's value may be read through the local that names the table (the module-local
	-- shape), so the local and its fields are one component.
	local ownLocal = record.localByName and record.localByName[tableRecord.name] or 0
	if ownLocal == 0 then
		local base = tableRecord.name:match("([^%.]+)$")
		ownLocal = base and record.localByName and record.localByName[base] or 0
	end
	if ownLocal ~= 0 then addEdge(graph, from, nodeOf(ws, graph, Q_LOCAL, file, ownLocal)) end
	local fieldExprs = tableRecord.fieldExprs
	for index = 1, #tableRecord.fields do
		if tableRecord.fields[index] == name and fieldExprs then
			local root = fieldExprs[index]
			if root and root ~= 0 then walk(ws, graph, file, from, root, 0, 0) end
		end
	end
	local writeExprs = tableRecord.writeExprs
	for index = 1, #tableRecord.writes do
		if tableRecord.writes[index] == name and writeExprs then
			local root = writeExprs[index]
			if root and root ~= 0 then walk(ws, graph, file, from, root, 0, 0) end
		end
	end
	-- A method declared `function M.f()` is a field of the table.
	local maps = fileIndex(ws, graph, file)
	local tableBase = tableRecord.name:match("([^%.]+)$") or tableRecord.name
	local methodSeen = {}
	for _, entry in ipairs(maps.methodByOwner[tableRecord.name] or {}) do
		addTableMethodEntry(ws, graph, file, from, name, methodSeen, entry)
	end
	for _, entry in ipairs(maps.methodByBase[tableBase] or {}) do
		addTableMethodEntry(ws, graph, file, from, name, methodSeen, entry)
	end
	-- A class of the same name as the table answers its undeclared fields from self-writes.
	local classSeen = {}
	for _, entry in ipairs(maps.classByTable[tableRecord.name] or {}) do
		addTableClassEntry(ws, graph, file, from, name, skeleton, classSeen, entry)
	end
	if tableBase ~= tableRecord.name then
		for _, entry in ipairs(maps.classByTable[tableBase] or {}) do
			addTableClassEntry(ws, graph, file, from, name, skeleton, classSeen, entry)
		end
	end
	-- Values imported into this module through a returned table: `Methods.union = union` written
	-- in another file lands on this table's exported path.
	local exportPath = tableRecord.exportPath
	if exportPath ~= nil then
		local byPath = ws.importWrites[record.canonicalPath]
		local byField = byPath and byPath[exportPath]
		local list = byField and byField[name]
		if list then
			for index = 1, #list do
				local entry = list[index]
				if entry.expr and entry.expr ~= 0 then
					walk(ws, graph, entry.file, from, entry.expr, entry.owner or 0, 0)
				end
			end
		end
	end
end

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param file integer
---@param id integer
local function buildTableFieldKeyEdges(ws, graph, file, id)
	local record = ws.files[file]
	local sub = graph.sub[id - 1]
	local tableIndex = math.floor(sub / FIELD_SHIFT)
	local nameId = sub - tableIndex * FIELD_SHIFT
	local name = ws.store:nameText(nameId)
	if not name then return end
	addTableFieldEdges(ws, graph, file, tableIndex, name, id)
end

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param file integer
---@param id integer
local function buildLocalEdges(ws, graph, file, id)
	local record = ws.files[file] --[[@as lye.sig.File]]
	local skeleton = record.skeleton
	local localIndex = graph.sub[id - 1]
	if type(localIndex) ~= "number" or localIndex < 1
		or localIndex > columns.fileLocalCount(skeleton) then
		return
	end
	local annotation = columns.fileLocalAnnotation(skeleton, localIndex)
	if annotation and annotation ~= "" then return end
	local requireName = columns.fileLocalRequireName(skeleton, localIndex)
	if requireName then
		-- A require'd local's value is the module export: its fields are the target table's.
		addExportEdges(ws, graph, id, targetOf(ws, file, requireName), 0)
		return
	end
	local init = columns.fileLocalInit(skeleton, localIndex)
	if init then walk(ws, graph, file, id, init, 0, 0) end
	local writeCount = columns.fileLocalWriteCount(skeleton, localIndex)
	for writeIndex = 1, writeCount do
		local root = columns.fileLocalWriteExpr(skeleton, localIndex, writeIndex)
		if root and root ~= 0 then walk(ws, graph, file, id, root, 0, 0) end
	end
	if columns.fileLocalValueKind(skeleton, localIndex) == "table" then
		local tableIndex = record.tableByName[columns.fileLocalName(skeleton, localIndex)]
		if tableIndex then
			local tableRecord = skeleton.tables[tableIndex]
			local seen = {}
			if tableRecord then
				for index = 1, #tableRecord.fields do
					local name = tableRecord.fields[index]
					if not seen[name] then
						seen[name] = true
						addTableFieldEdges(ws, graph, file, tableIndex, name, id)
					end
				end
				for index = 1, #tableRecord.writes do
					local name = tableRecord.writes[index]
					if not seen[name] then
						seen[name] = true
						addTableFieldEdges(ws, graph, file, tableIndex, name, id)
					end
				end
			end
			local methods = fileIndex(ws, graph, file).methodByOwner[
				columns.fileLocalName(skeleton, localIndex)]
			if methods then
				for method = 1, #methods do
					addEdge(graph, id, nodeOf(ws, graph, Q_SIG, file, methods[method].index))
				end
			end
		end
	end
end

--- Add the method a class field names. Module level: the three owner maps walk it from a hot
--- loop and a closure there is an UCLO abort.
---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param file integer
---@param id integer
---@param name string
---@param seen table<lye.sig.StrataFileEntry, boolean>
---@param entry lye.sig.StrataFileEntry?
local function addMethodEntry(ws, graph, file, id, name, seen, entry)
	if entry and entry.last == name and not seen[entry] then
		seen[entry] = true
		addEdge(graph, id, nodeOf(ws, graph, Q_SIG, file, entry.index))
	end
end

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param file integer
---@param id integer
local function buildClassFieldEdges(ws, graph, file, id)
	local record = ws.files[file] --[[@as lye.sig.File]]
	local skeleton = record.skeleton
	local sub = graph.sub[id - 1]
	local classIndex = math.floor(sub / FIELD_SHIFT)
	local nameId = sub - classIndex * FIELD_SHIFT
	local name = ws.store:nameText(nameId)
	local class = skeleton.classes[classIndex]
	if not class or not name then return end
	-- A declared `---@field` is authoritative: the real query returns it before reading anything
	-- inferred, so the declaration-only answer needs no edges.
	for index = 1, #class.fields do
		if class.fields[index].name == name then return end
	end
	local tableIndex = classTableIndex(record, class)
	if tableIndex ~= 0 then
		addEdge(graph, id, nodeOf(ws, graph, Q_TFIELD, file, tableIndex * FIELD_SHIFT + nameId))
	end
	if class.methodTable then
		addEdge(graph, id, nodeOf(ws, graph, Q_TFIELD, file, class.methodTable * FIELD_SHIFT + nameId))
	end
	-- Methods are fields of the class, through the class's real owner bindings.
	local classPlain = class.name:gsub("%*+$", "")
	local maps = fileIndex(ws, graph, file)
	local methodSeen = {}
	for _, entry in ipairs(maps.methodByOwner[classPlain] or {}) do addMethodEntry(ws, graph, file, id, name, methodSeen, entry) end
	local classBase = classPlain:match("([^%.]+)$") or classPlain
	local classRoot = classBase:gsub("lib$", "")
	for _, entry in ipairs(maps.methodByBase[classBase] or {}) do addMethodEntry(ws, graph, file, id, name, methodSeen, entry) end
	for _, entry in ipairs(maps.methodByRoot[classRoot] or {}) do addMethodEntry(ws, graph, file, id, name, methodSeen, entry) end
	for index = 1, #class.selfWrites do
		local write = class.selfWrites[index]
		if write.field == name and write.expr and write.expr ~= 0 then
			walk(ws, graph, file, id, write.expr, write.functionIndex or 0, 0)
		end
	end
	for index = 1, #class.parents do
		local targets = classTargets(ws, record, class.parents[index])
		for target = 1, #targets do
			local entry = targets[target]
			addEdge(graph, id, nodeOf(ws, graph, Q_FIELD, entry.file,
				entry.class * FIELD_SHIFT + nameId))
		end
	end
end

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param id integer
local function buildNodeEdges(ws, graph, id)
	local kind = graph.kind[id - 1]
	local file = graph.file[id - 1]
	if kind == Q_SIG then
		buildSignatureEdges(ws, graph, file, id)
	elseif kind == Q_RETURNS then
		buildReturnsEdges(ws, graph, file, id)
	elseif kind == Q_LOCAL then
		buildLocalEdges(ws, graph, file, id)
	elseif kind == Q_TFIELD then
		buildTableFieldKeyEdges(ws, graph, file, id)
	elseif kind == Q_FIELD then
		buildClassFieldEdges(ws, graph, file, id)
	end
end

---@param ws lye.sig.Workspace
---@param graph lye.sig.StrataGraph
---@param file integer
local function addBaseNodes(ws, graph, file)
	local record = ws.files[file] --[[@as lye.sig.File]]
	local skeleton = record.skeleton
	for index = 1, #skeleton.functions do
		addNode(graph, Q_SIG, file, index)
		addNode(graph, Q_RETURNS, file, index)
	end
	for index = 1, columns.fileLocalCount(skeleton) do addNode(graph, Q_LOCAL, file, index) end
	for index = 1, #skeleton.tables do
		local tableRecord = skeleton.tables[index]
		local seen = {}
		for field = 1, #tableRecord.fields do
			local name = tableRecord.fields[field]
			if not seen[name] then
				seen[name] = true
				addNode(graph, Q_TFIELD, file, index * FIELD_SHIFT + ws.store:nameId(name))
			end
		end
		for write = 1, #tableRecord.writes do
			local name = tableRecord.writes[write]
			if not seen[name] then
				seen[name] = true
				addNode(graph, Q_TFIELD, file, index * FIELD_SHIFT + ws.store:nameId(name))
			end
		end
	end
	for index = 1, #skeleton.classes do
		local class = skeleton.classes[index]
		local seen = {}
		for field = 1, #class.fields do
			local name = class.fields[field].name
			if not seen[name] then
				seen[name] = true
				addNode(graph, Q_FIELD, file, index * FIELD_SHIFT + ws.store:nameId(name))
			end
		end
		for write = 1, #class.selfWrites do
			local name = class.selfWrites[write].field
			if not seen[name] then
				seen[name] = true
				addNode(graph, Q_FIELD, file, index * FIELD_SHIFT + ws.store:nameId(name))
			end
		end
		local tableIndex = classTableIndex(record, class)
		if tableIndex ~= 0 then
			local tableRecord = skeleton.tables[tableIndex]
			if tableRecord then
				for field = 1, #tableRecord.fields do
					local name = tableRecord.fields[field]
					if name ~= "__index" and not seen[name] then
						seen[name] = true
						addNode(graph, Q_FIELD, file, index * FIELD_SHIFT + ws.store:nameId(name))
					end
				end
				for write = 1, #tableRecord.writes do
					local name = tableRecord.writes[write]
					if not seen[name] and not seen[name] then
						seen[name] = true
						addNode(graph, Q_FIELD, file, index * FIELD_SHIFT + ws.store:nameId(name))
					end
				end
			end
		end
		local classPlain = class.name:gsub("%*+$", "")
		local maps = fileIndex(ws, graph, file)
		local methodSeen = {}
			---@param entry lye.sig.StrataFileEntry
			local function addMethodEntry(entry)
				if not entry or methodSeen[entry] then return end
			methodSeen[entry] = true
			local fieldName = entry.last
			if fieldName and not seen[fieldName] then
				seen[fieldName] = true
				addNode(graph, Q_FIELD, file, index * FIELD_SHIFT + ws.store:nameId(fieldName))
			end
		end
		local classBase = classPlain:match("([^%.]+)$") or classPlain
		local classRoot = classBase:gsub("lib$", "")
		for _, entry in ipairs(maps.methodByOwner[classPlain] or {}) do addMethodEntry(entry) end
		for _, entry in ipairs(maps.methodByBase[classBase] or {}) do addMethodEntry(entry) end
		for _, entry in ipairs(maps.methodByRoot[classRoot] or {}) do addMethodEntry(entry) end
		local providerNames = {}
		local classProvider = ws.classProviders and ws.classProviders[class.name]
		if classProvider then
			for fieldName in pairs(classProvider) do providerNames[#providerNames + 1] = fieldName end
		end
		if tableIndex ~= 0 and skeleton.tables[tableIndex] and ws.importProviders and record.canonicalPath then
			local exportPath = skeleton.tables[tableIndex].exportPath
			local byPath = exportPath ~= nil and ws.importProviders[record.canonicalPath] or nil
			local byField = byPath and byPath[exportPath]
			if byField then
				for fieldName in pairs(byField) do providerNames[#providerNames + 1] = fieldName end
			end
		end
		for providerIndex = 1, #providerNames do
			local fieldName = providerNames[providerIndex]
			if not seen[fieldName] then
				seen[fieldName] = true
				addNode(graph, Q_FIELD, file, index * FIELD_SHIFT + ws.store:nameId(fieldName))
			end
		end
	end
end

local SCRATCH_ARRAYS = {}
local COMP_ARRAYS = {}
---@class lye.sig.StrataScratch
---@field index ffi.array<ffi.uint32_t>
---@field low ffi.array<ffi.uint32_t>
---@field onStack ffi.array<ffi.uint8_t>
---@field stack ffi.array<ffi.uint32_t>
---@field frameNode ffi.array<ffi.uint32_t>
---@field frameNext ffi.array<ffi.uint32_t>
---@field frameEntered ffi.array<ffi.uint8_t>

---@type lye.sig.StrataScratch
local scratch = {}
local scratchCapacity = 0

--- Scratch arrays for Tarjan, reused across builds. A fresh Lua table per node/edge made every
--- component rebuild allocate several tables; flat arrays are cleared in C and stay small.
---@param count integer
---@return lye.sig.StrataScratch
local function ensureScratch(count)
	if scratch.index == nil or count > scratchCapacity then
		local capacity = scratchCapacity > 0 and scratchCapacity + math.floor(scratchCapacity / 2) or 256
		while capacity < count do capacity = capacity + math.floor(capacity / 2) end
		scratchCapacity = capacity
		local size = capacity + 1
		scratch.index = allocate(size, "uint32_t", SCRATCH_ARRAYS)
		scratch.low = allocate(size, "uint32_t", SCRATCH_ARRAYS)
		scratch.onStack = allocate(size, "uint8_t", SCRATCH_ARRAYS)
		scratch.stack = allocate(size, "uint32_t", SCRATCH_ARRAYS)
		scratch.frameNode = allocate(size, "uint32_t", SCRATCH_ARRAYS)
		scratch.frameNext = allocate(size, "uint32_t", SCRATCH_ARRAYS)
		scratch.frameEntered = allocate(size, "uint8_t", SCRATCH_ARRAYS)
	end
	ffi.fill(scratch.index, (count + 1) * 4, 0)
	ffi.fill(scratch.onStack, count + 1, 0)
	return scratch
end

--- Tarjan over the graph using flat reused arrays, nodes visited in id order. Components are
--- numbered as their roots finish; the numbering is deterministic because node ids are created
--- in sorted file order and then in expression order.
---@param graph lye.sig.StrataGraph
---@param firstStart integer?
---@param baseCount integer?
---@param oldComp ffi.array<ffi.uint32_t>?
---@param oldNodes integer?
---@return ffi.array<ffi.uint32_t> component
---@return integer count
local function components(graph, firstStart, baseCount, oldComp, oldNodes)
	local count = graph.count
	local s = ensureScratch(count)
	local index, low, onStack, stack = s.index, s.low, s.onStack, s.stack
	local frameNode, frameNext, frameEntered = s.frameNode, s.frameNext, s.frameEntered
	local comp = allocate(count + 1, "uint32_t", COMP_ARRAYS)
	if oldComp ~= nil and oldNodes ~= nil then
		ffi.copy(comp, oldComp, (oldNodes + 1) * 4)
	end
	local top, counter, componentCount, frameCount = 0, 0, baseCount or 0, 0
	for start = firstStart or 1, count do
		if index[start] == 0 then
			frameCount = frameCount + 1
			frameNode[frameCount] = start
			frameNext[frameCount] = 1
			frameEntered[frameCount] = 0
			while frameCount > 0 do
				local node = frameNode[frameCount]
				if frameEntered[frameCount] == 0 then
					counter = counter + 1
					index[node] = counter
					low[node] = counter
					top = top + 1
					stack[top] = node
					onStack[node] = 1
					frameEntered[frameCount] = 1
				end
				local slot = node - 1
				local edgeStart, edgeCount = graph.edgeStart[slot], graph.edgeCount[slot]
				local descended = false
				if edgeCount > 0 then
					local nextEdge = frameNext[frameCount]
					while nextEdge <= edgeCount do
						local target = graph.edgeTarget[edgeStart + nextEdge - 1]
						nextEdge = nextEdge + 1
						frameNext[frameCount] = nextEdge
						if index[target] == 0 then
							frameCount = frameCount + 1
							frameNode[frameCount] = target
							frameNext[frameCount] = 1
							frameEntered[frameCount] = 0
							descended = true
							break
						elseif onStack[target] ~= 0 and index[target] < low[node] then
							low[node] = index[target]
						end
					end
				end
				if not descended then
					if low[node] == index[node] then
						componentCount = componentCount + 1
						repeat
							local member = stack[top]
							top = top - 1
							onStack[member] = 0
							comp[member] = componentCount
						until member == node
					end
					frameCount = frameCount - 1
					if frameCount > 0 then
						local parent = frameNode[frameCount]
						if low[node] < low[parent] then low[parent] = low[node] end
					end
				end
			end
		end
	end
	return comp, componentCount
end

--- A component member's human label, the same naming `query` uses for cycle findings.
---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param sub number
---@return string
local function itemLabel(ws, kind, file, sub)
	local record = ws.files[file]
	local skeleton = record and record.skeleton
	if not skeleton then return tostring(sub) end
	if kind == Q_SIG or kind == Q_RETURNS then
		local fnRecord = skeleton.functions[sub]
		return fnRecord and fnRecord.id or tostring(sub)
	elseif kind == Q_LOCAL then
		if sub >= 1 and sub <= columns.fileLocalCount(skeleton) then
			return columns.fileLocalName(skeleton, sub)
		end
		return tostring(sub)
	elseif kind == Q_FIELD then
		local classIndex = math.floor(sub / FIELD_SHIFT)
		local nameId = sub - classIndex * FIELD_SHIFT
		local class = skeleton.classes[classIndex]
		local name = ws.store:nameText(nameId) or tostring(nameId)
		return (class and class.name or tostring(classIndex)) .. "." .. name
	elseif kind == Q_TFIELD then
		local tableIndex = math.floor(sub / FIELD_SHIFT)
		local nameId = sub - tableIndex * FIELD_SHIFT
		local tableRecord = skeleton.tables[tableIndex]
		local name = ws.store:nameText(nameId) or tostring(nameId)
		return (tableRecord and tableRecord.name or tostring(tableIndex)) .. "." .. name
	end
	return tostring(sub)
end

--- The number of return positions a function's body can produce.
---@param record lye.skeleton.Function
---@return integer
local function returnPositions(record)
	local count = 0
	local statementCount = columns.returnCount(record)
	for index = 1, statementCount do
		local valueCount = columns.returnValueCount(record, index)
		if valueCount > count then count = valueCount end
	end
	return count
end

---@param text string
---@return boolean
local function variadicTail(text)
	return text:match("^%s*%.%.%.") ~= nil or text:match("%.%.%.%s*$") ~= nil
end

--- Whether a function's return annotations cover every position its body can return.
---@param record lye.skeleton.Function
---@return boolean
local function returnsComplete(record)
	local count = columns.annotationReturnCount(record)
	if count == 0 then return returnPositions(record) == 0 end
	if variadicTail(columns.annotationReturn(record, count)) then return true end
	return count >= returnPositions(record)
end

--- Sorted file indices for the graph, maintained between rebuilds: existing files keep their
--- order, and newly loaded files are merged in, so an edit or a require does not re-sort the
--- whole workspace.
---@param ws lye.sig.Workspace
---@return integer[]
local function sortedFiles(ws)
	local files = ws.files
	local fileCount = ws.fileCount
	local cached = ws.strataOrder
	local known = ws.strataOrderCount or 0
	if cached ~= nil and known == fileCount then
		local active = 0
		local valid = true
		for index = 1, #cached do
			local record = files[cached[index]]
			if record == nil or record.removed then valid = false; break end
			active = active + 1
		end
		if valid and active == fileCount then return cached end
	end
	if cached ~= nil and known < fileCount then
		local kept = {}
		local valid = true
		for index = 1, #cached do
			local file = cached[index]
			local record = files[file]
			if record == nil or record.removed then valid = false; break end
			kept[#kept + 1] = file
		end
		if valid then
			local added = {}
			for index = known + 1, fileCount do
				local record = files[index]
				if record and not record.removed then added[#added + 1] = index end
			end
			table.sort(added, function(left, right)
				return (files[left] --[[@as lye.sig.File]]).path < (files[right] --[[@as lye.sig.File]]).path
			end)
			local merged = {}
			local leftAt, rightAt = 1, 1
			while leftAt <= #kept and rightAt <= #added do
				local left, right = kept[leftAt], added[rightAt]
				if (files[left] --[[@as lye.sig.File]]).path <= (files[right] --[[@as lye.sig.File]]).path then
					merged[#merged + 1] = left
					leftAt = leftAt + 1
				else
					merged[#merged + 1] = right
					rightAt = rightAt + 1
				end
			end
			for index = leftAt, #kept do merged[#merged + 1] = kept[index] end
			for index = rightAt, #added do merged[#merged + 1] = added[index] end
			ws.strataOrder = merged
			ws.strataOrderCount = fileCount
			return merged
		end
	end
	local order = {}
	for index = 1, fileCount do
		local record = files[index]
		-- The node ids are this file order: leaving a record out because its skeleton is not in
		-- hand would renumber every file after it.
		if record and not record.removed then order[#order + 1] = index end
	end
	table.sort(order, function(left, right)
		return (files[left] --[[@as lye.sig.File]]).path < (files[right] --[[@as lye.sig.File]]).path
	end)
	ws.strataOrder = order
	ws.strataOrderCount = fileCount
	return order
end

--- A stable fingerprint of one node's outgoing edges, so an edit that leaves the graph's edges
--- unchanged keeps the previous components instead of running Tarjan again.
---@param graph lye.sig.StrataGraph
---@param slot integer
---@return integer
local function edgeFingerprint(graph, slot)
	local start, count = graph.edgeStart[slot], graph.edgeCount[slot]
	local hash = 2166136261 + count
	for index = 0, count - 1 do
		hash = bit.bxor(hash, graph.edgeTarget[start + index])
		hash = (hash * 16777619) % 4294967296
	end
	return hash
end

--- Build the static graph and its components for the current revision.
---@param ws lye.sig.Workspace
---@return lye.sig.StrataBuild
function strata.ensure(ws)
	local previous = ws.strata
	if previous and previous.revision == ws.revision then return previous end
	local graph = ws.strataGraph
	local first = graph == nil
	if first then
		graph = {
			kind = nil, file = nil, sub = nil, built = nil,
			edgeStart = nil, edgeCount = nil, edgeCapacity = nil, edgeTarget = nil,
			edgeUsed = 0, edgePoolCapacity = 0,
			freeEdgeStart = {}, freeEdgeCapacity = {}, freeEdgeCount = 0,
			nodeCapacity = 0,
			index = {}, count = 0, edgeHash = {},
			walking = {}, fileHash = {}, methodIndex = {}, fileIndex = {},
		} --[[@as lye.sig.StrataGraph]]
		ws.strataGraph = graph
	end
	graph = graph --[[@as lye.sig.StrataGraph]]
	-- Deterministic node ids: files in canonical path order.
	local order = sortedFiles(ws)
	-- Only a file whose text changed gets its nodes and edges re-derived. A revision that only
	-- invalidates resolution reuses the graph and its components.
	local dirty, dirtyCount, existingDirty = {}, 0, false
	for position = 1, #order do
		local file = order[position]
		local hash = ws.files[file].contentHash
		local previousHash = graph.fileHash[file]
		if first or previousHash ~= hash then
			if not first and previousHash ~= nil then existingDirty = true end
			dirty[file] = true
			dirtyCount = dirtyCount + 1
			graph.fileHash[file] = hash
			graph.methodIndex[file] = nil
			graph.fileIndex[file] = nil
		end
	end
	if dirtyCount == 0 and previous then
		-- Nothing the graph is derived from changed; keep the components as they are.
		previous.revision = ws.revision
		return previous
	end
	local countBefore = graph.count
	for position = 1, #order do
		local file = order[position]
		if first or dirty[file] then addBaseNodes(ws, graph, file) end
	end
	local graphChanged = first or graph.count ~= countBefore
	if dirtyCount > 0 then
		for node = 1, graph.count do
			if dirty[graph.file[node - 1]] then
				graph.edgeCount[node - 1] = 0
				graph.built[node - 1] = 0
			end
		end
		local node = 1
		while node <= graph.count do
			local slot = node - 1
			if graph.built[slot] == 0 then
				graph.built[slot] = 1
				buildNodeEdges(ws, graph, node)
				local hash = edgeFingerprint(graph, slot)
				if graph.edgeHash[slot] ~= hash then graphChanged = true end
				graph.edgeHash[slot] = hash
			end
			node = node + 1
		end
	end
	if graph.count ~= countBefore then graphChanged = true end
	if previous ~= nil and not graphChanged then
		previous.revision = ws.revision
		return previous
	end
	local appendOnly = previous ~= nil and not first and graph.count > countBefore and not existingDirty
	if appendOnly then
		for node = countBefore + 1, graph.count do
			local slot = node - 1
			local start, edgeCount = graph.edgeStart[slot], graph.edgeCount[slot]
			for index = 0, edgeCount - 1 do
				if graph.edgeTarget[start + index] <= countBefore then appendOnly = false; break end
			end
			if not appendOnly then break end
		end
	end
	local comp, compCount
	if appendOnly then
		comp, compCount = components(graph, countBefore + 1, previous.count,
			previous.componentOfNode, countBefore)
	else
		comp, compCount = components(graph)
	end
	local sizes = allocate(compCount + 1, "uint32_t", COMP_ARRAYS)
	local flags = allocate(compCount + 1, "uint8_t", COMP_ARRAYS)
	local mutualOk = allocate(compCount + 1, "uint8_t", COMP_ARRAYS)
	local hasField = allocate(compCount + 1, "uint8_t", COMP_ARRAYS)
	ffi.fill(mutualOk, compCount + 1, 1)
	for nodeId = 1, graph.count do
		local compId = comp[nodeId]
		local kind = graph.kind[nodeId - 1]
		sizes[compId] = sizes[compId] + 1
		if kind == Q_FIELD then hasField[compId] = 1 end
		if kind ~= Q_SIG and kind ~= Q_RETURNS then mutualOk[compId] = 0 end
	end
	local classCounts = {}
	local mutualCount, classFieldCount = 0, 0
	for compId = 1, compCount do
		local value = 0
		-- A component of one key is a self-recursive read (a recursive local function's returns
		-- reading the same returns, a self-returning signature). It is a cycle too:
		-- cover it with the same rule so the answer cannot depend on warm order.
		if mutualOk[compId] ~= 0 and sizes[compId] > 1 then
			value = value + MUTUAL
			mutualCount = mutualCount + 1
		end
		if hasField[compId] ~= 0 then
			value = value + CLASS_FIELD
			classFieldCount = classFieldCount + 1
		end
		flags[compId] = value
	end
	if mutualCount > 0 then classCounts[MUTUAL] = mutualCount end
	if classFieldCount > 0 then classCounts[CLASS_FIELD] = classFieldCount end
	local built = {
		revision = ws.revision,
		epoch = previous and previous.epoch + 1 or 1,
		flags = flags,
		sizes = sizes,
		classCounts = classCounts,
		complete = {},
		count = compCount,
		componentOfNode = comp,
		graph = graph,
	}
	local fileCount = ws.fileCount
	ws.strata = built
	assert(fileCount == ws.fileCount, "strata build must not add files")
	return built
end

--- The current build, rebuilt when an input revision moved.
---@param ws lye.sig.Workspace
---@return lye.sig.StrataBuild?
function strata.current(ws)
	local built = ws.strata
	if built and built.revision == ws.revision then return built end
	return strata.ensure(ws)
end

---@param kind integer
---@return boolean
function strata.isRuleKind(kind)
	return kind == Q_SIG or kind == Q_RETURNS or kind == Q_LOCAL or kind == Q_TFIELD
		or kind == Q_FIELD
end

---@param built lye.sig.StrataBuild
---@param kind integer
---@param file integer
---@param sub number
---@return integer component id, or 0 when the key is not a node
function strata.componentOf(built, kind, file, sub)
	-- The graph already indexes a node by (kind, file, sub); the component array answers from the
	-- node id, so no second nested map over every node is kept.
	local graph = built.graph
	local byKind = graph.index[kind]
	local byFile = byKind and byKind[file]
	local node = byFile and byFile[sub]
	if node == nil then return 0 end
	return built.componentOfNode[node] or 0
end

---@param built lye.sig.StrataBuild
---@param compId integer
---@return boolean
function strata.enabled(built, compId)
	if compId == 0 then return false end
	return (built.flags[compId] or 0) ~= 0
end

---@param ws lye.sig.Workspace
---@param file integer
---@param text string?
---@return boolean
local function parses(ws, file, text)
	if not text or text == "" then return false end
	-- This is only a grammar probe for whether a declaration is complete; it has no class
	-- generic frame, so unresolved names must not become findings on the declaration.
	local context = signatureState.get("context")
	context.pushFrame(ws, file)
	local parsed = context.parseQuiet(text)
	context.popFrame()
	return parsed ~= nil
end

--- The static class of a query key: its declaration-only answer is trustworthy only when the
--- declaration is complete (5b). Values of value items are never used.
---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param sub number
---@return boolean
local function declarationComplete(ws, kind, file, sub)
	local record = ws.files[file]
	if not record or not record.skeleton then return false end
	local skeleton = record.skeleton
	if kind == Q_LOCAL or kind == Q_TFIELD then return false end
	if kind == Q_RETURNS then
		local fnRecord = skeleton.functions[sub]
		if not fnRecord then return false end
		if not returnsComplete(fnRecord) then return false end
		return columns.annotationReturnCount(fnRecord) > 0
	end
	if kind == Q_SIG then
		local fnRecord = skeleton.functions[sub]
		if not fnRecord then return false end
		if columns.annotationReturnCount(fnRecord) == 0 then return false end
		if not returnsComplete(fnRecord) then return false end
		local returnsStart = fnRecord.isMethod and 2 or 1
		local paramCount = columns.paramCount(fnRecord)
		for index = returnsStart, paramCount do
			local name, typeText = columns.paramName(fnRecord, index), columns.paramTypeText(fnRecord, index)
			if name ~= "..." then
				if not parses(ws, file, typeText) then return false end
			elseif not parses(ws, file, columns.annotationVararg(fnRecord)) then
				return false
			end
		end
		return true
	end
	if kind == Q_FIELD then
		local classIndex = math.floor(sub / FIELD_SHIFT)
		local nameId = sub - classIndex * FIELD_SHIFT
		local class = skeleton.classes[classIndex]
		local name = ws.store:nameText(nameId)
		if not class or not name then return false end
		for index = 1, #class.fields do
			local field = class.fields[index]
			if field.name == name then return parses(ws, file, field.type) end
		end
		return false
	end
	return false
end

---@param ws lye.sig.Workspace
---@param built lye.sig.StrataBuild
---@param kind integer
---@param file integer
---@param sub number
---@return boolean
local function complete(built, ws, kind, file, sub)
	local byKind = built.complete[kind]
	if not byKind then byKind = {}; built.complete[kind] = byKind end
	local byFile = byKind[file]
	if not byFile then byFile = {}; byKind[file] = byFile end
	local held = byFile[sub]
	if held ~= nil then return held end
	local value = declarationComplete(ws, kind, file, sub)
	byFile[sub] = value
	return value
end

--- The declaration-only answer for a same-component read. Complete declarations answer exactly
--- what the real query would; every other key answers `unknown`.
---@param ws lye.sig.Workspace
---@param kind integer
---@param file integer
---@param sub number
---@return integer
function strata.declared(ws, kind, file, sub)
	local built = ws.strata
	if not built then return ws.held[ws.errorUnknown] --[[@as integer]] end
	if not complete(built, ws, kind, file, sub) then
		if kind == Q_RETURNS then
			local record = ws.files[file] and ws.files[file].skeleton.functions[sub]
			if record and columns.annotationReturnCount(record) > 0 and returnsComplete(record) then
				local value = signatureState.get("annotate").declaredReturn(ws, file, sub)
				if value and value ~= 0 then return value end
			end
		end
		return ws.held[ws.errorUnknown] --[[@as integer]]
	end
	if kind == Q_RETURNS then
		local value = signatureState.get("annotate").declaredReturn(ws, file, sub)
		if value and value ~= 0 then return value end
		return ws.held[ws.errorUnknown] --[[@as integer]]
	end
	local query = signatureState.get("query")
	local saved = query.declaring
	query.declaring = true
	local value = query.computeDirect(ws, kind, file, sub)
	query.declaring = saved
	if value == 0 then return ws.held[ws.errorUnknown] --[[@as integer]] end
	return value
end

--- The component hints `strata.stats` reports: the deterministic anchor of each component, the
--- lowest path then lowest label among its nodes. Only a tool asks for them, so they are read when
--- it does: computing them with the graph made every build read every node's skeleton.
---@param ws lye.sig.Workspace
---@param built lye.sig.StrataBuild
---@return table<integer, string>
local function anchorLabels(ws, built)
	local graph = built.graph
	---@type table<integer, string>
	local bestPath = {}
	---@type table<integer, string>
	local bestLabel = {}
	---@type table<integer, string>
	local labels = {}
	for nodeId = 1, graph.count do
		local compId = built.componentOfNode[nodeId]
		if compId then
			local file = graph.file[nodeId - 1]
			local record = ws.files[file]
			local path = record and record.path or ""
			local label = itemLabel(ws, graph.kind[nodeId - 1], file, graph.sub[nodeId - 1])
			if not bestPath[compId] or path < bestPath[compId]
				or (path == bestPath[compId] and label < bestLabel[compId]) then
				bestPath[compId], bestLabel[compId], labels[compId] = path, label, label
			end
		end
	end
	return labels
end

--- A plain summary of the current build for a tool: node and edge counts, the size histogram, the
--- component classes and every multi-node component's members. No behaviour, no logging.
---@param ws lye.sig.Workspace
---@return lye.sig.StrataStats
function strata.stats(ws)
	local built = strata.ensure(ws)
	local graph = built.graph
	---@type table<string, integer>
	local histogram = {}
	for comp = 1, built.count do
		local size = built.sizes[comp]
		local bucket
		if size <= 1 then bucket = "1"
		elseif size <= 2 then bucket = "2"
		elseif size <= 5 then bucket = "3-5"
		elseif size <= 10 then bucket = "6-10"
		elseif size <= 25 then bucket = "11-25"
		elseif size <= 50 then bucket = "26-50"
		elseif size <= 100 then bucket = "51-100"
		elseif size <= 250 then bucket = "101-250"
		else bucket = ">250" end
		histogram[bucket] = (histogram[bucket] or 0) + 1
	end
	local edges = 0
	for node = 1, graph.count do
		edges = edges + graph.edgeCount[node - 1]
	end
	local components = {}
	local anchors = anchorLabels(ws, built)
	for comp = 1, built.count do
		if built.flags[comp] ~= 0 then
			local members = {}
			for node = 1, graph.count do
				if built.componentOfNode[node] == comp then
					members[#members + 1] = itemLabel(ws, graph.kind[node - 1], graph.file[node - 1], graph.sub[node - 1])
				end
			end
			components[#components + 1] = {
				id = comp, size = built.sizes[comp], flags = built.flags[comp],
				anchor = anchors[comp], members = members,
			}
		end
	end
	return {
		nodes = graph.count, edges = edges, components = built.count,
		histogram = histogram, classCounts = built.classCounts, multi = components,
	}
end



--- The canonical member list of a static component: kind, then file path, then sub-key.
---@param ws lye.sig.Workspace
---@param comp integer
---@return {kind: integer, file: integer, sub: number, entry: integer, path: string}[]
function strata.members(ws, comp)
	local built = ws.strata
	local graph = built and built.graph
	if not graph then return {} end
	local query = signatureState.get("query")
	local list = {}
	for node = 1, graph.count do
		if built.componentOfNode[node] == comp then
			local file = graph.file[node - 1]
			local record = ws.files[file]
			local kind = graph.kind[node - 1]
			local sub = graph.sub[node - 1]
			list[#list + 1] = {
				kind = kind, file = file, sub = sub,
				entry = query.entry(ws, kind, file, sub),
				path = record and record.path or "",
			}
		end
	end
	table.sort(list, function(left, right)
		if left.kind ~= right.kind then return left.kind < right.kind end
		if left.path ~= right.path then return left.path < right.path end
		return left.sub < right.sub
	end)
	return list
end

return strata
