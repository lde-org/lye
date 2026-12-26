--- workspace: m1
--- file: main.lua
-- A template literal takes the strings it names, as an annotation and in a conditional.
---@generic const S: string
---@param name S
---@return S extends `.${string}` ? "method" : "function"
local function kindOf(name) error(name) end
---@type "method"
local method = kindOf(".name")
---@type "function"
local fn = kindOf("(a) => a.name")
---@type `v${integer}`
local version = "v12"
---@type `v${integer}`
local wrong = "12" --! error[type]: expected ``v${integer}``, found `"12"`
return method, fn, version, wrong
