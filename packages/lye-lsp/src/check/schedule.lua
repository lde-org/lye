--[[
	The schedule phase: which files of the batch share a text, which modules a `require` reaches,
	and in what order the units may run.

	Two paths that hold one text are one analysis but two files to report, so a node carries every
	path that shares its key. A module already kept is no node at all: what requires it is
	satisfied. The graph is then planned into units, each a set of members whose answers can be
	worked out together.
]]

local schedule = require("lye-lsp.schedule")
local timing = require("lye-lsp.timing")
local shared = require("lye-lsp.check.shared")
local plugins = require("lye-lsp.check.plugins")
local interface = require("lye-lsp.check.interface")

local phase = {}

---@class lye.check.Scheduled
---@field graph { nodes: lye.schedule.Node[], deps: table<string, table<string, boolean>>, dependents: table<string, table<string, boolean>> }
---@field units lye.schedule.Unit[]
---@field plan lye.schedule.Plan
---@field groupsByKey table<string, lye.schedule.Node>
---@field groupOrder lye.schedule.Node[]
---@field nodeByKey table<string, lye.schedule.Node>
---@field batchByKey table<string, string>
---@field cachedFindings table<string, lye.DiagnosticEntry[]>
---@field unreadable table<string, string>
---@field moduleAt fun(owner: string?, name: string): lye.schedule.Node?

---@class lye.check.ScheduleInput
---@field paths string[]
---@field sourcesByPath table<string, string>
---@field keysByPath table<string, string>
---@field writtenByPath table<string, string>
---@field requiresByPath table<string, string[]|nil>
---@field store lye.check.Store?

