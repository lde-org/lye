-- A field inherited from a generic parent has the type the child gave the parent.
---@class GP.Base<T, D = string>
---@field x T
---@field list T[]
---@field other D
---@class GP.Child: GP.Base<number>
---@class GP.Deep: GP.Child
---@param child GP.Child
---@param deep GP.Deep
return function(child, deep)
	local x = child.x --? x: number
	local list = child.list --? list: number[]
	local other = child.other --? other: string
	local far = deep.x --? far: number
	child.x = 2
	child.x = "s" --! error[type]@2: expected `number`, found `"s"`
	return x, list, other, far
end
