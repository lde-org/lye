---@class OptionalFieldDescriptionWritable
---@field value string? the value the file holds now
---@class RequiredFieldDescriptionPlain
---@field value string plain description
---@class RequiredFieldDescriptionProse
---@field value string how? prose
---@class OptionalFieldDescriptionWritableHolder
---@field optional OptionalFieldDescriptionWritable
---@field plain RequiredFieldDescriptionPlain
---@field prose RequiredFieldDescriptionProse
---@param holder OptionalFieldDescriptionWritableHolder
local function assign(holder)
	holder.optional.value = nil
	holder.plain.value = nil --! error[type]: expected `string`, found `nil`
	holder.prose.value = nil --! error[type]: expected `string`, found `nil`
end
return assign
