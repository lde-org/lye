--[[
	Semantic tokens: the lexical walk, the comments it carves, the plugin overlay, and the
	encoding. A document's colour is one byte string in the protocol's relative encoding — five
	uint32 per token — which is also the `tokens` record section an indexer writes and the engine
	answers a dirty document with. A cache holds that string and the spans it described, never a
	table per number.

	The walk is a pure function of an analysis and its view (`encode`).
]]

local timing = require("lye-lsp.trace")
local position = require("lye-framework.position")
local json = require("lye-json")
local framework = require("lye-framework")
local select = require("lye-engine")
local lexer = require("lye-lexer")
local plugin = require("lye-plugin")
local rapidhash = require("rapidhash")
local analyzerNames = require("lye-parser.names")
local KIND = lexer.KIND
local syntax = require("lye-lsp.language.semantic_map")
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
---
--- `typed` says whether the bodies behind the names are checked. The syntax pass answers the
--- colour that needs only the parse and the binder; the typed pass adds the references only the
--- types can name, and a plugin is not asked about a node's type before those bodies exist.
-- The plugin callbacks a token pass hands out read this state instead of closing over the
-- document. A closure made per request captures the tree/result, and a recorded trace keeps the
-- old tree alive for the process; these are module-level functions with a call-scoped table.
---@class lye.lsp.TokenTypeState
---@field server lye.Server
---@field uri string
---@field result lye.Tree
---@field typed boolean
---@type lye.lsp.TokenTypeState?
local tokenTypeState
---@param nodeIdx integer?
---@return integer?
local function typeOfNodeState(nodeIdx)
	local state = tokenTypeState
	if state == nil or not state.typed then return nil end
	local result = state.result
	if not nodeIdx or nodeIdx < 1 or nodeIdx > result:nodeCount() then return nil end
	local names = state.server.names[state.uri]
	if names == nil then return nil end
	return syntax.typeOfExpression(names, nodeIdx, result:start(nodeIdx))
end
---@param node lye.Node
---@return string?
local function callNameState(node)
	local state = tokenTypeState
	if state == nil then return nil end
	local name = analyzerNames.callName(state.result, node:index())
	if type(name) == "string" then return name end
	return nil
end

---@param server lye.Server
---@param uri string
---@param result lye.Tree
---@param view lye.View
---@param typed boolean
---@param preparedKinds table<integer, string>? kinds already known for a refined incremental answer
---@param preparedNames lye.engine.Result?
---@param preparedAnnotations lye.doc.Annotation[]?
---@param preparedAsked lye.plugin.Span[]?
---@return ffi.array<lye.lsp.ffi.span> spans
---@return integer spanCount
---@return integer spanCapacity
---@return string bytes
---@return table<integer, string> kinds
---@return lye.plugin.Span[] asked
local function encodeDocument(server, uri, result, view, typed, preparedKinds, preparedNames,
	preparedAnnotations, preparedAsked)
	local started = timing.now()
	-- What lye reads is the lowered text, and what the editor colours is its own: every span is
	-- carried back through the map before a token is written down.
	local text = view.text
	local encoding = server.server.encoding
	local stageStarted = timing.now()

	local kinds, names, annotations
	if preparedKinds ~= nil then
		kinds, names, annotations = preparedKinds, preparedNames, preparedAnnotations
	elseif typed then
		kinds, names, annotations = tokenKinds.collect(server, uri, result, text)
	else
		kinds, names, annotations = tokenKinds.syntax(server, uri, result, text)
	end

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
	if annotations == nil then annotations = {} end
	local emitComment = tokenComments.emitter(text, annotations, emitSpan)

	local stream = result.tokens
	for at = 1, stream.count do
		local token = stream.arena[at]
		local written = stream.texts[at] or ""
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
	---@type lye.engine.Result
	local analysis = names or {}
	local asked = preparedAsked
	if asked == nil then
		local savedTypeState = tokenTypeState
		tokenTypeState = { result = result, server = server, uri = uri, typed = typed }
		local ok, resultAsked = pcall(plugin.tokens, view.specs, {
			uri = uri, source = view.source, text = view.text, root = packages.packageRoot(server, uri),
			map = view.map, parsed = result, analysis = analysis,
			typeOf = typeOfNodeState,
			ownerOf = select.ownerOf,
			callName = callNameState,
		})
		tokenTypeState = savedTypeState
		if not ok then error(resultAsked, 0) end
		asked = resultAsked
	end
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
	return packed, packedCount, packedCapacity, tokensPacked.bytes(data, count), kinds, asked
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
	local _, _, _, bytes = encodeDocument(server, uri, result, view, true)
	return bytes
