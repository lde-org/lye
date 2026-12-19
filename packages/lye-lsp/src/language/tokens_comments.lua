--[[
	Cutting a doc comment into the tokens an editor colours: its tags, parameter names and types,
	split at newlines because a token may not cross one.
]]

local tokensLegend = require("lye-lsp.language.tokens_legend")

local tokenComments = {}

---@param text string
---@param annotations lye.doc.Annotation[]
---@param emitSpan fun(from: integer, to: integer, target: string, modifiers: integer?)
---@return fun(token: lye.lexer.ffi.token, written: string)
function tokenComments.emitter(text, annotations, emitSpan)
	local documentationModifier = tokensLegend.TOKEN_MODIFIER.documentation --[[@as integer?]]
	local annotationAt = 1
	---@param token lye.lexer.ffi.token
	---@param written string
	local function emitComment(token, written)
		---@type { start: integer, stop: integer, target: string }[]
		local carved = {}
		local count_ = 0
		---@param from integer
		---@param to integer
		---@param target string
		local function carve(from, to, target)
			if to < from or from < token.start or to > token.stop then return end
			count_ += 1
			carved[count_] = { start = from, stop = to, target = target }
		end

		-- Only the tag the comment *starts* with is an annotation; one mid-sentence is prose about one.
		local at, stop = written:find(tokensLegend.DOC_TAG .. tokensLegend.DOC_TAG_NAME)
		-- Whether this comment is an annotation at all: one that begins with a tag.
		local isAnnotation = at and stop and written:sub(1, at - 1):match("^[ \t]*$") ~= nil
		while isAnnotation and at and stop do
			carve(token.start + at - 1, token.start + stop - 1, "keyword")
			at, stop = written:find(tokensLegend.DOC_TAG .. tokensLegend.DOC_TAG_NAME, stop + 1)
		end

		-- A member of a multi-line alias: `---@alias T` followed by `--- | "a"` lines. The body is
		-- joined by the reader, so the bar that joins it and the values it names are the pieces an
		-- editor colours separately.
		local member = written:match("^%-%-%-?%s*(|.*)$")
		local bar = member and written:find("|", 1, true)
		if member and bar then
			-- Offsets are inside the comment, so the member's own are found from where it starts.
			carve(token.start + bar - 1, token.start + bar - 1, "operator")
			local quote = member:find("[\"']")
			while quote do
				local opened = member:sub(quote, quote)
				local close = member:find(opened, quote + 1, true)
				if not close then break end
				local from = token.start + bar + quote - 2
				carve(from, from + close - quote, "string")
				quote = member:find("[\"']", close + 1)
			end
		end

		-- The name of a parameter reads as a parameter, and the identifiers in a type read as a
		-- type. A string literal inside a type stays a string; the punctuation around them is
		-- grammar and stays part of the comment.
		while annotations[annotationAt] and annotations[annotationAt].start < token.start do
			annotationAt += 1
		end
		for index = annotationAt, #annotations do
			local annotation = annotations[index]
			if annotation.start > token.stop then break end
			if annotation.stop <= token.stop then
				-- A bracketed annotation — `--[[@as T]]` — is one comment token whose tag is not
				-- at the start of a `---` line, so the keyword carve above never saw it. Find
				-- the `@` inside the annotation's own span.
				if not isAnnotation then
					local tagAt = text:find("@", annotation.start, true)
					local tagStop = tagAt and text:find("[^%w_]", tagAt + 1) or nil
					if tagAt and tagAt < (annotation.typeStart or annotation.stop) then
						carve(tagAt, (tagStop or annotation.stop) - 1, "keyword")
					end
				end
				-- `private`, `const` or `noescape` before the name is part of the annotation's
				-- grammar, coloured as the tag is.
				local modifierSpans = annotation.modifierSpans
				if modifierSpans then
					for _, span in ipairs(modifierSpans) do carve(span.start, span.stop, "keyword") end
				end
				---@type integer?
				local nameStart = annotation.nameStart
				---@type integer?
				local nameStop = annotation.nameStop
				if nameStart and nameStop then
					-- What the name in an annotation *is*: a parameter is a parameter, a class or
					-- an alias names a type, and the name of a field is a field.
					local target = "variable"
					if annotation.tag == "param" then
						target = "parameter"
					elseif annotation.tag == "class" or annotation.tag == "alias" or annotation.tag == "opaque"
						or annotation.tag == "generic" then
						target = "type"
					elseif annotation.tag == "field" and annotation.name then
						-- `---@field [integer] T` names a key type rather than a field, and a key
						-- type reads as a type.
						target = annotation.name:sub(1, 1) == "[" and "type" or "property"
					end
					carve(nameStart, nameStop, target)
				end
				local typeSpans = annotation.typeSpans
				if typeSpans and #typeSpans > 0 then
					for _, span in ipairs(typeSpans) do
						tokensLegend.typeWords(text, span.start, span.stop, carve)
					end
				else
					---@type integer?
					local typeStart = annotation.typeStart
					---@type integer?
					local typeStop = annotation.typeStop
					if typeStart and typeStop then
						tokensLegend.typeWords(text, typeStart, typeStop, carve)
					end
				end
			end
		end
		annotationAt = math.min(annotationAt, #annotations + 1)
		while annotations[annotationAt] and annotations[annotationAt].stop <= token.stop do
			annotationAt += 1
		end

		if count_ == 0 then
			emitSpan(token.start, token.stop, "comment")
			return
		end
		table.sort(carved, function(left, right) return left.start < right.start end)

		---@param from integer
		---@param to integer
		---@param target string
		---@param modifiers integer?
		local function emitLines(from, to, target, modifiers)
			-- Split at newlines: a span that crosses one cannot be encoded.
			local cursor = from
			while cursor <= to do
				local newline = text:find("\n", cursor, true)
				local lineStop = (newline and newline - 1 < to) and newline - 1 or to
				emitSpan(cursor, lineStop, target, modifiers)
				cursor = lineStop + 2
			end
		end

		local cursor, seen = token.start, token.start - 1
		for _, span in ipairs(carved) do
			if span.start > seen then
				if span.start > cursor then
					emitLines(cursor, span.start - 1, "comment", documentationModifier)
				end
				emitLines(span.start, span.stop, span.target)
				cursor = span.stop + 1
				seen = span.stop
			end
		end
		if cursor <= token.stop then
			emitLines(cursor, token.stop, "comment", documentationModifier)
		end
	end


	return emitComment
end

return tokenComments
