--# requirePaths ?.lua
--- file: a.lua
local b = require("b")
---@type X
local x = nil
return x --? field x.fromB@8: number
--- disk: b.lua
---@alias X { fromB: number }
return {}
--- write: 1 b.lua
---@alias X { fromC: string }
return {}
--- invalidate: 2 b.lua
--- edit: 3 a.lua
@@ -4,1 +4,1 @@
 return x --? field x.fromB@8: nil --? field x.fromC@8: string
