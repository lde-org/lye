--[[
	The entries of a C enum's Lua table, with comments removed and top-level commas split, and
	the literal values an `---@enum` annotation names.
]]

local number = require("lye-lexer.number")

local enums = {}

---@param body string
---@return string[]
local function entries(body)
	local cleaned, index = {}, 1
	while index <= #body do
		local char = body:sub(index, index)
		if char == "'" or char == '"' then
			local quote = char
			cleaned[#cleaned + 1] = char
			index = index + 1
			while index <= #body do
				local quoted = body:sub(index, index)
				cleaned[#cleaned + 1] = quoted
				if quoted == "\\" then
					cleaned[#cleaned + 1] = body:sub(index + 1, index + 1)
					index = index + 2
				elseif quoted == quote then
					index = index + 1
					break
				else
					index = index + 1
				end
			end
		elseif char == "-" and body:sub(index + 1, index + 1) == "-" then
			local newline = body:find("\n", index + 2, true)
			index = newline and newline + 1 or #body + 1
		else
			cleaned[#cleaned + 1] = char
			index = index + 1
		end
	end
	local text = table.concat(cleaned)
	local result, from, depth, quote = {}, 1, 0, nil
	for at = 1, #text + 1 do
		local char = text:sub(at, at)
		if quote then
			if char == "\\" then
				quote = quote
			end
		end
		if not quote then
			if char == "'" or char == '"' then quote = char
			elseif char == "{" or char == "(" or char == "[" then depth = depth + 1
			elseif char == "}" or char == ")" or char == "]" then depth = depth - 1
			elseif (char == "," or char == "") and depth == 0 then
				local entry = text:sub(from, at - 1):match("^%s*(.-)%s*$") or ""
				if entry ~= "" then result[#result + 1] = entry end
				from = at + 1
			end
		elseif char == quote and text:sub(at - 1, at - 1) ~= "\\" then
			quote = nil
		end
	end
	return result
end

---@param written string?
---@return string?
local function literalValue(written)
	if written == nil then return nil end
	written = written:match("^%s*(.-)%s*$") or written
	if written == "" then return nil end
	local numeric, numericSuffix = number.parse(written)
	if numeric ~= nil or numericSuffix ~= nil
		or written:match('^".*"$') or written:match("^'.*'$") then
		return written
	end
	return nil
end

--- Parse the table starting at `open`. Returns the `|`-joined literal union the annotation
--- names and the key -> literal map for its fields.
---@param source string
---@param open integer
---@return string? values
---@return table<string, string>? fields
function enums.parse(source, open)
	if not source or not open then return nil, nil end
	local depth, index, close = 0, open, nil
	while index <= #source do
		local char = source:sub(index, index)
		if char == "{" then
			depth = depth + 1
		elseif char == "}" then
			depth = depth - 1
			if depth == 0 then close = index; break end
		end
		index = index + 1
	end
	if not close then return nil, nil end
	local values, seen, fields = {}, {}, nil
	for _, entry in ipairs(entries(source:sub(open + 1, close - 1))) do
		local written = entry:match("=%s*([^,}]+)") or entry
		local literal = literalValue(written)
		if literal ~= nil and not seen[literal] then
			seen[literal] = true
			values[#values + 1] = literal
		end
		local key, value = entry:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
		if key ~= nil and value ~= nil and literalValue(value) ~= nil then
			fields = fields or {}
			fields[key] = value
		end
	end
	return #values > 0 and table.concat(values, "|") or nil, fields
end

return enums
