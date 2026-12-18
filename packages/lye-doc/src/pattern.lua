--[[
	What a Lua pattern says about what a call returns.

	Only the shape is read: how many captures, whether each is a position, whether the pattern
	can fail to match any subject, whether it is malformed. What the captures match is not
	modelled.
]]

local pattern = {}

--- Whether a pattern matches at its initial position whatever the subject is. Every item must be
--- optional (`x*`, `x-`, `x?`), so an empty match always exists; a trailing `$` additionally
--- requires the match to reach the subject's end, which only an absorber (`.*`/`.-`) covering the
--- rest can guarantee. A leading `^` pins that empty match to the first position, which a search
--- elsewhere satisfies anyway.
---@param text string
---@return boolean infallible
local function cannotFail(text)
	local length = #text
	local index = 1
	local startAnchored = false
	if length > 0 and text:sub(1, 1) == "^" then
		startAnchored = true
		index = 2
	end
	local endAnchored = false
	local required = false
	local absorber = false
	--- Read the quantifier after an item: `*`, `-` and `?` make it optional, `+` keeps it
	--- required, and no quantifier is a required single match.
	---@param at integer
	---@return integer after
	local function quantifier(at)
		local mark = text:sub(at, at)
		if mark == "*" or mark == "-" or mark == "?" then return at + 1 end
		required = true
		if mark == "+" then return at + 1 end
		return at
	end
	while index <= length do
		local char = text:sub(index, index)
		if char == "%" then
			local escaped = text:sub(index + 1, index + 1)
			if escaped == "b" then
				-- `%bxy` needs a balanced pair between its delimiters.
				required = true
				index = index + 4
			elseif escaped == "f" then
				-- `%f[set]` is a frontier assertion about the subject's characters.
				required = true
				local close = index + 2
				if text:sub(close, close) == "[" then
					close = close + 1
					if text:sub(close, close) == "^" then close = close + 1 end
					if text:sub(close, close) == "]" then close = close + 1 end
					local stop = text:find("]", close, true)
					close = stop and stop + 1 or length + 1
				end
				index = close
			elseif escaped ~= "" and escaped:match("[1-9]") then
				-- A back-reference holds only when the capture it names matched.
				required = true
				index = index + 2
			else
				index = quantifier(index + 2)
			end
		elseif char == "[" then
			local close = index + 1
			if text:sub(close, close) == "^" then close = close + 1 end
			if text:sub(close, close) == "]" then close = close + 1 end
			local stop = text:find("]", close, true)
			index = quantifier(stop and stop + 1 or length + 1)
		elseif char == "(" then
			if text:sub(index + 1, index + 1) == ")" then
				-- A position capture is zero-width and always succeeds.
				index = index + 2
			else
				index = index + 1
			end
		elseif char == ")" then
			index = index + 1
		elseif char == "." then
			local mark = text:sub(index + 1, index + 1)
			if mark == "*" or mark == "-" then
				absorber = true
				index = index + 2
			else
				index = quantifier(index + 1)
			end
		elseif char == "$" and index == length then
			endAnchored = true
			index = index + 1
		else
			index = quantifier(index + 1)
		end
	end
	if required then return false end
	-- `^…$` must consume the whole subject: only an absorber can do that for every subject.
	if startAnchored and endAnchored and not absorber then return false end
	return true
end

--- Reads a written pattern.
---@param text string
---@return integer captures how many captures it makes, `()` among them
---@return boolean[] positions which of them are position captures, which are numbers
---@return boolean infallible it matches at its initial position whatever the subject is
---@return string? malformed what is wrong with it, when something is
function pattern.read(text)
	local captures, positions = 0, {}
	local captures, positions = 0, {}
	-- How many captures are open at this point: a `)` closes one, and only a `)` with nothing open
	-- is malformed. Returning on the first one called every pattern with a capture broken.
	local open = 0
	local index = 1
	while index <= #text do
		local char = text:sub(index, index)
		if char == "%" then
			if index == #text then return captures, positions, false, "a `%` with nothing after it" end
			index += 2
		elseif char == "[" then
			-- A set is one term: `[(]` is a literal bracket and nothing inside it captures.
			local close = index + 1
			if text:sub(close, close) == "^" then close += 1 end
			if text:sub(close, close) == "]" then close += 1 end
			local stop = text:find("]", close, true)
			if not stop then return captures, positions, false, "a `[` with no `]`" end
			index = stop + 1
		elseif char == "(" then
			captures += 1
			open += 1
			positions[captures] = text:sub(index + 1, index + 1) == ")"
			index += 1
		elseif char == ")" then
			if open == 0 then return captures, positions, false, "a `)` with no `(`" end
			open -= 1
			index += 1
		else
			index += 1
		end
	end
	if open > 0 then return captures, positions, false, "a `(` with no `)`" end
	return captures, positions, cannotFail(text), nil
end

return pattern
