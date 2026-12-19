--- workspace: m1
--- file: main.lua
---@class (exact) ExactPoint
---@field x number
---@field y number
---@type ExactPoint
local exactPoint = { x = 1, y = 2 }
---@class (partial) PartialPoint
---@field x number
---@type PartialPoint
local partialPoint = { x = 1 }
---@class (bogus) BogusPoint --! error[invalid-annotation]: invalid class modifier `bogus`
---@field x number
---@type BogusPoint
local bogusPoint = { x = 1 }
return exactPoint, partialPoint, bogusPoint
