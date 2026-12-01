--[[
	Dependency recording for refinement.

	Refinement works a node again when something it was worked out from moved. This module keeps
	the record of those inputs and the version of each: a node's cached entry and row, a name's
	flow state, a shape's row, and the return table a call reads.

	The record is made while `infer.of` computes, so a node's inputs are exactly the cells it read.
	One frame is open per computation; a read lands in the innermost frame. A computed child is
	recorded in its parent as its cache entry and row, not as its own inputs: a parent changes only
	when the child's answer changes.

	A row is versioned, not hashed. `lye-doc.arena` reports every row write through `arena.onWrite`,
	so a version is bumped in one table assignment and a read records a number. Only rows that have
	been read get an entry, which keeps the map the size of the interesting set.

	Switches, all read once at load:

	- LYE_SHADOW=1 runs today's full refinement with the record open. After each round it compares
	  the nodes whose answer moved with the nodes the record predicted; a node outside the
	  prediction is logged as a missing input. The cache is also dumped round by round into
	  LYE_SHADOW_DUMP, when set, so two runs can be diffed where they first disagree.
	- LYE_DEPS_SWITCH=1 refines only the predicted set. This is the mode the snapshot gate has to
	  pass before it can become the default.
	- LYE_DEPS=1 records without changing what refinement visits.
	- LYE_REFINE_STATS=1 collects the round counters. Only the switches above pay for recording.

	Nothing here runs unless one of those is set: the default analysis path is untouched.
]]

local bit = require("bit")

local shadow = {}

--- Whether refinement is driven by the record, rather than by a walk of every placeholder. Not
--- the default: the record has not been proved complete over the corpus yet.
shadow.switched = os.getenv("LYE_DEPS_SWITCH") == "1"
--- Whether today's full refinement runs for the recording to be checked against. Implies recording.
shadow.verify = os.getenv("LYE_SHADOW") == "1"
--- Whether recording runs at all. Either mode above needs it, and LYE_DEPS=1 alone records without
--- changing what refinement visits.
shadow.enabled = shadow.verify or shadow.switched or os.getenv("LYE_DEPS") == "1"
--- Whether refinement counters are collected. Off: the clock reads alone would cost more than the
--- rounds on a small file.
shadow.metricsEnabled = os.getenv("LYE_REFINE_STATS") == "1" or shadow.verify or shadow.switched
--- Whether the cache is dumped after each round. Read once: the environment cannot change.
shadow.dumpEnabled = os.getenv("LYE_SHADOW_DUMP") ~= nil

---@class lye.shadow.Types
---@field KIND table<string, integer>
---@field isMutable fun(held: lye.Type): boolean
---@field isNarrowed fun(held: lye.Type): boolean
---@field display fun(held: lye.Type): string

---@class lye.shadow.Arena
---@field onWrite (fun(arenaIndex: integer, id: integer))?

--- The lye-doc modules are only needed to record, so a run with every switch off does not load
--- them and pays one boolean test on the analysis path instead.
---@type lye.shadow.Types
local types
---@type lye.shadow.Arena
local arena
---@type table<string, integer>
local KIND
if shadow.enabled then
	types = require("lye-doc.type")
	arena = require("lye-doc.arena")
	KIND = types.KIND
end

---@class lye.shadow.Metrics
---@field refines integer refinement rounds run
---@field examined integer placeholder entries looked at
---@field recomputed integer nodes worked out again (or promoted in place)
---@field narrowed integer narrowed reads worked out again
---@field tables integer table literals rebuilt
---@field changed integer nodes whose cached answer moved, verification mode only
---@field missed integer changed nodes the record did not predict, verification mode only
---@field time number clock seconds spent inside refinement
---@field checked integer records examined for staleness
---@field missCache integer misses whose input was a cached node
---@field missRow integer misses whose input was a row
---@field missNoRecord integer misses with no record at all
---@field missOwnRow integer misses that rewrote the node's own row in place
---@field logged integer misses written out
local metrics = {
	refines = 0, examined = 0, recomputed = 0, narrowed = 0, tables = 0,
	changed = 0, missed = 0, time = 0, checked = 0,
	missCache = 0, missRow = 0, missNoRecord = 0, missOwnRow = 0, logged = 0,
}
shadow.metrics = metrics

---@param held lye.Type?
---@return number
local function keyOf(held)
	if held == nil then return 0 end
	return held.arena * 4294967296 + held.id
