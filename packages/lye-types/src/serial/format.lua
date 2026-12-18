--[[
	The bytes a type entry starts with, the one double scratch every encoder/decoder shares, and
	the little-endian writer/reader primitives the signature cache and the skeleton cache share.
]]

local bit = require("bit")
local buffer = require("string.buffer")
local ffi = require("ffi")

ffi.cdef[[
	union lye_double_union { double d; uint32_t u[2]; };
]]

---@class lye.types.BinaryWriter
---@field buf string.buffer

---@class lye.types.BinaryReader
---@field ptr ffi.ptr<ffi.uint8_t>
---@field len integer
---@field at integer

local format = {
	MAGIC = "LTY\x07",
	DOUBLE = ffi.new("double[1]"),
}

---@return lye.types.BinaryWriter
function format.newWriter()
	return { buf = buffer.new() }
end

---@param writer lye.types.BinaryWriter
---@param needed integer
---@return ffi.ptr<ffi.uint8_t>
function format.reserve(writer, needed)
	return ffi.cast("uint8_t*", writer.buf:reserve(needed))
end

---@param writer lye.types.BinaryWriter
---@param value integer
function format.u32(writer, value)
	local pointer = format.reserve(writer, 4)
	pointer[0] = bit.band(value, 0xFF)
	pointer[1] = bit.band(bit.rshift(value, 8), 0xFF)
	pointer[2] = bit.band(bit.rshift(value, 16), 0xFF)
	pointer[3] = bit.band(bit.rshift(value, 24), 0xFF)
	writer.buf:commit(4)
end

---@param writer lye.types.BinaryWriter
---@param value integer
function format.i32(writer, value)
	if value < 0 then value = value + 4294967296 end
	format.u32(writer, value)
end

---@param writer lye.types.BinaryWriter
---@param value number
function format.f64(writer, value)
	local pointer = format.reserve(writer, 8)
	ffi.cast("double*", pointer)[0] = value
	writer.buf:commit(8)
end

---@param writer lye.types.BinaryWriter
---@param value string
function format.text(writer, value)
	format.u32(writer, #value)
	if #value > 0 then
		writer.buf:put(value)
	end
end

---@param reader lye.types.BinaryReader
---@return integer
function format.readU32(reader)
	local pointer = reader.ptr
	local at = reader.at
	reader.at = at + 4
	local value = bit.bor(pointer[at], bit.lshift(pointer[at + 1], 8),
		bit.lshift(pointer[at + 2], 16), bit.lshift(pointer[at + 3], 24))
	if value < 0 then return value + 4294967296 end
	return value
end

---@param reader lye.types.BinaryReader
---@return integer
function format.readI32(reader)
	local value = format.readU32(reader)
	if value >= 2147483648 then return value - 4294967296 end
	return value
end

---@param reader lye.types.BinaryReader
---@return number
function format.readF64(reader)
	local value = ffi.cast("double*", reader.ptr + reader.at)[0]
	reader.at = reader.at + 8
	return value
end

---@param reader lye.types.BinaryReader
---@return string
function format.readText(reader)
	local length = format.readU32(reader)
	if length == 0 then return "" end
	local value = ffi.string(reader.ptr + reader.at, length)
	reader.at = reader.at + length
	return value
end

return format
