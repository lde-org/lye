--- workspace: m1
--- file: main.lua
---@type { foo: number }
local x = { foo = "s" } --! error[type]: field `foo`: expected `number`, found `string`
return x
