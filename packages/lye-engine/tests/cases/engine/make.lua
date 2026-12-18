--# defer-drain
--- file: q1.lua
local function make() return { x = 1 } end
local arena = make()
local function reader() if arena == nil then return end end
local function grow() local b = make(); arena = b end --? arena@49: { x: number }
