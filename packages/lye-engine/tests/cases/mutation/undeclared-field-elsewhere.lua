--# strict
-- A class that is only a declaration takes new fields in its own file, not in another one.
--- file: point.lua
---@class UF.Point
---@field x integer
---@param point UF.Point
local function own(point) point.cache = 1 end
return own
--- file: user.lua
---@param point UF.Point
return function(point)
	point.x = 1
	point.typo = 1 --! error[missing-field]@2: no field `typo` on `UF.Point`
end
