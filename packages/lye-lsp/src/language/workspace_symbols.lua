--[[
	Workspace symbol lookup.
]]

local timing = require("lye-lsp.trace")
local position = require("lye-framework.position")
local json = require("lye-json")
local Parser = require("lye-parser")
local positions = require("lye-lsp.language.positions")
local engineSelect = require("lye-engine")
local fs = require("fs")
local Uri = require("lye-resolve.uri")


local workspace_symbols = {}

--- The line index of a source, kept per call rather than rebuilt: a workspace symbol request is
--- rare enough that caching it would be more bookkeeping than it saves.
---@param source string
---@return lye.framework.LineIndex
local function nameIndex(source)
	return position.buildLineIndex(source)
end

--- The symbols one file declares: its named functions and its file-level locals. A local a
--- function literal gave a name to is that function, already listed, so it is not listed twice.
---@param server lye.Server
---@param uri string
---@param source string the text the offsets were read from
---@param index lye.framework.LineIndex
---@param built lye.skeleton.Skeleton
---@param out lye.lsp.WorkspaceSymbol[]
---@return nil
local function skeletonSymbols(server, uri, source, index, built, out)
	local columns = require("lye-skeleton.columns")
	local named = {}
	for at = 1, #built.functions do
		local record = built.functions[at]
		if record.name ~= nil then
			named[at] = true
			out[#out + 1] = {
				name = record.name,
				kind = 12,
				location = {
					uri = uri,
					range = positions.toRange(server, source, index, record.start, record.stop),
				},
			}
		end
	end
	for at = 1, columns.fileLocalCount(built) do
		local owner = columns.fileLocalFunction(built, at)
		if owner == nil or not named[owner] then
			local name = columns.fileLocalName(built, at)
			local start = columns.fileLocalStart(built, at)
			if name ~= nil and name ~= "" then
				out[#out + 1] = {
					name = name,
					kind = 13,
					location = {
						uri = uri,
						range = positions.toRange(server, source, index, start, start + #name - 1),
					},
				}
			end
		end
	end
end

--- Every symbol of the workspace from the engine's skeletons: a file a live workspace holds is
--- read from the skeleton it already has, and one it does not hold is built for its names and
--- dropped. No file is analysed or checked for a symbol request.
---@param server lye.Server
---@param out lye.lsp.WorkspaceSymbol[]
---@return integer files
local function skeletonSymbolsOfWorkspace(server, out)
	local expand = require("lye-lsp.check.expand")
	local shared = require("lye-lsp.check.shared")
	local skeleton = require("lye-skeleton")
	local roots = server.server.rootPaths or { server.server.rootPath }
	local seen = {}
	local files = 0
	for _, root in ipairs(roots) do
		if root then
			for _, path in ipairs(expand.discover(root)) do
				if path:match("%.lua$") then
					local file = shared.absolute(path)
					if not seen[file] then
						seen[file] = true
						local source = fs.read(file)
						if type(source) == "string" then
							files += 1
							local built = engineSelect.heldSkeleton(file, source)
							if built == nil then
								built = skeleton.build(source, Parser.new(source):parse())
							end
							skeletonSymbols(server, Uri.fromPath(file), source, nameIndex(source),
								built, out)
						end
					end
				end
			end
		end
	end
	return files
end

---@param server lye.Server
---@return lye.lsp.WorkspaceSymbol[]
function workspace_symbols.workspaceSymbols(server)
	if server.workspace then return server.workspace end
	local started = timing.now()

	local out = json.array()
	local files = skeletonSymbolsOfWorkspace(server, out)
	server.workspace = out
	timing.mark("workspace-symbols", started, string.format("files=%d symbols=%d", files, #out))
	return out
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return unknown
function workspace_symbols.onWorkspaceSymbol(server, params)
	local query = (params.query or ""):lower()
	local out = json.array()
	for _, symbol in ipairs(workspace_symbols.workspaceSymbols(server)) do
		---@cast symbol { name: string }
		if query == "" or symbol.name:lower():find(query, 1, true) then out[#out + 1] = symbol end
	end
	return out
end

return workspace_symbols
