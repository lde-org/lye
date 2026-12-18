--# compact
--- file: main.lua
---@class Thing
---@field ram any
---@field three any
local Thing = {}
function Thing.make() return setmetatable({}, { __index = Thing }) end
return Thing --? export: Thing
--- edit: 1 main.lua
@@ -6,1 +6,1 @@
 return Thing --? export: Thing
