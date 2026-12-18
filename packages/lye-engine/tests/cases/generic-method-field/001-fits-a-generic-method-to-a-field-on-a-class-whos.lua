---@alias R.ScaleUnitInput number
---@class R.StyleBuilder
---@field values { width: number? }
---@field version number
---@field w fun<Self: R.StyleBuilder>(self: Self, value: R.ScaleUnitInput): Self
local methods = {}
methods.__index = methods
---@generic Self: R.StyleBuilder
---@param value R.ScaleUnitInput
---@param self Self
---@return Self
function methods:w(value)
	self.values.width = value
	self.version = self.version + 1
	return self
end
