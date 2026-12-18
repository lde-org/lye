local value ---@type string?
local function f()
	---@cast value -nil
	local result = value:upper()
	local value = 1
	return result, value
end
return f
