--[[
	Document changes, idle analysis, and forgetting closed buffers.
]]

local timing = require("lye-lsp.trace")
local framework = require("lye-framework")
local json = require("lye-json")
local views = require("lye-lsp.language.views")
local engineSelect = require("lye-engine")
local packages = require("lye-lsp.language.packages")
local diagnostics = require("lye-lsp.language.diagnostics")
local tokens = require("lye-lsp.language.tokens")

local IDLE_DELAY_SMALL, IDLE_DELAY_MEDIUM, IDLE_DELAY_LARGE, CHECKPOINT_QUIET = 0, 0, 250, 400

local document = {}

---@param server lye.Server
---@param params lye.lsp.ChangeParams
---@param atOnce boolean? the open document's answer is due now
---@param deferChecks boolean? lay the open document out now and let the check cursor follow
---@return nil
function document.onDocumentChanged(server, params, atOnce, deferChecks)
	local uri = params.textDocument?.uri
	if not uri then return end
	local started = timing.now()
	local previousText = server.lastTexts[uri]
	server.epoch = server.epoch + 1
	server.workspaceIndex:invalidate(uri)

	-- Where this text first differs from the text the held parse read. The change ranges the
	-- editor sent are not used: a burst may have applied several of them since the last analysis,
	-- and one span covering all of them is still the right text to re-read, where the first one
	-- alone would be an offset into text this session never read. A plugin-lowered document has a
	-- different text at different offsets, so it never resumes.
	local view = packages.view(server, uri)
	if view then
		server.cache.spans[uri] = server.cache:span(uri, view.text, not view.map:isEmpty())
	end
	timing.detail("change-span", started)

	-- The text has moved on, so what was worked out for the old text is not an answer about this
	-- one. It is dropped rather than analysed over: a burst of keystrokes arrives faster than a
	-- file can be analysed, and the ones in between are answers nobody reads. The parse stays.
	document.forget(server, uri)
	timing.detail("change-forget", started)

	if atOnce then
		local span = server.cache.spans[uri]
		---@type lye.Tree?
		local result = views.analyze(server, uri, span and span.prefix > 0 and span.from or nil,
			deferChecks)
		if result ~= nil then
			-- An open whose checks the layout already completed is this version's answer, and it
			-- goes out now: left to the idle pass, a change queued behind the open would replace it
			-- before it was ever published. Only a check set the cursor still owes is deferred.
			local analyzed = server.names and server.names[uri]
			local analyzedFile = analyzed and analyzed.file
			local owed = analyzedFile ~= nil and analyzedFile.checkPending == true
			if not owed then diagnostics.publishDiagnostics(server, uri, result) end
			if owed then
				-- The text is laid out; the bodies are the check cursor's, one at a time, so a
				-- request that arrives behind this open is not waiting for every body in it.
				server.dirty[uri] = true
				server.dirtyAt = server.dirtyAt or {}
				server.dirtyAt[uri] = started
				server.dirtyEpoch = server.dirtyEpoch or {}
				server.dirtyEpoch[uri] = server.epoch
			end
			-- The first keystroke should not also be the first run of the walk that colours it.
			-- The syntax answer is kept, so the first ask is a copy of what this pass built while
			-- the editor was still showing the file.
			pcall(tokens.warm, server, uri)
		end
		local stored = server.server.documents:get(uri)
		server.lastTexts[uri], server.lastIndexes[uri] = view and view.text or nil, stored and stored.lineIndex or nil
		timing.detail("open", started, "bytes=%d", stored and #stored.text or 0)
		if server.cache.analysis[uri] then server.cache.current = uri end
		views.evictCache(server)
		return
	end
	server.dirty[uri] = true
	-- When this change arrived. The newest dirty document is the one the writer is looking at, so
	-- it is analysed first and the others wait for the next tick.
	server.dirtyAt = server.dirtyAt or {}
	server.dirtyAt[uri] = started
	server.dirtyEpoch = server.dirtyEpoch or {}
	server.dirtyEpoch[uri] = server.epoch
	server.pendingChanges = server.pendingChanges or {}
	server.pendingChangeTexts = server.pendingChangeTexts or {}
	server.pendingChanges[uri] = params.contentChanges
	server.pendingChangeTexts[uri] = previousText
	local stored = server.server.documents:get(uri)
	server.lastTexts[uri], server.lastIndexes[uri] = view and view.text or nil, stored and stored.lineIndex or nil
	timing.detail("change", started, "bytes=%d", view and #view.text or 0)
end

--- Every document whose text has changed since it was last analysed, read once the editor has
--- stopped sending. This is what makes typing cost one analysis rather than one per keystroke. The
--- one most recently changed goes first — that is the document the writer is looking at — and the
--- rest follow in the same pass: nothing promises another idle tick if no further message arrives,
--- and an editor is owed diagnostics for every document it changed.
---
--- Without `force`, a change younger than the debounce deadline only reports how long is left; the
--- listener waits for that or for the next message, so a burst is coalesced instead of blocking
--- the editor behind an analysis nobody will read. A request that needs the answer passes `true`.
---@param server lye.Server
---@param force boolean? analyse now, whatever the clock says
---@param collect boolean? a checkpoint is wanted with the answer, for a session that is ending
---@param defer boolean? leave checks for the step cursor
---@param light boolean? a request that reads one body only
---@param only string? the one document a request needs laid out
---@return number? the milliseconds until this work is due, when it was not done now
function document.onIdle(server, force, collect, defer, light, only)
	local profileStart = os.clock()
	-- A document a request is about must be laid out from the text the request is about. The dirty
	-- flag is a scheduling hint, and a pass that ran before a change reached this worker, or for
	-- an earlier document, can leave it clear while the held parse reads other text.
	if only ~= nil and server.dirty[only] == nil then
		local view = packages.view(server, only)
		local held = server.cache.parsed[only]
		if view ~= nil and (held == nil or held.source ~= view.text) then
			server.dirty[only] = true
			server.dirtyAt = server.dirtyAt or {}
			server.dirtyAt[only] = timing.now()
			server.dirtyEpoch = server.dirtyEpoch or {}
			server.dirtyEpoch[only] = server.epoch
		end
	end
	local dirty = {}
	for uri in pairs(server.dirty) do
		if only == nil or uri == only then
		dirty[#dirty + 1] = {
			uri = uri,
			at = server.dirtyAt and server.dirtyAt[uri] or 0,
			seq = server.dirtyEpoch and server.dirtyEpoch[uri] or 0,
		}
		end
	end
	if #dirty == 0 then
		local emptyDirty = true
		-- A request may have analysed a document on demand since the last pass, and that analysis
		-- stored without a pass of its own. Trim here so a read-only session between changes is
		-- held to the same budget as a typing one.
		views.evictCache(server)
		-- A request is waiting for this pass's answer: the collection can happen after it, in a
		-- pass nothing is waiting on.
		if force and not collect then return nil end
		local remaining = CHECKPOINT_QUIET - (timing.now() - (server.lastMessageAt or 0))
		if remaining > 0 then return remaining end
		server:checkpoint()
		return nil
	end
	table.sort(dirty, function(a, b)
		if a.at ~= b.at then return a.at > b.at end
		if a.seq ~= b.seq then return a.seq > b.seq end
		return a.uri < b.uri
	end)
	if not force then
		-- The largest dirty document decides: one that costs a type pass is worth waiting for,
		-- even when the document the writer is looking at is small.
		local bytes = 0
		for _, entry in ipairs(dirty) do
			local document = server.server.documents:get(entry.uri)
			if document and #document.text > bytes then bytes = #document.text end
		end
		local delay = bytes <= 8192 and IDLE_DELAY_SMALL
		or (bytes <= 131072 and IDLE_DELAY_MEDIUM or IDLE_DELAY_LARGE)
		local newest = assert(dirty[1])
		local remaining = delay - (timing.now() - newest.at)
		if remaining > 0 then return remaining end
	end

	for _, entry in ipairs(dirty) do
		local uri = entry.uri
		server.dirty[uri] = nil
		if server.dirtyAt then server.dirtyAt[uri] = nil end
		if server.dirtyEpoch then server.dirtyEpoch[uri] = nil end
		local started = entry.at > 0 and entry.at or timing.now()
		local analyzeStarted = timing.now()
		local span = server.cache.spans[uri]
		---@type lye.Tree?
		-- The text the parse cache holds is this document's current text: another document's
		-- change bumps the session epoch, but does not make this layout stale.
		local parseHeld = server.cache.parsed[uri]
		local currentDocument = server.server.documents:get(uri)
		local laidOut = defer and server.deferredChecks ~= nil
			and server.deferredChecks[uri] == true and parseHeld ~= nil
			and currentDocument ~= nil and parseHeld.source == currentDocument.text
		local result
		if not laidOut then
			result = views.analyze(server, uri, span and span.prefix > 0 and span.from or nil,
				defer, light)
		end
		if laidOut and currentDocument ~= nil then
			-- The change pass laid the text out and the engine still owes body checks; a query
			-- reads the cached names and ensures the one body it needs. Nothing to re-analyse.
			server.dirty[uri] = true
			-- The order the changes arrived is the order they publish in, so a pass that only
			-- laid the text out keeps the change's own timestamp.
			server.dirtyAt[uri] = entry.at > 0 and entry.at or timing.now()
			server.dirtyEpoch[uri] = server.epoch
		elseif result then
			---@cast result lye.Tree
			local analyzed = server.names and server.names[uri]
			local analyzedFile = analyzed and analyzed.file
			if defer or (analyzedFile ~= nil and analyzedFile.checkPending == true) then
				-- A deferred pass only lays the new text out: the query that asked for it reads
				-- the one body it needs, and the idle tick that completes the checks publishes
				-- every dirty document in one pass, newest first. Publishing here would give a
				-- burst one pass per change and the older document's answer first.
				server.dirty[uri] = true
				server.dirtyAt[uri] = entry.at > 0 and entry.at or timing.now()
				server.dirtyEpoch[uri] = server.epoch
			else
				diagnostics.publishDiagnostics(server, uri, result)
			end
		end
		timing.detail("keystroke", started, "analyze=%.1fms", timing.now() - analyzeStarted)
	end
	-- The newest changed document is the one the writer is looking at, so it is the one the cache
	-- keeps whatever the older ones needed.
	local newestEntry = assert(dirty[1])
	if server.cache.analysis[newestEntry.uri] then server.cache.current = newestEntry.uri end
	views.evictCache(server)
	-- A forced pass is one a request is waiting on; the collection belongs after its answer,
	-- unless the caller asked for it now because the session is ending.
	if collect or not force then server:checkpoint() end
	return nil
end

--- Everything the old text meant, dropped: the analysis and its parsed annotations. The parse
--- tree stays, because the next text is read against it.
---@param server lye.Server
---@param uri string
---@return nil
function document.forget(server, uri)
	local started = timing.now()
	server.cache:forget(uri)
	timing.detail("forget-cache", started)
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return nil
function document.onDocumentClosed(server, params)
	local uri = params.textDocument?.uri
	if not uri then return end
	document.release(server, uri)
	server.server:notify(framework.METHOD.publishDiagnostics, { uri = uri, diagnostics = json.array() })
	-- The document's trees and facts are unreachable now, and the editor is not waiting for the
	-- close notification's answer. This is the one place a full collection is worth its pause.
	server:checkpoint(true)
end

--- Everything the session holds for a document, dropped: its analysis, its layers, its engine
--- file and its view. The document store's own entry is the caller's.
---@param server lye.Server
---@param uri string
---@return nil
function document.release(server, uri)
	server.workspaceIndex:invalidate(uri)

	server.epoch = server.epoch + 1
	-- The declarations and module answers it contributed, and then the parse, annotations and
	-- predecessor that only an open document is worth holding.
	document.forget(server, uri)
	server.cache:close(uri)
	engineSelect.close(uri)
	server.dirty[uri] = nil
	if server.dirtyAt then server.dirtyAt[uri] = nil end
	if server.dirtyEpoch then server.dirtyEpoch[uri] = nil end
	if server.views then
		local view = server.views[uri]
		if view then
			-- A view is found by the line index of the text it was read from, and by that of the
			-- lowered text it made, so both keys go with it.
			local byIndex = server.viewByIndex
			if byIndex then
				if byIndex[view.sourceIndex] == view then byIndex[view.sourceIndex] = nil end
				if byIndex[view.index] == view then byIndex[view.index] = nil end
			end
			server.views[uri] = nil
		end
	end
	if server.tokens_ then server.tokens_[uri] = nil end
	if server.fastTokens_ then server.fastTokens_[uri] = nil end
	if server.syntaxTokens_ then server.syntaxTokens_[uri] = nil end
	if server.tokensOwed_ then server.tokensOwed_[uri] = nil end
	server.lastTexts[uri], server.lastIndexes[uri] = nil, nil
	if server.pendingChanges then server.pendingChanges[uri] = nil end
	if server.pendingChangeTexts then server.pendingChangeTexts[uri] = nil end
end

--- The editor wrote the buffer to disk. The document is no longer dirty: what was analysed is the
--- text on disk, and the next change is the one that makes the analysis stale.
---@param server lye.Server
---@param params lye.lsp.Params
---@return nil
function document.onDocumentSaved(server, params)
	local uri = params.textDocument?.uri
	if not uri then return end
	server.epoch = server.epoch + 1
	server.workspaceIndex:invalidate(uri)
	server.dirty[uri] = nil
	if server.dirtyAt then server.dirtyAt[uri] = nil end
	if server.dirtyEpoch then server.dirtyEpoch[uri] = nil end
end

---@class lye.SymbolTarget
---@field uri string
---@field text string
---@field index lye.framework.LineIndex
---@field names lye.engine.Result
---@field offset integer
---@field name string
---@field start integer
---@field stop integer
---@field kind "local"|"global"|"field"|"type"
---@field localScope boolean
---@field owner string? the class a field belongs to, when the analysis can say
---@field variable lye.engine.Variable?
---@field declaration lye.Declaration|lye.doc.Annotation?

return document
