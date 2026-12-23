-- A captured list has the type of its elements whatever its length.
---@class LL.V
---@field x number
---@param x number
---@return LL.V
local function make(x) return { x = x } end
local LIST = {
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
	make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1), make(1),
}
return function()
	local held = LIST
	--? held: LL.V[]
	return held
end
