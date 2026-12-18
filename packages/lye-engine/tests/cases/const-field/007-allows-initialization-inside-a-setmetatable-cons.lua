--- workspace: m1
--- file: main.lua
---@class Widget
---@field const id number
local Widget = {}
---@param id number
---@return Widget
local function make(id)
	local self = setmetatable({}, Widget)
	self.id = id
	return self
end
local w = make(1)
w.id = 2 --! error[const-field]: cannot assign to const field `id`
return w