end
shadow.keyOf = keyOf

--- A row handle as the key its version is stored under.
---@param held lye.Type
local function rowKeyOf(held)
	return held.arena * 4294967296 + held.id
end

--- Two 32-bit accumulators, folded into one number that is exact in a double.
---@param high integer
---@param low integer
---@return number
local function stamp(high, low)
	return high * 2097152 + bit.band(low, 2097151)
end

---@param hash integer
---@param value integer
---@return integer
local function mix(hash, value)
	hash = bit.bxor(hash, value)
	hash = bit.rol(hash, 13)
	return bit.bxor(hash, bit.rshift(hash, 7))
end

--- The state of a name as `typeAt` would read it. The version is bumped by every write to a field
--- `typeAt` reads, so a stamp is one lookup: hashing the assignment list here would make a read
--- quadratic in the number of writes, which is the cost the flow cache exists to avoid.
---@param session lye.shadow.Session
---@param variable lye.analyzer.Variable
---@return number
local function variableStamp(session, variable)
	local history = variable.depVersion or 0
	local result = session.result
	local facts = result ~= nil and result.factsVersion or 0
	return stamp(mix(0x811c9dc5, history), mix(0x01000193, facts))
end
shadow.variableStamp = variableStamp

--- A write to a field `typeAt` reads. Called from every site that changes a name's type state.
---@param variable lye.analyzer.Variable
function shadow.touch(variable)
	variable.depVersion = (variable.depVersion or 0) + 1
end

--- Which names hold each row in their flow state. A placeholder promoted in place is a new answer
--- for every name that holds it, and the promotion does not know which names those are. The name
--- registers when its state is read, so a later write can move the version the reader compares.
---@param session lye.shadow.Session
---@param variable lye.analyzer.Variable
local function watchVariable(session, variable)
	local version = variable.depVersion or 0
	if variable.watchedVersion == version then return end
	variable.watchedVersion = version
	local watching = session.watch
	---@param held lye.Type?
	local function add(held)
		if held == nil then return end
		local key = rowKeyOf(held)
		local names = watching[key]
		if names == nil then
			names = {}
			watching[key] = names
		end
		names[variable] = true
	end
	add(variable.declared)
	add(variable.inferred)
	add(variable.initializer)
	add(variable.evolvedType)
	local assignments = variable.assignments
	for index = 1, #assignments do add(assignments[index].type) end
end

--- The row a value names, made versioned on first use so a later write is seen.
---@param session lye.shadow.Session
---@param held lye.Type
---@return number key
---@return integer version
local function rowVersion(session, held)
	local key = rowKeyOf(held)
	local version = session.rows[key]
	if version == nil then
		version = 0
		session.rows[key] = version
	end
	return key, version
end

--- How many related rows one read may record. A class graph can be large and deeply shared; a
--- read's answer is decided by the rows near it, and the budget keeps one read from walking the
--- whole arena.
local relatedBudget = 0

--- Record a row and the rows a read of it can reach: a class's parents and metatable, a list's
--- element, an index signature, a union's members, a callable's results and parameters, and a
--- shape's field values. Any of them can move the answer a read of this value gives.
---@param session lye.shadow.Session
---@param frame lye.shadow.Frame
---@param held lye.Type
---@param depth integer
local function recordRelated(session, frame, held, depth)
	if relatedBudget <= 0 then return end
	relatedBudget -= 1
	local rows = frame.rows
	if rows == nil then
		rows = {}
		frame.rows = rows
	end
	local key, version = rowVersion(session, held)
	rows[key] = version
	if depth <= 0 then return end
	local metatable = held:metatable()
	if metatable ~= nil then recordRelated(session, frame, metatable, depth - 1) end
	for index = 1, held:parentCount() do
		recordRelated(session, frame, held:parentAt(index), depth - 1)
	end
	local element = held:element()
	if element ~= nil then recordRelated(session, frame, element, depth - 1) end
	local indexed = held:indexed()
	if indexed ~= nil then
		if indexed.keyType ~= nil then recordRelated(session, frame, indexed.keyType, depth - 1) end
		if indexed.type ~= nil then recordRelated(session, frame, indexed.type, depth - 1) end
	end
	local kind = held:kind()
	if kind == KIND.union or kind == KIND.intersection then
		for index = 1, held:memberCount() do
			recordRelated(session, frame, held:memberAt(index), depth - 1)
		end
	elseif kind == KIND.fn then
		local returns = held:returns()
		if returns ~= nil then recordRelated(session, frame, returns, depth - 1) end
		for index = 1, held:paramCount() do
			recordRelated(session, frame, held:paramAt(index), depth - 1)
		end
	elseif kind == KIND.object or kind == KIND.class then
		-- The field rows are inputs without walking what each field holds: a read of one field
		-- records its own answer's dependencies when it makes it.
		for index = 1, held:fieldCount() do
			if relatedBudget <= 0 then return end
			relatedBudget -= 1
			local _, field = held:fieldAt(index)
			if field ~= nil then
				local fieldKey, fieldVersion = rowVersion(session, field)
				rows[fieldKey] = fieldVersion
			end
		end
	end
