--[[
	The regions a proof says cannot run, kept per scope.

	A contradiction says a read cannot happen; a platform comparison says a whole branch cannot
	run. Both are the same bookkeeping: a range of the document no finding should be reported from.
	The ranges are kept per scope rather than one per scope, because a contradiction says nothing
	about text after the guard that produced it.
]]

local dead = {}

--- Records that a region cannot run. A range is kept for each proof rather than one for the
--- scope, because a contradiction says nothing about text after the guard that produced it. A
--- range already recorded adds nothing, so typing the same read again cannot grow the list.
---@param self { deadScopes: table<integer, { from: integer, stop: integer }[]>?, unreachable: { from: integer, stop: integer }[]? }
---@param offset integer
---@param scope { id: integer, stop: integer }
---@param guardStop integer? where the guard that proved it stops holding
---@return nil
function dead.mark(self, offset, scope, guardStop)
	---@type table<integer, { from: integer, stop: integer }[]>
	local deadScopes = self.deadScopes or {}
	self.deadScopes = deadScopes
	-- A contradiction is only proof for as long as the guards that produced it hold: a condition
	-- on one operand of an `and` says nothing past that operand, while the scope holding the read
	-- can be the whole body of a function. The range stops where the guard does.
	local stop = scope.stop
	if guardStop and guardStop < stop then stop = math.max(guardStop, offset) end
	local list = deadScopes[scope.id]
	if not list then
		list = {}
		deadScopes[scope.id] = list
	end
	-- The same read is asked about again when typing moves: the answer is already recorded.
	for _, held in ipairs(list) do
		if held.from <= offset and held.stop >= stop then return end
	end
	-- Two ranges of one scope need not meet: a contradiction in one expression says nothing about
	-- the text between it and the next, so each is kept and only the ones that touch merge.
	local range = { from = offset, stop = stop }
	local isMerged = true
	while isMerged do
		isMerged = false
		local kept = {}
		for _, held in ipairs(list) do
			if held.stop < range.from or held.from > range.stop then
				kept[#kept + 1] = held
			else
				if held.from < range.from then range.from = held.from end
				if held.stop > range.stop then range.stop = held.stop end
				isMerged = true
			end
		end
		list = kept
	end
	local at = #list + 1
	for index = 1, #list do
		if list[index].from > range.from then
			at = index
			break
		end
	end
	table.insert(list, at, range)
	deadScopes[scope.id] = list
	-- The flat list the report filter reads is rebuilt from the per-scope ranges rather than
	-- appended to: a range that merged into another one is not evidence of its own.
	local unreachable = {}
	for _, ranges in pairs(deadScopes) do
		for _, held in ipairs(ranges) do unreachable[#unreachable + 1] = held end
	end
	self.unreachable = unreachable
end

return dead
