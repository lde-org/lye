--[[
LuaLS annotation parsing.

Annotations are comments, so they are read from the token stream rather than the parser, which
discards them. Types are kept as written and interpreted only where a check is made.
]]

local lexer = require("lye-lexer")
local docText = require("lye-doc.text")

local doc = {}

---@alias lye.doc.Tag
---| "type"|"param"|"return"|"class"|"interface"|"field"|"alias"|"opaque"|"cast"|"as"|"generic"
---| "overload"|"deprecated"|"meta"|"diagnostic"|"async"|"nodiscard"|"operator"|"guard"|"unknown"
---| "enum"|"package"|"private"|"protected"|"public"|"version"|"see"
---| "forward"|"module-load"|"nonnil"

---@class lye.doc.Span
---@field start integer
---@field stop integer

---@class lye.doc.Annotation
---@field tag lye.doc.Tag
---@field text string the annotation body, after the tag
---@field name string? the identifier it names, for tags that take one
---@field type string? the declared type, where the tag takes one
---@field typeText string? the type text before it is parsed
---@field values string[]? every value a `@return` names
---@field extras table<string, string>? trailing `key value` pairs, as in `---@param x string # note`
---@field comment string?
---@field visibility lye.doc.Visibility? what a member annotation says about who may read it
---@field ["const"] boolean? a field that cannot be assigned after construction
---@field noescape boolean? the parameter's callee invokes it before returning
---@field guard boolean? whether a `---@guard` parameter must be truthy for its registrar callback
---@field interface boolean? `---@interface`: a class-shaped declaration fitted structurally
---@field total boolean? an index signature whose every key is present
---@field classModifier string? the parenthesized word before a class name, as `(exact)`
---@field start integer byte offset of the comment
---@field stop integer
---@field nameStart integer? byte offset of the name, so an editor can mark it as one
---@field nameStop integer?
---@field typeStart integer? byte offset of the type, for the same reason
---@field typeStop integer?
---@field typeSpans lye.doc.Span[]? every written type, when a comma list or generic list names more than one
---@field modifierSpans lye.doc.Span[]? the modifier words before the name (`private`, `const`, `noescape`)

---@class lye.doc.File
---@field annotations lye.doc.Annotation[]
---@field isDefinition boolean? the file declares a library rather than an implementation

-- Tags this reader understands, and whether they name an identifier.
local TAGS = {
	["type"] = true, ["param"] = true, ["return"] = true, ["class"] = true,
	["interface"] = true, ["field"] = true, ["alias"] = true, ["opaque"] = true, ["cast"] = true, ["as"] = true, ["generic"] = true,
	["overload"] = true, ["deprecated"] = true, ["meta"] = true, ["diagnostic"] = true,
	["async"] = true, ["nodiscard"] = true, ["operator"] = true, ["guard"] = true,
	["enum"] = false, ["package"] = false, ["private"] = false, ["protected"] = false,
	["public"] = false, ["nodiscard"] = true, ["version"] = false, ["see"] = false,
	["forward"] = false, ["module-load"] = true, ["nonnil"] = true,
}

local byte = string.byte

--- A byte that `%s` covers, which is all a line of source can hold around a tag's text.
---@param code integer
local function isSpace(code)
	return code == 32 or code == 9 or code == 10 or code == 13 or code == 11 or code == 12
end

--- Trim leading and trailing whitespace. The loop returns the text itself when there is none to
--- cut, which is most calls: two `gsub` passes were most of this function's cost in a pre-pass.
---@param text string
local function trim(text)
	local first, last = 1, #text
	while first <= last and isSpace(byte(text, first)) do first += 1 end
	while last >= first and isSpace(byte(text, last)) do last -= 1 end
	if first == 1 and last == #text then return text end
	if first > last then return "" end
	return text:sub(first, last)
end

--- Split `name type # comment`, where the comment is optional and introduced by `#`.
--- The separator needs whitespace before it because a type can contain `#` in a table
--- shape, as in `{ # number }`.
---@param body string
---@return string
---@return string?
local function splitBody(body)
	-- A plain search for `#` runs far ahead of the pattern engine, and most bodies carry none.
	local hash = body:find("#", 1, true)
	while hash do
		if hash > 1 and hash < #body and isSpace(byte(body, hash - 1)) and isSpace(byte(body, hash + 1)) then
			return body:sub(1, hash - 2), trim(body:sub(hash + 1))
		end
		hash = body:find("#", hash + 1, true)
	end
	return body, nil
end

--- The characters a word written after a space must open with for the space to bind the two words
--- into one type: `string | nil` is one type, and the space inside it is not prose. Brackets count
--- for depth, so `table<string, number>` needs none of this.
local CONTINUES = {
	["|"] = true, [","] = true, ["."] = true, ["["] = true, ["]"] = true, ["?"] = true,
	["*"] = true, ["("] = true, [")"] = true, ["<"] = true, [">"] = true, ["{"] = true,
	["}"] = true, [":"] = true, ["&"] = true, ["+"] = true, ["-"] = true,
}

