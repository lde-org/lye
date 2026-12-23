-- `T["value"]` waits for the call to say what `T` is.
---@class IP.Type<T>
---@field value T
---@generic T
---@param held T
---@return T["value"]
local function valueOf(held) return held.value end
---@param held IP.Type<number>
return function(held)
	local one = valueOf(held) --? one: number
	local two = valueOf({ value = "s" }) --? two: "s"
	return one, two
end
