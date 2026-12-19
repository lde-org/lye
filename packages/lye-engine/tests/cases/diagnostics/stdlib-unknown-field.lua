--- workspace: m1
--- file: main.lua
-- The standard library's definition files are its whole API: a name they do not declare is a
-- misspelling, not a field the program adds later.
local items = { "a", "b" }
table.inser(items, "c") --! error[missing-field]: no field `inser` on `tablelib`
print(math.flor(1.5)) --! error[missing-field]: no field `flor` on `mathlib`
-- Lua 5.2's `table.unpack` is not LuaJIT's by default; `unpack` is.
print(table.unpack(items)) --! error[missing-field]: no field `unpack` on `tablelib`
print(unpack(items))
-- A gsub callback may return a number; Lua converts it.
local replaced = ("a1"):gsub("%d", function() return 1 end)
-- A class the definitions declare without members stays open for the program's fields.
local ffi = require("ffi")
---@param p ffi.cdata*
local function read(p) return tonumber(p.n) end
return replaced, read
