--[[
	A written signature: the parameter list, its generic names, and the values it returns.
]]

local scan = require("lye-types.scan")
local kind = require("lye-types.kind")

local parsefn = {}

local trim = scan.trim
local splitTopLevel = scan.splitTopLevel
local splitValues = scan.splitValues

---@type (fun(st: lye.types.Store, text: string, resolve: (fun(text: string, argTypes: integer[]?): integer?)?): integer?)?
local parseCallback = nil

---@param callback fun(st: lye.types.Store, text: string, resolve: (fun(text: string, argTypes: integer[]?): integer?)?): integer?
---@return nil
function parsefn.setParser(callback)
	parseCallback = callback
end

---@param st lye.types.Store
---@param text string
---@param resolve (fun(text: string, argTypes: integer[]?): integer?)?
---@return integer?
local function parseText(st, text, resolve)
	if parseCallback == nil then return nil end
	return parseCallback(st, text, resolve)
end

---@param text string
---@return integer? openAt
---@return integer? closeAt
---@return string? declared
local function fnParamsScan(text)
	local head = text:match("^fu?n%s*%(")
	local declared
	if not head then
		local openAt = text:match("^fu?n%s*<") and text:find("<", 1, true) or nil
		local closeAt, depth
		if openAt then
			depth = 0
			for index = openAt, #text do
				local char = text:sub(index, index)
				if char == "<" then depth = depth + 1
				elseif char == ">" then
					depth = depth - 1
					if depth == 0 then closeAt = index break end
				end
			end
		end
		if not openAt or not closeAt or not text:sub(closeAt + 1):match("^%s*%(") then return nil end
		declared = text:sub(openAt + 1, closeAt - 1)
	end
	local openAt = text:find("(", 1, true)
	local depth, closeAt = 0, nil
	for index = openAt, #text do
		local char = text:sub(index, index)
		if char == "(" then depth = depth + 1
		elseif char == ")" then
			depth = depth - 1
			if depth == 0 then closeAt = index break end
		end
	end
	if not closeAt then return nil end
	return openAt, closeAt, declared
end

---@type table<string, { openAt: integer?, closeAt: integer?, declared: string? }|false>
local fnShapes = setmetatable({}, { __mode = "k" })

---@param text string
---@return integer? openAt
---@return integer? closeAt
---@return string? declared
local function fnParams(text)
	local held = fnShapes[text]
	if held ~= nil then
		if held == false then return nil end
		return held.openAt, held.closeAt, held.declared
	end
	local openAt, closeAt, declared = fnParamsScan(text)
	fnShapes[text] = openAt and { openAt = openAt, closeAt = closeAt, declared = declared } or false
	return openAt, closeAt, declared
end

---@param text string
---@return boolean
local function hasReturn(text)
	local openAt, closeAt = fnParams(text)
	local tail = closeAt and text:sub(closeAt + 1) or ""
	return openAt ~= nil and (tail:match("^%s*[-:]?>") ~= nil or tail:match("^%s*:") ~= nil)
end

