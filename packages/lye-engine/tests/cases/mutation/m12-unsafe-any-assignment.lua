--# strict
--# severity unsafe-any=error
---@type any --! error[no-any]: `any` disables type checking
local a = nil
---@type string
local s = a --! error[unsafe-any]: unsafe use of value of type `any`
