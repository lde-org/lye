--# strict
-- A declared shape is closed: a write names one of its fields. A table built up in place, a
-- value a function made, and a class with its own table stay open.
---@class CW.Point
---@field x integer
---@class CW.Open
---@field x integer
local Open = {}
Open.__index = Open
function Open:grow() self.extra = 1 end
---@return { a: number }
local function made() return { a = 1 } end
---@param io { count: integer }
---@param map { count: integer, [string]: integer }
---@param point CW.Point
---@param count number
local function writes(io, map, point, count)
	io.nope = 2 --! error[missing-field]@2: no field `nope` on `{ count: integer }`
	io.count = 1.5 --! error[type]@2: expected `integer`, found `1.5`
	io.count = 3
	io.count = count
	map.anything = 2
	point.x = 2.5 --! error[type]@2: expected `integer`, found `2.5`
	local built = { a = 1 }
	built.b = 2
	local held = made()
	held.extra = 1
	return built, held
end
return { writes, Open }
