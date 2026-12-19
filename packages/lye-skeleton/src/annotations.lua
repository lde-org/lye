--[[
	Annotation text helpers: grouping doc comments above a declaration, reading generic
	parameters and class parents, and assembling a function's parameter/return annotations.
	They work on parser text and `lye.doc.Annotation` rows only.
]]

local bit = require("bit")
local shared = require("lye-skeleton.shared")

---@class lye.skeleton.AnnotationHelpers
local annotations = {}

---@param source string
---@param from integer
---@param to integer
---@return boolean
local function isWhitespace(source, from, to)
	if from > to then return true end
	local at = source:find("%S", from)
	return at == nil or at > to
end

--- Whether a gap between two annotations opens a new paragraph. A run of doc lines is one block
--- even though each line ends in whitespace; an empty line separates two blocks, and only the
--- block directly above a declaration annotates it.
---@param source string
---@param from integer
---@param to integer
---@return boolean
local function hasBlankLine(source, from, to)
	local newlines = 0
	for at = from, to do
		local byte = source:byte(at)
		if byte == 10 then
			newlines = newlines + 1
			if newlines >= 2 then return true end
		end
	end
	return false
end

--- Whether an annotation is written after code on its line. Such an annotation belongs to that
--- statement and can never start a block for the declaration below it.
---@param source string
---@param start integer
---@return boolean
local function isTrailingAnnotation(source, start)
	local at = start - 1
	while at >= 1 do
		local byte = source:byte(at)
		if byte == 10 then return false end
		if byte ~= 32 and byte ~= 9 and (byte < 11 or byte > 13) then return true end
		at = at - 1
	end
	return false
end

