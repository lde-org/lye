---@class Pos
---@field line integer
---@class Location
---@field uri string
---@field at Pos
---@class Pos
---@field character integer
---@operator add(Pos): Pos

-- The second `Pos` block adds to `Pos`, not to `Location`, the class declared before it.
---@type Location
local loc = { uri = "x", at = { line = 0, character = 0 } }
---@type Pos
local pos = { line = 0 } --! error[type]: missing field `character`
local sum = pos + pos
--? sum: Pos
return loc, sum
