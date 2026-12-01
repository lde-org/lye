--[[
	The text a string literal holds, with the quotes removed.

	Escapes stay as written: decoding them needs an unescaper, and every reader so far compares
	plain names.
]]

---@param text string the literal as written, quotes included
---@return string
local function stringValue(text)
	local quote = text:sub(1, 1)
	if quote == '"' or quote == "'" then return text:sub(2, -2) end
	local level = text:match("^%[(=*)%[")
	if level then return text:sub(#level + 3, -(#level + 3)) end
	return text
end

return stringValue
