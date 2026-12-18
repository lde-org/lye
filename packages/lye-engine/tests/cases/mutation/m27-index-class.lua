---@class SrcIdx
---@field [string] number
local SrcIdx = {}
---@class DstIdx
---@field [string] string
---@param d DstIdx
local function take(d) end
take(SrcIdx) --! error[type]: argument to `take`: expected `DstIdx`, found `SrcIdx`
