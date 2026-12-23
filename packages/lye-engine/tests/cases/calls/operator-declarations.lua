--# strict
-- Lua asks the left operand's operator first, and the declaration that takes the other operand
-- answers. Several declarations of one operator are its overloads.
---@class OD.V2
---@field private kind "v2"
---@operator mul(number|OD.V2): OD.V2
---@class OD.V3
---@field private kind "v3"
---@operator mul(number|OD.V3): OD.V3
---@class OD.V4
---@field private kind "v4"
---@class OD.M4
---@field private kind "m4"
---@operator mul(OD.V4): OD.V4
---@operator mul(OD.M4): OD.M4
---@class OD.Child: OD.M4
---@param v2 OD.V2
---@param v3 OD.V3
---@param v4 OD.V4
---@param m4 OD.M4
---@param child OD.Child
---@param either OD.V4|OD.M4
return function(v2, v3, v4, m4, child, either)
	local scaled = v2 * 2 --? scaled: OD.V2
	local swapped = 2 * v2 --? swapped: OD.V2
	local mixed = v2 * v3 --! error[operator]@16: right operand of `*`: expected `OD.V2|number`, found `OD.V3`
	local vector = m4 * v4 --? vector: OD.V4
	local matrix = m4 * m4 --? matrix: OD.M4
	local inherited = child * v4 --? inherited: OD.V4
	local both = m4 * either --? both: OD.M4|OD.V4
	return { scaled, swapped, mixed, vector, matrix, inherited, both }
end
