--[[
	Semantic tokens: the lexical walk, the comments it carves, the plugin overlay, and the
	encoding. A document's colour is one byte string in the protocol's relative encoding — five
	uint32 per token — which is also the `tokens` record section an indexer writes and the engine
	answers a dirty document with. A cache holds that string and the spans it described, never a
	table per number.

	The walk is a pure function of an analysis and its view (`encode`); the requests below are the
	in-process path that answers them until the store and the engine own the routing.
]]

local timing = require("lye-lsp.timing")
local position = require("lye-framework.position")
local json = require("lye-json")
local types = require("lye-doc.type")
local lexer = require("lye-lexer")
local plugin = require("lye-plugin")
local rapidhash = require("rapidhash")
local analyzerNames = require("lye-analyzer.names")
local KIND = lexer.KIND
local expressions = require("lye-lsp.language.expressions")
local tokensSpans = require("lye-lsp.language.tokens_spans")
local tokensPacked = require("lye-lsp.language.tokens_packed")
local tokensLegend = require("lye-lsp.language.tokens_legend")
local tokenKinds = require("lye-lsp.language.tokens_kinds")
local tokenComments = require("lye-lsp.language.tokens_comments")
local tokenMerge = require("lye-lsp.language.tokens_merge")
local views = require("lye-lsp.language.views")
local packages = require("lye-lsp.language.packages")
local diagnostics = require("lye-lsp.language.diagnostics")

local tokens = {}

--- The protocol's copy of a packed answer. The values are a table for the length of the response
--- and no longer; the cache and the record keep the words as bytes.
---@param bytes string
---@param resultId string
---@return lye.lsp.TokenAnswer
local function answerOf(bytes, resultId)
	return { data = tokensPacked.values(bytes), resultId = resultId }
end

--- The identity of a packed answer: the digest of the words it carries, so an answer a client
--- holds is named by its content. The store, the engine and the in-process cache all name the
--- same bytes the same way.
---@param bytes string
---@return string
function tokens.resultId(bytes)
	return rapidhash.hex(bytes)
end

--- The protocol's answer for packed words, with the identity a delta request names.
---@param bytes string
---@param resultId string
---@return lye.lsp.TokenAnswer
function tokens.answer(bytes, resultId)
	return answerOf(bytes, resultId)
end

