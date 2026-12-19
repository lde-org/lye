--[[
	The module name of a path in the layout lde builds: `packages/lye-doc/src/type.lua` is
	`lye-doc.type`, a leading `src.` is dropped, an `init` file is its directory, and separators
	become dots.
]]

local sourcePaths = {}

---@param root string
---@param path string
---@return string?
function sourcePaths.moduleName(root, path)
	local base = root:gsub("[/\\]+$", "")
	if path:sub(1, #base + 1) ~= base .. "/" then return nil end
	local relative = path:sub(#base + 2)
	if relative == "" then return nil end
	local name = (relative:gsub("%.lua$", ""):gsub("/init$", ""):gsub("[/\\]", "."))
	local pkg, rest = name:match("^packages%.([%w_%-]+)%.src%.(.+)$")
	if pkg then
		name = pkg .. "." .. rest
	elseif name:match("^src%.") then
		name = name:sub(5)
	end
	return name
end

return sourcePaths
