--[[
	LuaJIT numeric literal syntax, shared by the parser and the annotation/enum readers.

	The lexer scans numbers by byte and already has the value; this module answers the same
	question for text that came from source slices (enum entries, type annotations). LuaJIT's
	literal forms are decimal/binary/hex integers and floats, underscores between or after
	digits, and the `ULL`/`LL`/imaginary `i` suffixes. A suffixed literal is cdata, not a Lua
	number, so it answers no numeric value and its normalized suffix instead.
]]

local number = {}

---@param byte integer?
---@return boolean
local function isDigit(byte) return byte ~= nil and byte >= 48 and byte <= 57 end
---@param byte integer?
---@return boolean
local function isHexDigit(byte)
	return byte ~= nil and ((byte >= 48 and byte <= 57) or (byte >= 65 and byte <= 70) or (byte >= 97 and byte <= 102))
end

--- Normalized suffix starting at `at`, or nil.
---@param text string
---@param at integer
---@return "ULL"|"LL"|"i"|nil suffix
---@return integer? after
local function readSuffix(text, at)
	local first = text:byte(at)
	if first == nil then return nil, nil end
	if first == 117 or first == 85 then
		local second, third = text:byte(at + 1), text:byte(at + 2)
		if second and third and (second == 108 or second == 76) and (third == 108 or third == 76) then
			return "ULL", at + 3
		end
	elseif first == 108 or first == 76 then
		local second = text:byte(at + 1)
		if second == 108 or second == 76 then return "LL", at + 2 end
	elseif first == 105 or first == 73 then
		return "i", at + 1
	end
	return nil, nil
end

---@param text string
---@return number? value the Lua number value, or nil for a cdata-suffixed literal or malformed text
---@return "ULL"|"LL"|"i"|nil suffix the cdata suffix when the literal is cdata
function number.parse(text)
	if type(text) ~= "string" or text == "" then return nil, nil end
	local at, stop = 1, #text
	local negative = false
	local sign = text:byte(at)
	if sign == 45 then
		negative = true
		at += 1
	elseif sign == 43 then
		return nil, nil
	end
	if at > stop then return nil, nil end

	local base = 10
	local first = text:byte(at)
	if first == 48 then
		local mark = text:byte(at + 1)
		if mark == 120 or mark == 88 then base = 16; at += 2
		elseif mark == 98 or mark == 66 then base = 2; at += 2 end
	end

	local digits = 0
	local isFloat = false
	if base == 2 then
		while at <= stop do
			local byte = text:byte(at)
			if byte == 95 then at += 1
			elseif byte == 48 or byte == 49 then digits += 1; at += 1
			else break end
		end
	elseif base == 16 then
		while at <= stop do
			local byte = text:byte(at)
			if byte == 95 then at += 1
			elseif isHexDigit(byte) then digits += 1; at += 1
			else break end
		end
		if text:byte(at) == 46 then
			isFloat = true; at += 1
			while at <= stop do
				local byte = text:byte(at)
				if byte == 95 then at += 1
				elseif isHexDigit(byte) then digits += 1; at += 1
				else break end
			end
		end
		local mark = text:byte(at)
		if mark == 112 or mark == 80 then
			isFloat = true; at += 1
			local expSign = text:byte(at)
			if expSign == 43 or expSign == 45 then at += 1 end
			local expDigits = 0
			while at <= stop do
				local byte = text:byte(at)
				if byte == 95 then at += 1
				elseif isDigit(byte) then expDigits += 1; at += 1
				else break end
			end
			if expDigits == 0 then return nil, nil end
		end
	else
		-- Single-digit literals are common: consume the first byte before entering a loop so
		-- a one-digit number never reaches a loop header inside the lexer trace.
		if at <= stop then
			local byte = text:byte(at)
			if byte == 95 then at += 1
			elseif isDigit(byte) then digits += 1; at += 1 end
		end
		if at <= stop then
			local nextByte = text:byte(at)
			if nextByte == 95 or isDigit(nextByte) then
				while at <= stop do
					local byte = text:byte(at)
					if byte == 95 then at += 1
					elseif isDigit(byte) then digits += 1; at += 1
					else break end
				end
			end
		end
		if text:byte(at) == 46 then
			isFloat = true; at += 1
			while at <= stop do
				local byte = text:byte(at)
				if byte == 95 then at += 1
				elseif isDigit(byte) then digits += 1; at += 1
				else break end
			end
		end
		local mark = text:byte(at)
		if mark == 101 or mark == 69 then
			isFloat = true; at += 1
			local expSign = text:byte(at)
			if expSign == 43 or expSign == 45 then at += 1 end
			local expDigits = 0
			while at <= stop do
				local byte = text:byte(at)
				if byte == 95 then at += 1
				elseif isDigit(byte) then expDigits += 1; at += 1
				else break end
			end
			if expDigits == 0 then return nil, nil end
		end
	end
	if digits == 0 then return nil, nil end

	local suffix, after = readSuffix(text, at)
	if suffix then
		if after ~= stop + 1 then return nil, nil end
		return nil, suffix
	end
	if at ~= stop + 1 then return nil, nil end

	local cleaned = text:sub(negative and 2 or 1):gsub("_", "")
	local value = tonumber(cleaned)
	if value == nil then return nil, nil end
	if negative then value = -value end
	return value, nil
end

return number