--- Walk a document's analysis and encode its colour. Every span the types, the comments and the
--- plugins name is collected in the editor's offsets, merged into one list, and written in the
--- protocol's relative encoding. The span array is returned because a keystroke asks for a patch
--- of it before the next type pass runs.
---@param server lye.Server
---@param uri string
---@param result lye.Tree
---@param view lye.View
---@return ffi.array<lye.lsp.ffi.span> spans
---@return integer spanCount
---@return integer spanCapacity
---@return string bytes
local function encodeDocument(server, uri, result, view)
	local started = timing.now()
	-- What lye reads is the lowered text, and what the editor colours is its own: every span is
	-- carried back through the map before a token is written down.
	local text = view.text
	local encoding = server.server.encoding
	local stageStarted = timing.now()

	local kinds, names, annotations = tokenKinds.collect(server, uri, result, text)

	-- Every span the walk below decides is collected rather than written out: a plugin answers with
	-- spans of its own over the same text, and the two sets have to become one before any of it is
	-- carried back through the map and written down.
	timing.detail("token-kinds", stageStarted)
	stageStarted = timing.now()
	-- Four numbers per span, from the first one written: this list is walked once and merged, so
	-- a table per token would only be garbage the collector has to find and the traces keep.
	---@type (integer|string)[]
	local spans = {}
	local spanCount = 0

	---@param spanStart integer
	---@param spanStop integer
	---@param target string
	---@param modifiers integer?
	local function emitSpan(spanStart, spanStop, target, modifiers)
		if spanStop < spanStart then return end
		spanCount += 4
		spans[spanCount - 3], spans[spanCount - 2] = spanStart, spanStop
		spans[spanCount - 1], spans[spanCount] = target, modifiers or 0
	end

	-- What the parser calls a token, in the vocabulary this server advertises.

	--- A doc comment is emitted as the comment it is, with the tags, parameter names and types
	--- inside it marked out. The spans are cut at newlines because a token may not cross one.
	--- Tokens and annotations are both in source order, so the annotations a comment can hold
	--- start at or after the last cursor: a comment walks only its own annotations, not the file's.
	local emitComment = tokenComments.emitter(text, annotations, emitSpan)

	local stream = result.tokens
	for at = 1, stream.count do
		local token = stream.arena[at]
		local written = stream.texts[at]
		if token.kind == KIND.comment then
			emitComment(token, written)
		else
			---@type string?
			local target
			if token.kind == KIND.keyword then
				target = "keyword"
			elseif token.kind == KIND.string then
				-- The literal is a string. What is read rather than spelled — a pattern's escapes,
				-- a format's conversions — is a plugin's to colour, and it answers over this text.
				target = "string"
			elseif token.kind == KIND.number then
				target = "number"
			elseif token.kind == KIND.symbol and written ~= "::" and written ~= "label" then
				target = "operator"
			elseif token.kind == KIND.name then
				target = kinds[token.start] or "variable"
			end
			if target then
				emitSpan(token.start, token.stop, target)
			end
		end
	end

	timing.detail("token-walk", stageStarted)
	stageStarted = timing.now()

	-- What the plugins asked to colour, by the byte of *the reader's* text: a plugin colours the
	-- language it reads, so its spans are already in the offsets the editor holds and need no map.
	-- A kind the legend does not have is left out rather than advertised to an editor that cannot
	-- know it.
	local pluginStarted = timing.now()
	---@param nodeIdx integer?
	local function typeOfNode(nodeIdx)
		if not nodeIdx or nodeIdx < 1 or nodeIdx > result:nodeCount() then return nil end
		return expressions.typeOfExpression(server.names[uri], nodeIdx, result:start(nodeIdx))
	end
	---@param node lye.Node
	local function callNameOf(node)
		local name = analyzerNames.callName(result, node:index())
		if type(name) == "string" then return name end
		return nil
	end
	---@type lye.analyzer.Result
	local analysis = names or {}
	local asked = plugin.tokens(view.specs, {
		uri = uri, source = view.source, text = view.text, root = packages.packageRoot(server, uri),
		map = view.map, parsed = result, analysis = analysis,
		typeOf = typeOfNode,
		ownerOf = types.ownerOf,
		callName = callNameOf,
	})
	timing.detail("plugin-tokens", pluginStarted, "plugins=%d spans=%d", #view.specs, #asked)
	timing.detail("token-plugin", stageStarted)
	stageStarted = timing.now()

	local flat, total = tokenMerge.merge(spans, asked, view)

	timing.detail("token-merge", stageStarted)
	stageStarted = timing.now()

	-- The merged list becomes the struct array a keystroke can shift; only its five-word encoding
	-- is what the editor is sent, and that is packed as it is written.
	local packed, packedCount, packedCapacity = tokensPacked.packSpans(flat, total)
	local write, finish = tokensSpans.tokenEncoder(view.source, view.sourceIndex, encoding)
	local words = tokensPacked.words(packed)
	for index = 0, packedCount - 1 do
		local base = index * 4
		write(words[base], words[base + 1], words[base + 2], words[base + 3])
	end
	local data, count = finish()
	timing.detail("token-encode", stageStarted, "tokens=%d spans=%d", count / 5, total)
	timing.detail("tokens-encode", started)
	return packed, packedCount, packedCapacity, tokensPacked.bytes(data, count)
end

--- The `tokens` record section of an analysis: the document's colour in the protocol's relative
--- encoding, five uint32 per token, as raw bytes. The indexer writes it for a saved file and the
--- engine produces it for a dirty one; a query never needs anything else to answer tokens.
---@param server lye.Server
---@param uri string
---@param result lye.Tree
---@param view lye.View
---@return string bytes
function tokens.encode(server, uri, result, view)
	local _, _, _, bytes = encodeDocument(server, uri, result, view)
	return bytes
end

--- The `tokens` record section for a protocol answer: the handler's numbers, packed as the bytes
--- a record keeps. A worker that extracted facts by calling the handler converts its answer here.
---@param values integer[]
---@return string bytes
function tokens.section(values)
	return tokensPacked.section(values)
end

--- The edit that turns the answer a client holds into `current`. The held answer is replaced from
--- its first word, which is the whole answer when nothing survived the edit. `previous` is the
--- held answer as a record keeps it — raw words — or a `uint32_t` array whose `previousWords` the
--- caller passes; `current` is the answer now, in either form.
---@param previous string|ffi.array<ffi.uint32_t>
---@param current string|ffi.array<ffi.uint32_t>
---@param previousWords integer? words of a cdata `previous`
---@param currentWords integer? words of a cdata `current`
---@return integer deleteCount words the client drops, five per token
---@return integer[] data the replacement words
function tokens.delta(previous, current, previousWords, currentWords)
	local oldWords = type(previous) == "string" and #previous / 4 or assert(previousWords)
	return oldWords, tokensPacked.values(current, currentWords)
end

--- The cache entry for an answer, by its identity, among the open documents' caches.
---@param server lye.Server
---@param uri string
---@param resultId string?
---@return lye.lsp.TokenCache?
local function entryOf(server, uri, resultId)
	if not resultId then return nil end
	local accurate = server.tokens_ and server.tokens_[uri]
	if accurate and accurate.resultId == resultId then return accurate end
	local fast = server.fastTokens_ and server.fastTokens_[uri]
	if fast and fast.resultId == resultId then return fast end
	return nil
end

---@param server lye.Server
---@param uri string
---@param patchedOnly boolean? answer only when the text before the edit's answer can be shifted
function tokens.fastSemanticTokens(server, uri, patchedOnly)
	---@type lye.framework.Document?
	local document = server.server.documents:get(uri)
	local view = uri and packages.view(server, uri)
	if not document or not view or not view.map:isEmpty() then return nil end
	server.fastTokens_ = server.fastTokens_ or {}
	server.tokens_ = server.tokens_ or {}
	local held = server.fastTokens_[uri]
	if held and held.text == document.text then return answerOf(held.data, held.resultId) end

	local started = timing.now()

	-- A changed document usually asks for colour before the type pass has run. The spans of the
	-- answer for the text before the edit still describe every byte the edit did not touch, so the
	-- edit is applied to them and only the changed region loses its colour until the next answer.
	-- This is the difference between re-scanning a document per keystroke and shifting the
	-- list a keystroke moved.
	local cached = server.fastTokens_[uri]
	if not (cached and cached.spans) then
		local accurate = server.tokens_[uri]
		if accurate and accurate.spans then
			cached = accurate
			-- The shift below compacts the list in place; the answer it described is the one this
			-- request replaces.
			server.tokens_[uri] = nil
		end
	end
	local changes = server.pendingChanges and server.pendingChanges[uri]
	local before = server.pendingChangeTexts and server.pendingChangeTexts[uri]
	local beforeIndex = server.lastIndexes[uri]
	if cached and cached.spans and before and beforeIndex and cached.text == before
	and changes and #changes == 1 and changes[1].range then
		local change = changes[1]
		local beforeText, beforeLine = assert(before), assert(beforeIndex)
		local range = assert(change.range)
		local start, stop = assert(range.start), assert(range["end"])
		local from = position.toOffset(beforeText, beforeLine,
		start.line, start.character, server.server.encoding)
		local to = position.toOffset(beforeText, beforeLine,
		stop.line, stop.character, server.server.encoding)
		if to < from then from, to = to, from end
		local inserted = change.text or ""
		local delta = #inserted - (to - from)
		local spans, spanCount, spanCapacity = tokensSpans.shiftTokenSpans(
			cached.spans, assert(cached.spanCount), assert(cached.spanCapacity), from, to, delta, inserted)
		timing.detail("tokens-fast-shift", started, "spans=%d", spanCount)
		local write, finish = tokensSpans.tokenEncoder(view.source, view.sourceIndex, server.server.encoding)
		local words = tokensPacked.words(spans)
		for index = 0, spanCount - 1 do
			local base = index * 4
			write(words[base], words[base + 1], words[base + 2], words[base + 3])
		end
		local data, count = finish()
		local bytes = tokensPacked.bytes(data, count)
		local resultId = tokens.resultId(bytes)
		server.fastTokens_[uri] = {
			text = document.text, resultId = resultId, data = bytes, count = count,
			spans = spans, spanCount = spanCount, spanCapacity = spanCapacity,
		}
		timing.detail("tokens-fast-patch", started, "tokens=%d spans=%d", count / 5, spanCount)
		return answerOf(bytes, resultId)
	end

	if patchedOnly then return nil end
	local stream = lexer.tokenize(view.text)
	timing.detail("tokens-fast-lex", started, "tokens=%d", stream.count)
	local write, finish = tokensSpans.tokenEncoder(view.source, view.sourceIndex, server.server.encoding)
	for at = 1, stream.count do
		local token = stream.arena[at]
		local written = stream.texts[at] or ""
		---@type string?
		local kind
		if token.kind == KIND.comment then
			kind = "comment"
		elseif token.kind == KIND.keyword then
			kind = "keyword"
		elseif token.kind == KIND.string then
			kind = "string"
		elseif token.kind == KIND.number then
			kind = "number"
		elseif token.kind == KIND.symbol and written ~= "::" and written ~= "label" then
			kind = "operator"
		elseif token.kind == KIND.name then
			kind = "variable"
		end
		if kind then
			local kindNumber = tokensLegend.TOKEN_TYPE[kind]
			if kindNumber then write(token.start, token.stop, kindNumber) end
		end
	end
	local data, count = finish()
	local bytes = tokensPacked.bytes(data, count)
	local resultId = tokens.resultId(bytes)
	server.fastTokens_[uri] = {
		text = document.text, resultId = resultId, data = bytes, count = count,
	}
	timing.detail("tokens-fast", started, "tokens=%d", count / 5)
	return answerOf(bytes, resultId)
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return lye.lsp.TokenAnswer
function tokens.onSemanticTokens(server, params)
	local started = timing.now()
	local uri = params.textDocument?.uri
	---@type lye.framework.Document?
	local document = uri and server.server.documents:get(uri)
	---@type lye.Tree?
	local result = uri and server.analysis[uri]
	if uri and not result and server.dirty[uri] then
		-- The text changed and the type pass that describes it is waiting for the burst to end.
		-- Colour is not a question about types: the scanner answers every token the editor holds
		-- now, which is what makes a keystroke cost a lex rather than an analysis. The next ask,
		-- after the pass, answers with what the types say.
		local fast = tokens.fastSemanticTokens(server, uri, true)
		if fast then
			timing.detail("tokens-request", started, "fast=1")
			return fast
		end
	end
	if uri and not result then
		result = views.analyze(server, uri)
		-- The request is the first look since the change: the diagnostics the edit produced are
		-- due now, not only after the next quiet moment.
		if result then
			---@cast result lye.Tree
			diagnostics.publishDiagnostics(server, uri, result)
		end
	end
	---@type lye.View?
	local view = uri and packages.view(server, uri)
	if not uri or not document or not result or not view then return { data = json.array() } end

	-- Colouring a document is a walk of all of it, and an editor asks for it again as the cursor
	-- moves and the view scrolls: the answer for a document that has not changed is the answer.
	server.tokens_ = server.tokens_ or {}
	local held = server.tokens_[uri]
	if held and held.text == document.text then
		timing.detail("tokens", started, "cached=1")
		return answerOf(held.data, held.resultId)
	end

	local packed, packedCount, packedCapacity, bytes = encodeDocument(server, uri, result, view)
	local resultId = tokens.resultId(bytes)
	local answer = answerOf(bytes, resultId)
	server.tokens_[uri] = {
		text = document.text, resultId = resultId, data = bytes, count = #bytes / 4,
		spans = packed, spanCount = packedCount, spanCapacity = packedCapacity,
	}
	timing.detail("tokens", started, "cached=0 tokens=%d spans=%d", #bytes / 20, packedCount)
	timing.detail("tokens-request", started, "fast=0")
	return answer
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return unknown
function tokens.onSemanticTokensDelta(server, params)
	local uri = params.textDocument?.uri
	local previous = params.previousResultId
	-- The only answer a delta can be made against is one the document still holds: the identity a
	-- client names must be its result, or the answer is sent whole.
	local held = uri and entryOf(server, uri, previous)
	local answer = tokens.onSemanticTokens(server, params)
	local current = uri and entryOf(server, uri, answer.resultId)
	if held and current and answer.data then
		local deleteCount, data = tokens.delta(held.data, current.data)
		return {
			resultId = answer.resultId,
			edits = { { start = 0, deleteCount = deleteCount, data = data } },
		}
	end
	return answer
end

return tokens
