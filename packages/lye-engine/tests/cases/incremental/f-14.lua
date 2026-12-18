--# defer-drain
--- workspace: w2
--- file: main.lua
---@param p MissingParam --! error[unknown-type]: cannot find type `MissingParam`
local function f(p)
	local a = 1
	return a
end
---@type MissingChunk? --! error[unknown-type]: cannot find type `MissingChunk`
local chunkValue --! error[unknown-type]: cannot find type `MissingChunk`
return f(chunkValue)
--- edit: 1 main.lua
---@param p MissingParam --! error[unknown-type]@13: cannot find type `MissingParam`
local function f(p)
	local a 1
	return a
end
---@type MissingChunk? --! error[unknown-type]@9: cannot find type `MissingChunk`
local chunkValue --! error[unknown-type]@7: cannot find type `MissingChunk`
return f(chunkValue)
--- edit: 2 main.lua
@@ -1,1 +1,1 @@
 ---@param p MissingParam --! error[unknown-type]@13: cannot find type `MissingParam`
@@ -6,2 +6,2 @@
 ---@type MissingChunk? --! error[unknown-type]@9: cannot find type `MissingChunk`
 local chunkValue --! error[unknown-type]@7: cannot find type `MissingChunk`
