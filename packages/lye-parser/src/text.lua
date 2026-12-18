--[[
	The text a string literal holds, with its delimiters removed and escapes decoded.

	This is a pure decoder. Analyzing a source file must never compile or execute any part of it,
	so no `loadstring`/`load` is used here. Long-bracket strings are taken verbatim.
]]

---@param code integer
---@return string
local function utf8(code)
	if code < 0x80 then return string.char(code) end
	if code < 0x800 then
		return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40)
	end
	if code < 0x10000 then
		return string.char(0xE0 + math.floor(code / 0x1000),
			0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
	end
	return string.char(0xF0 + math.floor(code / 0x40000),
		0x80 + math.floor(code / 0x1000) % 0x40,
		0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
end

local BYTE = {}
for code = 0, 255 do BYTE[code] = string.char(code) end

local SIMPLE = {
	[97] = "\a", [98] = "\b", [102] = "\f", [110] = "\n", [114] = "\r",
	[116] = "\t", [118] = "\v", [92] = "\\", [34] = '"', [39] = "'", [10] = "\n",
}

---@param byte integer?
---@return integer?
local function hexDigit(byte)
	if not byte then return nil end
	if byte >= 48 and byte <= 57 then return byte - 48 end
	if byte >= 65 and byte <= 70 then return byte - 55 end
	if byte >= 97 and byte <= 102 then return byte - 87 end
	return nil
end

---@param text string
---@return string
local function decodeShort(text)
	local first = text:find("\\", 1, true)
	if not first then return text end
	local out, index, length = {}, 1, #text
	while index <= length do
		local escape = text:find("\\", index, true)
		if escape == nil then
			out[#out + 1] = text:sub(index, length)
			index = length + 1
		elseif escape > index then
			out[#out + 1] = text:sub(index, escape - 1)
			index = escape
		else
			local byte = text:byte(index + 1)
			if byte == nil then
				out[#out + 1] = ""
				index = index + 2
			else
				local simple = SIMPLE[byte]
				if simple then
					out[#out + 1] = simple
					index = index + 2
				elseif byte >= 48 and byte <= 57 then
					local value = byte - 48
					local at = index + 2
					local nextByte = text:byte(at)
					if nextByte and nextByte >= 48 and nextByte <= 57 then
						value = value * 10 + (nextByte - 48)
						at = at + 1
						nextByte = text:byte(at)
						if nextByte and nextByte >= 48 and nextByte <= 57 then
							value = value * 10 + (nextByte - 48)
							at = at + 1
						end
					end
					out[#out + 1] = BYTE[value % 256]
					index = at
				elseif byte == 120 then
					local high = hexDigit(text:byte(index + 2))
					local low = hexDigit(text:byte(index + 3))
					if high and low then
						out[#out + 1] = BYTE[high * 16 + low]
						index = index + 4
					else
						out[#out + 1] = "x"
						index = index + 2
					end
				elseif byte == 122 then
					index = index + 2
					while index <= length do
						local space = text:byte(index)
						if space == 32 or space == 9 or space == 10 or space == 13
							or space == 11 or space == 12 then
							index = index + 1
						else
							break
						end
					end
				elseif byte == 117 then
					local hex = text:sub(index + 3, -2):match("^{([^}]*)}")
					local code = hex and tonumber(hex, 16)
					if code then
						out[#out + 1] = utf8(code)
						index = index + 4 + #hex
					else
						out[#out + 1] = "u"
						index = index + 2
					end
				else
					out[#out + 1] = BYTE[byte]
					index = index + 2
				end
			end
		end
	end
	if #out == 1 then return out[1] end
	return table.concat(out)
end

---@param text string the literal as written, delimiters included
---@return string
local function stringValue(text)
	local quote = text:byte(1)
	if quote == 34 or quote == 39 then
		local inner = text:sub(2, -2)
		if not inner:find("\\", 1, true) then return inner end
		return decodeShort(inner)
	end
	if quote == 91 then
		local level = text:match("^%[(=*)%[")
		if level then return text:sub(#level + 3, -(#level + 3)) end
	end
	return decodeShort(text)
end

return stringValue
