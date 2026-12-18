--- workspace: m6
--- file: main.lua
---@type string?
local value = "x"
local list = {}
list[#list + 1] = value
--? list: string[]
local joined = table.concat(list, ",")
--? joined: string
local popped = {}
popped[#popped] = nil
--? popped: table
---@param queue string[]?
---@param bucket table<string, boolean>
local function takeFirst(queue, bucket)
	if queue == nil or #queue == 0 then return nil end
	local name = table.remove(queue, 1)
	--? name: string
	bucket[name] = true
	return name
end
---@class TableSortCapture
---@field writes integer[]
---@field owners integer[]
---@field starts integer[]
---@param cap TableSortCapture
---@param rounds integer
local function sortCaptures(cap, rounds)
	for round = 1, rounds do
		local ordered = {}
		for index = 1, #cap.writes do
			ordered[index] = {
				owner = assert(cap.owners[index]), start = assert(cap.starts[index]),
				expr = cap.writes[index],
			}
		end
		table.sort(ordered, function(a, b) return a.owner < b.owner end)
		if round == rounds then
			--? ordered: { expr: integer, owner: integer, start: integer }[]
			return ordered
		end
	end
	return {}
end
return { value, list, joined, popped, takeFirst, sortCaptures }
