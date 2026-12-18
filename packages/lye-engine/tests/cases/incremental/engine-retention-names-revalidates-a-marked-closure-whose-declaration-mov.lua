--# defer
--# query-first
--- file: e4d.lua
local shape = { spin = 0 }
---@class Scene
---@field spin number
local Scene = {}
function Scene.new()
	local this = setmetatable(shape, Scene)
	local f = function() return this end --? node@30: Scene
	return this, f
end
--- edit: 1 e4d.lua
@@ -1,1 +1,1 @@
-local shape = { spin = 0 }
+local ~shape = { spin = 0 }
@@ -7,1 +7,1 @@
 	local f = function() return this end --? node@30: Scene
--- edit: 2 e4d.lua
@@ -1,1 +1,1 @@
-local ~shape = { spin = 0 }
+local shape = { spin = 0 }
@@ -7,1 +7,1 @@
 	local f = function() return this end --? node@30: Scene
