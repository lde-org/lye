--- workspace: m1
--- file: main.lua
-- An omitted optional argument passes nil, so the generic only it names is nil, not open, and
-- the omission is not held to the generic's constraint.
---@generic O
---@param opts? O
---@return O extends { default: number } ? "default" : "opt"
local function option(opts) return nil end
local omitted = option() --? omitted: "opt"
local given = option({ default = 1 }) --? given: "default"
---@generic O: { many: boolean? }
---@param opts? O
---@return O extends nil ? "one" : "many"
local function positional(opts) return "one" end
local one = positional() --? one: "one"
local many = positional({ many = true }) --? many: "many"
return omitted, given, one, many
