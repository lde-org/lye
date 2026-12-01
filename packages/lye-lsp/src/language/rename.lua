--[[
	Prepare-rename, rename and file-move edits.
]]

local position = require("lye-framework.position")
local json = require("lye-json")
local symbols = require("lye-lsp.language.symbols")
local packages = require("lye-lsp.language.packages")
local positions = require("lye-lsp.language.positions")


local rename = {}

---@param server lye.Server
---@param params lye.lsp.Params
function rename.onPrepareRename(server, params)
	local target = symbols.symbolAt(server, params)
	if not target then return nil end
	return {
		range = positions.toRange(server, target.text, target.index, target.start, target.stop),
		placeholder = target.name,
	}
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return { changes: table<string, lye.lsp.TextEdit[]> }?
function rename.onRename(server, params)
	local target = symbols.symbolAt(server, params)
	local newName = params.newName
	if not target or type(newName) ~= "string" or not newName:match("^[%a_][%w_]*$") then return nil end

	---@type table<string, lye.lsp.TextEdit[]>
	local changes = {}
	for _, reference in ipairs(symbols.referencesTo(server, target, true)) do
		local edits = changes[reference.uri]
		if not edits then
			edits = json.array()
			---@cast edits lye.lsp.TextEdit[]
			changes[reference.uri] = edits
		end
		edits[#edits + 1] = { range = reference.range, newText = newName }
	end
	if next(changes) == nil then return nil end
	return { changes = changes }
end

--- A module file is about to move: every `require` that resolved to it names the module the file
--- will answer to. The string is edited, not replaced wholesale, so the quotes and the call around
--- it stay as the reader wrote them.
---@param server lye.Server
---@param params lye.lsp.Params
---@return { changes: table<string, lye.lsp.TextEdit[]> }?
function rename.onWillRenameFiles(server, params)
	---@type table<string, lye.lsp.TextEdit[]>
	local changes = {}
	local files = params.files or {}
	---@cast files { oldUri: string, newUri: string }[]
	for _, file in ipairs(files) do
		local oldUri, newUri = file.oldUri, file.newUri
		if type(oldUri) == "string" and type(newUri) == "string" then
			local oldPath, newPath = oldUri:gsub("^file://", ""), newUri:gsub("^file://", "")
			local oldRoot, newRoot = server.server:rootFor(oldUri), server.server:rootFor(newUri)
			local declarations = server.declarations
			local workspace = server.workspaceIndex
			if not declarations or not workspace then return nil end
			local oldName = oldRoot and declarations:moduleNameFor(oldRoot, oldPath)
			local newName = newRoot and declarations:moduleNameFor(newRoot, newPath)
			if oldName and newName and oldName ~= newName then
				for _, info in ipairs(workspace:requires()) do
					---@cast info lye.WorkspaceFile
					local text = workspace:text(info)
					for _, required in ipairs(info.requires) do
						---@cast required lye.WorkspaceRequire
						if text and required.value == oldName
						and packages.moduleFile(server, required.value, info.uri) == oldPath then
							local lineIndex = position.buildLineIndex(text)
							---@type lye.lsp.TextEdit[]?
							local edits = changes[info.uri]
							if not edits then
								edits = json.array()
								---@cast edits lye.lsp.TextEdit[]
								changes[info.uri] = edits
							end
							edits[#edits + 1] = {
								range = positions.toRange(server, text, lineIndex, required.start + 1, required.stop - 1),
								newText = newName,
							}
						end
					end
				end
			end
		end
	end
	if next(changes) == nil then return nil end
	return { changes = changes }
end

return rename
