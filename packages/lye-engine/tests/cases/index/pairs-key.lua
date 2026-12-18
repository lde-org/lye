---@opaque PairId integer
---@param map table<string, integer>
---@return string
local function firstKey(map)
	for key, value in pairs(map) do
		local seen = value --? seen: integer
		return key --? key: string
	end
	return ""
end

---@type { [PairId]!: integer }
local total = {}
---@type PairId
local id = 1 --[[@as PairId]]
---@return PairId
local function firstTotal()
	for key in pairs(total) do
		return key --? key: PairId
	end
	return id
end

return firstKey, firstTotal