end

--- Record one value a computation read, with the rows its answer depends on.
---@param session lye.shadow.Session
---@param frame lye.shadow.Frame
---@param held lye.Type
---@param depth integer
local function recordValue(session, frame, held, depth)
	relatedBudget = 64
	recordRelated(session, frame, held, depth)
end

--- Record that the innermost computation read a value's row.
---@param session lye.shadow.Session
---@param frame lye.shadow.Frame
---@param held lye.Type?
local function recordRow(session, frame, held)
	if held == nil then return end
	local rows = frame.rows
	if rows == nil then
		rows = {}
		frame.rows = rows
	end
	local key, version = rowVersion(session, held)
	rows[key] = version
end

--- Record that the innermost computation read a node's cached entry.
---@param session lye.shadow.Session
---@param frame lye.shadow.Frame
---@param node integer
---@param held lye.Type?
local function recordCache(session, frame, node, held)
	local entries = frame.cacheEntries
	if entries == nil then
		entries = {}
		frame.cacheEntries = entries
	end
	entries[node] = keyOf(held)
	if held ~= nil then recordValue(session, frame, held, 2) end
end

--- The innermost open computation, or nil outside one.
---@param session lye.shadow.Session
local function frameOf(session)
	local depth = session.depth
	if depth == 0 then return nil end
	return session.frames[depth]
end

--- Whether a computed answer is one refinement can still revisit: a placeholder, a narrowed read,
--- or a literal whose shape a later value can still reach.
---@param held lye.Type
local function isCandidate(held)
	if types.isMutable(held) or types.isNarrowed(held) then return true end
	local kind = held:kind()
	return kind == KIND.object or kind == KIND.array or kind == KIND.class
end

---@class lye.shadow.Frame
---@field node integer the node being worked out
---@field cacheEntries table<integer, number>? node -> cached handle read
---@field rows table<number, integer>? row key -> version read
---@field vars table<table, number>? name -> state hash read
---@field rets table<string, number>? callee name -> return handle read

---@class lye.shadow.Session
---@field result lye.analyzer.Result
---@field rows table<number, integer> row key -> version
---@field deps table<integer, lye.shadow.Frame> node -> the inputs it was worked out from
---@field frames lye.shadow.Frame[]
---@field depth integer
---@field parent lye.shadow.Session?
---@field verify boolean
---@field watch table<number, table<lye.analyzer.Variable, boolean>> row key -> names holding it
---@field snapshot { keys: table<integer, number>, versions: table<number, number>, texts: table<integer, string>? }?
---@field predictions table<integer, boolean>?
local Session = {}
Session.__index = Session

--- The session whose refinement is running, innermost first. Row writes bump the version in each
--- one: a file analysed for a `require` is read while its caller's analysis is open.
---@type lye.shadow.Session?
local active

---@param result lye.analyzer.Result
---@return lye.shadow.Session?
function shadow.newSession(result)
	if not shadow.enabled then return nil end
	local session = setmetatable({
		result = result, rows = {}, deps = {}, frames = {}, depth = 0,
		parent = active, verify = shadow.verify, watch = {},
	}, Session)
	active = session
	return session
end

---@param session lye.shadow.Session?
function shadow.finishSession(session)
	if session == nil then return end
	if active == session then active = session.parent end
end

