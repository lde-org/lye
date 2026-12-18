---@class Point
---@field x number
local Point = {}
Point.__index = Point
---@return Point
function Point.new()
	return setmetatable({ x = 1 }, Point)
end
local p = Point.new()
local value = p.x
--@ a            ^
--? hover@a: number