end

--- The colour that needs only the parse and the binder, as the record's bytes. It is what a
--- document answers while the engine still owes its bodies, so a keystroke never waits for them.
---@param server lye.Server
---@param uri string
---@param result lye.Tree
---@param view lye.View
---@return string bytes
function tokens.syntax(server, uri, result, view)
	local _, _, _, bytes = encodeDocument(server, uri, result, view, false)
	return bytes
end

--- Whether the engine still owes the bodies behind this document's names. The syntax answer is
--- the one that can be given without them; computing the full answer now would check a body per
--- queried name, which is the cost this split keeps off the request.
---@param server lye.Server
---@param uri string
---@return boolean
function tokens.isPending(server, uri)
	local names = server.names[uri]
	if names == nil then return false end
	-- New mode publishes the engine's file on the result, which the v2 result class does not name.
	local file = rawget(names, "file")
	return file ~= nil and file.checkPending == true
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
	local syntax = server.syntaxTokens_ and server.syntaxTokens_[uri]
	if syntax and syntax.resultId == resultId then return syntax end
	return nil
end

---@param server lye.Server
---@param uri string
---@param patchedOnly boolean? answer only when the text before the edit's answer can be shifted
---@return lye.lsp.TokenAnswer?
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
			local kindNumber = tokensLegend.TOKEN_TYPE[kind] --[[@as integer?]]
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

