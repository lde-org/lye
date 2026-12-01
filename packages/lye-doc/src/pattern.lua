--[[
	What a Lua pattern says about what a call returns.

	Only the shape is read: how many captures, whether each is a position, whether the pattern is
	anchored at both ends, whether it is malformed. What the captures match is not modelled.
]]

local pattern = {}

--- Reads a written pattern.
---@param text string
---@return integer captures how many captures it makes, `()` among them
---@return boolean[] positions which of them are position captures, which are numbers
---@return boolean anchored it starts with `^` and ends with `$`, so it cannot fail to match
---@return string? malformed what is wrong with it, when something is
function pattern.read(text)
	local captures, positions = 0, {}
	local anchored = text:sub(1, 1) == "^" and text:sub(-1) == "$"
	-- How many captures are open at this point: a `)` closes one, and only a `)` with nothing open
	-- is malformed. Returning on the first one called every pattern with a capture broken.
	local open = 0
	local index = 1
	while index <= #text do
		local char = text:sub(index, index)
		if char == "%" then
			if index == #text then return captures, positions, anchored, "a `%` with nothing after it" end
			index += 2
		elseif char == "[" then
			-- A set is one term: `[(]` is a literal bracket and nothing inside it captures.
			local close = index + 1
			if text:sub(close, close) == "^" then close += 1 end
			if text:sub(close, close) == "]" then close += 1 end
			local stop = text:find("]", close, true)
			if not stop then return captures, positions, anchored, "a `[` with no `]`" end
			index = stop + 1
		elseif char == "(" then
			captures += 1
			open += 1
			positions[captures] = text:sub(index + 1, index + 1) == ")"
			index += 1
		elseif char == ")" then
			if open == 0 then return captures, positions, anchored, "a `)` with no `(`" end
			open -= 1
			index += 1
		else
			index += 1
		end
	end
	if open > 0 then return captures, positions, anchored, "a `(` with no `)`" end
	return captures, positions, anchored, nil
end

--- The calls whose pattern decides what they give back, by the field they are written with. The
--- pattern is the first argument of a method call — `s:find(p)` — and the second of a dotted one,
--- `string.find(s, p)`, which is the only difference between the two spellings.
---@type table<string, boolean>
pattern.CALLS = { find = true, match = true, gsub = true }

--- The values a pattern call gives back, or nil when this cannot say: the captures the pattern
--- makes, and whether they may be absent. `find` reports the match before its captures, `match`
--- the captures themselves, and `gsub` a result and a count that are never nil.
---@param subject string the field it was called with, `find` or `match`
---@param text string the pattern as written
function pattern.values(subject, text)
	local types = require("lye-doc.type")
	if not pattern.CALLS[subject] then return nil end
	local captures, positions, anchored, malformed = pattern.read(text)
	if malformed then return nil end
	local values = {}
	---@param held lye.Type
	---@param always boolean? a value this call always gives, whatever the pattern does
	local function add(held, always)
		if always or anchored then
			values[#values + 1] = held
		else
			values[#values + 1] = types.union({ held, types.NIL_TYPE })
		end
	end
	if subject == "find" then
		add(types.NUMBER)
		add(types.NUMBER)
		for index = 1, captures do add(positions[index] and types.NUMBER or types.STRING) end
	elseif subject == "match" then
		if captures == 0 then
			add(types.STRING)
		else
			for index = 1, captures do add(positions[index] and types.NUMBER or types.STRING) end
		end
	else
		add(types.STRING, true)
		add(types.NUMBER, true)
	end
	return values
end

--- The types a `gsub` replacement function is handed. Lua passes the captures the pattern
--- makes, or the whole match when it makes none; a position capture is a number, every other
--- capture a string. Nil when this cannot say, so the declaration's own signature stands.
---@param subject string
---@param text string the pattern as written
---@return lye.Type[]?
function pattern.parameters(subject, text)
	if subject ~= "gsub" then return nil end
	local types = require("lye-doc.type")
	local captures, positions, _, malformed = pattern.read(text)
	if malformed then return nil end
	if captures == 0 then return { types.STRING } end
	local params = {}
	for index = 1, captures do
		params[index] = positions[index] and types.NUMBER or types.STRING
	end
	return params
end

--- The answers a pattern call gives, each a whole result list: a match that succeeds has every
--- capture, and one that fails has nothing. A position the call's own declaration reads one at a
--- time cannot express that — `local name, params = s:match(p)` must know the second is present
--- exactly when the first is. Nil for a call whose values are not decided this way.
---@param subject string
---@param text string the pattern as written
---@return lye.Type[][]?
function pattern.answers(subject, text)
	local types = require("lye-doc.type")
	if subject ~= "find" and subject ~= "match" then return nil end
	local captures, positions, anchored, malformed = pattern.read(text)
	if malformed then return nil end
	local offset = subject == "find" and 2 or 0
	local count = captures > 0 and captures or 1
	---@param present boolean
	local function list(present)
		local values = {}
		if subject == "find" then
			values[1] = present and types.NUMBER or types.NIL_TYPE
			values[2] = present and types.NUMBER or types.NIL_TYPE
		end
		for index = 1, count do
			---@type lye.Type? what a successful match gives at the position, nil for `find`'s
			--- non-capture positions
			local held
			if subject == "find" and captures == 0 then
				held = nil
			elseif captures == 0 then
				held = types.STRING
			else
				held = positions[index] and types.NUMBER or types.STRING
			end
			values[offset + index] = present and held or types.NIL_TYPE
		end
		return values
	end
	if anchored then return { list(true) } end
	return { list(true), list(false) }
end

return pattern
