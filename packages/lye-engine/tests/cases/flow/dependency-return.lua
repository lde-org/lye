--# requirePaths target/?.lua target/?/init.lua
--- file: target/dep/init.lua
---@param p string
function M.basename(p)
	return string.match(p, "([^/\\]+)$") or ""
end
---@param p string
function M.dirname(p)
	local dir = p:match("^(.*)[/\\]")
	if dir == "" then return "/" end
	return dir or "."
end
return M
--- file: target/atlas/init.lua
---@class DepAssertAtlas
---@field width number
---@return DepAssertAtlas?
---@return string?
function Atlas.fromBytes()
	return { width = 16 } --[[@as DepAssertAtlas]], nil
end
return Atlas
--- file: main.lua
local dep = require("dep")
local Atlas = require("atlas")
local function run(p)
	local localName = string.match(p, "([^/\\]+)$") or ""
	local name = dep.basename(p) --? name: string
	local dir = dep.dirname(p) --? dir: string
	return #localName, #name, #dir
end
local function runAtlas()
	local atlas = assert(Atlas.fromBytes()) --? atlas: DepAssertAtlas
	return atlas.width
end
