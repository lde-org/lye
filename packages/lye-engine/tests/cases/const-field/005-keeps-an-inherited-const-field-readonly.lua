---@class Base
---@field const id number
local Base = {}
---@class Child: Base
---@field name string
local Child = {}
---@param c Child
local function touch(c)
	c.id = 2 --! error[const-field]: cannot assign to const field `id`
end
