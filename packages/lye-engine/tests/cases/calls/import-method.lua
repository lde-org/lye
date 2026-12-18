--# requirePaths ?.lua
--- workspace: m1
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
---@param self P
function Printer:writeExpression(i) return i end
Printer.assignExpression = function(self, i) return i end
return true
--- file: chains.lua
local Printer = require("printer")
---@param self P
function Printer:chain(i)
	return self:writeExpression(i)
end
function Printer:assignChain(i)
	return self:assignExpression(i)
end
return true
