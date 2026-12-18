--[[
	The files the guard-page tests run a package's pipeline over: the 4.4k-line corpus every gate
	names, and two real files from the lde checkout beside this one when it is present.

	Tests run with the package directory as their working directory, so a package's corpus is one
	sibling away and the lde checkout — the lde-test dependency already points into it — is three.
]]

local sources = {}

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
	for _, candidate in ipairs({
		"../lye-skeleton/corpus/analyzer_m.lua",
		"corpus/analyzer_m.lua",
		"../../packages/lye-skeleton/corpus/analyzer_m.lua",
	}) do
		if read(candidate) then return candidate end
	end
	return nil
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
	for _, path in ipairs({
		"../../../lde/packages/lde-core/src/compiler.lua",
		"../../../lde/packages/lde/src/util/resolve.lua",
	}) do
		local text = read(path)
		if text then found[#found + 1] = { path = path, text = text } end
	end
	return found
end

return sources
