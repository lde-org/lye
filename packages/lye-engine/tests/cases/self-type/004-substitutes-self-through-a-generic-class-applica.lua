--- workspace: m2
--- file: main.lua
---@class Box<T>
---@field value T
local Box = {}
---@return Self
function Box:copy()
	return self
end
---@class NumberBox: Box<number>
local NumberBox = {}
---@param b NumberBox
local function use(b)
	local copied = b:copy()
	local n = copied.value
--?        ^ NumberBox
	return n
end
