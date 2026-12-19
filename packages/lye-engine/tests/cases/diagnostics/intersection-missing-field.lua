--- workspace: m1
--- file: main.lua
-- An intersection of declared shapes carries only their fields.
---@alias P { x: number }
---@alias Q { y: string }
---@type P & Q
local x = { x = 1, y = "a" }
local nope = x.nope --! error[missing-field]: no field `nope` on `P & Q`
local a = x.x --? a: number
local b = x.y --? b: string
return nope, a, b
