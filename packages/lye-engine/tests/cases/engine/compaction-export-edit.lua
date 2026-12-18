--# compact
--- file: main.lua
local M = { value = 1 }
return M --? export: { value: number }
--- edit: 1 main.lua
local M = { value = "s" }
return M --? export: { value: string }
