---@generic const T
---@param v T
---@return T
local function keep(v) return v end
local a = keep("x")
--? a: "x"
---@generic T
---@param v T
---@return T
local function widen(v) return v end
local b = widen("x")
--? b: string
---@generic const T: string, U
---@param v T
---@param w U
---@return T, U
local function pair(v, w) return v, w end
local c, d = pair("y", "z")
--? c: "y"
--? d: string
return a, b, c, d
