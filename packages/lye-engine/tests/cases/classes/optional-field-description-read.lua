---@class OptionalFieldDescriptionRead
---@field value string? the value the file holds now
---@class OptionalFieldDescriptionProse
---@field value string how? prose
---@param described OptionalFieldDescriptionRead
---@param plain OptionalFieldDescriptionProse
local function show(described, plain)
	local a = described.value
	local c = a:upper() --! error[nil-read]
	local d = plain.value:upper()
	return c, d
end
return show
