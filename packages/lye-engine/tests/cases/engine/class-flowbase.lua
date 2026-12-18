--- file: app.lua
---@class FlowBase
---@field id number
---@class FlowChild: FlowBase
---@field extra string
---@return FlowChild
local function makeChild() return {} end
obj = makeChild()
obj.extra = 1 --! error[type]@1: expected `string`, found `1`
