-- A handler table keyed by a string that is not a Lua name: the annotation block above the `[`
-- is the field's, the same as the block above a named key.
local handlers = {
	---@param message string
	["covers:find"] = function(message)
		local bracketed = message --? bracketed: string
		return #bracketed
	end,
	---@param message string
	find = function(message)
		local named = message --? named: string
		return #named
	end,
}
return handlers
