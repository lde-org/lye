--- workspace: m2
--- file: main.lua
---@class C1
---@field a number
---@field b number
do
	---@param c C1
	local function f(c) end
	f({ b = 1 }) --! error[type]: argument to `f`: missing field `a` from `C1`
end
---@class C2
---@field a number
---@field b number
---@field c number
do
	---@param x C2
	local function f(x) end
	f({ c = 1 }) --! error[type]: argument to `f`: missing fields `a` and `b` from `C2`
end
---@class C3
---@field a number
---@field b number
---@field c number
---@field d number
---@field e number
do
	---@param x C3
	local function f(x) end
	f({ e = 1 }) --! error[type]: argument to `f`: missing fields `a`, `b`, `c` and 1 more from `C3`
end
---@class C4
---@field fov number
do
	---@param c C4
	local function f(c) end
	f({ fov = "45" }) --! error[type]: argument to `f`: field `fov`: expected `number`, found `string`
end
---@class C5
---@field fov number
do
	---@param c C5
	local function f(c) end
	f({ fov = 45, zoom = 3 }) --! error[type]: argument to `f`: no field `zoom` on `C5`
end
---@class C6.Vec
---@field x number
---@field y number
---@class C6.Camera
---@field pos C6.Vec
do
	---@param c C6.Camera
	local function f(c) end
	f({ pos = { x = 1 } }) --! error[type]: argument to `f`: missing field `y` from `C6.Vec`
end
return true
