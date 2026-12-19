--- workspace: m1
--- file: main.lua
-- Two declared shapes meet as one shape: each field reads its type, and a name neither declares
-- is missing.
---@type { a: integer } & { b: string }
local x
local p = x.a --? p: integer
local z = x.nope --! error[missing-field]: no field `nope` on `{ a: integer, b: string }`
---@alias IP { x: number }
---@alias IQ { y: string }
---@type IP & IQ
local w = { x = 1, y = "a" }
---@type IP & IQ
local v = { x = 1, y = "a", extra = true } --! error[type]: no field `extra` on `IP & IQ`
return p, z, w, v
