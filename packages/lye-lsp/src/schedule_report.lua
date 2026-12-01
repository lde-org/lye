--[[
	The debug view of one check's schedule: which unit each module belongs to, who ran it, how
	long it took and whether any answer was worked out twice. Everything here is read from tables
	the check already built; the module is loaded by `check.files` only when `LYE_SCHEDULE=1`, so a
	normal run pays nothing for it.
]]

local scheduleReport = {}

---@param path string
---@param cwd string
local function relative(path, cwd)
	local written = path
	if cwd ~= "" and written:sub(1, #cwd + 1) == cwd .. "/" then written = written:sub(#cwd + 2) end
	written = written:gsub("^%./", "")
	return written
end

---@param unit lye.schedule.Unit
---@param cwd string
local function unitLabel(unit, cwd)
	local seen, parts = {}, {}
	for _, node in ipairs(unit.members) do
		local paths = node.files or { node.path or node.id }
		for _, path in ipairs(paths) do
			local written = relative(path, cwd)
			if not seen[written] then
				seen[written] = true
				parts[#parts + 1] = written
			end
		end
	end
	return table.concat(parts, " + ")
end

---@param value number
local function milliseconds(value)
	return string.format("%.1fms", value)
end

---@class lye.schedule.Report
---@field runStarted number
---@field runEnded number
---@field cwd string
---@field graph { nodes: lye.schedule.Node[], deps: table<string, table<string, boolean>>, dependents: table<string, table<string, boolean>> }
---@field units lye.schedule.Unit[]
---@field events table<integer, { worker: integer, started: number, ended: number }>
---@field ranks table<string, integer>
---@field computed table<string, integer>
---@field computedBy table<string, table<string, boolean>>
---@field computedPath table<string, string>
---@field workerCount integer

---@param data lye.schedule.Report
function scheduleReport.print(data)
	local cwd = data.cwd
	local units = data.units
	local events = data.events
	local eventByNode = {} ---@type table<string, { worker: integer, started: number, ended: number }>
	for _, unit in ipairs(data.units) do
		local event = events[unit.id]
		if event then
			for _, node in ipairs(unit.members) do eventByNode[node.id] = event end
		end
	end

	---@param unit lye.schedule.Unit
	local function eventOf(unit)
		for _, node in ipairs(unit.members) do
			local event = eventByNode[node.id]
			if event then return event end
		end
	end

	---@param unit lye.schedule.Unit
	local function rankOf(unit)
		local best = 0
		for _, node in ipairs(unit.members) do
			best = math.max(best, data.ranks[node.id] or unit.rank)
		end
		return best
	end

	local function annotation(unit)
		local event = eventOf(unit)
		if event then
			local who = event.worker == 0 and "main" or ("w" .. event.worker)
			return string.format("[%s] t=%.1f-%.1f (%s) rank=%d", who,
				event.started - data.runStarted, event.ended - data.runStarted,
				milliseconds(event.ended - event.started), rankOf(unit))
		end
		return string.format("[cached] rank=%d", rankOf(unit))
	end

	---@param left lye.schedule.Unit
	---@param right lye.schedule.Unit
	local function before(left, right)
		return unitLabel(left, cwd) < unitLabel(right, cwd)
	end

	local printed = {} ---@type table<integer, boolean>
	---@param unit lye.schedule.Unit
	---@param depth integer
	local function walk(unit, depth)
		local indent = string.rep("  ", depth)
		if printed[unit.id] then
			io.stderr:write("↑ ", unitLabel(unit, cwd), "\n")
			return
		end
		printed[unit.id] = true
		io.stderr:write(indent, unitLabel(unit, cwd), " ", annotation(unit), "\n")
		local children = {}
		for id in pairs(unit.dependencies) do children[#children + 1] = units[id] end
		table.sort(children, before)
		for _, child in ipairs(children) do
			walk(child, depth + 1)
		end
	end

	local roots = {}
	for _, unit in ipairs(units) do
		if next(unit.dependents) == nil then roots[#roots + 1] = unit end
	end
	table.sort(roots, before)
	io.stderr:write("schedule: ", #units, " units, ", #data.graph.nodes, " nodes\n")
	for _, root in ipairs(roots) do walk(root, 0) end

	-- Per-worker busy time: what each process spent inside units, against the run's wall time.
	local busy = {} ---@type table<integer, { units: integer, busy: number }>
	for _, event in pairs(events) do
		local held = busy[event.worker]
		if not held then
			held = { units = 0, busy = 0 }
			busy[event.worker] = held
		end
		held.units += 1
		held.busy += event.ended - event.started
	end
	local wall = data.runEnded - data.runStarted
	io.stderr:write("workers:\n")
	local indexes = {}
	for worker in pairs(busy) do indexes[#indexes + 1] = worker end
	table.sort(indexes)
	if #indexes == 0 then
		io.stderr:write("  none (nothing was analysed)\n")
	end
	for _, worker in ipairs(indexes) do
		local held = busy[worker]
		local idle = math.max(0, wall - held.busy)
		local who = worker == 0 and "main" or ("w" .. worker)
		io.stderr:write(string.format("  %s units=%d busy=%s idle=%s\n",
			who, held.units, milliseconds(held.busy), milliseconds(idle)))
	end

	-- The chain of units that finished last: the one whose end is the run's wall time, then the
	-- dependency of it that finished last, until a unit with none.
	local last
	for _, unit in ipairs(units) do
		local event = eventOf(unit)
		local lastEvent = last and eventOf(last)
		if event and (not lastEvent or event.ended > lastEvent.ended) then last = unit end
	end
	io.stderr:write("critical path:")
	if not last then
		io.stderr:write(" none (nothing was analysed)\n")
	else
		local chain, seen = {}, {}
		while last and not seen[last.id] do
			seen[last.id] = true
			chain[#chain + 1] = last
			local best
			local bestEvent
			for id in pairs(last.dependencies) do
				local event = eventOf(units[id])
				if event and (not bestEvent or event.ended > bestEvent.ended) then
					best = units[id]
					bestEvent = event
				end
			end
			last = best
		end
		local parts = {}
		for index = #chain, 1, -1 do
			local unit = chain[index]
			local event = assert(eventOf(unit))
			parts[#parts + 1] = string.format("%s (%s)", unitLabel(unit, cwd),
				milliseconds(event.ended - event.started))
		end
		io.stderr:write(" ", table.concat(parts, " -> "), string.format(" wall=%s\n", milliseconds(wall)))
	end

	-- Every answer worked out, and whether one was worked out more than once.
	local displayIds = {} ---@type table<string, boolean>
	for _, node in ipairs(data.graph.nodes) do displayIds[node.id] = true end
	local keys = {}
	for key in pairs(data.computed) do keys[#keys + 1] = key end
	table.sort(keys)
	io.stderr:write("computed:\n")
	local duplicates = 0
	local seenDuplicates = {} ---@type table<string, boolean>
	for _, key in ipairs(keys) do
		local count = data.computed[key]
		local path = data.computedPath[key]
		local where = path and (" " .. relative(path, cwd)) or ""
		io.stderr:write(string.format("  %s computed %d%s\n", key, count, where))
		if count > 1 and not seenDuplicates[key] then
			seenDuplicates[key] = true
			local workers = {}
			for worker in pairs(data.computedBy[key] or {}) do workers[#workers + 1] = worker end
			table.sort(workers)
			duplicates += 1
			io.stderr:write(string.format("DUPLICATE %s computed %d times by %s\n", key, count,
				table.concat(workers, ", ")))
		end
	end
	io.stderr:write("duplicates: ", duplicates, "\n")

	local onDemand = {}
	for _, key in ipairs(keys) do
		if not displayIds[key] then onDemand[#onDemand + 1] = key end
	end
	io.stderr:write("on demand:")
	if #onDemand == 0 then
		io.stderr:write(" none\n")
	else
		io.stderr:write("\n")
		for _, key in ipairs(onDemand) do
			local path = data.computedPath[key]
			io.stderr:write(string.format("  %s computed %d%s\n", key, data.computed[key],
				path and (" " .. relative(path, cwd)) or ""))
		end
	end
	io.stderr:flush()
end

return scheduleReport
