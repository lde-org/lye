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

--- The name chain ending at `index`, read backwards over `.` and `:` separators. The owner is
--- every part but the last and the method is the last.
---@param tokens lye.lexer.Tokens
---@param index integer the last name token
---@return string? owner
---@return string? name
---@return integer start
---@return boolean isMethod
local function chainAt(tokens, index)
	local arena, texts = tokens.arena, tokens.texts
	local parts, start, isMethod = {}, nil, false
	local at = index
	while at >= 1 do
		if at < index then
			local separator = texts[at + 1]
			if separator == ":" then isMethod = true
			elseif separator ~= "." then break end
		end
		if arena[at].kind ~= KIND.name then break end
		table.insert(parts, 1, texts[at])
		start = arena[at].start
		-- Step over the separator before this name, if there is one.
		if at >= 2 and (texts[at - 1] == "." or texts[at - 1] == ":") then at -= 2
		else break end
	end
	if #parts < 2 then return nil, nil, index, false end
	local name = parts[#parts]
	table.remove(parts)
	return table.concat(parts, "."), name, start, isMethod
end

---@param tokens lye.lexer.Tokens
---@return lye.WorkspaceMethod[]
---@return lye.WorkspaceRequire[]
local function scanStructure(tokens)
	local arena, texts = tokens.arena, tokens.texts
	local methods = {}
	local requires = {}
	---@param occurrence lye.WorkspaceMethod
	local function addMethod(occurrence)
		-- A declaration is one place; a file that mentions the same method twice still has one
		-- declaration of it.
		for _, held in ipairs(methods) do
			if held.owner == occurrence.owner and held.name == occurrence.name
			and held.start == occurrence.start then return end
		end
		methods[#methods + 1] = occurrence
	end

	for index = 1, tokens.count do
		local kind = arena[index].kind
		local text = texts[index]
		if kind == KIND.keyword and text == "function" then
			-- `function Owner:method(`. The next name starts the chain, and the `(` ends it.
			local nextIndex = index + 1
			while nextIndex <= tokens.count and arena[nextIndex].kind == KIND.comment do nextIndex += 1 end
			if nextIndex <= tokens.count and arena[nextIndex].kind == KIND.name then
				local last = nextIndex
				while last <= tokens.count do
					local after = last + 1
					while after <= tokens.count and arena[after].kind == KIND.comment do after += 1 end
					if after <= tokens.count and (texts[after] == "." or texts[after] == ":") then
						local nameAt = after + 1
						while nameAt <= tokens.count and arena[nameAt].kind == KIND.comment do nameAt += 1 end
						if nameAt <= tokens.count and arena[nameAt].kind == KIND.name then last = nameAt
						else break end
					else
						break
					end
				end
				local owner, name, start, isMethod = chainAt(tokens, last)
				if owner and name then
					addMethod({ owner = owner, name = name, start = start, stop = arena[last].stop, isMethod = isMethod })
				end
			end
		elseif kind == KIND.name and text ~= nil then
			-- `Owner:method = function` and `Owner.method = function`, the assignment spelling.
			local equal = index + 1
			while equal <= tokens.count and arena[equal].kind == KIND.comment do equal += 1 end
			if equal <= tokens.count and texts[equal] == "=" then
				local functionIndex = equal + 1
				while functionIndex <= tokens.count and arena[functionIndex].kind == KIND.comment do functionIndex += 1 end
				if functionIndex <= tokens.count and arena[functionIndex].kind == KIND.keyword
				and texts[functionIndex] == "function" then
					local owner, name, start, isMethod = chainAt(tokens, index)
					if owner and name then
						addMethod({ owner = owner, name = name, start = start, stop = arena[index].stop, isMethod = isMethod })
					end
				end
			end
		elseif kind == KIND.string then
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
	return methods, requires
end

--- The class each table of a file declares: `---@class pkg.Thing` over `local Thing = {}` makes
--- `function Thing:grow` a method of `pkg.Thing`, and that is the name a class type is looked up
--- by in another file.
---@param source string
---@param annotations lye.doc.Annotation[]
local function classOfTable(source, annotations)
	local out = {}
	for _, annotation in ipairs(annotations or {}) do
		if annotation.tag == "class" then
			local className = (annotation.text or annotation.name or ""):match("^([^%s:<]+)")
			local rest = source:sub(annotation.stop + 1)
			for line in rest:gmatch("([^\n]*)\n") do
				if not line:match("^%s*$") and not line:match("^%s*%-%-") then
					local global = line:match("^%s*([%w_%.]+)%s*=%s*{%s*}%s*$")
					local localName = line:match("^%s*local%s+([%w_%.]+)%s*=%s*{%s*}%s*$")
					if className and (global or localName) then
						out[global or localName] = className
					end
					break
				end
			end
		end
	end
	return out
end

--- Scan one file: its packed occurrences, and the methods and requires it declares.
---@param source string
---@param tokens lye.lexer.Tokens
---@return { bytes: string, names: string, methods: lye.WorkspaceMethod[], requires: lye.WorkspaceRequire[] }
function scan.read(source, tokens)
	local file = doc.parse(source, tokens)
	local classOf = classOfTable(source, file.annotations)
	local methods, requires = scanStructure(tokens)
	for _, method in ipairs(methods) do method.class = classOf[method.owner] end
	local bytes, names = occurrences.encode(tokens, file.annotations)
	return { bytes = bytes, names = names, methods = methods, requires = requires }
end

return scan
