--[[
	The platform branch ranges of a parser tree, in the shape the analyzer's platform pass reads.

	The pass was written over the analyzer's scope objects (`children`, `branch`, `conditionIdx`);
	a parser tree carries the same scopes in its own arena, so they are wrapped once here rather
	than making the checker grow a second platform implementation.
]]

local analyzerPlatform = require("lye-doc.platform")

local platform = {}

---@param tree lye.Tree
---@param root string?
---@param target lye.Target?
---@return lye.platform.Inactive[]
function platform.inactive(tree, root, target)
	return analyzerPlatform.inactiveForTree(tree, target)
end

platform.covers = analyzerPlatform.covers
platform.target = analyzerPlatform.target
platform.guardAt = analyzerPlatform.guardAt
platform.digest = analyzerPlatform.digest

return platform
