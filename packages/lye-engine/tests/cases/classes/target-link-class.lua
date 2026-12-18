--# requirePaths target/?.lua
--- file: src/dup.lua
---@class Dup
---@field x number
local M = {}
--- file: target/dup.lua
---@class Dup # --! error[duplicate-type]: duplicate type `Dup`
---@field x number
local M = {}
--- file: main.lua
---@param value Dup
---@return number
local function read(value) return value.x end
local function run() return read({}) end --! error[type]: missing field
