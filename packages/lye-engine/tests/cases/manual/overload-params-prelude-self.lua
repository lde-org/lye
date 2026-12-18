--- workspace: m2
--- file: main.lua
--- file: meta/io.d.lua
---@meta io
---@class file*
local file = {}
---@overload fun(self: file*): string
---@return any
function file:read() end
return file
