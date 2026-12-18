---@class MutBox
---@field x number
---@param box MutBox
local function write(box)
	local key = "nope"
	box[key] = 1 --! error[missing-field]: no field `nope` on `MutBox`
end
