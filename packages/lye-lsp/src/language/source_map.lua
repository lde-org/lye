--[[
	Carrying a byte range back through a lowered document's edit map.
]]

local sourceMap = {}

---@param map lye.plugin.Map
---@param from integer
---@param to integer
function sourceMap.originalRange(map, from, to)
	return map:toOriginalRange(from, to)
end

---@param map lye.plugin.Map
---@param offset integer
function sourceMap.originalAt(map, offset)
	return (map:toOriginal(offset))
end

return sourceMap
