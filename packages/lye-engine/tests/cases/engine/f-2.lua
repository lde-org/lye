--- workspace: m8
--- file: engine-test.lua
---@type fun(n: number): number
local f = function(n) return n:upper() end --! error[index]@30: cannot index value of type `number` --? n@31: number
