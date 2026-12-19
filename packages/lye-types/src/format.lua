--[[
	Diagnostic message formatting: the shapes every message builder shares.

	A type in a message is the store's display, shortened at the top level so one diagnostic line
	stays readable: a union with more than four members keeps its first three and an ellipsis, and
	the whole string is capped at 80 columns. `display` itself is not touched, because hover shows
	the full type.
]]

local fmt = {}

--- The messages more than one package prints. lye-check reads them through its own MSG table, and
--- lye-signature's lint does not depend on lye-check to reach them.
fmt.MSG = {
	noAny = "`any` disables type checking",
	noAnyHelp = "write the type, or `unknown` if it is not known",
	plainTable = "`table` has no key or value types",
	plainTableHelp = "write `table<K, V>`, a shape `{ k: T }`, or a class",
	opaqueCdata = "`ffi.cdata*` is an untyped pointer",
	opaqueCdataHelp = "write `ffi.ptr<T>`, `ffi.array<T, N>` or a cdef struct type",
}

local QUOTE = { ['"'] = true, ["'"] = true }
local OPEN = { ["<"] = true, ["("] = true, ["["] = true, ["{"] = true }
local CLOSE = { [">"] = true, [")"] = true, ["]"] = true, ["}"] = true }

---@param text string
---@return integer[]
local function topLevelBars(text)
	local bars = {}
	local depth = 0
	local quote
	local index = 1
	local length = #text
	while index <= length do
		local char = text:sub(index, index)
		if quote then
			if char == "\\" then
				index = index + 1
			elseif char == quote then
				quote = nil
			end
		elseif QUOTE[char] then
			quote = char
		elseif OPEN[char] then
			depth = depth + 1
		elseif CLOSE[char] then
			if depth > 0 then depth = depth - 1 end
		elseif char == "|" and depth == 0 then
			bars[#bars + 1] = index
		end
		index = index + 1
	end
	return bars
end

--- A displayed type, shortened for a diagnostic line. An already displayed string, not an id.
---@param text string
---@return string
function fmt.typeText(text)
	local bars = topLevelBars(text)
	if #bars >= 4 then
		text = text:sub(1, (bars[3] --[[@as integer]]) - 1) .. "| …"
	end
	if #text > 80 then return text:sub(1, 79) .. "…" end
	return text
end

--- The backticked, shortened display of a type id, with computed aliases evaluated.
---@param store lye.types.Store
---@param id integer
---@return string
function fmt.type(store, id)
	if id == nil or id == 0 then return "" end
	return "`" .. fmt.typeText(store:displayEvaluated(id)) .. "`"
end

--- An identifier, type or operator in backticks.
---@param text string
---@return string
function fmt.code(text)
	return "`" .. text .. "`"
end

--- Up to three names in backticks, then a count of the rest.
---@param names string[]
---@param limit integer?
---@return string
function fmt.names(names, limit)
	limit = limit or 3
	local total = #names
	if total == 0 then return "" end
	local shown = total < limit and total or limit
	local parts = {}
	for index = 1, shown do parts[index] = "`" .. (names[index] --[[@as string]]) .. "`" end
	if total <= limit then
		if total == 1 then return parts[1] --[[@as string]] end
		if total == 2 then return (parts[1] --[[@as string]]) .. " and " .. (parts[2] --[[@as string]]) end
		return (parts[1] --[[@as string]]) .. ", " .. (parts[2] --[[@as string]]) .. " and " .. (parts[3] --[[@as string]])
	end
	local rest = total - limit
	return (parts[1] --[[@as string]]) .. ", " .. (parts[2] --[[@as string]]) .. ", "
		.. (parts[3] --[[@as string]]) .. " and " .. rest .. " more"
end

--- A count and its word, pluralised.
---@param count integer
---@param word string
---@return string
function fmt.plural(count, word)
	return tostring(count) .. " " .. word .. (count == 1 and "" or "s")
end

--- The expected/found shape, from already formatted (backticked) strings.
---@param expected string
---@param found string
---@return string
function fmt.mismatch(expected, found)
	return "expected " .. expected .. ", found " .. found
end

--- The candidate within edit distance two of a name, or nil when none or more than one is.
---@param name string
---@param candidates string[]
---@return string?
function fmt.didYouMean(name, candidates)
	local target = name:lower()
	local targetLength = #target
	---@type string?
	local best
	---@type integer
	local bestDistance = 3
	local ambiguous = false
	for index = 1, #candidates do
		local candidate = candidates[index]
		local other = candidate:lower()
		local otherLength = #other
		if math.abs(otherLength - targetLength) <= bestDistance then
			---@type integer[]
			local previous = {}
			for position = 0, otherLength do previous[position] = position end
			local aborted = false
			for row = 1, targetLength do
				---@type integer[]
				local current = { [0] = row }
				local rowMin = row
				local char = target:sub(row, row)
				for column = 1, otherLength do
					local cost = char == other:sub(column, column) and 0 or 1
					local value = (previous[column - 1] --[[@as integer]]) + cost
					local deletion = (previous[column] --[[@as integer]]) + 1
					if deletion < value then value = deletion end
					local insertion = (current[column - 1] --[[@as integer]]) + 1
					if insertion < value then value = insertion end
					current[column] = value
					if value < rowMin then rowMin = value end
				end
				if rowMin > bestDistance then
					aborted = true
					break
				end
				previous = current
			end
			local distance = aborted and nil or previous[otherLength] --[[@as integer?]]
			if distance ~= nil and distance < bestDistance then
				bestDistance = distance
				best = candidate
				ambiguous = false
			elseif distance ~= nil and distance == bestDistance then
				ambiguous = true
			end
		end
	end
	if ambiguous then return nil end
	return best
end

return fmt
