---@class CapturedValue
---@field value integer

---@type CapturedValue?
local captured = nil

local function grab(t)
	captured = t
end

grab({ value = 1 })
assert(captured)
local value = captured.value --? value: integer
return value
