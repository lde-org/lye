--- workspace: m1
--- file: main.lua
-- `C[keyof C]` in an alias body waits for C instead of reading the parameter's (no) fields.
---@alias Values<C> C[keyof C]
---@type Values<{ x: integer, y: string }>
local c = 1
local d = c --? d: integer|string
---@type Values<{ x: integer, y: string }>
local e = true --! error[type]: expected `integer|string`, found `true`
return d, e
