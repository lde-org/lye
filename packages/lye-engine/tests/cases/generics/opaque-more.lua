--- workspace: m2
--- file: main.lua
---@opaque NeedNodeId integer
do
	---@type NeedNodeId
	local badId = 1 --! error[type]: NeedNodeId
	assert(badId)
end
---@opaque PassNodeId integer
---@param rawValue integer
local function takeInteger(rawValue) return rawValue end
---@param opaqueId PassNodeId
local function takeOpaque(opaqueId) return opaqueId end
do
	local passId = 1 --[[@as PassNodeId]]
	takeInteger(passId)
	takeOpaque(passId)
end
---@opaque OpaqueFirst integer
---@opaque OpaqueSecond integer
do
	local first = 1 --[[@as OpaqueFirst]]
	---@type OpaqueSecond
	local second = first --! error[type]: OpaqueSecond
	assert(second)
end
---@opaque OptionalNodeId integer
do
	local maybeId = 1 --[[@as OptionalNodeId]]
	---@type OptionalNodeId?
	local maybe = maybeId
	---@type OptionalNodeId|string
	local either = maybeId
	if maybe ~= nil then
		---@type integer
		local rawMaybe = maybe
		assert(rawMaybe, either)
	end
end
---@opaque CastNodeId integer
---@type integer
local castRaw = 1
local castId = castRaw --[[@as CastNodeId]]
local castBack = castId --[[@as integer]]
--? castId: CastNodeId
--? castBack: integer
---@class OpaqueShape
---@field x number
---@field double fun(self: OpaqueShape): number
---@opaque ShapeId OpaqueShape
do
	local shape = {} --[[@as ShapeId]]
	local x = shape.x
	local doubled = shape:double()
	local sameShape = shape == x
	--? x: number
	--? doubled: number
	--? sameShape: boolean
end
---@opaque NumericId integer
do
	local numericId = 1 --[[@as NumericId]]
	local wrong = numericId == "not a number" --! error[type]
	assert(wrong)
end
return true
