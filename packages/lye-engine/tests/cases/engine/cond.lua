--- workspace: m33
--- file: main.lua
---@type lye.engine|lye.analyzer --! error[unknown-type]@9: cannot find type `lye.analyzer` --! error[unknown-type]@9: cannot find type `lye.engine`
local x --! error[unknown-type]@7: cannot find type `lye.analyzer` --! error[unknown-type]@7: cannot find type `lye.engine`
local cond = true
if cond then x = require("a") else x = require("b") end
local M = {}
M.f = function() return x.g() end --? x@25: unknown --? M@1: { f: fn() -> any }
--- file: a.lua
--- file: b.lua
