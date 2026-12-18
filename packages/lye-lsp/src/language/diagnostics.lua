--[[
	Publishing diagnostics for a document and for the workspace.
]]

local framework = require("lye-framework")
local json = require("lye-json")
local directives = require("lye-doc.directives")
local config = require("lye-lsp.config")
local views = require("lye-lsp.language.views")
local packages = require("lye-lsp.language.packages")
local positions = require("lye-lsp.language.positions")


local diagnostics = {}

--- Whether the client wants notes beside the message rather than appended to it.
---@param server { clientCapabilities: unknown?, server: { clientCapabilities: unknown? }? }
---@return boolean
local function relatedInformationSupported(server)
	local capabilities = server.clientCapabilities
		or (server.server and server.server.clientCapabilities)
	if type(capabilities) ~= "table" then return false end
	local textDocument = capabilities.textDocument
	if type(textDocument) ~= "table" then return false end
	local publish = textDocument.publishDiagnostics
	if type(publish) ~= "table" then return false end
	return publish.relatedInformation == true
end

--- Put each entry's notes where this client can read them: related information when it asks for
--- it, and otherwise the message's own following lines. Both are computed from the first-line
--- message, so the unknown-type dedupe has already run.
---@param items lye.lsp.Diagnostic[]
---@param uri string
---@param supported boolean
---@return nil
local function attachNotes(items, uri, supported)
	for index = 1, #items do
		local item = items[index]
		local notes = item.notes
		item.notes = nil
		if notes ~= nil and #notes > 0 then
			if supported then
				local information = json.array()
				for noteIndex = 1, #notes do
					local note = notes[noteIndex]
					information[#information + 1] = {
						location = { uri = uri, range = item.range },
						message = note.kind .. ": " .. note.text,
					}
				end
				item.relatedInformation = information
			else
				local message = item.message or ""
				for noteIndex = 1, #notes do
					local note = notes[noteIndex]
					message = message .. "\n" .. note.kind .. ": " .. note.text
				end
				item.message = message
			end
		end
	end
end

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
	local entries = names ~= nil and views.combinedDiagnostics(server, uri, result, names)
		or server.analysisDiagnostics[result] or result.diagnostics
	entries = directives.apply(entries, text, names and names.doc, diagnostics.diagnosticsPolicy(server, uri))
	local items = json.array()
	for _, entry in ipairs(entries) do
		local record = entry
		items[#items + 1] = {
			range = positions.toRange(server, text, index, record.start, record.stop),
			-- The severity the analysis gave it: a syntax error has none and is the loudest, and
			-- an unused local is a warning. Publishing everything as an error is how a warning
			-- becomes a red squiggle.
			severity = record.severity or 1,
			code = record.code or "syntax",
			source = "lye",
			message = record.message,
			notes = record.notes,
			data = record.data,
		}
	end
	-- One annotation name is one finding: a file-level query may publish it at the file start
	-- and the body check at the declaration. Keep the declaration answer.
	local nonzero = {}
	for _, item in ipairs(items) do
		if item.code == "unknown-type"
			and not (item.range.start.line == 0 and item.range.start.character == 0) then
			nonzero[item.message] = true
		end
	end
	if next(nonzero) ~= nil then
		local kept = json.array()
		for _, item in ipairs(items) do
			if not (item.code == "unknown-type" and item.range.start.line == 0
				and item.range.start.character == 0 and nonzero[item.message]) then
				kept[#kept + 1] = item
			end
		end
		items = kept
	end
	attachNotes(items, uri, relatedInformationSupported(server))
	return items, document
end

diagnostics.attachNotes = attachNotes
diagnostics.relatedInformationSupported = relatedInformationSupported

--- The workspace's diagnostic policy for a document: its package's `lye.json`, then the
--- workspace's. Kept out of the analysis so a configuration change is a re-report rather than a
--- re-analysis.
---@param server lye.Server
---@param uri string?
---@return lye.DiagnosticPolicy?
function diagnostics.diagnosticsPolicy(server, uri)
	-- The workspace that holds the document, not the first root the session opened: a multi-root
	-- session reads each document under the policy of the folder it belongs to.
	local workspaceRoot = uri ~= nil and server.server:rootFor(uri) or server.server.rootPath
	local settings = config.forPath(uri and packages.packageRoot(server, uri), workspaceRoot)
	return config.policy(settings)
end

--- The editor opened or closed a folder. The document store stands; the indexes, the symbol list
--- and the package answers are about folders and are read again.
---@param server lye.Server
---@param params lye.lsp.Params
---@return nil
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
	if roots[1] ~= nil then server.server.rootPath = roots[1] end
	server.workspace = nil
	server.workspaceIndex:clear()
	diagnostics.republishOpen(server)
end

--- Read every open document again under the policy now in force. A configuration change changes
--- what is reported, not what was inferred.
---@param server lye.Server
---@return nil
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
---@return nil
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
	local names = server.names and server.names[uri]
	local file = names and names.file
	if file ~= nil and (file.checkPending == true or file.bodiesReleased == true) then
		-- A pull is a final answer. A deferred layout leaves its body checks to the idle cursor,
		-- and whether that cursor reached this document before the request is a property of the
		-- machine's load, not of the file. Finish the checks here.
		result = views.analyze(server, uri, nil, false) or result
	end
	if result == nil then result = views.analyze(server, uri) end
	if result == nil then return { kind = "full", items = json.array() } end
	local items, document = diagnostics.diagnosticItems(server, uri, result)
	if not items or not document then return { kind = "full", items = json.array() } end
	return {
		kind = "full",
		resultId = uri .. ":" .. tostring(document.version or 0),
		items = items,
	}
end

return diagnostics