--- The same, for the word *before* the space. Only a character that still wants the word after it —
--- an operator or an opener — keeps the type going; a closing bracket ends an expression, so a
--- space after `)` or `]` begins prose.
local BINDS = {
	["|"] = true, [","] = true, ["."] = true, ["*"] = true, [":"] = true,
	["("] = true, ["["] = true, ["{"] = true, ["<"] = true, ["&"] = true,
}

--- Split a leading `<...>` parameter list from what follows it. A class or an alias writes its
--- parameters first, and the body after them is read on its own. The two halves are the source's
--- own slices, so the offsets a reader finds in them still point at the text.
---@param text string
---@return string params
---@return string body
local function splitParams(text)
	if text:sub(1, 1) ~= "<" then return "", text end
	local depth = 0
	for at = 1, #text do
		local char = byte(text, at)
		if char == 60 then
			depth = depth + 1
		elseif char == 62 then
			depth = depth - 1
			if depth == 0 then return text:sub(1, at), text:sub(at + 1) end
		end
	end
	return "", text
end

--- The type expression at the front of `text`, with any prose written after it dropped. Brackets
--- `()` `{}` `<>` `[]` nest, and a quoted string holds anything, so a space inside one of those is
--- part of the type. At the top level the first space that is neither bound to the word before it
--- nor followed by a continuation ends the type; everything past it is prose, as in
--- `---@param x string a sentence about it`.
---@param text string
local function cutType(text)
	text = trim(text)
	-- Both tests are scans of the whole text, so they run only for the spellings they are about.
	local conditional = text:find("extends", 1, true) ~= nil
		and text:find("%f[%w_]extends%f[^%w_]") ~= nil
	local keyof = #text >= 5 and text:sub(1, 5) == "keyof"
	local depth, quote, template, at, length = 0, 0, false, 1, #text
	while at <= length do
		local char = byte(text, at)
		if template then
			if char == 96 then template = false end
			at = at + 1
		elseif char == 96 then
			template = true
			at = at + 1
		elseif quote ~= 0 then
			if char == 92 then at = at + 2
			else
				if char == quote then quote = 0 end
				at = at + 1
			end
		elseif char == 34 or char == 39 then
			quote = char
			at = at + 1
		elseif depth == 0 and char ~= 32 and char ~= 9 and docText.comparisonAt(text, at) ~= nil then
			-- `A < B` compares; its `<` opens no bracket.
			-- Every two-character comparison ends in `=`.
			at = at + (byte(text, at + 1) == 61 and 2 or 1)
		elseif char == 40 or char == 123 or char == 91 or char == 60 then
			depth = depth + 1
			at = at + 1
		elseif char == 41 or char == 125 or char == 93 or char == 62 then
			if depth > 0 then depth = depth - 1 end
			at = at + 1
		elseif (char == 32 or char == 9) and depth == 0 then
			local stop = at
			while stop <= length do
				local code = byte(text, stop)
				if code ~= 32 and code ~= 9 then break end
				stop = stop + 1
			end
			if stop > length then break end
			local arrowHere = text:sub(at - 2, at - 1) == "->"
			local arrowNext = text:sub(stop, stop + 1) == "->"
			local afterKeyof = keyof and text:sub(1, at - 1):match("^keyof%s*$") ~= nil
			-- An operator on either side of the space belongs to a const expression: `A + B`
			-- and `A .. B` are one type, not a type followed by prose.
			local left = text:sub(1, at - 1)
			local right = text:sub(stop)
			local expression = left:match("%s%.%.$") ~= nil or left:match("%s[%+%-%*/%%%^]$") ~= nil
			or right:match("^%.%.%s") ~= nil or right:match("^[%+%-%*/%%%^]%s") ~= nil
			or docText.comparisonAt(text, stop) ~= nil or left:match("%s[=~<>]=$") ~= nil
			or left:match("%s[<>]$") ~= nil
			-- A leading `?` is the optional name marker (`field x? T`), not the optional type
			-- suffix (`field x T?`), so only that marker binds the word after the space.
			local optionalLead = at == 2 and text:sub(1, 1) == "?"
			if conditional or afterKeyof or arrowHere or arrowNext or expression or optionalLead
			or BINDS[text:sub(at - 1, at - 1)] or CONTINUES[text:sub(stop, stop)] then
				at = stop
			else
				break
			end
		else
			at = at + 1
		end
	end
	-- The loop reached the end without a top-level space: everything was the type.
	if at > length then return text end
	return trim(text:sub(1, at - 1))
end

--- One `---|` member of an alias union: the default marker `>` and the prose after the member are
--- documentation. The lines are joined into one type text, so a comment left in the text would end
--- the type at the first member and drop every member written after it.
---@param member string
---@return string
local function continuationType(member)
	local first = member:sub(1, 1)
	if first == ">" or first == "+" then member = trim(member:sub(2)) end
	return cutType(member)