-- Every row write reports here. Only rows that have been read have a version to move; a row read
-- for the first time is stamped when it is read. Nothing listens when recording is off, so the
-- hook stays nil and `lye-doc.arena` skips the call.
if shadow.enabled then
	arena.onWrite = function(arenaIndex, id)
		local key = arenaIndex * 4294967296 + id
		local session = active
		while session ~= nil do
			local version = session.rows[key]
			if version ~= nil then session.rows[key] = version + 1 end
			local names = session.watch[key]
			if names ~= nil then
				for variable in pairs(names) do
					variable.depVersion = (variable.depVersion or 0) + 1
				end
			end
			session = session.parent
		end
	end
end

--- A node's computation opens. Every path out of `infer.of` closes it, including the ones that
--- return without caching.
---@param node integer
function Session:enter(node)
	local depth = self.depth + 1
	self.depth = depth
	self.frames[depth] = { node = node }
end

--- The node's computation ended; what it read is its own record if refinement can still revisit
--- it, and its answer is recorded in the parent as an input there.
---@param ctx lye.infer.Context
---@param node integer
---@param value lye.Type
function Session:leave(ctx, node, value)
	local depth = self.depth
	local frame = self.frames[depth]
	self.frames[depth] = nil
	self.depth = depth - 1
	local cached = ctx.cache[node]
	local answer = cached or value
	-- The node's own answer is not an input to itself: a table literal adds its fields and a
	-- placeholder is promoted in place while the record stands.
	if frame.rows ~= nil then frame.rows[rowKeyOf(answer)] = nil end
	if frame.cacheEntries ~= nil then frame.cacheEntries[node] = nil end
	local parent = depth > 1 and self.frames[depth - 1] or nil
	if parent ~= nil then
		recordCache(self, parent, node, answer)
	end
	-- A refinement pass may put the placeholder it started with back after this computation, in
	-- place of the settled answer just worked out. The record is about the node's inputs, not the
	-- handle they happened to produce, so a node that had one keeps it.
	if (cached ~= nil and isCandidate(cached)) or self.deps[node] ~= nil then
		self.deps[node] = frame
	else
		self.deps[node] = nil
	end
end

--- `infer.of` read a node that was already cached.
---@param node integer
---@param held lye.Type
function Session:readCache(node, held)
	local frame = frameOf(self)
	if frame == nil then return end
	recordCache(self, frame, node, held)
end

--- `typeAt` read a name while a computation was open.
---@param variable lye.analyzer.Variable
function Session:readVariable(variable)
	watchVariable(self, variable)
	local frame = frameOf(self)
	if frame == nil then return end
	local vars = frame.vars
	if vars == nil then
		vars = {}
		frame.vars = vars
	end
	vars[variable] = variableStamp(self, variable)
end

--- A read of the return table, by the node that made the call.
---@param name string
---@param held lye.Type?
function Session:readReturn(name, held)
	local frame = frameOf(self)
	if frame == nil then return end
	local rets = frame.rets
	if rets == nil then
		rets = {}
		frame.rets = rets
	end
	rets[name] = keyOf(held)
	recordRow(self, frame, held)
end

--- A value read inside a computation; its row is an input. A union or intersection also reads its
--- members, so a member promoted in place moves what the value means.
---@param held lye.Type?
function Session:readRow(held)
	local frame = frameOf(self)
	if frame == nil or held == nil then return end
	recordValue(self, frame, held, 3)
end

--- Whether any input a node was worked out from moved since.
---@param ctx lye.infer.Context
---@param node integer
---@return boolean
function Session:isStale(ctx, node)
	local deps = self.deps[node]
	if deps == nil then return false end
	local entries = deps.cacheEntries
	if entries ~= nil then
		for index, key in pairs(entries) do
			if keyOf(ctx.cache[index]) ~= key then return true end
		end
	end
	local rows = deps.rows
	if rows ~= nil then
		for key, version in pairs(rows) do
			if self.rows[key] ~= version then return true end
		end
	end
	local vars = deps.vars
	if vars ~= nil then
		for variable, hash in pairs(vars) do
			if variableStamp(self, variable) ~= hash then return true end
		end
	end
	local rets = deps.rets
	if rets ~= nil then
		local returns = ctx.returns
		for name, key in pairs(rets) do
			if keyOf(returns[name]) ~= key then return true end
		end
	end
	return false
end

--- Every cached node whose record says one of its inputs moved.
---@param ctx lye.infer.Context
---@return table<integer, boolean>
function Session:staleSet(ctx)
	local stale = {}
	for node in pairs(self.deps) do
		metrics.checked += 1
		if self:isStale(ctx, node) then stale[node] = true end
	end
	return stale
