--- workspace: w3
--- file: printer.lua
---@class P
---@field text string
local Printer = {}
Printer.__index = Printer
---@return P
function Printer.new() return setmetatable({ text = "" }, Printer) end
return Printer
--- file: exprs.lua
local Printer = require("printer")
return true
--- file: chains.lua
local Printer = require("printer")
---@param self P
function Printer:chain(i)
	return self:writeExpression(i) --! error[missing-field]: no field `writeExpression` on `P`
end
return true
