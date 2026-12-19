--[[
	Text helpers shared by annotation parsing: splitting comma lists outside brackets and
	finding where a written type ends before a description.
]]

local textLib = {}

local CONTINUES = {
	["-"] = true, [":"] = true, ["|"] = true, [","] = true, ["&"] = true,
	["<"] = true, ["["] = true, ["{"] = true,
}

---@param piece string
---@return boolean
local function signatureReturnContinues(piece)
	local async = piece:match("^%s*async%s+")
	if async then
		piece = piece:sub(#async + 1)
	end
	if not (piece:match("^%s*fu?n%s*[%(<]") or piece:match("^%s*function%s*%(")) then
		return false
	end
	local openAt = piece:find("(", 1, true)
	if not openAt then return false end
	local depth, closeAt = 0, nil
	for index = openAt, #piece do
		local byte = piece:byte(index)
		if byte == 40 then
			depth += 1
		elseif byte == 41 then
			depth -= 1
			if depth == 0 then closeAt = index break end
		end
	end
	if not closeAt then return false end
	local tail = piece:sub(closeAt + 1)
	return tail:match("^%s*[-:]?>") ~= nil or tail:match("^%s*:") ~= nil
end

---@param source string
---@param separator integer
---@return string[]
local function splitTopLevel(source, separator)
	local parts, depth, from = {}, 0, 1
	local quote, template = nil, false
	local at = 1
	while at <= #source do
		local byte = source:byte(at)
		if template then
			if byte == 96 then template = false end
		elseif quote ~= nil then
			if byte == 92 then at += 1
			elseif byte == quote then quote = nil end
		elseif byte == 96 then template = true
		elseif byte == 34 or byte == 39 then quote = byte
		elseif byte == 40 or byte == 123 or byte == 60 or byte == 91 then
			depth += 1
		elseif byte == 41 or byte == 125 or byte == 62 or byte == 93 then
			if depth > 0 then depth -= 1 end
		elseif byte == separator and depth == 0
		and not (separator == 124 and signatureReturnContinues(source:sub(from, at - 1))) then
			parts[#parts + 1] = source:sub(from, at - 1)
			from = at + 1
		end
		at += 1
	end
	parts[#parts + 1] = source:sub(from)
	return parts
end

---@param source string
---@param separator integer
---@return string[]
function textLib.splitAt(source, separator)
	return splitTopLevel(source, separator)
end

local COMPARISONS = { ["=="] = true, ["~="] = true, ["<="] = true, [">="] = true }

--- The comparison operator at `at`, written with a space on each side: `A < B` is a comparison,
--- while `Box<A>` and `Map<K, V> | X` are brackets. Mirrors lye-types' scanner.
---@param source string
---@param at integer
---@return string?
local function comparisonAt(source, at)
	if source:byte(at - 1) ~= 32 then return nil end
	local two = source:sub(at, at + 1)
	if COMPARISONS[two] and source:byte(at + 2) == 32 then return two end
	local one = source:sub(at, at)
	if (one == "<" or one == ">") and source:byte(at + 1) == 32 then return one end
	return nil
end

textLib.comparisonAt = comparisonAt

---@param source string
---@return integer?
function textLib.typeEndScan(source)
	local depth, template, quote = 0, false, nil
	local conditional = source:find("%f[%w_]extends%f[^%w_]") ~= nil
	local at = 1
	while at <= #source do
		local char = source:sub(at, at)
		if template then
			if char == "`" then template = false end
		elseif quote then
			if char == "\\" then at += 1
			elseif char == quote then quote = nil end
		elseif char == "`" then
			template = true
		elseif char == '"' or char == "'" then
			quote = char
		else
			if char == "-" and source:sub(at + 1, at + 1) == "-" then return at - 1 end
			local comparison = comparisonAt(source, at)
			if comparison then
				-- The operator and its right operand belong to this type.
				at += #comparison
			elseif char == "<" or char == "{" or char == "(" or char == "[" then
				depth += 1
			elseif char == ">" or char == "}" or char == ")" or char == "]" then
				depth -= 1
			elseif char == " " and depth == 0 then
				local after = source:sub(at + 1):match("^(%S)")
				local before = source:sub(at - 1, at - 1)
				local rest = source:sub(at + 1)
				local left = source:sub(1, at - 1)
				local expression = rest:match("^%.%.%s") ~= nil or rest:match("^[%+%-%*/%%%^]%s") ~= nil
					or left:match("%s%.%.$") ~= nil or left:match("%s[%+%-%*/%%%^]$") ~= nil
					or comparisonAt(source, at + 1) ~= nil
				if not (conditional or CONTINUES[before] or (after and CONTINUES[after]) or expression) then
					return at - 1
				end
			end
		end
		at += 1
	end
end

---@type table<string, false|integer>
local typeEnds = setmetatable({}, { __mode = "k" })

---@param source string
---@return integer?
function textLib.typeEnd(source)
	local held = typeEnds[source]
	if held ~= nil then
		if held == false then return nil end
		return held
	end
	local stop = textLib.typeEndScan(source)
	typeEnds[source] = stop or false
	return stop
end

---@class lye.doc.ValuePart
---@field value string the type text
---@field from integer first byte of the type in the source text
---@field to integer last byte of the type
---@field name string? the name written after the type
---@field nameFrom integer? first byte of the name
---@field nameTo integer? last byte of the name

---@class lye.doc.Trimmed
---@field from integer
---@field to integer
---@field value string

---@param source string
---@param from integer
---@param to integer
---@return lye.doc.Trimmed?
function textLib.trimBounds(source, from, to)
	local slice = source:sub(from, to)
	local lead = #(slice:match("^%s*") or "")
	local trail = #(slice:match("%s*$") or "")
	local first, last = from + lead, to - trail
	if first > last then return nil end
	return { from = first, to = last, value = slice:sub(lead + 1, #slice - trail) }
end

---@class lye.doc.Range
---@field from integer
---@field to integer

---@param source string
---@param separator integer
---@return lye.doc.Range[]
function textLib.splitRanges(source, separator)
	local ranges = {}
	local depth, quote, template, from = 0, nil, false, 1
	local at = 1
	while at <= #source do
		local byte = source:byte(at)
		if template then
			if byte == 96 then template = false end
		elseif quote ~= nil then
			if byte == 92 then at += 1
			elseif byte == quote then quote = nil end
		elseif byte == 96 then
			template = true
		elseif byte == 34 or byte == 39 then
			quote = byte
		elseif byte == 40 or byte == 123 or byte == 60 or byte == 91 then
			depth += 1
		elseif byte == 41 or byte == 125 or byte == 62 or byte == 93 then
			if depth > 0 then depth -= 1 end
		elseif byte == separator and depth == 0 then
			ranges[#ranges + 1] = { from = from, to = at - 1 }
			from = at + 1
		end
		at += 1
	end
	ranges[#ranges + 1] = { from = from, to = #source }
	return ranges
end

---@param source string
---@return lye.doc.ValuePart[]
function textLib.splitValueParts(source)
	local whole = textLib.trimBounds(source, 1, #source)
	if not whole then return { { value = source, from = 1, to = #source } } end
	if whole.value:match("^fu?n%s*[%(<]") or whole.value:match("^function%s*%(") then
		if textLib.typeEnd(whole.value) == #whole.value then
			return { { value = whole.value, from = whole.from, to = whole.to } }
		end
		local open = whole.value:find("(", 1, true)
		local close
		if open then
			local depth = 0
			for at = open, #whole.value do
				local char = whole.value:sub(at, at)
				if char == "(" then
					depth += 1
				elseif char == ")" then
					depth -= 1
					if depth == 0 then close = at break end
				end
			end
		end
		if close and whole.value:sub(close + 1):match("^%s*:") then
			return { { value = whole.value, from = whole.from, to = whole.to } }
		end
	end
	---@type lye.doc.ValuePart[]
	local parts = {}
	for _, range in ipairs(textLib.splitRanges(source, 44)) do
		local trimmed = textLib.trimBounds(source, range.from, range.to)
		if trimmed then
			if trimmed.value:sub(1, 1) == "#" then break end
			local stop = textLib.typeEnd(trimmed.value)
			local raw = stop and trimmed.value:sub(1, stop) or trimmed.value
			local value = textLib.trimBounds(raw, 1, #raw)
			local rest, lead = "", 0
			if stop then
				local after = trimmed.value:sub(stop + 1)
				lead = #(after:match("^%s*") or "")
				rest = after:sub(lead + 1)
			end
			local named = rest:match("^[%a_][%w_]*$") ~= nil
			local comment = rest:sub(1, 1) == "#"
			if #parts > 0 and rest ~= "" and not named and not comment then break end
			if value and value.value ~= "" then
				local part = {
					value = value.value,
					from = trimmed.from + value.from - 1,
					to = trimmed.from + value.to - 1,
				}
				if named then
					assert(stop)
					part.name = rest
					part.nameFrom = trimmed.from + stop + lead
					part.nameTo = part.nameFrom + #rest - 1
				end
				parts[#parts + 1] = part
			end
			if comment or (rest ~= "" and not named) then break end
		end
	end
	if #parts == 0 then return { { value = source, from = 1, to = #source } } end
	return parts
end

---@param source string
---@return string[]
function textLib.splitValues(source)
	local values = {}
	for index, part in ipairs(textLib.splitValueParts(source)) do values[index] = part.value end
	return values
end

return textLib
