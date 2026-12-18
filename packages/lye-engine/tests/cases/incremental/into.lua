--- workspace: m6
--- file: src/a.lua
local into = {}
---@cast into Missing.Type --! error[unknown-type]@14: cannot find type `Missing.Type`
return into
--- edit: 1 src/a.lua
----@cast into Missing.Type
+---@cast into ~Missing.Type --! error[unknown-type]@14: cannot find type `~Missing.Type`
--- edit: 2 src/a.lua
----@cast into ~Missing.Type
+---@cast into Missing.Type --! error[unknown-type]@14: cannot find type `Missing.Type`
