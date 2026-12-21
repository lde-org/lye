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

-- A list written in the call keeps its positions and its literals, as a lone literal does.
local list = keep({ "x", "y" })
--? list: { 1: "x", 2: "y" }
local one = keep({ "x" })
--? one: { 1: "x" }
local mixed = keep({ "x", 1, true })
--? mixed: { 1: "x", 2: 1, 3: true }
local wide = widen({ "x", "y" })
--? wide: string[]
local held = { "x", "y" }
local name = keep(held)
--? name: string[]
---@alias Kinds { int: number, bool: boolean }
---@alias Taken<P> #P extends 0 ? (fun(): nil) : #P extends 1 ? (fun(a: Kinds[P[1]]): nil) : (fun(a: Kinds[P[1]], b: Kinds[P[2]]): nil)
---@generic const P: (keyof Kinds)[]
---@param params P
---@return Taken<P>
local function define(params) return params --[[@as Taken<P>]] end
local none, single, both = define({}), define({ "int" }), define({ "int", "bool" })
none()
single(1)
both(1, true)
single("no") --! error[type]: argument to `single`: expected `number`, found `"no"`
both(1, 2) --! error[type]: argument to `both`: expected `boolean`, found `2`
define({ "nope" }) --! error[type]: argument to `define`: expected `("bool"|"int")[]`, found `{ 1: "nope" }`
return a, b, c, d, list, one, mixed, wide, name