end

--- Where a tag begins on a line: `---@param`, and `--- @param` too. The space is what a writer
--- puts there when they think of the annotation as prose, and LuaLS reads it, so a reader that
--- insisted on the tight form would silently ignore half of someone's file.
doc.TAG_PATTERN = "%-%-%-[ \t]*@"

--- The first tag at or after `from`. The pattern needs three dashes, so a plain search for them
--- answers the common line with no tag several times faster than the pattern engine does; only a
--- line that holds the dashes pays for the pattern, and it starts where the dashes do.
---@param line string
---@param from integer?
local function findTag(line, from)
	local dashes = line:find("---", from or 1, true)
	if not dashes then return nil end
	return line:find(doc.TAG_PATTERN, dashes)
end

--- Whether the bytes before a tag at `at` are whitespace alone. A comment token keeps its own
--- `--` opener, so `--   ---@class Foo` has the prefix `--   ` before the tag: the two dashes a
--- plain comment opened with are not disposable. Read as bytes; a `sub` and two `match` calls per
--- tag was a pre-pass hotspot. The one multi-line form that has a prefix is a line inside a block
--- comment, which starts at the newline and may be indented — whitespace, and only whitespace.
---@param line string
---@param at integer
local function isTagPrefix(line, at)
	local index = 1
	while index < at and isSpace(byte(line, index)) do index += 1 end
	return index == at
end

--- The span a piece of an annotation occupies in the line it was written on. The pieces are
--- located by their own text, read forwards from where the previous one ended.
---@param comment string
---@param text string
---@param from integer
local function spanOf(comment, text, from)
	local at = comment:find(text, from, true)
	if not at then return nil end
	return at, at + #text - 1
end

--- How many brackets a written type leaves open at its end, ignoring quoted strings. A record
--- written over several `---` lines — the spelling LuaLS reads — is one type, and the lines below
--- the tag are its continuation until the brackets balance.
---@param text string
local function openDepth(text)
	local depth, quote, template, at, length = 0, 0, false, 1, #text
	while at <= length do
		local char = byte(text, at)
		if template then
			if char == 96 then template = false end
		elseif char == 96 then
			template = true
		elseif quote ~= 0 then
			if char == 92 then at += 1
			elseif char == quote then quote = 0 end
		elseif char == 34 or char == 39 then
			quote = char
		elseif char == 40 or char == 123 or char == 91 or char == 60 then
			depth += 1
		elseif char == 41 or char == 125 or char == 93 or char == 62 then
			if depth > 0 then depth -= 1 end
		end
		at += 1
	end
	return depth
end

