local Builder = require("builder")
local b = Builder.new()
local out = b:add():add():build()
--@ last                     ^
local middle = b:add():add():build()
--@ inner                ^
local single = b:build()
--@ plain            ^
--? hover@last: Builder:build() -> string
--? hover@last: Finish the build.
--? hover@inner: Builder:add() -> Builder
--? hover@inner: Add one part.
--? hover@plain: b:build() -> string
--? hover@plain: Finish the build.
--- file: builder.lua
---@class Builder
local Builder = {}
Builder.__index = Builder
---@return Builder
function Builder.new() return setmetatable({}, Builder) end
--- Add one part.
---@return Builder
function Builder:add() return self end
--- Finish the build.
---@return string
function Builder:build() return "" end
return Builder
