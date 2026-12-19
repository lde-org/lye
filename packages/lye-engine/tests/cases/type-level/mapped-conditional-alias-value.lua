--- workspace: m1
--- file: main.lua
-- A mapped value that applies a conditional alias reads as the alias's result.
---@alias Unwrap<X> X extends { value: infer T } ? T : never
---@alias Fields<S> { [K in keyof S]: Unwrap<S[K]> }
---@type Fields<{ a: { value: integer }, b: { value: string } }>
local f = { a = 1, b = "x" }
local g = f --? g: { a: integer, b: string }
return g
