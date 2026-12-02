--[[
	What a batch check works out, and in what order.

	A file is checked against the modules it requires: their interfaces have to be known before it
	is analysed. One file requiring a library and another requiring the same library would each
	work it out in the process they are in, so the work is arranged as a graph first — the files of
	the batch and every module they reach, each node an interface to work out — and the order of
	the graph is what several processes share. A cycle of requires is one unit: the analyzer
	already reads a module that is mid-analysis through a placeholder, and a unit is that reading.

	The graph and the plan are pure: the caller says where a module is and whether its interface
	is already in the cache, and gets back nodes, units and a queue. Nothing here reads a file.
]]

local lexer = require("lye-lexer")

local schedule = {}

---@class lye.schedule.Node
---@field id string the analysis key: the text and plugins an answer is about
---@field kind "file"|"module"
---@field weight integer estimated cost, in source bytes
---@field path string? the file the node is read from
---@field source string? the text as the reader wrote it
---@field written string? the text lye reads, when a plugin lowered it
---@field text string? the digest of the text it is analysed from, when a caller sends one instead
---@field requires string[]? the literal names the text requires, when the pre-pass already read them
---@field owner string? the package whose files a `require` in this one resolves in
---@field scopeRoot string? the package whose declarations this node is analysed against
---@field isReady boolean? whether the interface is already in the cache
---@field isBuiltin boolean? a module the definitions ship rather than a file
---@field files string[]? the batch files this node stands for, when it is one
---@field isMissing boolean? a file of the group has no kept findings
---@field hasOwner boolean? the group's first packaged path was chosen as its reader
---@field cached table<string, lye.DiagnosticEntry[]>? kept findings of the group's paths

