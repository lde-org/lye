--[[
	Annotation type text: string -> type id.

	The grammar is LuaLS's type expression language, ported from `lye-doc.type`: unions split at
	bars, intersections bind tighter, `fn(...) -> ...` is a signature, `{ ... }` is a shape or a
	mapped type, and `T[K]`, `keyof T`, template literals and conditionals are type operations.
	Prose after a type is cut where the type ends, so `---@param x string the name` reads `string`.

	`resolve` is the only way a name becomes a declared class or alias; without one a name is an
	unresolved `extern`, which is what keeps a generic variable a variable.
]]

local kind = require("lye-types.kind")
local store = require("lye-types.store")
local scan = require("lye-types.scan")
local parsefn = require("lye-types.parsefn")
local number = require("lye-lexer.number")

local KIND = kind.KIND
local SIMPLE = kind.SIMPLE
local FLAG = kind.FLAG

local Methods = store.Methods
local kindOf = store.kindOf
local fieldCount = store.fieldCount
local fieldNameAt = store.fieldNameAt
local fieldTypeAt = store.fieldTypeAt
local indexOf = store.indexOf

local trim = scan.trim
local splitTopLevel = scan.splitTopLevel
local typeEnd = scan.typeEnd
local conditionalParts = scan.conditionalParts
local indexedParts = scan.indexedParts
local expressionParts = scan.expressionParts
local mappedParts = scan.mappedParts
local quotedText = scan.quotedText
local parseFn = parsefn.parseFn
local hasReturn = parsefn.hasReturn

local parse = {}

local invalidTotalKeys = {}

--- Whether a key type is (or transparently aliases) a `---@opaque` nominal type.
---@param st lye.types.Store
---@param id integer
---@return boolean
local function isOpaqueKey(st, id)
	if id == 0 then return false end
	for _ = 1, 16 do
		if kindOf(st, id) ~= KIND.alias then return false end
		if store.hasFlag(st, id, FLAG.OPAQUE) then return true end
		local body = st:aliasBody(id)
		if body == nil or body == 0 or body == id then return false end
		id = body
	end
	return false
end
parse.isOpaqueKey = isOpaqueKey

---@return string[]
function parse.takeInvalidTotalKeys()
	local out = invalidTotalKeys
	invalidTotalKeys = {}
	return out
end

---@return nil
function parse.clearInvalidTotalKeys()
	for index = #invalidTotalKeys, 1, -1 do invalidTotalKeys[index] = nil end
end

local mappedKeyVar, mappedStore, mappedResolve
-- `infer R` inside a conditional's extends clause is scoped to the true branch, including the
-- conditionals nested there. The scopes are module-level scratch so a nested conditional pushes
-- and pops without a closure per parse.
local conditionalInferStack, conditionalInferCount = {}, 0
---@type (fun(text: string, argTypes: integer[]?): integer?)?
local conditionalResolve

---@param text string
---@param argTypes integer[]?
---@return integer?
local function inferName(text, argTypes)
	local name = trim(text)
	for index = conditionalInferCount, 1, -1 do
		local held = conditionalInferStack[index][name]
		if held ~= nil then return held end
	end
	-- A nested conditional inside a true branch is parsed with this resolver itself as the outer
	-- one; falling back to it would recurse forever for a name no `infer` binds.
	if conditionalResolve and conditionalResolve ~= inferName then
		return conditionalResolve(text, argTypes)
	end
	return nil
end

---@param text string
---@param argTypes integer[]?
---@return integer?
local function mappedName(text, argTypes)
	if mappedStore and text == mappedKeyVar then return mappedStore:extern(text) end
	if mappedResolve and mappedResolve ~= mappedName then return mappedResolve(text, argTypes) end
	return nil
end

---@param fields table<string, integer>
---@return integer
local function nextIndex(fields)
	local at = 1
	while fields[tostring(at)] ~= nil do at = at + 1 end
	return at
end

