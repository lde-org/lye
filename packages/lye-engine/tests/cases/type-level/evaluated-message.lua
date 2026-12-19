---@alias Push<S, V> { V, S }
---@alias Add<A: number, B: number> A + B
---@alias Run<P, S> P extends "" ? { S[1] } : P extends `add ${infer R}` ? Run<R, Push<S[2][2], Add<S[2][1], S[1]>>> : P extends `one ${infer R}` ? Run<R, Push<S, 1>> : never
---@type Run<"one one add ", {}>
local result
---@type { 3 }
local wrong = result --! error[type]: expected `{ 1: 3 }`, found `{ 1: 2 }`
return wrong
