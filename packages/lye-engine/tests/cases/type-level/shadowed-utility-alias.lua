--- workspace: m1
--- file: main.lua
-- A workspace alias named like a built-in utility is the workspace's alias, and an application
-- under test is the value it names.
---@alias Pick<Program, Frame> Frame[1] extends "loop" ? Frame[2] : Program
---@alias Run<Program, Frame> Program extends `go ${infer Rest}` ? Run<Pick<Program, Frame>, Frame> : Program extends "body " ? "body-ran" : { "unknown", Program }
---@type Run<"go ", { "loop", "body ", "after " }>
local x = "body-ran"
return x
