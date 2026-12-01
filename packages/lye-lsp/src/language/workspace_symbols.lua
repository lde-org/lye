--[[
	Workspace symbol lookup.
]]

local timing = require("lye-lsp.timing")
local position = require("lye-framework.position")
local json = require("lye-json")
local Parser = require("lye-parser")
local positions = require("lye-lsp.language.positions")


local workspace_symbols = {}

---@param server lye.Server
function workspace_symbols.workspaceSymbols(server)
	if server.workspace then return server.workspace end
	local started = timing.now()

	local out = json.array() --[[@as lye.lsp.WorkspaceSymbol[] ]]
	local roots = server.server.rootPaths or { server.server.rootPath }
	local seenFiles = {}
	local files = 0
	---@param root string?
	local function scan(root)
		if not root then return end
		local pipe = io.popen(string.format(
		"find %q -type f -name '*.lua' -not -path '*/target/*' -not -path '*/.*/*' | head -2000", root))
		if not pipe then return end
		for file in pipe:lines() do
			---@cast file string
			if not seenFiles[file] then
				seenFiles[file] = true
				local handle = io.open(file, "rb")
				-- A directory named like a file opens and then reads as nil, which is not a document.
				local source = handle and handle:read("*a")
				if handle then handle:close() end
				if type(source) == "string" then
					---@cast source string
					files += 1
					-- A symbol is a name the file declares, so the tree is all that is needed: analysing
					-- every file of a project to list them typed and checked a workspace nobody asked
					-- about, and one request over 126 files took the process from 17 MiB to 44.
					local result = Parser.new(source):parse()
					local index = nameIndex(source)
					local uri = "file://" .. file
					for at = 1, result:declarationCount() do
						local declaration = result:declarationAt(at)
						local qualifier = declaration:qualifier()
						local name = declaration:name()
						if qualifier ~= "param" and qualifier ~= "label"
							and name and not name:find("[%.:]") then
							local range = positions.toRange(server, source, index,
								declaration:start(), declaration:stop())
							out[#out + 1] = {
								name = name,
								kind = declaration:isFunction() and 12 or 13,
								location = { uri = uri, range = range },
							}
						end
					end
				end
			end
		end
		pipe:close()
	end
	for _, root in ipairs(roots) do scan(root) end
	server.workspace = out
	timing.mark("workspace-symbols", started, string.format("files=%d symbols=%d", files, #out))
	return out
end

--- The line index of a source, kept per call rather than rebuilt: a workspace symbol request is
--- rare enough that caching it would be more bookkeeping than it saves.
---@param source string
function nameIndex(source)
	return position.buildLineIndex(source)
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
