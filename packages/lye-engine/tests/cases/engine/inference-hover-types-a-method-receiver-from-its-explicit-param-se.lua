--- file: m.lua
---@class Base
---@field title string
---@return Base
local function make() return { title = "" } end
---@class Entry
---@field name string
---@class TreeRow
---@field entry Entry
---@class Tree: Base
---@field rows TreeRow[]
---@field at number
local App = make()
---@param self Tree
function App:flatten() --! error[type]@1: expected `fn(Tree) -> Entry`, found `fn(Tree) -> Entry?`
	local chosen = self.rows[self.at] and self.rows[self.at].entry --! error[nil-read]@40: `self.rows[self.at]` is possibly nil
	return chosen --? node@9: Entry?
end
