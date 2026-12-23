--# strict
-- An instance's metatable is its class table. A type that names none does not say there is none.
---@class GU.Class
---@field size integer
---@param instance GU.Class
return function(instance)
	local meta = getmetatable(instance).__index --? meta: GU.Class
	local text = getmetatable("") --? text: unknown
	return meta, text
end