end

--- Snapshot the cache and the rows its values name, so the next round's changes can be told.
---@param ctx lye.infer.Context
function Session:beforeRefine(ctx, label)
	if not self.verify then return end
	local cache = ctx.cache
	local keys, versions = {}, {}
	local deep = os.getenv("LYE_SHADOW_DEEP") == "1"
	local texts = deep and {} or nil
	for node, held in pairs(cache) do
		keys[node] = keyOf(held)
		local key = rowVersion(self, held)
		versions[key] = self.rows[key]
		if texts ~= nil then texts[node] = types.display(held) end
	end
	self.snapshot = { keys = keys, versions = versions, texts = texts }
	self.predictions = self:staleSet(ctx)
end

--- What changed in the full round, against what the record predicted.
---@param ctx lye.infer.Context
---@param label string?
function Session:afterRefine(ctx, label)
	if not self.verify then return end
	local snapshot = self.snapshot
	if snapshot == nil then return end
	self.snapshot = nil
	local keys, versions, texts = snapshot.keys, snapshot.versions, snapshot.texts
	local changed = {}
	local reasons = {}
	for node, key in pairs(keys) do
		local held = ctx.cache[node]
		-- An entry the round cleared is not an answer that changed: the same clearing happens
		-- whichever nodes the rule visits, and the value is rebuilt where the round needs it.
		if held ~= nil then
			local moved = keyOf(held) ~= key
			local why
			if moved then why = string.format("cache %s->%s", tostring(key), tostring(keyOf(held))) end
			if not moved then
				local rowKey = rowKeyOf(held)
				local before = versions[rowKey]
				if before ~= nil and self.rows[rowKey] ~= before then
					moved = true
					why = string.format("row %s %s->%s", tostring(rowKey), tostring(before),
						tostring(self.rows[rowKey]))
				end
			end
			-- A fresh handle that says the same thing is the same answer: refinement rebuilds
			-- unions and mutables, and what a reader sees is the text. Comparing text costs a
			-- display per cached node, so it is the deep pass's job.
			if moved and texts ~= nil and types.display(held) == texts[node] then moved = false end
			if moved then
				changed[#changed + 1] = node
				reasons[node] = why
			end
		end
	end
	table.sort(changed)
	local predicted = self.predictions or {}
	local missed = 0
	for _, node in ipairs(changed) do
		if not predicted[node] then
			missed += 1
			self:reportMiss(ctx, node, label, reasons[node])
		end
	end
	metrics.changed += #changed
	metrics.missed += missed
	self.predictions = nil
end

--- One missing input: the node, what it is, and what it read.
---@param ctx lye.infer.Context
---@param node integer
---@param label string?
---@param reason string?
function Session:reportMiss(ctx, node, label, reason)
	local held = ctx.cache[node]
	local kind
	local ok, name = pcall(function() return ctx.tree:kind(node) end)
	if ok then kind = tostring(name) end
	local deps = self.deps[node]
	local category
	if deps == nil then
		category = "no-record"
	elseif reason ~= nil and reason:sub(1, 5) == "cache" then
		category = "cache"
	else
		category = "row"
	end
	if deps ~= nil and held ~= nil and self.rows[rowKeyOf(held)] ~= nil then
		-- The node's own answer was rewritten in place. It is not an input to itself, and a reader
		-- of it sees the same row either way; counted apart from the edges that are missing.
		local own = rowKeyOf(held)
		if reason ~= nil and reason:find(tostring(own), 1, true) ~= nil then category = "own-row" end
	end
	if category == "own-row" then
		-- The node's own answer was rewritten in place by another reader of the same row. That is
		-- not an input, and the same rewrite happens whichever nodes the rule visits.
		metrics.missOwnRow += 1
		return
	end
	if category == "no-record" then
		metrics.missNoRecord += 1
	elseif category == "cache" then
		metrics.missCache += 1
	else
		metrics.missRow += 1
	end
	local limit = tonumber(os.getenv("LYE_SHADOW_LIMIT") or "200") --[[@as integer]]
	if metrics.logged >= limit then return end
	metrics.logged += 1
	local written = {}
	if deps == nil then
		written[#written + 1] = "no-record"
	else
		local entries = deps.cacheEntries
		if entries ~= nil then
			for index, key in pairs(entries) do
				local now = ctx.cache[index]
				written[#written + 1] = string.format("cache:%d %s->%s", index, tostring(key),
					tostring(keyOf(now)))
			end
		end
		local rows = deps.rows
		if rows ~= nil then
			for key, version in pairs(rows) do
				written[#written + 1] = string.format("row:%s %s->%s", tostring(key),
					tostring(version), tostring(self.rows[key]))
			end
		end
		local vars = deps.vars
		if vars ~= nil then
			for variable, hash in pairs(vars) do
				written[#written + 1] = string.format("var:%s %s->%s", tostring(variable.name),
					tostring(hash), tostring(variableStamp(self, variable)))
			end
		end
		local rets = deps.rets
		if rets ~= nil then
			for name_, key in pairs(rets) do
				written[#written + 1] = string.format("ret:%s %s->%s", tostring(name_), tostring(key),
					tostring(keyOf(ctx.returns[name_])))
			end
		end
	end
	local start, stop
	if ok then start, stop = ctx.tree:start(node), ctx.tree:stop(node) end
	io.stderr:write(string.format("shadow miss %s/%s node=%d kind=%s at=%s-%s value=%s why=%s inputs=[%s]\n",
		tostring(label or "-"), category, node, tostring(kind), tostring(start), tostring(stop),
		tostring(held and held:kind()), tostring(reason), table.concat(written, ", ")))
end

--- The cache as it stands, one line per node, into the file the environment names. Two runs can be
--- diffed round by round to find where a decision first changed an answer.
---@param ctx lye.infer.Context
---@param label string?
function shadow.dumpRefine(ctx, label)
	local path = os.getenv("LYE_SHADOW_DUMP")
	if path == nil then return end
	types = types or require("lye-doc.type")
	local handle = assert(io.open(path, "ab"))
	handle:write("== ", tostring(label), " ==\n")
	local nodes = {}
	for node in pairs(ctx.cache) do nodes[#nodes + 1] = node end
	table.sort(nodes)
	for _, node in ipairs(nodes) do
		local held = ctx.cache[node]
		local ok, shown = pcall(function() return types.display(held) end)
		handle:write(string.format("%d %s\n", node, ok and shown or "?"))
	end
	handle:close()
end

--- Fold one refinement round's cost into the counters.
---@param examined integer placeholder entries looked at
---@param recomputed integer nodes worked out again
---@param tables integer table literals rebuilt
---@param elapsed number
function shadow.countRefine(examined, recomputed, tables, elapsed)
	metrics.refines += 1
	metrics.examined += examined
	metrics.recomputed += recomputed
	metrics.tables += tables
	metrics.time += elapsed
end

---@param count integer
function shadow.countNarrowed(count)
	metrics.narrowed += count
end

function shadow.stats()
	return {
		refines = metrics.refines, examined = metrics.examined, recomputed = metrics.recomputed,
		narrowed = metrics.narrowed, tables = metrics.tables, changed = metrics.changed,
		missed = metrics.missed, time = metrics.time, checked = metrics.checked,
		missCache = metrics.missCache, missRow = metrics.missRow,
		missNoRecord = metrics.missNoRecord, missOwnRow = metrics.missOwnRow,
	}
end

function shadow.resetStats()
	metrics.refines, metrics.examined, metrics.recomputed = 0, 0, 0
	metrics.narrowed, metrics.tables, metrics.changed, metrics.missed = 0, 0, 0, 0
	metrics.time, metrics.checked, metrics.logged = 0, 0, 0
	metrics.missCache, metrics.missRow, metrics.missNoRecord, metrics.missOwnRow = 0, 0, 0, 0
end

--- One line of totals, for a run that wants the counters without reading fields.
---@return string
function shadow.summary()
	return string.format(
		"refines=%d examined=%d recomputed=%d narrowed=%d tables=%d time=%.3f checked=%d " ..
		"changed=%d missed=%d (cache=%d row=%d own-row=%d no-record=%d)",
		metrics.refines, metrics.examined, metrics.recomputed, metrics.narrowed, metrics.tables,
		metrics.time, metrics.checked, metrics.changed, metrics.missed, metrics.missCache,
		metrics.missRow, metrics.missOwnRow, metrics.missNoRecord)
end

return shadow
