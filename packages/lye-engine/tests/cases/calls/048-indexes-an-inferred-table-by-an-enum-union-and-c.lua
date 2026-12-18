--- workspace: m12
--- file: main.lua
---@enum lacer.PrimitiveTag
local TAG = { TRIANGLE = 0, SPHERE = 1, CUBE = 2 }
---@class lacer.Primitive
---@field tag lacer.PrimitiveTag
local Primitive = {}
---@param value lacer.Primitive
---@return number minX
---@return number minY
---@return number minZ
---@return number maxX
---@return number maxY
---@return number maxZ
local function bounds(value) return 1, 2, 3, 4, 5, 6 end
local BOUNDS = {
	[TAG.TRIANGLE] = bounds,
	[TAG.SPHERE] = bounds,
	[TAG.CUBE] = bounds,
}
---@type lacer.Primitive
local value = {}
local choose = BOUNDS[value.tag]
if choose == nil then return 0 end
local minX, minY, minZ, maxX, maxY, maxZ = choose(value)
local total = minX + minY + minZ + maxX + maxY + maxZ
--?           ^ number
return total
--?    ^ number
