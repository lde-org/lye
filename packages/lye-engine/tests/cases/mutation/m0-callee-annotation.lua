---@type fun(extra: string): number
local f = function() return 1 end
f() --! warning[missing-argument]: missing argument `extra` in call to `f`
