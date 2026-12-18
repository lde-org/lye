---@class Bag
---@field _name string
local Bag = {}
Bag.__index = Bag
function Bag.new() return setmetatable({ _name = "bag" }, Bag) end
---@param value any
function Bag:push(value)
	table.insert(self, value) --! error[type]: argument to `table.insert`: expected `any[]`, found `Bag`
	table.sort(self) --! error[type]: argument to `table.sort`: expected `unknown[]`, found `Bag`
	return table.remove(self, 1) --! error[type]: argument to `table.remove`: expected `unknown[]`, found `Bag`
end
return Bag