--- Group annotations into contiguous runs, then map an offset to the run directly above it.
---@param list lye.doc.Annotation[]
---@param source string
---@return lye.skeleton.AnnotationBlock[]
local function annotationBlocks(list, source)
	local blocks = {}
	local first = 1
	for index = 2, #list do
		local previous = list[index - 1] --[[@as lye.doc.Annotation]]
		local current = list[index] --[[@as lye.doc.Annotation]]
		local from, to = previous.stop + 1, current.start - 1
		if not isWhitespace(source, from, to) or hasBlankLine(source, from, to)
			or isTrailingAnnotation(source, previous.start) then
			blocks[#blocks + 1] = { first = first, last = index - 1 }
			first = index
		end
	end
	if #list > 0 then blocks[#blocks + 1] = { first = first, last = #list } end
	-- A block written after code on its line belongs to that line's statement, never to the
	-- declaration below it: `local pending = {} ---@type string[]`.
	for index = 1, #blocks do
		local block = blocks[index]
		-- Walk back over the block's own line instead of slicing the source up to it: the slice
		-- was the file's length per block, which is quadratic on a file with many blocks.
		local firstAnnotation = list[block.first] --[[@as lye.doc.Annotation]]
		local at = firstAnnotation.start - 1
		local trailing = false
		while at >= 1 do
			local byte = source:byte(at)
			if byte == 10 then break end
			if byte ~= 32 and byte ~= 9 and (byte < 11 or byte > 13) then
				trailing = true
				break
			end
			at = at - 1
		end
		block.trailing = trailing
	end
	return blocks
end

--- The block written directly above an offset, or nil.
---@param blocks lye.skeleton.AnnotationBlock[]
---@param list lye.doc.Annotation[]
---@param source string
---@param offset integer
---@return integer first
---@return integer last
local function blockAbove(blocks, list, source, offset)
	local count = #blocks
	if count == 0 then return 0, -1 end
	local found = 0
	if count <= 4 then
		if count == 4 and (list[blocks[4].last] --[[@as lye.doc.Annotation]]).start < offset then found = 4
		elseif count >= 3 and (list[blocks[3].last] --[[@as lye.doc.Annotation]]).start < offset then found = 3
		elseif count >= 2 and (list[blocks[2].last] --[[@as lye.doc.Annotation]]).start < offset then found = 2
		elseif (list[blocks[1].last] --[[@as lye.doc.Annotation]]).start < offset then found = 1
		end
	else
		local low, high = 1, count
		while low <= high do
			local mid = bit.rshift(low + high, 1)
			local middleBlock = blocks[mid] --[[@as lye.skeleton.AnnotationBlock]]
			local middleAnnotation = list[middleBlock.last] --[[@as lye.doc.Annotation]]
			if middleAnnotation.start < offset then
				found = mid
				low = mid + 1
			else
				high = mid - 1
			end
		end
	end
	if found == 0 then return 0, -1 end
	local block = blocks[found] --[[@as lye.skeleton.AnnotationBlock]]
	if block.trailing then return 0, -1 end
	local lastAnnotation = list[block.last] --[[@as lye.doc.Annotation]]
	local from, to = lastAnnotation.stop + 1, offset - 1
	if not isWhitespace(source, from, to) or hasBlankLine(source, from, to) then return 0, -1 end
	return block.first, block.last
end

---@param text string
---@return string
local function trimText(text)
	return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

---@param text string
---@param separator integer
---@return string[]
local function splitTopLevel(text, separator)
	local parts, depth, quote, start = {}, 0, 0, 1
	local at, length = 1, #text
	while at <= length do
		local code = text:byte(at)
		if quote ~= 0 then
			if code == 92 then at = at + 1 elseif code == quote then quote = 0 end
		elseif code == 34 or code == 39 then
			quote = code
		elseif code == 40 or code == 123 or code == 91 or code == 60 then
			depth = depth + 1
		elseif code == 41 or code == 125 or code == 93 or code == 62 then
			if depth > 0 then depth = depth - 1 end
		elseif depth == 0 and code == separator then
			parts[#parts + 1] = text:sub(start, at - 1)
			start = at + 1
		end
		at = at + 1
	end
	parts[#parts + 1] = text:sub(start)
	return parts
end

--- A written generic name without its dots, and whether a trailing `...` declares a pack.
---@param name string
---@return string
---@return boolean? pack
local function genericName(name)
	local pack = name:sub(-3) == "..." or nil
	name = name:gsub("^%.%.%.", ""):gsub("%.%.%.$", "")
	return name, pack
end

--- A written generic parameter without its `const` modifier, and whether it had one: `const T`
--- keeps the literal a call binds rather than widening it.
---@param head string
---@return string
---@return boolean? const
local function constGeneric(head)
	local after = head:match("^const%s+(.*)$")
	if after == nil then return head, nil end
	return after, true
end

---@param text string
---@return lye.skeleton.Generic[]
---@return string body
local function parseGenerics(text)
	if text:sub(1, 1) ~= "<" then return {}, text end
	local depth, close = 0, 0
	for at = 1, #text do
		local code = text:byte(at)
		if code == 60 then depth = depth + 1
		elseif code == 62 then
			depth = depth - 1
			if depth == 0 then close = at; break end
		end
	end
	if close == 0 then return {}, text end
	local generics = {}
	for _, piece in ipairs(splitTopLevel(text:sub(2, close - 1), 44)) do
		local part = trimText(piece)
		if part ~= "" then
			-- A parameter may write the type an omitted argument takes: `D = 0`. The default is
			-- part of the declaration, not of the name.
			local head, default = part:match("^(.-)%s*=%s*(.+)$")
			if head == nil then head = part else head = trimText(head) end
			local isConst
			head, isConst = constGeneric(head)
			local name, constraint = head:match("^([%w_%.%-]+)%s*:%s*(.-)%s*$")
			if not name then name = head end
			local bare, pack = genericName(name)
			default = default and trimText(default) or nil
			generics[#generics + 1] = {
				name = trimText(bare),
				constraintText = constraint and constraint ~= "" and constraint or nil,
				defaultText = default ~= nil and default ~= "" and default or nil,
				pack = pack,
				const = isConst,
			}
		end
	end
	return generics, text:sub(close + 1)
end

---@param typeText string?
---@return string?
local function constraintOf(typeText)
	if not typeText then return nil end
	local value = trimText(typeText):gsub("^:%s*", "")
	return value ~= "" and value or nil
end

---@param annotation lye.doc.Annotation
---@return boolean
local function annotationOptional(annotation)
	local name = annotation.name
	local text = annotation.text
	if not name or not text then return false end
	local at = text:find(name, 1, true)
	return at ~= nil and text:sub(at + #name, at + #name) == "?"
end

--- The generics and the rest of a written type, or no generics when the block writes none.
---@param annotation lye.doc.Annotation
---@return lye.skeleton.Generic[]
---@return string
local function genericParts(annotation)
	local written = annotation.type
	if written == nil or written == "" then return {}, "" end
	return parseGenerics(written)
end

---@param annotation lye.doc.Annotation
---@param source string?
---@return lye.skeleton.Generic[]
---@return string[]
---@return integer[]
---@return integer[]
local function classShape(annotation, source)
	local generics, rest = genericParts(annotation)
	local parents, parentStarts, parentStops = {}, {}, {}
	rest = trimText(rest)
	if rest:sub(1, 1) == ":" then
		local cursor = annotation.typeStart or annotation.start
		for _, piece in ipairs(splitTopLevel(rest:sub(2), 44)) do
			local parent = trimText(piece)
			if parent ~= "" then
				local index = #parents + 1
				parents[index] = parent
				-- The parent is written in the annotation's type text, so its own span is a search
				-- from where the previous one ended. A duplicated parent name must not find the
				-- first one again.
				local at = source ~= nil and cursor ~= nil and source:find(parent, cursor, true)
				if at then
					parentStarts[index] = at
					parentStops[index] = at + #parent - 1
					cursor = at + #parent
				else
					parentStarts[index] = annotation.typeStart or annotation.start
					parentStops[index] = annotation.typeStop or annotation.stop
				end
			end
		end
	end
	return generics, parents, parentStarts, parentStops
end

---@param annotation lye.doc.Annotation
---@param source string
---@return string?
local function varargAnnotationType(annotation, source)
	if annotation.tag == "param" and annotation.name == nil and annotation.text then
		local trimmed = trimText(annotation.text)
		if trimmed:sub(1, 3) == "..." then return trimText(trimmed:sub(4)) end
	end
	local raw = source:sub(annotation.start, annotation.stop)
	local value = raw:match("@vararg%s+(.-)%s*$")
	return value and trimText(value) or nil
end

--- Split a written type list at top-level commas, so `local a, b` with
--- `---@type number, string` gives each name its own type. Brackets, generics, strings and
--- function types keep their commas inside one part.
---@param text string
---@return string[]
local function typeParts(text)
	local parts, depth, from = {}, 0, 1
	local quote = nil
	for at = 1, #text + 1 do
		local char = text:sub(at, at)
		if quote then
			if char == quote and text:sub(at - 1, at - 1) ~= "\\" then quote = nil end
		elseif char == '"' or char == "'" then quote = char
		elseif char == "<" or char == "{" or char == "(" or char == "[" then depth = depth + 1
		elseif char == ">" or char == "}" or char == ")" or char == "]" then depth = depth - 1
		elseif (char == "," or char == "") and depth == 0 then
			local part = text:sub(from, at - 1):gsub("^%s+", ""):gsub("%s+$", "")
			-- A function type's return list starts after `):`/`) ->`; commas there separate its
			-- results, not the values of a multi-target annotation, and run to the enclosing
			-- delimiter (the end of this part at depth 0).
			-- `fun(...)` is the written form; `fn(...)` and `function(...)` are accepted too.
			local isFunction = part:match("^fun%s*[%({<]") ~= nil
				or part:match("^fn%s*[%({<]") ~= nil
				or part:match("^function%s*[%({<]") ~= nil
			local returnsList = isFunction and (part:find("%)%s*:") ~= nil or part:find("%)%s*%-%>") ~= nil)
			if char == "," and returnsList then
				-- Keep the comma in this part.
			else
				if part ~= "" then parts[#parts + 1] = part end
				from = at + 1
			end
		end
	end
	return parts
end

---@param list lye.doc.Annotation[]
---@param first integer
---@param last integer
---@param source string
---@return lye.skeleton.Annotations
local function functionAnnotations(list, first, last, source)
	local params, returns, generics, overloads, operators = {}, {}, {}, {}, {}
	local returnSpans = {}
	local overloadSpans = {}
	local varargTypeText, predicate, functionTypeText = nil, nil, nil
	local deprecated, nodiscard, isAsync = false, false, false
	local guardParam, guardTruth = nil, nil
	local forward, moduleLoad, nonnil = nil, nil, nil
	for index = first, last do
		local annotation = list[index] --[[@as lye.doc.Annotation]]
		if annotation.tag == "param" then
			if annotation.name == "..." then
				varargTypeText = annotation.typeText or annotation.type
			elseif annotation.name then
				params[#params + 1] = {
					name = annotation.name, typeText = annotation.typeText or annotation.type,
					optional = annotationOptional(annotation), noescape = annotation.noescape or false,
					typeStart = annotation.typeStart or annotation.start,
					typeStop = annotation.typeStop or annotation.stop,
				}
			else
				local vararg = varargAnnotationType(annotation, source)
				if vararg then varargTypeText = vararg end
			end
		elseif annotation.tag == "unknown" then
			local vararg = varargAnnotationType(annotation, source)
			if vararg then varargTypeText = vararg end
		elseif annotation.tag == "return" then
			local written = trimText(annotation.type or "")
			local asserts, rest = false, written
			local withoutAssert = rest:match("^asserts%s+(.+)$")
			if withoutAssert then asserts = true; rest = withoutAssert end
			local name, typeText = rest:match("^([%w_%.]+)%s+is%s+(.+)$")
			if name then
				predicate = {
					name = name, typeText = trimText(typeText),
					negated = false, asserts = asserts,
				}
			elseif annotation.values then
				for _, value in ipairs(annotation.values) do
					returns[#returns + 1] = value
					returnSpans[#returnSpans + 1] = { start = annotation.typeStart or annotation.start,
						stop = annotation.typeStop or annotation.stop }
				end
			elseif annotation.type then
				returns[#returns + 1] = annotation.type
				returnSpans[#returnSpans + 1] = { start = annotation.typeStart or annotation.start,
					stop = annotation.typeStop or annotation.stop }
			end
		elseif annotation.tag == "generic" then
			local written = trimText(annotation.text or "")
			---@param piece string
			local function addGeneric(piece)
				local part = trimText(piece)
				if part == "" then return end
				local head, default = part:match("^(.-)%s*=%s*(.+)$")
				if head == nil then head = part else head = trimText(head) end
				local isConst
				head, isConst = constGeneric(head)
				local name, constraint = head:match("^([%w_%.%-]+)%s*:%s*(.-)%s*$")
				if not name then name = head end
				local bare, pack = genericName(name)
				generics[#generics + 1] = {
					name = bare,
					pack = pack,
					const = isConst,
					constraintText = constraint and constraint ~= "" and constraint or nil,
					defaultText = default and trimText(default) ~= "" and trimText(default) or nil,
				}
			end
			if written == "" then
				if annotation.name then
					local bare, pack = genericName(annotation.name)
					generics[#generics + 1] = {
						name = bare, pack = pack, constraintText = constraintOf(annotation.type),
					}
				end
			elseif not written:find(",", 1, true) then
				addGeneric(written)
			else
				for _, piece in ipairs(splitTopLevel(written, 44)) do addGeneric(piece) end
			end
		elseif annotation.tag == "overload" then
			overloads[#overloads + 1] = annotation.typeText or annotation.type or ""
			overloadSpans[#overloadSpans + 1] = { start = annotation.start, stop = annotation.stop }
		elseif annotation.tag == "type" then
			functionTypeText = annotation.typeText or annotation.type or annotation.text
		elseif annotation.tag == "deprecated" then
			deprecated = true
		elseif annotation.tag == "nodiscard" then
			nodiscard = true
		elseif annotation.tag == "async" then
			isAsync = true
		elseif annotation.tag == "guard" and annotation.name and annotation.guard ~= nil then
			guardParam = annotation.name
			guardTruth = annotation.guard
		elseif annotation.tag == "forward" then
			local written = trimText(annotation.text or "")
			if written ~= "" then forward = written end
		elseif annotation.tag == "module-load" and annotation.name then
			moduleLoad = annotation.name
		elseif annotation.tag == "nonnil" and annotation.name then
			nonnil = annotation.name
		elseif annotation.tag == "operator" then
			local written = trimText(annotation.typeText or annotation.type or annotation.text or "")
			local op, params, result = written:match("^([%w_]+)%s*%((.-)%)%s*:%s*(.+)$")
			if op then
				operators[#operators + 1] = {
					op = op, paramText = trimText(params or ""), typeText = trimText(result),
				}
			else
				local bare, value = written:match("^([%w_]+)%s*:%s*(.+)$")
				if bare then
					operators[#operators + 1] = { op = bare, paramText = "", typeText = trimText(value) }
				end
			end
		end
	end
	return shared.annotations({
		params = params, returns = returns, returnSpans = returnSpans,
		generics = generics, overloads = overloads, overloadSpans = overloadSpans,
		varargTypeText = varargTypeText, deprecated = deprecated, nodiscard = nodiscard,
		async = isAsync, typeText = functionTypeText, operators = operators, predicate = predicate,
		guardParam = guardParam, guardTruth = guardTruth,
		forward = forward, moduleLoad = moduleLoad, nonnil = nonnil,
	})
end

--- The `---@type` written after a statement on the same line. It is that statement's
--- annotation, not the block above the next declaration.
---@param list lye.doc.Annotation[]
---@param source string
---@param start integer the statement's first byte
---@return string?
local function trailingType(list, source, start)
	local count = #list
	if count == 0 then return nil end
	local after = count + 1
	if count <= 4 then
		if list[1].start > start then after = 1
		elseif count >= 2 and list[2].start > start then after = 2
		elseif count >= 3 and list[3].start > start then after = 3
		elseif count == 4 and list[4].start > start then after = 4
		end
	else
		local low, high = 1, count
		while low <= high do
			local middle = bit.rshift(low + high, 1)
			if (list[middle] --[[@as lye.doc.Annotation]]).start > start then after = middle; high = middle - 1
			else low = middle + 1 end
		end
	end
	if after <= #list then
		local annotation = list[after] --[[@as lye.doc.Annotation]]
		-- Same line: no newline between the statement's first byte and the annotation. The first
		-- newline at or after `start` answers that in one bounded scan, where counting the
		-- newlines of both source prefixes scanned the whole file per statement.
		local newline = source:find("\n", start, true)
		if annotation.tag == "type" and (newline == nil or newline >= annotation.start) then
			return annotation.typeText or annotation.type
		end
	end
end

---@param list lye.doc.Annotation[]
---@param first integer
---@param last integer
---@return string?
local function declarationType(list, first, last)
	if first > last then return nil end
	local annotation = list[first] --[[@as lye.doc.Annotation]]
	if annotation.tag == "type" then return annotation.typeText or annotation.type end
	if first + 1 <= last then
		annotation = list[first + 1] --[[@as lye.doc.Annotation]]
		if annotation.tag == "type" then return annotation.typeText or annotation.type end
	end
	if first + 2 <= last then
		annotation = list[first + 2] --[[@as lye.doc.Annotation]]
		if annotation.tag == "type" then return annotation.typeText or annotation.type end
	end
	if first + 3 <= last then
		for index = first + 3, last do
			annotation = list[index] --[[@as lye.doc.Annotation]]
			if annotation.tag == "type" then return annotation.typeText or annotation.type end
		end
	end
	return nil
end

annotations.isWhitespace = isWhitespace
annotations.hasBlankLine = hasBlankLine
annotations.isTrailingAnnotation = isTrailingAnnotation
annotations.annotationBlocks = annotationBlocks
annotations.blockAbove = blockAbove
annotations.trimText = trimText
annotations.splitTopLevel = splitTopLevel
annotations.genericName = genericName
annotations.parseGenerics = parseGenerics
annotations.constraintOf = constraintOf
annotations.annotationOptional = annotationOptional
annotations.genericParts = genericParts
annotations.classShape = classShape
annotations.varargAnnotationType = varargAnnotationType
annotations.typeParts = typeParts
annotations.functionAnnotations = functionAnnotations
annotations.trailingType = trailingType
annotations.declarationType = declarationType

return annotations
