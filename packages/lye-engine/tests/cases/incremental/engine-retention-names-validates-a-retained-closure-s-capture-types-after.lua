--# defer
--# query-first
--- file: e4c.lua
---@class Scene
---@field spin number
local Scene = {}
Scene.__index = Scene
function Scene.new()
	local this = setmetatable({ spin = 0 }, Scene)
	local f = function() return this end --? node@30: Scene
	return this, f
end
return Scene
--- edit: 1 e4c.lua
@@ -5,3 +5,3 @@
 function Scene.new() --! error[type]: expected `fn() -> { [integer]: Scene, spin: number }, fn() -> Scene`, found `fn() -> { [number]: Scene, spin: number }, fn() -> Scene`
-	local this = setmetatable({ spin = 0 }, Scene)
+	local this = setmetatable({ spin = 0~ }, Scene) --! error[operator]: operator `~` cannot be applied to `string`
 	local f = function() return this end --? node@30: { [number]: Scene, spin: number }
--- edit: 2 e4c.lua
---@class Scene
---@field spin number
local Scene = {}
function Scene.new()
	local this = setmetatable({ spin = 0 }, Scene)
	local f = function() return this end --? node@30: Scene
	return this, f
end
