--- workspace: m1
--- file: main.lua
---@type { [string]!: number } --! error[total-key]: a total index signature requires an opaque key type, not `string`
local badMap = {}
return badMap
