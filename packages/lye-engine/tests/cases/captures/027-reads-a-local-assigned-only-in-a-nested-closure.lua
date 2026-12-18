--- workspace: m1
--- file: main.lua
---@class Node
---@field children Node[]
---@param root Node
local function f(root)
	local nav
	---@param node Node
	local function walk(node)
		if node.children[1] ~= nil then nav = node end
		for _, child in ipairs(node.children) do walk(child) end
	end
	walk(root)
	local held = nav
	return held
--?     ^ Node
end
