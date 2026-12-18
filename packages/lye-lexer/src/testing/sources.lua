--[[
	The files the guard-page tests run a package's pipeline over: the 4.4k-line corpus every gate
	names, and two real files from the lde checkout beside this one when it is present.

	Tests run with the package directory as their working directory, so a package's corpus is one
	sibling away and the lde checkout — the lde-test dependency already points into it — is three.
]]

local sources = {}

local fs = require("fs")

local SEP = package.config:sub(1, 1)
local SELF = assert(debug.getinfo(1, "S").source):sub(2):gsub("\\", "/")
local HERE = assert(SELF:match("^(.*)/[^/]+$"))
local PACKAGES = HERE:match("^(.*/packages)/") or (HERE .. "/../../../..")
local REPO = PACKAGES:match("^(.*)/packages$")

---@param path string
---@return string? text
local function read(path)
	local handle = io.open(path, "rb")
	if not handle then return nil end
	local text = handle:read("*a")
	handle:close()
	return text
end

sources.read = read

--- The 4.4k-line corpus file, `packages/lye-skeleton/corpus/analyzer_m.lua` from any package dir.
---@return string? path
function sources.analyzerPath()
	local candidates = {
		"../lye-skeleton/corpus/analyzer_m.lua",
		"corpus/analyzer_m.lua",
		"../../packages/lye-skeleton/corpus/analyzer_m.lua",
		PACKAGES .. "/lye-skeleton/corpus/analyzer_m.lua",
	}
	for _, candidate in ipairs(candidates) do
		if read(candidate) then return candidate end
	end
	return nil
end

--- The Lua files under a directory, sorted by path, with `/` separators on every system.
---@param dir string
---@return string[]
function sources.files(dir)
	dir = dir:gsub("\\", "/"):gsub("/+$", "")
	local found = {}
	for path in fs.scan(dir, "**" .. SEP .. "*.lua", { ignore = function() return false end }) do
		found[#found + 1] = dir .. "/" .. path:gsub("\\", "/")
	end
	table.sort(found)
	return found
end

--- The corpus plus the extra files that exist here, as `{ path, text }`.
---@return { path: string, text: string }[]
function sources.all()
	local found = {}
	local analyzer = sources.analyzerPath()
	if analyzer then
		local text = read(analyzer)
		if text then found[#found + 1] = { path = analyzer, text = text } end
	end
	local lde = {
		"../../../lde/packages/lde-core/src/compiler.lua",
		"../../../lde/packages/lde/src/util/resolve.lua",
	}
	if REPO then
		lde[#lde + 1] = REPO .. "/../lde/packages/lde-core/src/compiler.lua"
		lde[#lde + 1] = REPO .. "/../lde/packages/lde/src/util/resolve.lua"
	end
	for _, path in ipairs(lde) do
		local text = read(path)
		if text then found[#found + 1] = { path = path, text = text } end
	end
	if #found == 0 then
		for _, dir in ipairs({ PACKAGES .. "/lye-parser/src", PACKAGES .. "/lye-skeleton/src" }) do
			for _, path in ipairs(sources.files(dir)) do
				if not path:match("/lye%-parser/src/init%.lua$") then
					local text = read(path)
					if text then found[#found + 1] = { path = path, text = text } end
				end
			end
		end
	end
	return found
end

return sources
