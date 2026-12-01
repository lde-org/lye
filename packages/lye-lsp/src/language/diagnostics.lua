--[[
	Publishing diagnostics for a document and for the workspace.
]]

local framework = require("lye-framework")
local json = require("lye-json")
local directives = require("lye-analyzer.directives")
local config = require("lye-lsp.config")
local views = require("lye-lsp.language.views")
local packages = require("lye-lsp.language.packages")
local positions = require("lye-lsp.language.positions")


local diagnostics = {}

---@param server lye.Server
---@param uri string
---@param result lye.Tree
---@return lye.lsp.Diagnostic[]? diagnostics
---@return lye.framework.Document? document
function diagnostics.diagnosticItems(server, uri, result)
	---@type lye.framework.Document?
	local document = server.server.documents:get(uri)
	if not document then return nil end
	local text, index = document.text, document.lineIndex
	local names = server.names[uri]
	-- The analysis keeps its combined list beside the tree; a tree handed in from elsewhere has
	-- only the parser's own problems, which is what `diagnostics` holds.
	local entries = server.analysisDiagnostics[result] or result.diagnostics
	-- A directive in the document and the workspace's policy are applied here rather than in the
	-- analyzer: the same analysis then serves every policy, and changing `lye.json` does not cost
	-- a re-analysis.
	entries = directives.apply(entries, text, names and names.doc, diagnostics.diagnosticsPolicy(server, uri))
	local diagnostics = json.array()
	for _, entry in ipairs(entries) do
		diagnostics[#diagnostics + 1] = {
			range = positions.toRange(server, text, index, entry.start, entry.stop),
			-- The severity the analysis gave it: a syntax error has none and is the loudest, and
			-- an unused local is a warning. Publishing everything as an error is how a warning
			-- becomes a red squiggle.
			severity = entry.severity or 1,
			code = entry.code or "syntax",
			source = "lye",
			message = entry.message,
		}
	end
	return diagnostics, document
end

--- The workspace's diagnostic policy for a document: its package's `lye.json`, then the
--- workspace's. Kept out of the analysis so a configuration change is a re-report rather than a
--- re-analysis.
---@param server lye.Server
---@param uri string?
---@return lye.DiagnosticPolicy?
function diagnostics.diagnosticsPolicy(server, uri)
	local settings = config.forPath(uri and packages.packageRoot(server, uri), server.server.rootPath)
	return config.policy(settings)
end

--- The editor opened or closed a folder. The document store stands; the indexes, the symbol list
--- and the package answers are about folders and are read again.
---@param server lye.Server
---@param params lye.lsp.Params
function diagnostics.workspaceFoldersChanged(server, params)
	local event = params.event or {}
	local removed = {}
	---@type { uri: string }[]
	local removedFolders = event.removed or {}
	for _, folder in ipairs(removedFolders) do
		local uri = folder.uri
		if type(uri) == "string" then removed[uri:gsub("^file://", ""):gsub("[/\\]+$", "")] = true end
	end
	local roots = {}
	for _, root in ipairs(server.server.rootPaths or {}) do
		if not removed[root] then roots[#roots + 1] = root end
	end
	---@type { uri: string }[]
	local addedFolders = event.added or {}
	for _, folder in ipairs(addedFolders) do
		local uri = folder.uri
		if type(uri) == "string" then
			local path = uri:gsub("^file://", ""):gsub("[/\\]+$", "")
			if path ~= "" then roots[#roots + 1] = path end
		end
	end
	server.server.rootPaths = roots
	server.server.rootPath = roots[1]
	server.workspace = nil
	server.known = nil
	server.packageNames = nil
	server.declarations:setRoots(roots)
	server.workspaceIndex:clear()
	server.modules:clear()
	diagnostics.republishOpen(server)
end

--- Read every open document again under the policy now in force. A configuration change changes
--- what is reported, not what was inferred.
---@param server lye.Server
function diagnostics.republishOpen(server)
	if not server.server.documents then return end
	for uri in pairs(server.server.documents.byUri) do
		local result = views.analyze(server, uri)
		if result then diagnostics.publishDiagnostics(server, uri, result) end
	end
end

---@param server lye.Server
---@param uri string
---@param result lye.Tree
function diagnostics.publishDiagnostics(server, uri, result)
	local diagnostics, document = diagnostics.diagnosticItems(server, uri, result)
	if not diagnostics or not document then return end
	-- An empty set must still be published, or the client keeps showing stale markers.
	server.server:notify(framework.METHOD.publishDiagnostics, {
		uri = uri,
		diagnostics = diagnostics,
		version = document.version,
	})
end

--- Pull diagnostics for an open document. Clients that support `textDocument/diagnostic` use
--- this instead of, or beside, the push diagnostics above.
---
--- The analysis the last change produced is the answer about the text the client is asking for:
--- every change drops it, so a held one is the current text's. Analysing again here would cost a
--- whole analysis per pull for an answer that is already here, which is what a client that pulls
--- after each keystroke would pay twice.
---@param server lye.Server
---@param params lye.lsp.Params
---@return unknown
function diagnostics.onTextDocumentDiagnostic(server, params)
	local uri = params.textDocument?.uri
	if not uri then return { kind = "full", items = json.array() } end
	---@type lye.Tree?
	local result = server.analysis[uri]
	if not result then result = views.analyze(server, uri) end
	if not result then return { kind = "full", items = json.array() } end
	---@cast result lye.Tree
	local items, document = diagnostics.diagnosticItems(server, uri, result)
	if not items or not document then return { kind = "full", items = json.array() } end
	return {
		kind = "full",
		resultId = uri .. ":" .. tostring(document.version or 0),
		items = items,
	}
end

--- Workspace pull diagnostics: check every Lua file under the workspace root and return the
--- findings grouped by URI. This is the editor-visible equivalent of `lye check`.
---@param server lye.Server
---@param params lye.lsp.Params
---@return unknown
function diagnostics.onWorkspaceDiagnostic(server, params)
	local roots = server.server.rootPaths or { server.server.rootPath }
	local check = require("lye-lsp.check")
	local report = require("lye-lsp.report")
	local collector = report.collect()
	---@type string[]
	local paths = {}
	for _, root in ipairs(roots) do
		if root then
			for _, path in ipairs(check.expand({ root })) do paths[#paths + 1] = path end
		end
	end
	if #paths == 0 then return { items = json.array() } end
	check.files(paths, collector)
	local byUri = {}
	for _, entry in ipairs(collector.collect or {}) do
		if entry.line and entry.column and not entry.err then
			local path = entry.path
			---@cast path string
			local absolute = path:sub(1, 1) == "/" or path:sub(1, 1) == "\\"
			or path:match("^%a:[/\\]") ~= nil
			if not absolute then
				local base = server.server:rootFor("file://" .. path)
				or (server.server.rootPaths or {})[1] or server.server.rootPath
				if base then path = base .. "/" .. path:gsub("^%./", "") end
			end
			local uri = "file://" .. path
			local item = {
				range = {
					start = { line = entry.line - 1, character = entry.column - 1 },
					["end"] = { line = entry.line - 1, character = entry.column },
				},
				severity = entry.severity or 1,
				source = "lye",
				message = entry.message,
			}
			local list = byUri[uri]
			if not list then list = json.array(); byUri[uri] = list end
			list[#list + 1] = item
		end
	end
	local items = json.array()
	for uri, diagnostics in pairs(byUri) do
		items[#items + 1] = {
			uri = uri, version = nil, kind = "full", resultId = uri, items = diagnostics,
		}
	end
	return { items = items }
end

return diagnostics
