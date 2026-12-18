--[[
	Workspace pull diagnostics for the phase-6 engine.

	The engine checks the files no editor holds open one at a time, in the steps its thread takes
	between messages: a file is laid out like an open, its bodies go through the same check cursor
	the open documents use, and once its check set is complete its findings are kept and the file
	is released again. A request never waits for any of it: `workspace/diagnostic` is answered with
	what is known now, each file under a result id, and `workspace/diagnostic/refresh` asks the
	client to pull again once the sweep has found more.

	A kept finding stays an answer while every signature read its checks made answers the same:
	the engine retains those reads when the file is released, and after the editor changes
	anything the steps validate the kept files against them and check again the ones that moved.
]]

local fs = require("fs")
local json = require("lye-json")
local framework = require("lye-framework")
local engineSelect = require("lye-engine")
local views = require("lye-lsp.language.views")
local diagnostics = require("lye-lsp.language.diagnostics")
local document = require("lye-lsp.language.document")
local shared = require("lye-lsp.check.shared")
local plugins = require("lye-lsp.check.plugins")
local Uri = require("lye-resolve.uri")

local workspaceDiagnostics = {}

--- The findings of one file, as the last completed check of its text produced them.
---@class lye.lsp.SweepResult
---@field items lye.lsp.Diagnostic[]
---@field resultId string

---@class lye.lsp.Sweep
---@field started boolean the workspace's files have been listed
---@field results table<string, lye.lsp.SweepResult>
---@field queue string[] files to check, oldest first
---@field queueAt integer
---@field queued table<string, boolean>
---@field current string? the file laid out and being checked now
---@field generation integer bumped for every result produced
---@field announced integer the generation the client was last told about, by an answer or a refresh
---@field changes integer editor changes seen; a validation pass covers one value of it
---@field validated integer the change count the last complete validation pass covered
---@field validation string[]? the kept files the pass in progress still validates
---@field validationAt integer
---@field validationCache table<integer, table<integer, table<number, number|false>>>?

---@param server lye.Server
---@return lye.lsp.Sweep
local function stateOf(server)
	local held = server.sweep
	if held == nil then
		held = {
			started = false, results = {}, queue = {}, queueAt = 1, queued = {}, current = nil,
			generation = 0, announced = 0, changes = 0, validated = 0, validation = nil,
			validationAt = 1, validationCache = nil,
		}
		server.sweep = held
	end
	return held
end