--- The syntax answer for this text, from the cache or built now. Both the request path and the
--- open-time warm go through here, so the answer they keep is the same one.
---@param server lye.Server
---@param uri string
---@param result lye.Tree
---@param view lye.View
---@return lye.lsp.TokenCache held
local function syntaxCache(server, uri, result, view)
	local document = server.server.documents:get(uri)
	local text = (document and document.text) or ""
	server.syntaxTokens_ = server.syntaxTokens_ or {}
	local held = server.syntaxTokens_[uri]
	if held and held.text == text then return held end
	local bytes = tokens.syntax(server, uri, result, view)
	held = { text = text, resultId = tokens.resultId(bytes), data = bytes, count = #bytes / 4 }
	server.syntaxTokens_[uri] = held
	return held
end

--- Shift a byte-keyed kind map across one edit. Bytes inside the replaced range are dropped; the
--- dirty function body is re-walked and its fresh kinds overwrite the shifted ones.
---@param kinds table<integer, string>
---@param from integer
---@param stop integer
---@param delta integer
---@return table<integer, string>
local function shiftKinds(kinds, from, stop, delta)
	local out = {}
	for at, kind in pairs(kinds) do
		if at < from then
			out[at] = kind
		elseif at > stop then
			out[at + delta] = kind
		end
	end
	return out
end

--- The innermost function whose body holds the edit, or nil when the edit is outside every body.
---@param skeleton lye.skeleton.Skeleton
---@param at integer
---@return lye.skeleton.Function?
local function dirtyFunction(skeleton, at)
	local found
	for index = 1, #(skeleton.functions or {}) do
		local record = skeleton.functions[index]
		if record.bodyStart ~= nil and record.bodyStop ~= nil
			and record.bodyStart <= at and at <= record.bodyStop then
			if found == nil or record.bodyStart >= found.bodyStart then found = record end
		end
	end
	return found
end

--- The signature state a shifted kind map depends on. A token kind outside the dirty body can
--- change when the edit changes a class's learned fields, a declaration, or the edited function's
--- signature/returns, even though the text outside the body is unchanged. Record the state the
--- cached answer was built from so the next reuse can reject a move in any of them.
---@param file lye.engine.File?
---@return lye.lsp.TokenSignature?
local function signatureState(file)
	local skeleton = file and file.skeleton
	if skeleton == nil then return nil end
	local functions = {}
	for index = 1, #(skeleton.functions or {}) do
		local record = skeleton.functions[index]
		functions[record.id] = {
			sigHash = record.sigHash or 0, returnsHash = record.returnsHash or 0,
		}
	end
	return {
		declHash = skeleton.declHash or 0, learnedHash = skeleton.learnedHash or 0,
		functions = functions,
	}
end

--- The kinds for a refined answer after one body edit: reuse the previous map, shift it across the
--- edit, and re-walk only the dirty body. The full walk costs 500–900 ms on a large test file;
--- the shifted map plus one body is what keeps a refined request cheap.
---@param server lye.Server
---@param uri string
---@param result lye.Tree
---@param text string
---@param cached lye.lsp.TokenCache?
---@return table<integer, string>? kinds
---@return lye.engine.Result? names
---@return lye.doc.Annotation[]? annotations
---@return lye.plugin.Span[]? asked
local function incrementalKinds(server, uri, result, text, cached)
	if cached == nil or cached.kinds == nil or cached.text == nil or cached.text == text then
		return nil
	end
	local names = server.names[uri]
	if names == nil then return nil end
	---@type lye.engine.File?
	local file = rawget(names, "file")
	local edit = file and file.lastEdit
	local skeleton = file and file.skeleton
	if edit == nil or skeleton == nil or #cached.text + edit.delta ~= #text then return nil end
	-- The cache must be the text *before* this edit. A token answer taken in the edit state has
	-- the same length as a pre-undo cache and would otherwise be shifted as if it were the
	-- baseline, keeping the edit-state kind at an unchanged byte.
	local suffix = #cached.text - edit.stop
	if edit.start < 1 or edit.stop < edit.start - 1 or suffix < 0
		or #text - (edit.stop + edit.delta) ~= suffix then return nil end
	if cached.text:sub(1, edit.start - 1) ~= text:sub(1, edit.start - 1) then return nil end
	if suffix > 0 and cached.text:sub(edit.stop + 1) ~= text:sub(edit.stop + 1 + edit.delta) then
		return nil
	end
	-- A recovered tree has a different shape: a function's extent can move or split even when the
	-- text edit is small, so a kind map built on it is not a baseline for the next tree.
	if cached.recovered or result.syntaxRecovered == true then return nil end
	local dirty = dirtyFunction(skeleton, edit.start)
	if dirty == nil then return nil end
	-- A kind map is only a baseline when every function it recorded still has the same extent,
	-- shifted by this edit. Checking only the body being rewalked missed a deleted line that
	-- removed or moved a nested function: a name after it kept the edit state's kind through the
	-- undo even though the undo restored a class.
	---@type table<string, lye.skeleton.Function>
	local current = {}
	local currentCount = 0
	for index = 1, #(skeleton.functions or {}) do
		local record = skeleton.functions[index]
		if record.bodyStart ~= nil then
			current[record.id] = record
			currentCount += 1
		end
	end
	local cachedCount = 0
	for id, previous in pairs(cached.functions or {}) do
		local now = current[id]
		if now == nil then return nil end
		if previous.bodyStart == nil or previous.bodyStop == nil then return nil end
		local expectedStart = previous.bodyStart > edit.stop
			and previous.bodyStart + edit.delta or previous.bodyStart
		local expectedStop = previous.bodyStop > edit.stop
			and previous.bodyStop + edit.delta or previous.bodyStop
		if now.bodyStart ~= expectedStart or now.bodyStop ~= expectedStop then return nil end
		cachedCount += 1
	end
	if cachedCount ~= currentCount then return nil end
	-- A moved kind outside the dirty body is not a text-local answer. Learned self-fields,
	-- declarations, and the edited function's signature/returns are the signature inputs an edit
	-- can move while the bytes outside its body stay put; any move takes the full walk.
	local previous = cached.signature
	if previous == nil then return nil end
	if previous.declHash ~= (skeleton.declHash or 0)
		or previous.learnedHash ~= (skeleton.learnedHash or 0) then
		return nil
	end
	local previousDirty = previous.functions[dirty.id]
	if previousDirty == nil or previousDirty.sigHash ~= (dirty.sigHash or 0)
		or previousDirty.returnsHash ~= (dirty.returnsHash or 0) then
		return nil
	end
	local kinds = shiftKinds(cached.kinds, edit.start, edit.stop, edit.delta)
	local freshKinds, freshNames, freshAnnotations = tokenKinds.collect(server, uri, result, text,
		dirty.bodyStart, dirty.bodyStop)
	for at, kind in pairs(freshKinds) do kinds[at] = kind end
	return kinds, freshNames, freshAnnotations, nil
end

--- The answer the checked state allows. Once the bodies are checked it is the full walk, cached by
--- text like any other answer. While they are owed, and the client is one that can be asked to
--- request the refinement, it is the syntax pass: cheap, and recorded so the pass that completes
--- the bodies asks for the refined answer. A client without that capability is answered the full
--- walk, because nothing would tell it to ask again.
---@param server lye.Server
---@param uri string
---@param result lye.Tree
---@param view lye.View
---@return lye.lsp.TokenAnswer
local function answerFor(server, uri, result, view)
	local started = timing.now()
	local document = server.server.documents:get(uri)
	local text = (document and document.text) or ""
	if server.tokenRefresh == true and tokens.isPending(server, uri) then
		local wasHeld = server.syntaxTokens_ ~= nil and server.syntaxTokens_[uri] ~= nil
			and server.syntaxTokens_[uri].text == text
		local held = syntaxCache(server, uri, result, view)
		timing.detail("tokens", started, wasHeld and "cached=syntax"
			or string.format("cached=syntax tokens=%d", #held.data / 20))
		server.tokensOwed_ = server.tokensOwed_ or {}
		server.tokensOwed_[uri] = true
		return answerOf(held.data, held.resultId)
	end

	server.tokens_ = server.tokens_ or {}
	local held = server.tokens_[uri]
	if held and held.text == text then
		timing.detail("tokens", started, "cached=1")
		return answerOf(held.data, held.resultId)
	end
	local incremental, freshNames, freshAnnotations, asked = incrementalKinds(server, uri, result, text, held)
	server.tokenIncremental_ = incremental ~= nil
	local packed, packedCount, packedCapacity, bytes, kinds, usedAsked = encodeDocument(server, uri, result, view,
		true, incremental, freshNames, freshAnnotations, asked)
	local resultId = tokens.resultId(bytes)
	---@type table<string, { bodyStart: integer?, bodyStop: integer? }>
	local extents = {}
	local names = server.names[uri]
	local file = names and rawget(names, "file")
	if file ~= nil and file.skeleton ~= nil then
		for index = 1, #file.skeleton.functions do
			local record = file.skeleton.functions[index]
			extents[record.id] = { bodyStart = record.bodyStart, bodyStop = record.bodyStop }
		end
	end
	server.tokens_[uri] = {
		text = text, resultId = resultId, data = bytes, count = #bytes / 4,
		spans = packed, spanCount = packedCount, spanCapacity = packedCapacity, kinds = kinds,
		plugins = usedAsked, functions = extents, signature = signatureState(file),
		recovered = result.syntaxRecovered == true,
	}
	if server.tokensOwed_ then server.tokensOwed_[uri] = nil end
	timing.detail("tokens", started, "cached=0 tokens=%d spans=%d", #bytes / 20, packedCount)
	return answerOf(bytes, resultId)
end

--- Ask the client to request the colour again for every document whose syntax answer was served
--- and whose bodies are now checked. The main thread delivers this only to a client that declared
--- refresh support; one that did not asks on its own schedule, and its next request answers the
--- full set because the bodies are checked by then.
---@param server lye.Server
---@return nil
function tokens.refresh(server)
	local owed = server.tokensOwed_
	if owed == nil then return end
	local isReady = false
	for uri in pairs(owed) do
		if server.analysis[uri] == nil then
			owed[uri] = nil
		elseif not tokens.isPending(server, uri) then
			owed[uri] = nil
			isReady = true
		end
	end
	-- One refresh covers every open document, so one is enough however many were owed.
	if isReady and server.server ~= nil and server.server.connection ~= nil then
		server.server.connection:request(framework.METHOD.semanticTokensRefresh, nil)
	end
end

--- Build the syntax answer a pending document's first request will ask for, while the editor is
--- still showing the file, so that request is a copy. Nothing is owed by this pass: no client has
--- received the answer yet. A client without the refresh capability, and a document whose bodies
--- are checked, builds its full answer on the request instead.
---@param server lye.Server
---@param uri string
---@return nil
function tokens.warm(server, uri)
	if server.tokenRefresh ~= true or not tokens.isPending(server, uri) then return end
	local result = server.analysis[uri]
	local view = result and packages.view(server, uri)
	if result == nil or view == nil then return end
	-- Filling the cache is the whole point; no client has received this answer, so nothing is owed.
	syntaxCache(server, uri, result, view)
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
		-- Lay the text out, not check it: the syntax pass needs the parse and the binder, and the
		-- bodies are the idle pass's work. The request is the first look since the change, so the
		-- diagnostics the edit produced are due now, not only after the next quiet moment.
		result = views.ensureForFeature(server, uri)
		if result ~= nil then
			diagnostics.publishDiagnostics(server, uri, result)
		end
	end
	---@type lye.View?
	local view = uri and packages.view(server, uri)
	if not uri or not document or not result or not view then return { data = json.array() } end
	---@cast result lye.Tree
	local answer = answerFor(server, uri, result, view)
	timing.detail("tokens-request", started, "pending=%s", tostring(tokens.isPending(server, uri)))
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