---@param st lye.types.Store
---@param text string
---@param resolve (fun(text: string, argTypes: integer[]?): integer?)?
---@return integer?
function parse.parse(st, text, resolve)
	local trimmed = trim(text or "")
	if trimmed == "" then return nil end
	-- A `---|` member of an alias may mark the union's default with a leading `>`. The marker is
	-- the documentation's, not the type's, so it is stripped before anything reads the text.
	if trimmed:sub(1, 1) == ">" then
		trimmed = trim(trimmed:sub(2))
		if trimmed == "" then return nil end
	end
	local inferred = trimmed:match("^infer%s+([%w_%.]+)$")
	if inferred then return st:infer(inferred) end

	if not trimmed:match("^%-?%d") and trimmed:match("^[%w_%.%-%*]+$") then
		-- `A...` names a pack variable where a vararg, a spread return or a pack type argument
		-- takes the whole list; the variable is the row, and the position says it repeats.
		if #trimmed > 3 and trimmed:sub(-3) == "..." then return parse.parse(st, trimmed:sub(1, -4), resolve) end
		if trimmed == "true" then return st:booleanLiteral(true) end
		if trimmed == "false" then return st:booleanLiteral(false) end
		if trimmed == "integer" then return st:integerType() end
		if trimmed == "never" then return st:neverType() end
		if trimmed == "table" then return st.looseTableId end
		if trimmed == "function" then return st.functionId end
		if SIMPLE[trimmed] then return st:primitive(trimmed) end
		if resolve then
			local declared = resolve(trimmed)
			if declared then return declared end
		end
		return st:extern(trimmed)
	end

	local shaped = trimmed
	local asyncPrefix = ""
	if trimmed:sub(1, 6) == "async " then shaped = trimmed:sub(7); asyncPrefix = "async " end
	---@type integer?
	local stop = typeEnd(shaped)
	if stop then
		local at = stop
		shaped = shaped:sub(1, at):gsub("%s+$", "")
		-- Prose after the type (`# Reads a line.`) ends it here, before any literal, shape or
		-- signature is read: the quote branch below matches the whole string otherwise, so a
		-- string literal followed by a comment read as an unresolved name.
		trimmed = asyncPrefix .. shaped
	end
	if shaped:sub(1, 2) == "fn" or shaped:sub(1, 3) == "fun" or shaped:find("->", 1, true) then
		if hasReturn(shaped) then
			local signature = parseFn(shaped, st, resolve)
			if signature then return signature end
		end
	end

	local checkText, extendsText, thenText, elseText
	if trimmed:find("%f[%w_]extends%f[^%w_]") then
		checkText, extendsText, thenText, elseText = conditionalParts(trimmed)
	end
	if checkText and extendsText and thenText and elseText then
		local check = parse.parse(st, checkText, resolve)
		local wanted = parse.parse(st, extendsText, resolve)
		local savedResolve = conditionalResolve
		local inferred
		for name in extendsText:gmatch("infer%s+([%w_]+)") do
			inferred = inferred or {}
			inferred[name] = st:infer(name)
		end
		if inferred then
			conditionalInferCount = conditionalInferCount + 1
			conditionalInferStack[conditionalInferCount] = inferred
		end
		if resolve ~= inferName then conditionalResolve = resolve end
		local thenType = parse.parse(st, thenText, inferred and inferName or resolve)
		if inferred then
			conditionalInferStack[conditionalInferCount] = nil
			conditionalInferCount = conditionalInferCount - 1
		end
		conditionalResolve = savedResolve
		local elseType = parse.parse(st, elseText, resolve)
		if check and wanted and thenType and elseType then
			return st:conditional(check, wanted, thenType, elseType)
		end
	end

	local members = splitTopLevel(trimmed, 124)
	if #members > 1 then
		local parsed = {}
		for _, member in ipairs(members) do
			local one = parse.parse(st, member, resolve)
			if one then parsed[#parsed + 1] = one end
		end
		return #parsed > 0 and st:union(parsed, #(parsed)) or nil
	end

	local parts = splitTopLevel(trimmed, 38)
	if #parts > 1 then
		local parsed = {}
		for _, part in ipairs(parts) do
			local one = parse.parse(st, part, resolve)
			if one then parsed[#parsed + 1] = one end
		end
		return #parsed > 0 and st:intersection(parsed, #(parsed)) or nil
	end

	if trimmed:sub(1, 6) == "async " then return parse.parse(st, trimmed:sub(7), resolve) end

	local keysOf = trimmed:match("^keyof%s+(.+)$")
	if keysOf then
		local operand = parse.parse(st, keysOf, resolve)
		return operand and st:keyof(operand) or nil
	end

	if trimmed:sub(1, 1) == "`" and trimmed:sub(-1) == "`" then
		local content = trimmed:sub(2, -2)
		local partsList, at = {}, 1
		while true do
			local open, close = content:find("%${", at)
			if not open or not close then
				partsList[#partsList + 1] = content:sub(at)
				break
			end
			partsList[#partsList + 1] = content:sub(at, open - 1)
			local depth, stopAt = 1, close + 1
			while stopAt <= #content and depth > 0 do
				local char = content:sub(stopAt, stopAt)
				if char == "{" then depth = depth + 1
				elseif char == "}" then depth = depth - 1 end
				stopAt = stopAt + 1
			end
			if depth > 0 then
				partsList[#partsList + 1] = content:sub(open)
				break
			end
			local inner = parse.parse(st, content:sub(close + 1, stopAt - 2), resolve)
			if inner then partsList[#partsList + 1] = inner end
			at = stopAt
		end
		while #partsList > 0 and partsList[#partsList] == "" do table.remove(partsList) end
		return st:template(partsList)
	end

	if trimmed:sub(1, 1) == "(" then
		local depth = 0
		for index = 1, #trimmed do
			local char = trimmed:sub(index, index)
			if char == "(" then depth = depth + 1
			elseif char == ")" then
				depth = depth - 1
				if depth == 0 then
					if index == #trimmed then return parse.parse(st, trimmed:sub(2, -2), resolve) end
					break
				end
			end
		end
	end

	local first = trimmed:sub(1, 1)
	if first == '"' or first == "'" then
		-- The literal's own closing quote must end the text: `"a" == "b"` is two literals.
		local close = 2
		while close <= #trimmed and trimmed:sub(close, close) ~= first do
			close = close + (trimmed:sub(close, close) == "\\" and 2 or 1)
		end
		if #trimmed >= 2 and close == #trimmed then
			local inner = trimmed:sub(2, -2)
			inner = inner:gsub("\\n", "\n"):gsub("\\t", "\t"):gsub("\\r", "\r")
				:gsub("\\\"", '"'):gsub("\\'", "'"):gsub("\\\\", "\\")
			return st:stringLiteral(inner)
		end
	end

	---@type integer?
	local stopAt = typeEnd(trimmed)
	if stopAt then
		local at = stopAt
		trimmed = trimmed:sub(1, at):gsub("%s+$", "")
	end

	if trimmed:sub(1, 1) == "#" then
		local operand = parse.parse(st, trimmed:sub(2), resolve)
		if operand then return st:length(operand) end
	end

	local opAt, op
	if trimmed:find("[%+%-%*/%%%^]") or trimmed:find("%.%.") or trimmed:find(" [=~<>]=? ") then
		opAt, op = expressionParts(trimmed)
	end
	if opAt and op then
		local left = parse.parse(st, trimmed:sub(1, opAt - 1), resolve)
		local right = parse.parse(st, trimmed:sub(opAt + #op), resolve)
		if left and right then return st:operation(op, left, right) end
	end

	if trimmed:sub(-1) == "?" then
		local inner = parse.parse(st, trimmed:sub(1, -2), resolve)
		return inner and st:union({ inner, st.nilId or st:nilType() }, #({ inner, st.nilId or st:nilType() })) or nil
	end
	if trimmed:sub(-2) == "[]" then
		local inner = parse.parse(st, trimmed:sub(1, -3), resolve)
		return inner and st:array(inner) or nil
	end

	local baseText, keyText
	if trimmed:find("[", 1, true) then baseText, keyText = indexedParts(trimmed) end
	if baseText and keyText and keyText ~= "" then
		local object = parse.parse(st, baseText, resolve)
		local key = parse.parse(st, keyText, resolve)
		if object and key then return st:indexedAccess(object, key) end
	end

	if trimmed:sub(1, 6) == "table<" and trimmed:sub(-1) == ">" then
		local tableParts = splitTopLevel(trimmed:sub(7, -2), 44)
		local keyTextValue = trim(tableParts[1] or "any")
		local valueType = parse.parse(st, tableParts[2] or "any", resolve) or st:unknownType()
		local keyType = parse.parse(st, keyTextValue, resolve)
		local index = { key = keyTextValue, keyType = keyType, type = valueType }
		return st:objectOf(0, {}, {}, index)
	end

	if trimmed:sub(1, 1) == "{" and trimmed:sub(-1) == "}" then
		local keyVar, sourceText, valueText = mappedParts(trimmed)
		if keyVar then
			local source = parse.parse(st, sourceText --[[@as string]], resolve) or st:unknownType()
			mappedKeyVar, mappedStore, mappedResolve = keyVar, st, resolve
			local value = parse.parse(st, valueText --[[@as string]], mappedName) or st:unknownType()
			mappedKeyVar, mappedStore, mappedResolve = nil, nil, nil
			return st:mapped(keyVar, source, value)
		end
		---@type table<string, integer>
		local fields = {}
		local indexSignature
		local deferredSpread
		for _, field in ipairs(splitTopLevel(trimmed:sub(2, -2), 44)) do
			local spread = field:match("^%s*%.%.%.(.+)$")
			if spread then
				local held = parse.parse(st, spread, resolve)
				if held then
					local heldKind = kindOf(st, held)
					if heldKind == KIND.object then
						for index = 1, fieldCount(st, held) do
							fields[fieldNameAt(st, held, index)] = fieldTypeAt(st, held, index)
						end
						local spreadIndex = indexOf(st, held)
						if spreadIndex then indexSignature = spreadIndex end
					elseif heldKind == KIND.array then
						indexSignature = { key = "integer", type = store.aOf(st, held) }
					else
						-- The spread's shape is not known while the body is written: a generic
						-- parameter, or a deferred alias application. Keep the merge for the
						-- application that makes the operand concrete; the trailing fields fold in
						-- after it, with positional keys following the spread's length.
						deferredSpread = deferredSpread
							and st:operation("...", deferredSpread, held) or held
					end
				end
			else
				local keyName, bang, value = field:match("^%s*%[%s*([^%]]*)%s*%]%s*(!?)%s*:?%s*(.-)%s*$")
				if keyName then
					local parsedKey = parse.parse(st, keyName, resolve)
					local total = bang == "!"
					if total and not isOpaqueKey(st, parsedKey or 0) then
						invalidTotalKeys[#invalidTotalKeys + 1] = trim(keyName)
						total = false
					end
					local heldValue = parse.parse(st, value, resolve) or st:unknownType()
					if keyName == "integer" or keyName == "number" or keyName == "string" or keyName == "any" then
						indexSignature = { key = keyName, type = heldValue, total = total or nil }
					elseif parsedKey and kindOf(st, parsedKey) == KIND.numberLiteral then
						fields[tostring(store.valueOf(st, parsedKey))] = heldValue
					elseif parsedKey and kindOf(st, parsedKey) == KIND.stringLiteral then
						local text = assert(store.textOf(st, parsedKey))
						fields[text] = heldValue
					elseif parsedKey then
						indexSignature = { key = keyName, keyType = parsedKey, type = heldValue, total = total or nil }
					end
				else
					local name, marker, held = field:match("^%s*([%w_]+)%s*(%??)%s*:%s*(.-)%s*$")
					if name then
						fields[name] = parse.parse(st, marker == "?" and (held .. "?") or held, resolve)
							or st:unknownType()
					else
						local bare = trim(field)
						local held = bare ~= "" and parse.parse(st, bare, resolve)
						if held then fields[tostring(nextIndex(fields))] = held end
					end
				end
			end
		end
		local fieldCount = 0
		local nameIds, typeIds = {}, {}
		for name, fieldType in pairs(fields) do
			fieldCount = fieldCount + 1
			nameIds[fieldCount] = store.nameId(st, name)
			typeIds[fieldCount] = fieldType
		end
		if deferredSpread ~= nil then
			return st:operation("...", deferredSpread,
				st:objectOf(fieldCount, nameIds, typeIds, indexSignature))
		end
		return st:objectOf(fieldCount, nameIds, typeIds, indexSignature)
	end

	local value, suffix = number.parse(trimmed)
	if value ~= nil then return st:numberLiteral(value, trimmed) end
	if suffix ~= nil then
		local cnum = resolve and resolve("ffi.cnum*")
		if cnum and cnum ~= 0 then return cnum end
		return st:cdataType()
	end

	if trimmed == "true" then return st:booleanLiteral(true) end
	if trimmed == "false" then return st:booleanLiteral(false) end
	if trimmed == "integer" then return st:integerType() end
	if trimmed == "never" then return st:neverType() end
	if SIMPLE[trimmed] then return st:primitive(trimmed) end
	if trimmed == "table" then return st.looseTableId end
	if trimmed == "function" then return st.functionId end

	if trimmed:sub(1, 2) == "fn" or trimmed:sub(1, 3) == "fun" then
		local parsedFn = parseFn(trimmed, st, resolve)
		if parsedFn then return parsedFn end
	end
	if resolve then
		-- A generic application `Name<...>` parses its arguments with this parse's resolver, then
		-- lets the resolver name the application. Parsing them through the context instead would
		-- lose an `infer R` binding a conditional's extends clause established for this branch.
		local appliedName, inner = trimmed:match("^([%w_%.]+)%s*<(.*)>$")
		if appliedName then
			-- `Handle<>` applies a class to an empty pack: no arguments at all.
			local parts = trim(inner) == "" and {} or splitTopLevel(inner, 44)
			local args, count = {}, 0
			for _, part in ipairs(parts) do
				local parsed = parse.parse(st, trim(part), resolve)
				if parsed then
					count = count + 1
					args[count] = parsed
				end
			end
			if count == #parts then
				-- The resolver answers the built-in utilities too, after the workspace's own
				-- declarations: a file's `Pick<P, F>` alias shadows the shape utility.
				local declared = resolve(trimmed, args)
				if declared then return declared end
			end
		end
		local declared = resolve(trimmed)
		if declared then return declared end
	end
	-- The parser can be called without a workspace resolver for a bare shape utility.
	if not resolve and trimmed:sub(-1) == ">" then
		local appliedName, inner = trimmed:match("^([%w_%.]+)%s*<(.+)>$")
		if appliedName == "Partial" or appliedName == "Required"
			or appliedName == "Pick" or appliedName == "Omit" then
			local parts = splitTopLevel(inner, 44)
			local wanted = (appliedName == "Partial" or appliedName == "Required") and 1 or 2
			if #parts == wanted then
				local args, okay = {}, true
				for index = 1, #parts do
					local parsed = parse.parse(st, trim(parts[index]), nil)
					if not parsed then okay = false; break end
					args[index] = parsed
				end
					if okay then
						return st:operation(appliedName, args[1] --[[@as integer]], args[2] --[[@as integer?]] or 0)
					end
			end
		end
	end
	return st:extern(trimmed)
end

-- Kept for callers that need the quoting rule (the display of a string literal uses its own).

parse.quotedText = quotedText
parse.splitTopLevel = splitTopLevel
parse.splitValues = scan.splitValues
parse.typeEnd = typeEnd

Methods.parse = parse.parse
parsefn.setParser(parse.parse)

return parse