---@param input lye.check.ScheduleInput
---@return lye.check.Scheduled
function phase.run(input)
	local paths = input.paths
	local sourcesByPath, keysByPath = input.sourcesByPath, input.keysByPath
	local writtenByPath, requiresByPath = input.writtenByPath, input.requiresByPath
	local store = input.store

	-- The files of the batch by their analysis key: two paths can hold the same text, and one
	-- analysis answers for both — but each path is its own file to report, so a node carries every
	-- path that shares its text. A module reached on the way that is one of the files being
	-- checked is that file's node, so its findings and its interface are worked out by one
	-- analysis.
	local unreadable = {} ---@type table<string, string>
	local cachedFindings = {} ---@type table<string, lye.DiagnosticEntry[]>
	local roots, lazy, nodeByKey = {}, {}, {}
	local groupsByKey, groupOrder = {}, {} ---@type table<string, lye.schedule.Node>, lye.schedule.Node[]
	for _, path in ipairs(paths) do
		local source = sourcesByPath[path]
		local key = keysByPath[path]
		if type(source) ~= "string" or not key then
			unreadable[path] = string.format("%s: not a readable file", path)
		else
			local owner = shared.packageOf(path)
			local written = writtenByPath[path] or source
			local findings = store and store:hit(path, key, owner) or nil
			local group = groupsByKey[key]
			if not group then
				group = {
					id = key, kind = "file", files = {}, path = path, source = source, written = written,
					owner = owner, scopeRoot = owner, weight = #source,
					isReady = store ~= nil
						and interface.load(key, store --[[@as lye.check.Store ]], shared.textKey(written)) ~= nil,
					isMissing = false, cached = {}, requires = requiresByPath[path],
				}
				groupsByKey[key] = group
				groupOrder[#groupOrder + 1] = group
			elseif group.requires == nil and requiresByPath[path] then
				-- Another path of the same text was read here even when the first was not.
				group.requires = requiresByPath[path]
			end
			local files = group.files --[[@as string[] ]]
			files[#files + 1] = path
			if owner and not group.hasOwner then
				-- The first path of a package reads the text against that package's usual names.
				group.hasOwner = true
				group.path, group.owner, group.scopeRoot = path, owner, owner
			end
			if findings then
				local cached = group.cached --[[@as table<string, lye.DiagnosticEntry[]> ]]
				cached[path] = findings.diagnostics
			else
				group.isMissing = true
			end
		end
	end
	for _, group in ipairs(groupOrder) do
		if group.isMissing then
			roots[#roots + 1] = group
			nodeByKey[group.id] = group
		elseif not group.isReady then
			-- The findings are kept, but a file that needs this one's interface needs an answer
			-- that is not: the node is only scheduled if the graph reaches it.
			lazy[group.id] = group
		else
			for path, diagnostics in pairs(group.cached or {}) do cachedFindings[path] = diagnostics end
		end
	end

	local batchByKey = {}
	for key, group in pairs(groupsByKey) do
		local first = group.path --[[@as string ]]
		batchByKey[key] = first
	end

	-- Where a `require` resolves, and whether its answer is already kept. A module whose interface
	-- is in the cache needs no node: what requires it is satisfied. A module that is one of the
	-- batch's files is that file's node, so its findings and its interface are worked out by one
	-- analysis.
	local moduleInfo = {} ---@type table<string, lye.schedule.Node|false>
	-- The node a file made, by the path it was resolved to. Every `require` of one module is one
	-- edge, and a batch names a module from many files: without this each edge reads, lowers and
	-- hashes the whole file again only to find the answer the first edge already made.
	local nodeByPath = {} ---@type table<string, lye.schedule.Node|false>
	---@param path string
	---@param builtin string? the text the definitions ship, when the module is not a file
	---@param owner string?
	---@return lye.schedule.Node?
	local function moduleNode(path, builtin, owner)
		local known = nodeByPath[path]
		if known ~= nil then return known or nil end
		local node ---@type lye.schedule.Node?
		if builtin then
			local builtinSource = builtin
			local written = plugins.lowered(path, builtinSource)
			local key = plugins.analysisKey(path, written)
			-- The definitions ship `ffi`, and the `.d.lua` file that writes them is often one of
			-- the files being checked: it is the same text under an analysis key of its own, so a
			-- batch file is the node rather than a second copy of the same work.
			local batchPath = batchByKey[key]
			if batchPath then
				node = nodeByKey[key] or lazy[key] or groupsByKey[key]
				if node then
					moduleInfo[key] = node
					nodeByPath[path] = node
					return node
				end
				local ready = { id = key, kind = "module", weight = 0, isReady = true }
				moduleInfo[key] = ready
				nodeByPath[path] = ready
				return ready
			end
			local held = moduleInfo[key]
			if held ~= nil then
				nodeByPath[path] = held or false
				return held or nil
			end
			local isReady = store ~= nil
				and interface.load(key, store --[[@as lye.check.Store ]], shared.textKey(written)) ~= nil
			local builtinNode = {
				id = key, kind = "module", path = path, source = builtinSource, written = written,
				owner = owner, scopeRoot = owner, weight = #builtinSource, isReady = isReady,
				isBuiltin = true,
			}
			moduleInfo[key] = builtinNode
			nodeByPath[path] = builtinNode
			return builtinNode
		end
		local source = shared.readSource(path)
		if type(source) ~= "string" then
			nodeByPath[path] = false
			return nil
		end
		local written = plugins.lowered(path, source)
		local key = plugins.analysisKey(path, written)
		local held = moduleInfo[key]
		if held ~= nil then
			nodeByPath[path] = held or false
			return held or nil
		end
		local batchPath = batchByKey[key]
		if batchPath then
			node = nodeByKey[key] or lazy[key] or groupsByKey[key]
			if node then
				moduleInfo[key] = node
				nodeByPath[path] = node
				return node
			end
			local ready = { id = key, kind = "module", weight = 0, isReady = true }
			moduleInfo[key] = ready
			nodeByPath[path] = ready
			return ready
		end
		local moduleOwner = shared.packageOf(path) or owner
		local isReady = store ~= nil and moduleOwner ~= nil
			and interface.load(key, store --[[@as lye.check.Store ]], shared.textKey(written)) ~= nil
		local moduleNodeHeld = {
			id = key, kind = "module", path = path, source = source, written = written,
			owner = moduleOwner, weight = #source, isReady = isReady,
		}
		moduleInfo[key] = moduleNodeHeld
		nodeByPath[path] = moduleNodeHeld
		return moduleNodeHeld
	end

	---@param owner string?
	---@param name string
	---@param from string? the file the `require` is written in, when the name is resolved from it
	local function moduleAt(owner, name, from)
		local found = owner and plugins.modulePath(owner, name) or nil
		if not found and from then
			-- A file outside an lde package — a tool at the repository root — still requires the
			-- project's modules: its `require` resolves through the search paths its own
			-- `lye.json` writes, exactly as the analysis resolves it. Without this the graph has
			-- no edge from that file to what it reaches, and a worker runs it before its
			-- dependencies and works their whole closures out again.
			local root = shared.moduleRoot(from)
			if root then found = plugins.modulePath(root, name) end
		end
		local builtin = not found and plugins.builtinModule(name) or nil
		if not found and not builtin then return nil end
		if not found then return moduleNode("<builtin>/" .. name, builtin, owner) end
		return moduleNode(found --[[@as string ]], nil, owner)
	end
	local startedGraph = timing.detailed() and timing.now() or nil
	local graph = schedule.graph(roots, moduleAt)
	local units = schedule.units(graph)
	local plan = schedule.plan(units)
	if startedGraph then timing.detail("check-graph", startedGraph, "units=%d", #units) end
	shared.stats.schedule.units = #units
	for _, node in ipairs(graph.nodes) do
		if node.kind == "file" then
			for _, path in ipairs(node.files or {}) do cachedFindings[path] = nil end
		end
	end

	return {
		graph = graph, units = units, plan = plan,
		groupsByKey = groupsByKey, groupOrder = groupOrder, nodeByKey = nodeByKey,
		batchByKey = batchByKey, cachedFindings = cachedFindings, unreadable = unreadable,
		moduleAt = moduleAt,
	}
end

return phase
