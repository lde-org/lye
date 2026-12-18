--# requirePaths ?.lua
--- file: shape.lua
---@class Shape
---@field width number
local Shape = {}
return Shape
--- file: main.lua
local Shape = require("shape")
local s = Shape --? s: Shape
--? export: Shape
return s
