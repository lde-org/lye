--- workspace: m1
--- file: main.lua
-- `setmetatable(t, mt)` as a statement changes `t`: its `__call` makes the local callable. A
-- `__call` that takes no receiver ignores the table, so there is no receiver to check.
local t = {}
setmetatable(t, { __call = function(self, x) return x + 1 end })
local r = t(1) --? r: number
local u = setmetatable({}, { __call = function() return 1 end })
local v = u() --? v: 1
return r, v
