---@class DirLight
---@field dir number
---@field shadows boolean?
---@class PointLight
---@field pos number
---@field radius number?
---@alias Light DirLight|PointLight
---@class Lighting
---@field lights Light[]
---@param t Lighting
local function tweak(t)
	local lights = t.lights
	local key = lights[1]
	if key == nil then error("no key") end
	key.shadows = true
	local warm = lights[2]
	if warm == nil then error("no warm") end
	warm.radius = 10
end
return tweak
