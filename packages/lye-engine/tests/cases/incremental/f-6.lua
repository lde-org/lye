--- workspace: m12
--- file: inline.d.lua
---@meta _
function f(): string end
--- edit: 1 inline.d.lua
---@meta _
function f(): number end --? f@10: fn() -> number
