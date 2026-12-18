---@class LoopWriteItem
---@field returns integer
---@field returnsHash integer
---@class LoopWriteState
---@field items LoopWriteItem[]
---@param state LoopWriteState
---@param flag boolean
local function f(state, flag)
	local items = state.items
	for i = 1, #items do
		local values = {}
		if flag then
			values[1] = 1
			(items[i]).returns = values[1]
		end
		(items[i]).returnsHash = 0
	end
end
return f
