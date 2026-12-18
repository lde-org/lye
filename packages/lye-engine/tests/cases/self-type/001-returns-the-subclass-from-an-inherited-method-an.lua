---@class Base
---@field base number
local Base = {}
---@return Self
function Base:clone()
	return self
end
---@class Sub: Base
---@field extra string
local Sub = {}
---@param s Sub
local function use(s)
	local again = s:clone()
	local text: string = again.extra --! error[type]: global `string`: expected `stringlib`, found `string`
--?                   ^ Sub
	return text
end
