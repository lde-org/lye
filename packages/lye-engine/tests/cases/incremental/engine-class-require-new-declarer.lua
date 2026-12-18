--# requirePaths ?.lua
--- file: a.lua
local c = require("c") --! error[unknown-type]: cannot find type `X` --! error[unresolved-module]: cannot find module `c`
---@type X --! error[unknown-type]: cannot find type `X`
local x = nil --! error[unknown-type]: cannot find type `X`
return x
--- write: 1 c.lua
---@alias X { fromC: string }
return {}
--- invalidate: 2 c.lua
--- edit: 3 a.lua
-- refreshed
---@type X
local x = nil
return x --? field x.fromC@8: string
