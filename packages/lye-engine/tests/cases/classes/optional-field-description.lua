---@class OptionalFieldDescribed
---@field value string? the value the file holds now
---@class OptionalFieldHolder
---@field items table<string, OptionalFieldDescribed>
---@param direct OptionalFieldDescribed
---@param holder OptionalFieldHolder
local function clear(direct, holder)
	direct.value = nil
	local alias = direct
	alias.value = nil
	local held = holder.items["x"]
	if held == nil then return end
	held.value = nil
end
return clear
