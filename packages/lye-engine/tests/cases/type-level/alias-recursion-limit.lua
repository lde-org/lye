--- workspace: m1
--- file: main.lua
-- Tail recursion iterates well past a hundred steps; recursion past the limit, or one that
-- never ends, is reported at the annotation instead of becoming `unknown` silently.
---@alias Countdown<N> N extends 0 ? "done" : Countdown<N - 1>
---@type Countdown<500>
local a = "done"
---@alias Down<N> N extends 0 ? 0 : 1 + Down<N - 1>
---@type Down<-1> --! error[type]: type instantiation is too deep
local b
return a, b
