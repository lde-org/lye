--- file: m.lua
---@type unknown
local u
local n = #u --! error[unknown]@11: operator `#` cannot be applied to `unknown`
return n --? node@8: unknown
