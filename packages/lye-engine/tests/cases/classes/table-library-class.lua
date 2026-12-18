--- workspace: m6
--- file: main.lua
local ffi = require("ffi")
---@class BagClass: number[]
---@field _name string
local Bag = {}
Bag.__index = Bag
function Bag.new() return setmetatable({ _name = "bag" }, Bag) end
---@param value any
function Bag:push(value)
	local bagSelf = self --? bagSelf: BagClass
	table.insert(self, value)
	table.sort(self)
	return table.remove(self, 1)
end
---@class TableMapNode
---@field id number
---@class SparseNodeMap
---@field [integer] TableMapNode
---@param list TableMapNode[]
local function plainNodes(list) end
---@param list (TableMapNode?)[]
local function optionalNodes(list) end
---@type SparseNodeMap
local map = {}
optionalNodes(map)
plainNodes(map) --! error[type]
---@param list any[]
local function anyList(list) end
---@class UserHandle: userdata
---@param handle UserHandle
local function rejectUserdata(handle)
	anyList(handle) --! error[type]
end
---@class StringHandle: string
---@param text StringHandle
local function rejectString(text)
	anyList(text) --! error[type]
end
---@param ptr ffi.ptr<number>
local function rejectCData(ptr)
	anyList(ptr) --! error[type]
end
return Bag