---@param sweep lye.lsp.Sweep
---@param uri string
---@return nil
local function enqueue(sweep, uri)
	if sweep.queued[uri] then return end
	sweep.queued[uri] = true
	sweep.queue[#sweep.queue + 1] = uri
end

--- List every file of the workspace roots once, in the order a check of them would run.
---@param server lye.Server
---@param sweep lye.lsp.Sweep
---@return nil
local function start(server, sweep)
	sweep.started = true
	local roots = server.server.rootPaths or { server.server.rootPath }
	local expand = require("lye-lsp.check.expand")
	for _, root in ipairs(roots) do
		if root then
			for _, path in ipairs(expand.run({ root })) do
				local absolute = shared.absolute(path)
				if not plugins.isInactiveFile(absolute) then
					enqueue(sweep, server.server.documents:uriFor(absolute))
				end
			end
		end
	end
end

--- Whether the editor holds a document open: its own analysis answers for it.
---@param server lye.Server
---@param uri string
---@return boolean
local function isOpen(server, uri)
	local sweep = server.sweep
	return server.server.documents:get(uri) ~= nil and sweep ~= nil and sweep.current ~= uri
end

--- Answer `workspace/diagnostic` with what is known now. A file whose result id the client
--- already holds is reported unchanged.
---@param server lye.Server
---@param params lye.lsp.Params
---@return unknown
function workspaceDiagnostics.answer(server, params)
	local sweep = stateOf(server)
	if not sweep.started then start(server, sweep) end
	local previous = {}
	for _, held in ipairs(params.previousResultIds or {}) do
		if type(held) == "table" and type(held.uri) == "string" then previous[held.uri] = held.value end
	end
	local items = json.array()
	for uri, held in pairs(sweep.results) do
		if not isOpen(server, uri) then
			if previous[uri] == held.resultId then
				items[#items + 1] = { uri = uri, kind = "unchanged", resultId = held.resultId }
			else
				items[#items + 1] = { uri = uri, kind = "full", resultId = held.resultId, items = held.items }
			end
		end
	end
	-- An open document's findings are its current analysis, the same answer its own pull gives.
	for uri, opened in pairs(server.server.documents.byUri) do
		local result = server.analysis[uri]
		if result ~= nil and uri ~= sweep.current then
			local found = diagnostics.diagnosticItems(server, uri, result)
			if found ~= nil then
				items[#items + 1] = {
					uri = uri, kind = "full", version = opened.version,
					resultId = uri .. ":" .. tostring(opened.version or 0), items = found,
				}
			end
		end
	end
	sweep.announced = sweep.generation
	return { items = items }
end

--- Whether a completed check set is the sweep's file. The sweep keeps its findings, retains what
--- its checks read and releases it; nothing is published for a file no editor opened.
---@param server lye.Server
---@param uri string
---@return boolean consumed
function workspaceDiagnostics.completed(server, uri)
	local sweep = server.sweep
	if sweep == nil then return false end
	local current = sweep.current
	if current ~= uri then return false end
	local mutable = sweep
	mutable.current = nil
	local result = views.refreshDiagnostics(server, uri)
	local items = result and diagnostics.diagnosticItems(server, uri, result) or json.array()
	engineSelect.retain(uri)
	document.release(server, uri)
	server.server.documents:close(uri)
	sweep.generation = sweep.generation + 1
	sweep.results[uri] = { items = items or json.array(), resultId = tostring(sweep.generation) }
	return true
end

--- Lay out the next file the sweep owes a check, or validate one kept file, or tell the client
--- the sweep has more than it last answered. One of these per call.
---@param server lye.Server
---@return boolean didWork
function workspaceDiagnostics.step(server)
	local sweep = server.sweep
	if sweep == nil or not sweep.started then return false end
	-- The current file's bodies are the check cursor's; this step waits for them.
	if sweep.current ~= nil then return false end
	while sweep.queueAt <= #sweep.queue do
		local uri = sweep.queue[sweep.queueAt]
		sweep.queueAt = sweep.queueAt + 1
		if uri == nil then break end
		sweep.queued[uri] = nil
		if not isOpen(server, uri) then
			-- A Windows URI encodes its drive (`file:///c%3A/x`); only the decoder reads it back.
			local text = fs.read(Uri.toPath(uri))
			if type(text) == "string" then
				server.server.documents:open(uri, text, 0)
				sweep.current = uri
				if views.analyze(server, uri, nil, true) == nil then
					-- Nothing to check: the text is not a document lye reads.
					sweep.current = nil
					server.server.documents:close(uri)
				elseif server.deferredChecks == nil or server.deferredChecks[uri] ~= true then
					-- Laid out with every body already checked: there is no cursor step to wait for.
					workspaceDiagnostics.completed(server, uri)
				end
				return true
			end
			-- A file listed and gone since has no findings left.
			engineSelect.forgetRetained(uri)
			sweep.generation = sweep.generation + 1
			sweep.results[uri] = { items = json.array(), resultId = tostring(sweep.generation) }
			return true
		end
	end
	sweep.queue, sweep.queueAt = {}, 1
	if sweep.validation == nil and sweep.validated ~= sweep.changes then
		local list = {}
		for uri in pairs(sweep.results) do list[#list + 1] = uri end
		sweep.validation, sweep.validationAt, sweep.validationCache = list, 1, {}
		sweep.validated = sweep.changes
	end
	local list = sweep.validation
	if list ~= nil then
		local uri = list[sweep.validationAt]
		sweep.validationAt = sweep.validationAt + 1
		if sweep.validationAt > #list then sweep.validation, sweep.validationCache = nil, nil end
		if uri ~= nil and not isOpen(server, uri)
			and engineSelect.retainedChanged(uri, sweep.validationCache or {}) then
			enqueue(sweep, uri)
		end
		return true
	end
	if sweep.generation > sweep.announced then
		sweep.announced = sweep.generation
		-- The connection, not the session's handshake state: in the engine thread the main thread
		-- is the one that talks to the client, and it decides whether this client is asked.
		server.server.connection:request(framework.METHOD.workspaceDiagnosticRefresh, nil)
		return true
	end
	return false
end

--- The editor changed something the kept findings may have read. `uri` names the file the
--- change was about: an open document answers for itself until it closes, and a saved or
--- changed file is checked again.
---@param server lye.Server
---@param uri string?
---@param reread boolean the file's text on disk may differ from what was checked
---@return nil
function workspaceDiagnostics.changed(server, uri, reread)
	local sweep = server.sweep
	if sweep == nil or not sweep.started then return end
	sweep.changes = sweep.changes + 1
	-- The editor opened the file the sweep was checking: the document is the editor's now.
	local current = sweep.current
	local mutable = sweep
	if uri ~= nil and uri == current then mutable.current = nil end
	-- A pass that already read some answers read them before this change.
	mutable.validation = nil
	mutable.validationCache = nil
	if uri ~= nil and reread then
		sweep.results[uri] = nil
		engineSelect.forgetRetained(uri)
		enqueue(sweep, uri)
	end
end

return workspaceDiagnostics