---@param text string
---@param st lye.types.Store
---@param resolve (fun(text: string, argTypes: integer[]?): integer?)?
---@return integer?
local function parseFn(text, st, resolve)
	local openAt, closeAt, declared = fnParams(text)
	if not openAt or not closeAt then return nil end
	-- An inline signature declares its own generics: `fun<T>(value: T): T` or
	-- `fun<Self: Base>(self: Self): Self`. Parameter and return types name them, so the
	-- variable rows exist before those types are parsed, and each carries the written
	-- constraint: the row the signature names is the row a method declaring the same
	-- `Self: Base` produces, which is what lets the two compare equal.
	local resolveFn = resolve
	local generics, constraints, consts, order
	if declared then
		local entries = {}
		for _, partText in ipairs(splitTopLevel(declared, 44)) do
			local part = trim(partText)
			local colon = part:find(":", 1, true)
			local marked = part:match("^const%s+") ~= nil
			local name, constraintText
			if colon then
				name = trim(part:sub(1, colon - 1))
				constraintText = trim(part:sub(colon + 1))
			else
				name = part
			end
			name = name:gsub("^const%s+", "")
			-- `fun<A...>` declares a pack variable.
			local pack = name:sub(-3) == "..."
			if pack then name = trim(name:sub(1, -4)) end
			if name ~= "" then
				entries[#entries + 1] = {
					name = name,
					constraintText = constraintText ~= "" and constraintText or nil,
					const = marked,
					pack = pack,
				}
			end
		end
		if #entries > 0 then
			generics, constraints, consts, order = {}, {}, {}, {}
			local ids = {}
			for index = 1, #entries do
				local entry = entries[index]
				generics[entry.name] = true
				if entry.const then consts[entry.name] = true end
				order[#order + 1] = entry.name
				ids[entry.name] = st:genericParam(entry.name, nil, entry.pack)
			end
			---@param name string
			---@param argTypes integer[]?
			---@return integer?
			local function resolveOwn(name, argTypes)
				local held = ids[name]
				if held ~= nil then return held end
				if resolve then return resolve(name, argTypes) end
				return nil
			end
			-- A constraint may name a sibling generic (`K: keyof T`), and `T`'s own row depends
			-- on its constraint, so re-intern to a fixed point: acyclic constraints settle on
			-- the first pass, chains on the next.
			for _ = 1, 4 do
				local changed = false
				for index = 1, #entries do
					local entry = entries[index]
					local constraint = 0
					if entry.constraintText then
						constraint = parseText(st, entry.constraintText, resolveOwn) or 0
					end
					if constraint ~= (constraints[entry.name] or 0) then
						constraints[entry.name] = constraint
						changed = true
					end
					local held = st:genericParam(entry.name, constraint ~= 0 and constraint or nil, entry.pack)
					if held ~= ids[entry.name] then
						ids[entry.name] = held
						changed = true
					end
				end
				if not changed then break end
			end
			resolveFn = resolveOwn
		end
	end
	local returns = st:voidType()
	local isSpread = false
	local values
	local rest = text:sub(closeAt + 1):gsub("^%s*", "")
	local returned = rest:match("^[-:]?>%s*(.*)$") or rest:match("^:%s*(.*)$")
	if returned and returned ~= "" then
		local written = splitValues(returned, st, resolveFn)
		if written[#written] and written[#written]:sub(-3) == "..." then
			written[#written] = written[#written]:sub(1, -4):gsub("%s+$", "")
			if written[#written] == "" then written[#written] = nil end
			isSpread = true
		end
		if #written > 1 then
			values = {}
			for index = 1, #written do
				values[index] = parseText(st, written[index], resolveFn) or st:unknownType()
			end
		end
		if written[1] then returns = parseText(st, written[1], resolveFn) or st:anyType() end
		if written[1] == nil and isSpread then returns = st:anyType() end
	end
	local params, isVariadic, variadic, method = {}, false, nil, false
	for index, part in ipairs(splitTopLevel(text:sub(openAt + 1, closeAt - 1), 44)) do
		local one = trim(part)
		local bareSelf = index == 1 and one:match("^self%??$") ~= nil
		if bareSelf or (index == 1 and one:match("^self[%s%?:]")) then method = true end
		if one == "..." or one:match("^%.%.%.[%s:]*") then
			isVariadic = true
			local written = one:match("^%.%.%.[%s]*:?%s*(.*)$")
			if written and written ~= "" then variadic = parseText(st, written, resolveFn) end
		elseif one ~= "" then
			-- `noescape name: type` says the callee invokes this parameter before returning.
			-- The modifier needs a following named parameter: `noescape: number` is a parameter
			-- whose own name is `noescape`.
			local noescape = false
			local marked = one:match("^noescape%s+(.+)$")
			if marked and marked:match("^[%w_]+%??%s*:") then
				noescape = true
				one = marked
			end
			local _, marker, named = one:match("^([%w_]+)(%??)%s*:%s*(.*)$")
			local typeText = named or one
			local hasMarker = typeText:sub(-1) == "?" and not hasReturn(typeText)
			if hasMarker then typeText = typeText:sub(1, -2) end
			local optional = marker == "?" or hasMarker
			local paramType = bareSelf and st:unknownType() or parseText(st, typeText, resolveFn) or st:unknownType()
			if optional then paramType = st:union({ paramType, st.nilId or st:nilType() }, #({ paramType, st.nilId or st:nilType() })) end
			if noescape then paramType = st:noescape(paramType) end
			params[#params + 1] = paramType
		end
	end
	local firstReturn = values and values[1] or returns
	local signature = st:fn(params, values or { returns }, {
		isVariadic = isVariadic,
		isSpread = isSpread,
		variadic = variadic,
		method = method,
		generics = generics,
		genericOrder = order,
		constraints = constraints,
		consts = consts,
		extraFlags = firstReturn ~= nil and st:kindOf(firstReturn) == kind.KIND.never
			and kind.FLAG.NEVER_CANDIDATE or 0,
	}, #(params))
	return signature
end

---@param text string
---@return string? check
---@return string? extendsText
---@return string? thenText
---@return string? elseText

parsefn.parseFn = parseFn
parsefn.hasReturn = hasReturn
return parsefn
