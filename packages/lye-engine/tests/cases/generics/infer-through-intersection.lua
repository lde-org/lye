-- An intersection gives a pattern what its parts give it, whichever order they are written in.
---@class II.Type<T>
---@field value T
---@generic T
---@param held II.Type<T>
---@return T
local function valueOf(held) return held.value end
---@param first II.Type<number> & (fun(): number)
---@param second (fun(): number) & II.Type<string>
---@param plain II.Type<boolean>
return function(first, second, plain)
	local one = valueOf(first) --? one: number
	local two = valueOf(second) --? two: string
	local three = valueOf(plain) --? three: boolean
	return one, two, three
end
