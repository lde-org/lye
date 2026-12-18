--- workspace: m3
--- file: main.lua
---@class Cat
---@field meows boolean
---@class Dog
---@field barks boolean
local Cat, Dog = {}, {}
---@param a Cat|Dog
local function f(a)
	local cat, dog
	if a.meows then cat = a else dog = a end
	return cat, dog
--?     ^ Cat?
--?          ^ Dog?
end
