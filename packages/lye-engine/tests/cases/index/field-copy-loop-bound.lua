---@class BoundItem
---@field name string
---@class BoundInner
---@field items BoundItem[]
---@class BoundOuter
---@field inner BoundInner
---@param h BoundOuter
---@param name string
---@return boolean
local function has(h, name)
	local list = h.inner.items
	for i = 1, #list do
		if (list[i]).name == name then
			return true
		end
	end
	return false
end
return has
