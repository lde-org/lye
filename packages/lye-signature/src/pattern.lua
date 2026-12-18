--[[
	The result types of Lua's string pattern functions, shared by the signature evaluator and
	the checker's call typing. Only a pattern written as a literal at the call site is read; a
	runtime pattern remains whatever the definitions promise.
]]

---@class lye.sig.PatternApi
local pattern = {}
local signatureState = require("lye-signature.state")

local NAMES = { "find", "match", "gsub", "gmatch" }

--- The captures of a written pattern, through the one scanner the signature and checker both
--- use. Nil when the pattern is malformed.
---@param text string
---@return integer captures
---@return boolean[] positions
---@return boolean infallible
---@return string? malformed
function pattern.read(text)
	return require("lye-doc.pattern").read(text)
end

--- Which string library function a callee type id names, or nil when it is not one of the
--- pattern functions. Matching by type id keeps a shadowing local `string` or a user table's
--- `match` field out of the rule.
---@param ws lye.sig.Workspace
---@param id integer
---@return string?
function pattern.subjectFor(ws, id)
	if id == 0 or id == nil then return nil end
	local store = ws.store
	local modules = ws.prelude and ws.prelude.modules
	local module = modules and modules.string
	local global
	for index = 1, #NAMES do
		local found = module ~= nil and store:fieldOf(module, NAMES[index]) or 0
		if found == 0 then
			if global == nil then global = signatureState.get("init").globalOf(ws, "string") end
			found = global ~= 0 and store:fieldOf(global, NAMES[index]) or 0
		end
		if found ~= 0 and found == id then return NAMES[index] end
	end
	return nil
end

--- One capture's type: a `()` position is an integer, every other capture a string.
---@param store lye.types.Store
---@param info { captures: integer, positions: boolean[], infallible: boolean }
---@param index integer
---@return integer
local function captureType(store, info, index)
	return info.positions[index] and store:integerType() or store:stringType()
end

--- A result that can fail is optional; an infallible pattern has no absent capture.
---@param store lye.types.Store
---@param info { captures: integer, positions: boolean[], infallible: boolean }
---@param held integer
---@return integer
local function optional(store, info, held)
	if info.infallible then return held end
	return store:union2(held, store:nilType())
end

--- The captures a `gsub` replacement function is handed: the captures, or the whole match when
--- it makes none.
---@param store lye.types.Store
---@param info { captures: integer, positions: boolean[], infallible: boolean }
---@return integer[]
function pattern.params(store, info)
	local params = {}
	if info.captures == 0 then
		params[1] = store:stringType()
	else
		for index = 1, info.captures do
			params[index] = captureType(store, info, index)
		end
	end
	return params
end

--- The key a `gsub` table replacement is indexed by: its first capture, or the whole match.
---@param store lye.types.Store
---@param info { captures: integer, positions: boolean[], infallible: boolean }
---@return integer
function pattern.tableKey(store, info)
	if info.captures == 0 then return store:stringType() end
	return captureType(store, info, 1)
end

--- The iterator a `gmatch` call gives when its pattern is not written out: the definitions say
--- the iterator yields strings, and the number of them is the runtime pattern's. A spread string
--- result keeps every loop variable a string instead of `any` past the first two.
---@param store lye.types.Store
---@return integer
function pattern.gmatchFallback(store)
	local stringT = store:stringType()
	return store:fn({}, { stringT }, { isSpread = true })
end

--- The values a pattern call gives. `find` reports its two positions before the captures,
--- `match` the captures (or the whole match), `gmatch` one iterator returning them, and `gsub`
--- a result and a count.
---@param store lye.types.Store
---@param subject string
---@param info { captures: integer, positions: boolean[], infallible: boolean }
---@return integer[] values
function pattern.values(store, subject, info)
	local stringT = store:stringType()
	local values = {}
	if subject == "find" then
		values[1] = optional(store, info, store:integerType())
		values[2] = optional(store, info, store:integerType())
		for index = 1, info.captures do
			values[2 + index] = optional(store, info, captureType(store, info, index))
		end
	elseif subject == "match" then
		if info.captures == 0 then
			values[1] = optional(store, info, stringT)
		else
			for index = 1, info.captures do
				values[index] = optional(store, info, captureType(store, info, index))
			end
		end
	elseif subject == "gmatch" then
		local returns = {}
		if info.captures == 0 then
			returns[1] = stringT
		else
			for index = 1, info.captures do
				returns[index] = captureType(store, info, index)
			end
		end
		values[1] = store:fn({}, returns)
	else
		values[1] = stringT
		values[2] = store:integerType()
	end
	return values
end

--- The answers a pattern call can give, position-wise: the successful capture types and the
--- failure row (every position nil). The rows are per pattern, so a call site allocates none.
--- `nil` when the call has no failure answer (an infallible pattern, `gsub`, `gmatch`).
---@param store lye.types.Store
---@param subject string
---@param info { captures: integer, positions: boolean[], infallible: boolean, rows: integer[][]? }
---@return integer[][]? rows
function pattern.rows(store, subject, info)
	if subject == "gmatch" or subject == "gsub" or info.infallible then return nil end
	if info.rows ~= nil then return info.rows end
	local success = {}
	if subject == "find" then
		success[1] = store:integerType()
		success[2] = store:integerType()
		for index = 1, info.captures do
			success[2 + index] = captureType(store, info, index)
		end
	else
		-- `match` answers its captures, or the whole match when it makes none.
		if info.captures == 0 then
			success[1] = store:stringType()
		else
			for index = 1, info.captures do
				success[index] = captureType(store, info, index)
			end
		end
	end
	local failure = {}
	for index = 1, #success do failure[index] = store:nilType() end
	local rows = { success, failure }
	info.rows = rows
	return rows
end

return pattern
