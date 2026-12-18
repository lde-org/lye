--[[
	Rewrite relative `"path"` dependencies in a compilation snapshot to absolute paths.

	    lde run -C packages/lye-lsp ../../tools/rewrite-paths.lua <snapshot> <repo-root>

	The copy lives in TMPDIR, so `../../../threading` no longer points at the directory beside the
	checkout. Each path is resolved against the directory the original `lde.json` sits in and
	written absolute, which keeps the dependency resolving without reproducing the layout.
]]
-- Rule 11: raise the trace and mcode limits before loading anything that compiles Lua.
require("lye-lexer.jit")


local fs = require("fs")

local snapshot = assert(arg[1], "usage: rewrite-paths.lua <snapshot> <repo-root>")
local root = assert(arg[2], "usage: rewrite-paths.lua <snapshot> <repo-root>")
assert(snapshot:sub(1, 1) == "/" and root:sub(1, 1) == "/", "both paths must be absolute")
snapshot = snapshot:gsub("/$", "")
root = root:gsub("/$", "")

---@param path string
---@return string
local function normalize(path)
	path = path:gsub("\\", "/"):gsub("/+", "/")
	local parts = {}
	for segment in path:gmatch("[^/]+") do
		if segment == ".." then
			if #parts > 0 then parts[#parts] = nil end
		elseif segment ~= "." then
			parts[#parts + 1] = segment
		end
	end
	return "/" .. table.concat(parts, "/")
end

---@param path string
---@return string
local function parent(path)
	return path:match("^(.*)/[^/]+$") or path
end

---@param text string
---@param originalDir string
---@return string
local function rewrite(text, originalDir)
	local out, at = {}, 1
	while true do
		local start, stop, prefix, value, suffix = text:find('("path"%s*:%s*")([^"]+)(")', at)
		if not start then
			out[#out + 1] = text:sub(at)
			break
		end
		out[#out + 1] = text:sub(at, start - 1)
		if value:sub(1, 1) == "/" then
			out[#out + 1] = prefix .. value .. suffix
		else
			out[#out + 1] = prefix .. normalize(originalDir .. "/" .. value) .. suffix
		end
		at = stop + 1
	end
	return table.concat(out)
end

local changed = 0
for path in fs.scan(snapshot, "**/lde.json", { absolute = true, followSymlinks = false }) do
	local relative = path:sub(#snapshot + 2)
	local originalDir = relative == "lde.json" and root
		or normalize(root .. "/" .. parent(relative))
	local text = fs.read(path)
	if type(text) == "string" then
		local rewritten = rewrite(text, originalDir)
		if rewritten ~= text then
			fs.write(path, rewritten)
			changed = changed + 1
		end
	end
end
print(("rewrote %d lde.json file(s)"):format(changed))