---@param comment string
---@param start integer
---@param stop integer
---@return lye.doc.Annotation?
local function parse(comment, start, stop)
	-- `---@param x T`, and the bracketed `--[[@as T]]` a cast is written with inside an
	-- expression. Both spellings are read here so the spans a caller computes stay the ones the
	-- text has: the closing brackets are the piece's own and are dropped with the opener.
	local body
	if byte(comment, 1) == 45 and byte(comment, 2) == 45 and byte(comment, 3) == 91 then
		local level = comment:match("^%-%-%[(=*)%[")
		if level ~= nil then
			local token = "]" .. level .. "]"
			if comment:sub(-#token) == token then
				body = comment:sub(5 + #level, #comment - #token)
				body = body:gsub("^%s+", ""):gsub("%s+$", "")
			end
		end
	end
	if body == nil then
		-- Two dashes, an optional third, then the whitespace a writer leaves before the tag.
		local index = 3
		if byte(comment, index) == 45 then index += 1 end
		while isSpace(byte(comment, index)) do index += 1 end
		body = comment:sub(index)
	end
	if not body or body == "" then return nil end

	local tag = body:match("^@([%w_%-]+)")
	-- `TAGS` records whether a tag takes a name, so `false` means "known, and it does not" —
	-- testing the value for truth rather than for presence made every such tag unknown.
	if not tag or TAGS[tag] == nil then
		return { tag = "unknown", text = "", start = start, stop = stop }
	end
	-- `TAGS` answered for this name, so it is one of the tags the language has: a string that
	-- reached the table is a tag, which is what the annotation promises and a bare string is not.
	---@cast tag lye.doc.Tag
	-- An interface is a class-shaped declaration with structural fitting; the rest of the reader,
	-- the skeleton and the type layer treat it as a class with one extra flag.
	local isInterface = tag == "interface"
	local writtenTag = tag
	---@type lye.doc.Tag
	local annotationTag = tag
	if isInterface then
		tag = "class"
		annotationTag = "class"
	end

	local rest, commentText = splitBody(trim(body:sub(#writtenTag + 2)))
	-- A tag cannot be part of a type, so a second annotation sharing the line is where this one
	-- ends even if the line was not split before it got here.
	local nextTag = findTag(rest)
	if nextTag then rest = trim(rest:sub(1, nextTag - 1)) end
	---@type lye.doc.Annotation
	local annotation = {
		tag = annotationTag,
		text = rest,
		comment = commentText,
		start = start,
		stop = stop,
		extras = {},
	}
	if isInterface then annotation.interface = true end
	---@type lye.doc.ValuePart[]?
	local valueParts = nil
	-- The modifier words written before the name, in order, so an editor can mark them.
	---@type string[]
	local modifiers = {}
	-- LuaLS writes a class modifier ahead of the name: `---@class (exact) Point`. Keep the
	-- word on the annotation and drop it from what names the class, so the class still parses.
	if tag == "class" then
		local modifier, after = rest:match("^%(%s*([^%)%s]+)%s*%)%s*(.*)$")
		if modifier then
			annotation.classModifier = modifier
			modifiers[#modifiers + 1] = modifier
			rest = after
		end
	end

	if tag == "param" then
		-- `---@param noescape callback fun(): T` says the callee invokes the callback before it
		-- returns. The modifier sits before the parameter name, as `private` does on a field:
		-- `---@param noescape number` is still a parameter named `noescape`.
		local marked = rest:match("^noescape%s+(.+)$")
		if marked and marked:match("^[%w_%.%-]+%??%s+") then
			annotation.noescape = true
			modifiers[#modifiers + 1] = "noescape"
			rest = marked
		end
		-- `---@param x string` and `---@param x? string`, where `?` marks it optional. `%?`
		-- is not a character class on this LuaJIT, so the marker is matched literally.
		local name, marker, remaining = rest:match("^([%w_%.%-]+)(%??)(.*)$")
		annotation.name = name
		annotation.type = cutType(remaining or "")
		annotation.typeText = annotation.type
		-- The marker belongs to the type, not the name: an optional parameter can be nil. A
		-- signature is bracketed first, because `fun(s: string): string?` is a function that returns
		-- something which may be absent, where `(fun(s: string): string)?` is the parameter itself —
		-- a function, or nothing. Appending it loose made every optional callback a callback that
		-- returns nil, which then disagreed with the field it was handed to.
		if marker == "?" then
			local written = annotation.type or ""
			local signature = written:match("^fun%s*%(") or written:match("^fn%s*%(")
			annotation.type = signature and ("(" .. written .. ")?") or (written .. "?")
		end
	elseif tag == "field" then
		-- `---@field private const name type` writes modifiers first, as the codebase uses the
		-- spelling. They belong to the field rather than to its type: reading one as the name
		-- left the real field named `private` or `const` with the rest as its type.
		while true do
			local word, after = rest:match("^([%w_]+)%s+(.*)$")
			if word == nil then break end
			if word == "const" then
				annotation.const = true
				modifiers[#modifiers + 1] = word
				rest = after
			elseif word == "private" or word == "protected" or word == "public" then
				annotation.visibility = word
				modifiers[#modifiers + 1] = word
				rest = after
			else
				break
			end
		end
		-- `---@field [integer] T` is an index signature rather than a field: what a value indexed
		-- with that kind of key gives. The bracket is the name slot — a key type, not an
		-- identifier — and the type after it is the value's.
		local name, remaining = rest:match("^([%w_%.%-]+)(.*)$")
		if not name then
			local bracket, body = rest:match("^(%[[^%]]*%])(.*)$")
			name = bracket
			if body then
				local bang, after = body:match("^%s*(!?)%s*(.*)$")
				if bang == "!" then annotation.total = true end
				remaining = after
			end
		end
		annotation.name = name
		local written = trim((remaining or ""):gsub("^=", ""))
		annotation.type = cutType(written)
		annotation.typeText = annotation.type
	elseif tag == "alias" or tag == "generic" or tag == "class" or tag == "opaque" then
		-- `---@generic const T` keeps the literal a call binds to `T`, the way `<const T>` does
		-- in a signature. The word is a modifier of the parameter, not its name.
		if tag == "generic" then
			local after = rest:match("^const%s+(.*)$")
			if after ~= nil then
				annotation.const = true
				modifiers[#modifiers + 1] = "const"
				rest = after
			end
		end
		local name, remaining = rest:match("^([%w_%.%-]+)(.*)$")
		annotation.name = name
		local written = trim((remaining or ""):gsub("^=", ""))
		if tag == "class" or tag == "alias" or tag == "opaque" then
			-- A class or an alias writes its parameters first — `A<T: number> T[]`. An alias's
			-- body is the type it stands for; a class's body is a parent after `:`, and a sentence
			-- that follows the parameters is documentation rather than a type of its own.
			local params, body = splitParams(written)
			local colon = tag == "class" and body:find(":", 1, true) or nil
			if colon then
				local lead = body:match("^:%s*") or ":"
				annotation.type = params .. lead .. cutType(trim(body:sub(colon + 1)))
			elseif tag == "class" then
				annotation.type = params
			else
				local cut = cutType(trim(body))
				annotation.type = cut == "" and params or (params .. (body:match("^%s*") or "") .. cut)
			end
		else
			annotation.type = cutType(written)
		end
		annotation.typeText = annotation.type
	elseif tag == "return" then
		-- `---@return v is T` names a parameter and the type it proves rather than a type of its
		-- own: its words are the annotation, not prose, so it is kept whole. The tag form
		-- `type(v) == "table"` is the same predicate: a quoted tag name is narrowed by the
		-- runtime tag the string names.
		local asserted = rest:match("^asserts%s+")
		local condition = asserted and rest:match("^asserts%s+(.+)$") or rest
		local tagName, tagOp, tagLiteral = condition:match("^type%s*%(%s*([%w_%.]+)%s*%)%s*([=~]=)%s*\"([^\"]*)\"%s*$")
		if tagName == nil then
			tagName, tagOp, tagLiteral = condition:match("^type%s*%(%s*([%w_%.]+)%s*%)%s*([=~]=)%s*'([^']*)'%s*$")
		end
		if tagName then
			annotation.type = (asserted and "asserts " or "") .. tagName .. " is " .. (tagOp == "~=" and "-" or "") .. "\"" .. tagLiteral .. "\""
		elseif rest:match("^asserts%s+[%w_]+%s+is%s+") or rest:match("^[%w_]+%s+is%s+") then
			annotation.type = rest
		else
			-- `---@return A a, B b` names several values on one line, each with a name of its own.
			-- They are split here, where the text is still whole, so the signature can give every
			-- name after the first the type written for it.
			valueParts = docText.splitValueParts(rest)
			local values = {}
			for index, part in ipairs(valueParts) do values[index] = part.value end
			annotation.values = #values > 1 and values or nil
			annotation.type = values[1] or cutType(rest)
		end
		annotation.typeText = annotation.type
	elseif tag == "guard" then
		-- `---@guard condition false` declares that a callback argument to the callable this
		-- function returns runs only when the named parameter is that truth value. The name is
		-- already parsed; the word after it is kept as the required value rather than a type.
		local name, value = rest:match("^([%w_%.%-]+)%s+(%a+)%s*$")
		if name and (value == "true" or value == "false") then
			annotation.name = name
			annotation.guard = value == "true"
		end
	elseif tag == "type" or tag == "as" or tag == "overload" then
		annotation.type = cutType(rest)
		annotation.typeText = annotation.type
	elseif tag == "cast" then
		-- `---@cast name +type`: the name is part of what the analyzer reads, not prose, so the
		-- body is kept whole.
		annotation.type = rest
		annotation.typeText = rest
	elseif tag == "forward" then
		annotation.name = rest:match("^([%w_%.]+)")
	elseif tag == "module-load" or tag == "nonnil" then
		annotation.name = rest:match("^([%w_%.]+)")
	elseif tag == "meta" or tag == "diagnostic" then
		-- `---@meta name value` names a global and its kind. A diagnostic directive is
		-- `---@diagnostic disable-next-line: unused-local`: the action is the name, and the codes
		-- after the optional colon are the type text.
		if tag == "diagnostic" then
			local action, value = rest:match("^([%w_%-]+)%s*:?%s*(.*)$")
			annotation.name = action
			annotation.type = trim(value or "")
		else
			local name, value = rest:match("^([%w_]+)%s+(.*)$")
			annotation.name = name
			annotation.type = trim(value or "")
		end
		annotation.typeText = annotation.type
	end

	if annotation.type == "" then annotation.type, annotation.typeText = nil, nil end

	-- Offsets for the parts an editor colours separately: the name of a parameter reads as a
	-- parameter, and the type as a type. Searching starts after the tag, since a name as short as
	-- `a` also appears inside `param`.
	local header = 2
	if byte(comment, 3) == 45 then header = 3 end
	while isSpace(byte(comment, header + 1)) do header += 1 end
	local searchFrom = header + #writtenTag + 2
	local restAt = rest ~= "" and comment:find(rest, searchFrom, true) or nil
	if #modifiers > 0 then
		---@type lye.doc.Span[]
		local spans = {}
		for index = 1, #modifiers do
			local at, to = spanOf(comment, modifiers[index], searchFrom)
			if at then
				spans[#spans + 1] = { start = start + at - 1, stop = start + to - 1 }
				searchFrom = to + 1
			end
		end
		annotation.modifierSpans = spans
	end
	if annotation.name then
		local at, to = spanOf(comment, annotation.name, searchFrom)
		if at then
			annotation.nameStart, annotation.nameStop = start + at - 1, start + to - 1
			searchFrom = to + 1
		end
	end
	if annotation.typeText and annotation.typeText ~= "" then
		local at, to = spanOf(comment, annotation.typeText, searchFrom)
		if at then annotation.typeStart, annotation.typeStop = start + at - 1, start + to - 1 end
	end
	if restAt then
		if tag == "generic" then
			annotation.typeSpans = {
				{ start = start + restAt - 1, stop = start + restAt + #rest - 2 },
			}
		elseif valueParts then
			local spans = {}
			for index, part in ipairs(valueParts) do
				spans[index] = {
					start = start + restAt + part.from - 2,
					stop = start + restAt + part.to - 2,
				}
			end
			annotation.typeSpans = spans
		end
	end
	return annotation
end

--- Whether the byte at `at` in a line sits inside a backtick code span, in which case a tag
--- written there is a quotation rather than an annotation.
--- The level of a long-bracket opener at `from`, and the byte after its opening `[`.
---@param line string
---@param from integer first byte of the `--`
---@return integer? level
---@return integer? bodyStart
local function longBracketOpen(line, from)
	if line:sub(from, from + 1) ~= "--" then return nil end
	local level = line:match("^%[(=*)%[", from + 2)
	if level == nil then return nil end
	return #level, from + 4 + #level
end

--- The close of a bracketed annotation. The delimiter's level is the opener's: `]]` for
--- `--[[`, `]=]` for `--[=[`. A type may itself end in `]`/`[]`, so at level 0 the `]]` is the
--- close only when the brackets before it balance; quoted text holds anything, including a
--- bracket pair; and one forward scan answers it.
---@param line string
---@param from integer first byte of the `--`
---@return integer?
local function bracketedClose(line, from)
	local level, at = longBracketOpen(line, from)
	if level == nil then return nil end
	local token = "]" .. string.rep("=", level) .. "]"
	local tokenLength = level + 2
	local depth, quote = 0, 0
	while at <= #line do
		local byte = line:byte(at)
		if quote ~= 0 then
			if byte == 92 then at = at + 2
			else
				if byte == quote then quote = 0 end
				at = at + 1
			end
		elseif byte == 34 or byte == 39 or byte == 96 then
			quote = byte
			at = at + 1
		else
			if (level > 0 or depth == 0)
				and line:sub(at, at + tokenLength - 1) == token then
				return at
			end
			if level == 0 then
				if byte == 91 then depth = depth + 1
				elseif byte == 93 then depth = depth - 1 end
			end
			at = at + 1
		end
	end
	return nil
end

---@param line string
---@param at integer
local function quotedAt(line, at)
	local count, from = 0, 1
	while true do
		local found = line:find("`", from, true)
		if not found or found >= at then break end
		count += 1
		from = found + 1
	end
	return count % 2 == 1
end

--- Read a source's annotations: what each one says, and where the parts of it are written.
---@param source string
---@param tokens lye.lexer.Tokens? the tokens of this source, when the caller already has them
---@return lye.doc.File
function doc.parse(source, tokens)
	assert(type(source) == "string", "doc.parse expects a string")
	-- Every annotation tag carries `@`; a file with none can skip the comment walk entirely.
	if not source:find("@", 1, true) then return { annotations = {}, isDefinition = false } end

	---@type lye.doc.Annotation[]
	local annotations = {}
	-- The body of an alias may be written a member per line — `---@alias X` and then `--- | "a"` —
	-- which is the spelling LuaLS uses and the one this package's own annotations use. A line
	-- holding nothing but a `|` continues the alias above it, and the members are joined with the
	-- bars they were written with, so the body that comes out is the one a single line would give.
	---@type lye.doc.Annotation?
	local continued = nil
	-- A type whose brackets are still open runs over the comment lines below its tag: a record
	-- written one field per line, as `---@param opts {` and then `--- name: string` is read here.
	---@type lye.doc.Annotation?
	local typeContinuation = nil
	-- The parser lexes the same text on its way to a tree, and a caller that has done so already
	-- hands the tokens over rather than paying for a second pass over every byte.
	-- Only the comments are wanted, and asking the full lexer for them means scanning every name,
	-- number and operator on the way to the ones this reads.
	tokens = tokens or lexer.comments(source)
	local kinds, starts, texts = tokens.kinds, tokens.starts, tokens.texts
	for at = 1, #texts do
		if kinds[at] == lexer.KIND.comment then
			-- A block comment holds many lines; a short comment holds one. The offset
			-- advances by the real line length either way.
			local index = starts[at]
			local rest = texts[at]
			-- Whether this comment *is* a bracketed annotation, which is what the inline form is:
			-- `--[[@as Vec]]` written in the middle of an expression. The same text inside a `---`
			-- line is prose about the spelling, and is read as prose.
			local bracketedToken = rest:match("^%-%-%[=*%[%s*@") ~= nil
			while true do
				local newline = rest:find("\n", 1, true)
				local line = newline and rest:sub(1, newline - 1) or rest
				-- A line can hold more than one annotation: `---@param a Vec ---@param b Vec` is
				-- what a formatter leaves when it folds a block onto one line, and reading the line
				-- as one annotation puts the second tag inside the first one's type.
				-- A line of prose may quote an annotation — `-- write \`---@param a Vec\`` — and that
				-- is a sentence, not a tag. Only a tag the comment starts with, or one following
				-- another tag on the same line, is read as one.
				local at = findTag(line)
				-- A tag at the line's first byte has an empty prefix, which both accepted forms
				-- match; testing only the longer ones keeps the common spelling allocation-free.
				if at and at > 1 and not isTagPrefix(line, at) then
					at = nil
				end
				---@type lye.doc.Annotation?
				local last = nil
				while at do
					local nextAt = findTag(line, at + 4)
					-- A description may quote a tag — ``the first `---@return` type`` — and what is
					-- inside a code span is prose about the spelling, not a tag of its own; a class
					-- owns nothing past a `@return`, so reading it as one drops later fields.
					while nextAt and quotedAt(line, nextAt) do
						nextAt = findTag(line, nextAt + 4)
					end
					-- A single tag that is the whole line is the line itself; copying it would cost
					-- a substring per annotation for no difference in what the reader sees.
				local piece = at == 1 and nextAt == nil and line or line:sub(at, nextAt and nextAt - 1 or #line)
					---@type lye.doc.Annotation?
					local found = parse(piece, index + at - 1, index + at - 1 + #piece - 1)
					if found then
						annotations[#annotations + 1] = found
						last = found
					end
					at = nextAt
				end
				-- A bracketed annotation is written *inside* an expression — `f --[[@as Vec]].x` — so it
				-- is read from the comment token it forms rather than from a tag that starts a line.
				-- Only from a token that *is* one: those same characters turn up quoted in prose that
				-- explains the spelling, and reading that as a cast attached the type to whatever
				-- expression happened to sit above the sentence.
				if bracketedToken then
					local bracketed = line:find("%-%-%[=*%[%s*@")
					while bracketed do
						local level = longBracketOpen(line, bracketed)
						if not level then break end
						local close = bracketedClose(line, bracketed)
						if not close then break end
						local closeEnd = close + level + 1
						---@type lye.doc.Annotation?
						local found = parse(line:sub(bracketed, closeEnd),
							index + bracketed - 1, index + closeEnd - 1)
						if found then annotations[#annotations + 1] = found end
						bracketed = line:find("%-%-%[=*%[%s*@", closeEnd + 1)
					end
				end
				if typeContinuation then
					if last ~= nil then
						typeContinuation = nil
					else
						local member = line:gsub("^%s*%-%-%-?", ""):gsub("%s+$", "")
						if member == "" then
							typeContinuation = nil
						else
							local joined = (typeContinuation.type or "") .. " " .. member
							typeContinuation.type, typeContinuation.typeText = joined, joined
							if openDepth(joined) == 0 then typeContinuation = nil end
						end
					end
				end
				if last then
					continued = (last.tag == "alias" or last.tag == "opaque") and last or nil
					if last.type and openDepth(last.type) > 0 then typeContinuation = last end
				elseif continued then
					local member = line:gsub("^%s*%-%-%-?", ""):match("^%s*|%s*(.-)%s*$")
					if member then
						member = continuationType(member)
						if member ~= "" then
							local written = continued.type and (continued.type .. "|" .. member) or member
							continued.type, continued.typeText = written, written
						end
					else
						continued = nil
					end
				end
				if not newline then break end
				index += newline
				rest = rest:sub(newline + 1)
			end
		end
	end

	-- Attaching an annotation to the declaration below it is a lookup by offset, so the list is
	-- kept in source order. The tokens are read in source order and a line's tags in written
	-- order, so it is already ordered for every text; the sort is kept for a shape that is not.
	local isOrdered = true
	for index = 2, #annotations do
		local current = assert(annotations[index])
		local previous = assert(annotations[index - 1])
		if current.start < previous.start then
			isOrdered = false
			break
		end
	end
	if not isOrdered then
		table.sort(annotations, function(a, b) return a.start < b.start end)
	end

	-- A definition file describes a library rather than running: `---@meta` says so, the way LuaLS
	-- spells it, and the analyzer holds such a file to its annotations instead of to bodies it does
	-- not have. The name a `---@meta` line may carry — the global the file describes — is kept.
	local isDefinition = false
	for _, annotation in ipairs(annotations) do
		local tag = annotation.tag
		if tag == "meta" then
			isDefinition = true
			break
		end
	end

	return { annotations = annotations, isDefinition = isDefinition }
end

local DECLARATION_TAGS = {
	class = true, interface = true, alias = true, opaque = true, enum = true,
}

--- Whether a piece starts a declaration annotation, checked before paying for the full
--- annotation parser. Discovery asks every file for only the names it declares, so parsing
--- params, returns and fields there would allocate annotations nobody reads.
---@param piece string
---@return boolean
local function startsDeclaration(piece)
	local tag = piece:match("^%-%-%-?[ \t]*@([%w_]+)")
	if tag == nil then tag = piece:match("^%-%-%[=*%[[ \t]*@([%w_]+)") end
	return tag ~= nil and DECLARATION_TAGS[tag] == true
end

--- The class, interface, alias, opaque and enum names a source declares, in source order. It
--- walks the same comment tags as `doc.parse`, but parses only the declaration annotations.
---@param source string
---@return string[]
function doc.typeNames(source)
	local names = {}
	local tokens = lexer.comments(source)
	local kinds, texts = tokens.kinds, tokens.texts
	for at = 1, #texts do
		if kinds[at] == lexer.KIND.comment then
			local rest = texts[at]
			local bracketedToken = rest:match("^%-%-%[=*%[%s*@") ~= nil
			while true do
				local newline = rest:find("\n", 1, true)
				local line = newline and rest:sub(1, newline - 1) or rest
				local atTag = findTag(line)
				if atTag and atTag > 1 and not isTagPrefix(line, atTag) then atTag = nil end
				while atTag do
					local nextAt = findTag(line, atTag + 4)
					while nextAt and quotedAt(line, nextAt) do
						nextAt = findTag(line, nextAt + 4)
					end
					local piece = atTag == 1 and nextAt == nil and line
						or line:sub(atTag, nextAt and nextAt - 1 or #line)
					if startsDeclaration(piece) then
						local found = parse(piece, 0, 0)
						if found then
							if found.tag == "class" or found.tag == "interface"
								or found.tag == "alias" or found.tag == "opaque" then
								names[#names + 1] = found.name
							elseif found.tag == "enum" then
								local name = found.name
									or (found.text or ""):match("^%s*([%w_%.:%-%*]+)")
								if name ~= nil and name ~= "" then names[#names + 1] = name end
							end
						end
					end
					atTag = nextAt
				end
				if bracketedToken then
					local bracketed = line:find("%-%-%[=*%[%s*@")
					while bracketed do
						local level = longBracketOpen(line, bracketed)
						if not level then break end
						local close = bracketedClose(line, bracketed)
						if not close then break end
						local closeEnd = close + level + 1
						local piece = line:sub(bracketed, closeEnd)
						if startsDeclaration(piece) then
							local found = parse(piece, 0, 0)
							if found then
								if found.tag == "class" or found.tag == "interface"
									or found.tag == "alias" or found.tag == "opaque" then
									names[#names + 1] = found.name
								elseif found.tag == "enum" then
									local name = found.name
										or (found.text or ""):match("^%s*([%w_%.:%-%*]+)")
									if name ~= nil and name ~= "" then names[#names + 1] = name end
								end
							end
						end
						bracketed = line:find("%-%-%[=*%[%s*@", closeEnd + 1)
					end
				end
				if not newline then break end
				rest = rest:sub(newline + 1)
			end
		end
	end
	return names
end

--- The annotations that describe a declaration at `offset`: those whose comment ends above
--- it and which no other declaration has claimed.
---@param file lye.doc.File
---@param offset integer
---@return lye.doc.Annotation[]
function doc.attachedTo(file, offset)
	local out = {}
	for _, annotation in ipairs(file.annotations) do
		if annotation.stop < offset then
			out[#out + 1] = annotation
		else
			break
		end
	end
	return out
end

---@param file lye.doc.File
---@param tag lye.doc.Tag
---@return lye.doc.Annotation?
function doc.first(file, tag)
	for _, annotation in ipairs(file.annotations) do
		if annotation.tag == tag then return annotation end
	end
end

doc.classes = require("lye-doc.class")

--- The lines that declare a class or an alias: the comment above it, which is its documentation,
--- its own line, and the field annotations written under it. The annotation above the comment is
--- another type's business, so the walk stops there.
---@param source string
---@param annotations lye.doc.Annotation[]
---@param at integer the index of the class or alias annotation
---@return string
function doc.declarationLines(source, annotations, at)
	---@param text string
	---@param offset integer
	---@return integer
	local function lineStart(text, offset)
		local start = offset
		while start > 1 and text:sub(start - 1, start - 1) ~= "\n" do start = start - 1 end
		return start
	end
	---@param text string
	---@param start integer
	---@return string
	local function lineAt(text, start)
		local stop = text:find("\n", start, true) or (#text + 1)
		return (text:sub(start, stop - 1):gsub("^%s+", ""))
	end
	local annotation = assert(annotations[at])
	local declaration = lineStart(source, annotation.start)
	local lines = {}
	local above = declaration
	while #lines < 8 and above > 1 do
		local previous = lineStart(source, above - 1)
		local text = lineAt(source, previous)
		if not text:match("^%-%-") or text:match("^%-%-%-@") then break end
		table.insert(lines, 1, text)
		above = previous
	end
	lines[#lines + 1] = lineAt(source, declaration)
	for following = at + 1, #annotations do
		local next_ = annotations[following]
		if next_.tag ~= "field" or not next_.name then break end
		lines[#lines + 1] = lineAt(source, lineStart(source, next_.start))
	end
	return table.concat(lines, "\n")
end

return doc
