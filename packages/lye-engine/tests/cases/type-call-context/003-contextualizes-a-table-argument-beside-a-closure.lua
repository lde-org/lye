---@class R.A
---@field type "a"
---@field width number
---@generic T
---@param expected T
---@param opts { action: fun(): T }
---@param cb fun(): any
---@return T
local function use(expected, opts, cb) return expected end
---@type R.A
local expected
---@type R.A
local out = use(expected, { action = function() return { type = "a", width = 1 } end }, function() end)
return out
--?    ^ R.A
