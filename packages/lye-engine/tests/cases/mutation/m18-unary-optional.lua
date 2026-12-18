---@type number?
local n
local len = #n --! error[nil-read]: `#n` is possibly nil --! error[operator]: operator `#` cannot be applied to `number`
