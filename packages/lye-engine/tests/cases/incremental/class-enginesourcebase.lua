--- workspace: m5
--- file: two.lua
---@class EngineSourceBase
local Base = {}
---@class EngineSourceFirst: EngineSourceBase
---@field clicks number
local first = {}
function first:init()
	self.clicks = 0
end
function first:press()
	self.clicks = self.clicks + 1
	return self.clicks --? self@9: EngineSourceFirst
end
---@class EngineSourceSecond: EngineSourceBase
---@field clicks number
local second = {}
function second:init()
	self.clicks = 0
end
function second:press()
	self.clicks = self.clicks + 1
	return self.clicks
end
return first, second
--- edit: 1 two.lua
@@ -1,0 +1,2 @@
+---@class EngineSourceExtra
+local extra = --! warning[unused-local]@1: unused local `extra` --! error[type]@7: expected `EngineSourceExtra`, found `""`
--- edit: 2 two.lua
@@ -1,2 +1,0 @@
----@class EngineSourceExtra
-local extra =
@@ -13,1 +11,1 @@
 	return self.clicks --? self@9: EngineSourceFirst
