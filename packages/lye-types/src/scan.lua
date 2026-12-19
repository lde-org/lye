--[[
	Scanning the text of a type: where it ends, where a top-level separator is, and where a
	signature's parameter list closes. These answer with strings and numbers and are shared by the
	parser and the signature reader.
]]

local operate = require("lye-types.operate")

---@param text string
---@return string
local function trim(text)
	if #text == 0 then return text end
	local first = text:find("[^ \t\n\v\f\r]")
	if first == nil then return "" end
	local last = text:match("^.*()[^ \t\n\v\f\r]")
	if last == nil then return "" end
	if first == 1 and last == #text then return text end
	return text:sub(first, last)
end

---@param piece string
---@return boolean
local function signatureReturnContinues(piece)
	local async = piece:match("^%s*async%s+")
	if async then piece = piece:sub(#async + 1) end
	if not (piece:match("^%s*fu?n%s*[%(<]") or piece:match("^%s*function%s*%(")) then return false end
	local openAt = piece:find("(", 1, true)
	if not openAt then return false end
	local depth, closeAt = 0, nil
	for index = openAt, #piece do
		local byte = piece:byte(index)
		if byte == 40 then depth = depth + 1
		elseif byte == 41 then
			depth = depth - 1
			if depth == 0 then closeAt = index break end
		end
	end
	if not closeAt then return false end
	local tail = piece:sub(closeAt + 1)
	return tail:match("^%s*[-:]?>") ~= nil or tail:match("^%s*:") ~= nil
end

local SPECIAL_SCAN = "[\\\"'`%(%)%{%}%[%]<>%,|]"
local DOUBLE_QUOTE_SCAN = "[\\\"]"
local SINGLE_QUOTE_SCAN = "['\\]"

---@param text string
---@param separator integer
---@return string[]
local function splitTopLevel(text, separator)
	local pattern = SPECIAL_SCAN
	if separator ~= 44 and separator ~= 124 then
		local escaped = string.char(separator):gsub("(%W)", "%%%1")
		pattern = SPECIAL_SCAN:sub(1, -2) .. escaped .. "]"
	end
	if text:find(pattern, 1) == nil then return { text } end
	local parts, depth, from = {}, 0, 1
	local quote, template = nil, false
	local at = 1
	while at <= #text do
		if template then
			local close = text:find("`", at, true)
			if close == nil then break end
			template = false
			at = close + 1
		elseif quote ~= nil then
			local close = text:find(quote == 34 and DOUBLE_QUOTE_SCAN or SINGLE_QUOTE_SCAN, at)
			if close == nil then break end
			if text:byte(close) == 92 then
				at = close + 2
			else
				quote = nil
				at = close + 1
			end
		else
			local nextAt = text:find(pattern, at)
			if nextAt == nil then break end
			local byte = text:byte(nextAt)
			if byte == 96 then template = true
			elseif byte == 34 or byte == 39 then quote = byte
			elseif byte == 40 or byte == 123 or byte == 60 or byte == 91 then depth = depth + 1
			elseif byte == 41 or byte == 125 or byte == 93 then
				if depth > 0 then depth = depth - 1 end
			elseif byte == 62 then
				-- The `>` of `->` is not a closing bracket.
				if text:byte(nextAt - 1) ~= 45 and depth > 0 then depth = depth - 1 end
			elseif byte == separator and depth == 0
				and not (separator == 124 and signatureReturnContinues(text:sub(from, nextAt - 1))) then
				parts[#parts + 1] = text:sub(from, nextAt - 1)
				from = nextAt + 1
			end
			at = nextAt + 1
		end
	end
	parts[#parts + 1] = text:sub(from)
	return parts
end

local CONTINUES = {
	["-"] = true, [":"] = true, ["|"] = true, [","] = true, ["&"] = true,
	["<"] = true, ["["] = true, ["{"] = true,
}

local COMPARISONS = { ["=="] = true, ["~="] = true, ["<="] = true, [">="] = true, ["<"] = true, [">"] = true }

--- The comparison operator at `at`, written with a space on each side: `A < B` is a comparison,
--- while `Box<A>` and `Map<K, V> | X` are brackets.
---@param text string
---@param at integer
---@return string?
local function comparisonAt(text, at)
	if text:byte(at - 1) ~= 32 then return nil end
	local two = text:sub(at, at + 1)
	if COMPARISONS[two] and text:byte(at + 2) == 32 then return two end
	local one = text:sub(at, at)
	if (one == "<" or one == ">") and text:byte(at + 1) == 32 then return one end
	return nil
end

---@param text string
---@return integer?
local function typeEndScan(text)
	local depth, template, quote = 0, false, nil
	local conditional = text:find("%f[%w_]extends%f[^%w_]") ~= nil
	local at = 1
	while at <= #text do
		local byte = text:byte(at)
		if template then
			if byte == 96 then template = false end
		elseif quote then
			if byte == 92 then at = at + 1
			elseif byte == quote then quote = nil end
		elseif byte == 96 then template = true
		elseif byte == 34 or byte == 39 then quote = byte
		else
			if byte == 45 and text:byte(at + 1) == 45 then return at - 1 end
			local comparison = comparisonAt(text, at)
			if comparison then
				-- The operator and its right operand belong to this type.
				at = at + #comparison
			elseif byte == 60 or byte == 123 or byte == 40 or byte == 91 then depth = depth + 1
			elseif byte == 62 then
				if text:byte(at - 1) ~= 45 then depth = depth - 1 end
			elseif byte == 125 or byte == 41 or byte == 93 then depth = depth - 1
			elseif byte == 32 and depth == 0 then
				local after = text:sub(at + 1):match("^(%S)")
				local before = text:sub(at - 1, at - 1)
				local rest = text:sub(at + 1)
				local left = text:sub(1, at - 1)
				local expression = rest:match("^%.%.%s") ~= nil or rest:match("^[%+%-%*/%%%^]%s") ~= nil
					or left:match("%s%.%.$") ~= nil or left:match("%s[%+%-%*/%%%^]$") ~= nil
					or comparisonAt(text, at + 1) ~= nil or left:match("%s[=~<>]=$") ~= nil
					or left:match("%s[<>]$") ~= nil
				local arrow = before == ">" and text:sub(at - 2, at - 1) == "->"
				-- A prefix operator's operand is part of the same type: `keyof T` is one type, not
				-- the bare name `keyof` followed by prose.
				local prefix = left:match("^%s*keyof$") ~= nil or left:match("^%s*typeof$") ~= nil
				if not (conditional or arrow or prefix or CONTINUES[before]
						or (after and CONTINUES[after]) or expression) then
					return at - 1
				end
			end
		end
		at = at + 1
	end
end

---@type table<string, integer|false>
local typeEnds = setmetatable({}, { __mode = "k" })

---@param text string
---@return integer?
local function typeEnd(text)
	local held = typeEnds[text]
	if held ~= nil then
		if held == false then return nil end
		return held
	end
	local stop = typeEndScan(text)
	typeEnds[text] = stop or false
	return stop
end

---@param text string
---@param st lye.types.Store
---@param resolve (fun(text: string, argTypes: integer[]?): integer?)?
---@return string[]
local function splitValues(text, st, resolve)
	local whole = text:gsub("^%s+", ""):gsub("%s+$", "")
	if whole:match("^fu?n%s*[%(<]") or whole:match("^function%s*%(") then
		if typeEnd(whole) == #whole then return { whole } end
		local open = whole:find("(", 1, true)
		local close
		if open then
			local depth = 0
			for at = open, #whole do
				local char = whole:sub(at, at)
				if char == "(" then depth = depth + 1
				elseif char == ")" then
					depth = depth - 1
					if depth == 0 then close = at break end
				end
			end
		end
		if close and whole:sub(close + 1):match("^%s*:") then return { whole } end
	end
	local values = {}
	for _, part in ipairs(splitTopLevel(text, 44)) do
		local trimmed = trim(part)
		if trimmed ~= "" then
			if trimmed:sub(1, 1) == "#" then break end
			---@type integer?
			local stop = typeEnd(trimmed)
			local value = trimmed
			local rest = ""
			if stop then
				local at = stop
				value = trim(trimmed:sub(1, at))
				rest = trim(trimmed:sub(at + 1))
			end
			local named = rest:match("^[%a_][%w_]*$") ~= nil
			local comment = rest:sub(1, 1) == "#"
			if #values > 0 and rest ~= "" and not named and not comment then break end
			if value ~= "" then values[#values + 1] = value end
			if comment or (rest ~= "" and not named) then break end
		end
	end
	if #values == 0 then return { text } end
	return values
end

---@param text string
---@return string? template
---@return string? extendsType
---@return string? checkType
---@return string? elseType
local function conditionalParts(text)
	local depth, extendsAt, extendsStop = 0, nil, nil
	local template, quote = false, nil
	for at = 1, #text do
		local char = text:sub(at, at)
		if template then
			if char == "`" then template = false end
		elseif quote then
			if char == "\\" then at = at + 1
			elseif char == quote then quote = nil end
		elseif char == "`" then template = true
		elseif char == '"' or char == "'" then quote = char
		elseif char == "<" or char == "{" or char == "(" or char == "[" then depth = depth + 1
		elseif char == ">" or char == "}" or char == ")" or char == "]" then depth = depth - 1
		elseif depth == 0 and text:sub(at, at + 8) == " extends " then
			extendsAt, extendsStop = at, at + 8
			break
		end
	end
	if not extendsAt or not extendsStop then return nil end
	local question, condDepth
	local at = extendsStop + 1
	while at <= #text do
		local char = text:sub(at, at)
		if template then
			if char == "`" then template = false end
		elseif quote then
			if char == "\\" then at = at + 1
			elseif char == quote then quote = nil end
		elseif char == "`" then template = true
		elseif char == '"' or char == "'" then quote = char
		elseif char == "<" or char == "{" or char == "(" or char == "[" then depth = depth + 1
		elseif char == ">" or char == "}" or char == ")" or char == "]" then depth = depth - 1
		elseif depth == 0 and char == "?" then
			question = at
			break
		end
		at = at + 1
	end
	if not question then return nil end
	local colon
	condDepth = 0
	at = question + 1
	while at <= #text do
		local char = text:sub(at, at)
		if template then
			if char == "`" then template = false end
		elseif quote then
			if char == "\\" then at = at + 1
			elseif char == quote then quote = nil end
		elseif char == "`" then template = true
		elseif char == '"' or char == "'" then quote = char
		elseif char == "<" or char == "{" or char == "(" or char == "[" then depth = depth + 1
		elseif char == ">" or char == "}" or char == ")" or char == "]" then depth = depth - 1
		elseif depth == 0 and char == "?" then
			local after = text:sub(at + 1):match("^%s*(.)")
			local before = text:sub(at - 1, at - 1)
			local optional = after == ":" or (before ~= " " and after ~= nil and after:match("[|%]%),}]"))
			if not optional then condDepth = condDepth + 1 end
		elseif depth == 0 and char == ":" then
			if condDepth == 0 then colon = at break end
			condDepth = condDepth - 1
		end
		at = at + 1
	end
	if not colon or not question or not extendsStop then return nil end
	return trim(text:sub(1, extendsAt - 1)),
		trim(text:sub(extendsStop + 1, question - 1)),
		trim(text:sub(question + 1, colon - 1)),
		trim(text:sub(colon + 1))
end

---@param text string
---@return string? base
---@return string? key
local function indexedParts(text)
	local depth, start, at = 0, nil, 1
	while at <= #text do
		local char = text:sub(at, at)
		if char == '"' or char == "'" then
			local quote, from = char, at
			at = at + 1
			while at <= #text do
				local held = text:sub(at, at)
				if held == "\\" then at = at + 2
				elseif held == quote then at = at + 1 break
				else at = at + 1 end
			end
			if from == 1 and at - 1 == #text then return nil, nil end
		elseif char == "[" then
			if depth == 0 then start = at end
			depth = depth + 1
			at = at + 1
		elseif char == "]" then
			if depth > 0 then
				depth = depth - 1
				if depth == 0 then
					if start and at == #text then return text:sub(1, start - 1), text:sub(start + 1, at - 1) end
					start = nil
				end
			end
			at = at + 1
		else
			at = at + 1
		end
	end
	return nil, nil
end

local EXPRESSION_PRECEDENCE = operate.EXPRESSION_PRECEDENCE
local RIGHT_ASSOCIATIVE = { [".."] = true, ["^"] = true }

---@param text string
---@return integer? at
---@return string? operator
local function expressionParts(text)
	local depth, bestAt, bestOp, bestPrecedence = 0, nil, nil, nil
	local at = 1
	while at <= #text do
		local char = text:sub(at, at)
		local comparison = depth == 0 and comparisonAt(text, at) or nil
		if char == '"' or char == "'" then
			local quote = char
			at = at + 1
			while at <= #text do
				local held = text:sub(at, at)
				if held == "\\" then at = at + 2
				elseif held == quote then at = at + 1 break
				else at = at + 1 end
			end
		elseif char == "`" then
			at = at + 1
			while at <= #text and text:sub(at, at) ~= "`" do at = at + 1 end
			at = at + 1
		elseif comparison then
			local precedence = EXPRESSION_PRECEDENCE[comparison]
			if bestAt == nil or precedence < bestPrecedence or (precedence == bestPrecedence and at > bestAt) then
				bestAt, bestOp, bestPrecedence = at, comparison, precedence
			end
			at = at + #comparison
		elseif char == "<" or char == "{" or char == "(" or char == "[" then
			depth = depth + 1
			at = at + 1
		elseif char == ">" or char == "}" or char == ")" or char == "]" then
			depth = depth - 1
			at = at + 1
		elseif depth == 0 then
			local op
			if text:sub(at, at + 1) == ".." and text:sub(at + 2, at + 2) ~= "." then op = ".."
			elseif char == "+" or char == "-" or char == "*" or char == "/" or char == "%" or char == "^" then
				op = char
			end
			if op then
				local partOfName = false
				if op == "-" then
					local previous = text:sub(at - 1, at - 1)
					local following = text:sub(at + 1, at + 1)
					if previous ~= "" and following ~= "" and previous ~= " " and following ~= " "
						and (previous:match("[%a_]") or following:match("[%a_]")) then
						partOfName = true
					end
				end
				local before = text:sub(1, at - 1)
				local left = before:gsub("%s+$", "")
				local right = text:sub(at + #op):gsub("^%s+", "")
				local unary = op == "-" and (left == "" or left:sub(-1):match("[%(,%+%-%*/%%%^%.,<>=]") ~= nil)
				if not partOfName and not unary and left ~= "" and right ~= ""
					and not (op == "-" and text:sub(at + 1, at + 1) == ">") then
					local precedence = EXPRESSION_PRECEDENCE[op]
					local take = bestAt == nil or precedence < bestPrecedence
					if not take and precedence == bestPrecedence then
						if RIGHT_ASSOCIATIVE[op] then take = at < bestAt else take = at > bestAt end
					end
					if take then bestAt, bestOp, bestPrecedence = at, op, precedence end
				end
				at = at + #op
			else
				at = at + 1
			end
		else
			at = at + 1
		end
	end
	return bestAt, bestOp
end

---@param text string
---@return string? key
---@return string? source
---@return string? value
local function mappedParts(text)
	local key, from = text:match("^{%s*%[%s*([%w_]+)%s+in%s+()")
	if not key then return nil end
	local depth, close = 0, nil
	local at = from
	while at <= #text do
		local char = text:sub(at, at)
		if char == "[" then depth = depth + 1
		elseif char == "]" then
			if depth == 0 then close = at break end
			depth = depth - 1
		end
		at = at + 1
	end
	if not close then return nil end
	local source = trim(text:sub(from, close - 1))
	local value = text:sub(close + 1):match("^%s*:?%s*(.-)%s*}$")
	if not value then return nil end
	return key, source, value
end

---@param text string
---@return string
local function quotedText(text)
	if not text:find('"', 1, true) then return '"' .. text .. '"' end
	if not text:find("'", 1, true) then return "'" .. text .. "'" end
	return '"' .. (text:gsub('"', '\\"')) .. '"'
end

---@param text string?
---@param st lye.types.Store
---@param resolve (fun(text: string, argTypes: integer[]?): integer?)?
---@return integer?

return {
	trim = trim,
	signatureReturnContinues = signatureReturnContinues,
	splitTopLevel = splitTopLevel,
	typeEnd = typeEnd,
	splitValues = splitValues,
	conditionalParts = conditionalParts,
	indexedParts = indexedParts,
	expressionParts = expressionParts,
	mappedParts = mappedParts,
	quotedText = quotedText,
}
