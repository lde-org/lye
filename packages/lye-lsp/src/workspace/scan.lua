--[[
	The lexical scan behind the workspace index: every name a file writes, with enough context to
	say whether it is read as a field, declared, or written inside an annotation.

	The scan itself answers plain tables — methods, requires and the packed occurrence section the
	record holds. The packed section is `lye-lsp.workspace.occurrences`'s; this file only walks the
	tokens and annotations that make it.
]]

local lexer = require("lye-lexer")
local doc = require("lye-doc")
local occurrences = require("lye-lsp.workspace.occurrences")
local KIND = lexer.KIND

local scan = {}

---@param uri string
---@return string
function scan.pathOf(uri)
	return (uri:gsub("^file://", ""))
end

---@param path string
---@return string
function scan.uriOf(path)
	return path:sub(1, 7) == "file://" and path or ("file://" .. path)
end

---@param text string
---@return string
function scan.unquote(text)
	if #text < 2 then return text end
	local quote = text:sub(1, 1)
	if (quote ~= '"' and quote ~= "'") or text:sub(-1) ~= quote then return text end
	local body = text:sub(2, -2)
	local out = {}
	local index = 1
	while index <= #body do
		local char = body:sub(index, index)
		if char ~= "\\" then
			out[#out + 1] = char
			index += 1
		else
			local nextChar = body:sub(index + 1, index + 1)
			if nextChar == "n" then out[#out + 1] = "\n"; index += 2
			elseif nextChar == "t" then out[#out + 1] = "\t"; index += 2
			elseif nextChar == "r" then out[#out + 1] = "\r"; index += 2
			elseif nextChar == "a" then out[#out + 1] = "\a"; index += 2
			elseif nextChar == "b" then out[#out + 1] = "\b"; index += 2
			elseif nextChar == "f" then out[#out + 1] = "\f"; index += 2
			elseif nextChar == "v" then out[#out + 1] = "\v"; index += 2
			elseif nextChar == "x" then
				local hex = body:sub(index + 2, index + 3)
				local value = tonumber(hex, 16)
				if value then out[#out + 1] = string.char(value); index += 4
				else out[#out + 1] = nextChar; index += 2 end
			elseif nextChar:match("%d") then
				local digits = body:sub(index + 1, index + 3):match("^%d%d?%d?") or ""
				local value = tonumber(digits)
				if value and value <= 255 then out[#out + 1] = string.char(value); index += 1 + #digits
				else out[#out + 1] = nextChar; index += 2 end
			elseif nextChar == "z" then
				index += 2
				while (body:sub(index, index):match("%s")) do index += 1 end
			else
				out[#out + 1] = nextChar
				index += 2
			end
		end
	end
	return table.concat(out)
end

---@param tokens lye.lexer.Tokens
---@return lye.WorkspaceRequire[]
local function scanStructure(tokens)
	local arena, texts = tokens.arena, tokens.texts
	---@type lye.WorkspaceRequire[]
	local requires = {}
	for index = 1, tokens.count do
		local kind = arena[index].kind
		local text = texts[index] or ""
		if kind == KIND.string then
			-- `require("a.b")` and `require "a.b"`: the string is the module name, and a file rename
			-- is the one caller that needs every spelling of it.
			local previous = index - 1
			while previous >= 1 and arena[previous].kind == KIND.comment do previous -= 1 end
			local isRequire = previous >= 1 and texts[previous] == "require"
			if not isRequire and previous >= 2 and texts[previous] == "(" then
				local before = previous - 1
				while before >= 1 and arena[before].kind == KIND.comment do before -= 1 end
				isRequire = before >= 1 and texts[before] == "require"
			end
			if isRequire then
				requires[#requires + 1] = {
					value = scan.unquote(text), start = arena[index].start, stop = arena[index].stop,
				}
			end
		end
	end
	return requires
end

--- Scan one file: its packed occurrences and the requires it declares.
---@param source string
---@param tokens lye.lexer.Tokens
---@return { bytes: string, names: string, requires: lye.WorkspaceRequire[] }
function scan.read(source, tokens)
	local file = doc.parse(source, tokens)
	local requires = scanStructure(tokens)
	local bytes, names = occurrences.encode(tokens, file.annotations)
	return { bytes = bytes, names = names, requires = requires }
end

return scan
