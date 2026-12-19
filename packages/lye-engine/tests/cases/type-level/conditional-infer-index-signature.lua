--- workspace: m1
--- file: main.lua
-- `infer` captures through a map's value and key, written as `table<...>` or an index signature.
-- A one-argument `table<K>` names the key (its value is any).
---@alias MapKey1<T> T extends table<infer X> ? X : never
---@alias MapValue2<T> T extends table<string, infer V> ? V : never
---@alias MapValue3<T> T extends { [string]: infer V } ? V : never
---@alias MapKey<T> T extends table<infer K, boolean> ? K : never
---@type MapKey1<table<string, boolean>>
local a = "k"
---@type MapValue2<table<string, boolean>>
local b = true
---@type MapValue3<table<string, boolean>>
local c = true
---@type MapKey<table<integer, boolean>>
local d = 1
---@type MapValue2<table<string, boolean>>
local e = "no" --! error[type]: expected `boolean`, found `"no"`
local _ = a --? a: string
local _ = b --? b: boolean
local _ = c --? c: boolean
local _ = d --? d: integer
return a, b, c, d, e
