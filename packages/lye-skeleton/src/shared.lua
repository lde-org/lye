--[[
	Immutable empty lists shared by every skeleton record.

	A function with no parameters, returns, locals or annotations kept one empty table for each
	field, and a signature workspace holds every function of every file it materialized. The
	records are read-only after a build; an update assigns a fresh list before writing, so one
	empty table can stand for all of them.
]]

local shared = {}

shared.EMPTY_LIST = {} --[[@as unknown[] ]]

--- A list, or the shared empty one.
---@generic T
---@param list T[]? the built or decoded list
---@return T[]
function shared.list(list)
	if list == nil or #list == 0 then return shared.EMPTY_LIST --[[@as T[] ]] end
	return list
end

--- Replace the empty list fields of a function's annotations with the shared list.
---@overload fun(annotations: lye.skeleton.Annotations): lye.skeleton.Annotations
---@param annotations lye.skeleton.Annotations?
---@return lye.skeleton.Annotations?
function shared.annotations(annotations)
	if annotations == nil then return nil end
	annotations.params = shared.list(annotations.params)
	annotations.returns = shared.list(annotations.returns)
	annotations.generics = shared.list(annotations.generics)
	annotations.overloads = shared.list(annotations.overloads)
	annotations.operators = shared.list(annotations.operators)
	return annotations
end

return shared
