---@class R.R
---@field n number
---@return R.R
local function build() return { n = 1 } end
local function f()
	local r = build() --[[@as R.R]]
	return r.n
--?     ^ R.R
end
return f
