--- workspace: m19
--- file: engine-test.lua
local t = {}
table.sort(t, function(a, b) return a < b end) --! error[unknown]@37: operator `<` cannot be applied to `unknown`
return t
--- edit: 1 engine-test.lua
local t = {}
table.sort(t, function(a, b) return a < b end) --! error[unknown]@37: operator `<` cannot be applied to `unknown`
return t
local __lye_probe_1 = require("lye-types") --! error[unresolved-module]@23: cannot find module `lye-types`
