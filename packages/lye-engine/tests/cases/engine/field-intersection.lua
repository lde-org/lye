--- file: main.lua
---@class IntLeft
---@field x number
---@class IntRight
---@field x string
---@field y boolean
---@type IntLeft & IntRight
local v
return v --? field v.x@8: number & string --? field v.y@8: boolean