--- A string literal without its quotes, escapes kept as written, the way the parser reads one:
--- a module name is compared literally by every reader there is.
---@param text string
local function stringValue(text)
	local quote = text:sub(1, 1)
	if quote == '"' or quote == "'" then return text:sub(2, -2) end
	local level = text:match("^%[(=*)%[")
	if level then return text:sub(#level + 3, -(#level + 3)) end
	return text
end

--- The names a source passes to `require` as string literals, in the order it writes them, read
--- from tokens already produced. A computed argument is not a name this can know, and the
--- analysis still resolves it on demand; this only has to cover what a schedule can know before
--- analyses run.
---@param tokens lye.lexer.Tokens
---@return string[]
function schedule.requiresIn(tokens)
	local found, seen = {}, {}
	for index = 1, tokens.count - 1 do
		local token = tokens.arena[index]
		if token.kind == lexer.KIND.name and tokens.texts[index] == "require" then
			local nextIndex = index + 1
			local nextToken = tokens.arena[nextIndex]
			if nextToken.kind == lexer.KIND.symbol and tokens.texts[nextIndex] == "(" then
				nextIndex += 1
				nextToken = tokens.arena[nextIndex]
				if nextToken.kind == lexer.KIND.string then
					local name = stringValue(tokens.texts[nextIndex])
					if name ~= "" and not seen[name] then
						seen[name] = true
						found[#found + 1] = name
					end
				end
			elseif nextToken.kind == lexer.KIND.string then
				local name = stringValue(tokens.texts[nextIndex])
				if name ~= "" and not seen[name] then
					seen[name] = true
					found[#found + 1] = name
				end
			end
		end
	end
	return found
end

--- The names a source passes to `require` as string literals, in the order it writes them.
---@param source string
---@return string[]
function schedule.requiresOf(source)
	local isOk, tokens = pcall(lexer.tokenize, source)
	if not isOk then return {} end
	return schedule.requiresIn(tokens)
end

--- The nodes of the graph, each reachable from a root by a `require`, with the edges between
--- them. A node whose interface is already in the cache is not added: what depends on it is
--- already satisfied, and nothing under it has to be read. The walk is depth first in the order
--- the requires are written, so a module met from several files is read against the first one
--- that reached it — the same file the one-process check would have reached it from. When
--- `includeReady` is true the cached nodes are added for display but not walked: the scheduler
--- did not read what a cached answer requires, and the view shows the same graph it used.
---@param roots lye.schedule.Node[]
---@param moduleAt fun(owner: string?, name: string, from: string?): lye.schedule.Node? where a name resolves, with the cache state it has now
---@param includeReady boolean?
---@return { nodes: lye.schedule.Node[], deps: table<string, table<string, boolean>>, dependents: table<string, table<string, boolean>> }
function schedule.graph(roots, moduleAt, includeReady)
	local nodes = {} ---@type lye.schedule.Node[]
	local seen = {} ---@type table<string, boolean>
	local deps = {} ---@type table<string, table<string, boolean>>
	local dependents = {} ---@type table<string, table<string, boolean>>

	---@param node lye.schedule.Node
	---@param text string
	---@param isReady boolean?
	local function addNode(node, text, isReady)
		seen[node.id] = true
		nodes[#nodes + 1] = node
		deps[node.id] = deps[node.id] or {}
		dependents[node.id] = dependents[node.id] or {}
		if isReady then return end
		local requires = node.requires
		if not requires then
			requires = schedule.requiresOf(text)
			node.requires = requires
		end
		for _, name in ipairs(requires) do
			local dep = moduleAt(node.owner, name, node.path)
			if dep and (includeReady or not dep.isReady) then
				if not seen[dep.id] then
					if not dep.scopeRoot then dep.scopeRoot = node.scopeRoot or node.owner end
					addNode(dep, dep.written or dep.source or "", dep.isReady)
				end
				deps[node.id][dep.id] = true
				local list = dependents[dep.id] or {}
				dependents[dep.id] = list
				list[node.id] = true
			end
		end
	end

	for _, root in ipairs(roots) do
		if not seen[root.id] then addNode(root, root.written or root.source or "", false) end
	end
	return { nodes = nodes, deps = deps, dependents = dependents }
end

--- The strongly connected components of the graph, as units a process can take whole: a require
--- cycle is read by one process, because each module in it is the other's answer.
---@param graph { nodes: lye.schedule.Node[], deps: table<string, table<string, boolean>>, dependents: table<string, table<string, boolean>> }
---@return lye.schedule.Unit[]
function schedule.units(graph)
	local order = {} ---@type string[]
	for _, node in ipairs(graph.nodes) do order[#order + 1] = node.id end

	local indexOf, low, onStack, stack, components = {}, {}, {}, {}, {}
	local nextIndex = 0
	local function strongConnect(id)
		nextIndex += 1
		indexOf[id], low[id] = nextIndex, nextIndex
		stack[#stack + 1] = id
		onStack[id] = true
		for dep in pairs(graph.deps[id] or {}) do
			if not indexOf[dep] then
				strongConnect(dep)
				low[id] = math.min(low[id], low[dep])
			elseif onStack[dep] then
				low[id] = math.min(low[id], indexOf[dep])
			end
		end
		if low[id] == indexOf[id] then
			local component = {}
			while true do
				local held = table.remove(stack)
				onStack[held] = nil
				component[#component + 1] = held
				if held == id then break end
			end
			components[#components + 1] = component
		end
	end
	for _, id in ipairs(order) do
		if not indexOf[id] then strongConnect(id) end
	end

	local byId = {} ---@type table<string, lye.schedule.Node>
	for _, node in ipairs(graph.nodes) do byId[node.id] = node end
	-- Where the walk first reached each node, which is the order a one-file check reaches them in:
	-- a file, then what it requires, then what that requires. A cycle's members are worked out
	-- together, and the first one analysed is the one whose `require` of the next sends that module
	-- back through a placeholder — so starting at the member the batch's requires reach first makes
	-- a unit answer the same thing a single-file check does, however the processes are split.
	local position = {} ---@type table<string, integer>
	for index, id in ipairs(order) do position[id] = index end

	local units = {} ---@type lye.schedule.Unit[]
	for _, component in ipairs(components) do
		table.sort(component, function(a, b) return position[a] < position[b] end)
		local unit = { id = 0, members = {}, weight = 0, dependencies = {}, dependents = {}, rank = 0 }
		for _, id in ipairs(component) do
			local node = byId[id]
			unit.members[#unit.members + 1] = node
			unit.weight += node.weight or 0
		end
		units[#units + 1] = unit
	end
	table.sort(units, function(a, b) return position[a.members[1].id] < position[b.members[1].id] end)

	local unitOf = {} ---@type table<string, integer>
	for index, unit in ipairs(units) do
		unit.id = index
		for _, node in ipairs(unit.members) do unitOf[node.id] = index end
	end
	for _, unit in ipairs(units) do
		for _, node in ipairs(unit.members) do
			for dep in pairs(graph.deps[node.id] or {}) do
				local depUnit = unitOf[dep]
				if depUnit and depUnit ~= unit.id then unit.dependencies[depUnit] = true end
			end
		end
	end
	for _, unit in ipairs(units) do
		for dep in pairs(unit.dependencies) do
			local list = units[dep].dependents
			list[unit.id] = true
		end
	end

	---@param unit lye.schedule.Unit
	---@param visiting table<integer, boolean>
	local function rankOf(unit, visiting)
		if unit.rank > 0 then return unit.rank end
		if visiting[unit.id] then return unit.weight end
		visiting[unit.id] = true
		local best = 0
		for dependent in pairs(unit.dependents) do
			best = math.max(best, rankOf(units[dependent], visiting))
		end
		visiting[unit.id] = nil
		-- A unit no one waits for is worth its own weight; a shared library is worth its own
		-- weight and the longest chain that needs it.
		unit.rank = math.max(unit.weight, 1) + best
		return unit.rank
	end
	for _, unit in ipairs(units) do rankOf(unit, {}) end
	return units
end

---@class lye.schedule.Unit
---@field id integer
---@field members lye.schedule.Node[]
---@field weight integer
---@field rank integer the longest weighted chain that waits on this unit, itself included
---@field dependencies table<integer, boolean>
---@field dependents table<integer, boolean>

-- The collector's pace (`setpause`) a check's worker state runs a unit with. A state's peak is the
-- garbage an analysis leaves standing between two cycles, not what it keeps: a pause of 150 starts
-- the next cycle sooner. The units that start the longest chain keep a slow pace, because each of
-- their collections delays every unit after them, while the peak comes later, from the big
-- analyses further down the chain. Measured on this repository at 3 workers: a cold check's peak
-- resident set went from 655 to 566 MiB for 0.1-0.2 s of wall; a pause of 150 for every unit cost
-- 0.3 s. The editor's cold pre-warm keeps the default: with two states its chain is most of the
-- work, and the same pace cost 0.4 s of a first answer for 12% of its peak.
local CHAIN_START_PAUSE = 300
local PAUSE = 150

--- Whether a unit starts the plan's longest chain: its waiting chain is within a tenth of the
--- longest, so nearly everything after it waits on it.
---@param unit lye.schedule.Unit
---@param longest integer the largest rank in the plan
function schedule.startsChain(unit, longest)
	return unit.rank * 10 >= longest * 9
end

--- The collector pause a worker state sets before running a unit.
---@param startsChain boolean?
function schedule.collectorPause(startsChain)
	return startsChain and CHAIN_START_PAUSE or PAUSE
end

--- A binary heap of ready units, the one that releases the most waiting work first.
---
--- A unit needs its dependencies' interfaces, not their findings: once a dependency has said what
--- `require` of it comes to, the units waiting on it can be analysed while its own checks still
--- run. `waiting` counts the dependencies whose interface is not in hand yet, `published` says a
--- unit's interface is (so its dependents were released once), `released` says it is in the heap
--- or was taken from it, and `remainingUnits` counts what has not finished.
---@class lye.schedule.Plan
---@field units lye.schedule.Unit[]
---@field waiting table<integer, integer>
---@field published table<integer, boolean>
---@field released table<integer, boolean>
---@field ready integer[]
---@field rank table<integer, integer>
---@field remainingUnits integer units not yet finished
local Plan = {}
Plan.__index = Plan

---@param units lye.schedule.Unit[]
---@return lye.schedule.Plan
function schedule.plan(units)
	local plan = setmetatable({
		units = units, waiting = {}, published = {}, released = {}, ready = {}, rank = {},
		remainingUnits = #units,
	}, Plan)
	for _, unit in ipairs(units) do
		plan.rank[unit.id] = unit.rank
		local count = 0
		for _ in pairs(unit.dependencies) do count += 1 end
		plan.waiting[unit.id] = count
		if count == 0 then
			plan.released[unit.id] = true
			Plan.push(plan, unit.id)
		end
	end
	return plan
end

--- Whether the unit `a` should be handed out before `b`: the longer chain first, and a stable
--- order between units of the same rank so two runs hand out the same work.
---@param self lye.schedule.Plan
---@param a integer
---@param b integer
local function before(self, a, b)
	if self.rank[a] ~= self.rank[b] then return self.rank[a] > self.rank[b] end
	return a < b
end

---@param self lye.schedule.Plan
---@param id integer
function Plan.push(self, id)
	local heap = self.ready
	local at = #heap + 1
	heap[at] = id
	while at > 1 do
		local parent = math.floor(at / 2)
		if not before(self, heap[at], heap[parent]) then break end
		heap[at], heap[parent] = heap[parent], heap[at]
		at = parent
	end
end

---@param self lye.schedule.Plan
local function pop(self)
	local heap = self.ready
	local count = #heap
	if count == 0 then return nil end
	local top = heap[1]
	heap[1] = heap[count]
	heap[count] = nil
	count -= 1
	local at = 1
	while true do
		local left, right = at * 2, at * 2 + 1
		if left > count then break end
		local child = left
		if right <= count and before(self, heap[right], heap[left]) then child = right end
		if not before(self, heap[child], heap[at]) then break end
		heap[at], heap[child] = heap[child], heap[at]
		at = child
	end
	return top
end

--- The next unit to work on, or nil when none is ready. A unit is ready when every unit it
--- depends on has finished.
---@param self lye.schedule.Plan
---@return lye.schedule.Unit?
function Plan:next()
	local id = pop(self)
	if not id then return nil end
	return self.units[id]
end

--- Put a unit that was handed out but did not finish back at the front of the plan.
---@param self lye.schedule.Plan
---@param id integer
function Plan:requeue(id)
	Plan.push(self, id)
end

--- Say that a unit's interface is in hand — it has typed every member and can say what `require`
--- of each comes to — so the units waiting only for that can start while its checks still run.
--- Idempotent: a unit whose interface was published early also finishes later.
---@param self lye.schedule.Plan
---@param id integer
function Plan:interfaceReady(id)
	local unit = self.units[id]
	if not unit or self.published[id] then return end
	self.published[id] = true
	for dependent in pairs(unit.dependents) do
		self.waiting[dependent] -= 1
		if self.waiting[dependent] == 0 and not self.released[dependent] then
			self.released[dependent] = true
			Plan.push(self, dependent)
		end
	end
end

--- Mark a unit done. A unit that finished published its interface by finishing, so the units that
--- were only waiting for it go out now; one that published early released them already.
---@param self lye.schedule.Plan
---@param id integer
function Plan:done(id)
	self.remainingUnits -= 1
	self:interfaceReady(id)
end

--- How many units are not finished yet.
---@param self lye.schedule.Plan
function Plan:left()
	return self.remainingUnits
end

--- How many units the plan holds.
---@param self lye.schedule.Plan
function Plan:count()
	return #self.units
end

return schedule
