--- workspace: m1
--- file: main.lua
-- A type argument bound from a container keeps `integer`: only literals widen.
---@class Phantom<T>
---@field phantom? T
---@generic T
---@param value Phantom<T>
---@return T
local function option(value) return value.phantom end
---@type Phantom<integer>
local int = {}
local a = option(int) --? a: integer
---@generic T
---@param value T[]
---@return T
local function first(value) return value[1] end
---@type integer[]
local xs = { 1 }
local b = first(xs) --? b: integer
return a, b
