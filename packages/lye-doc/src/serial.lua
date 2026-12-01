--[[
	Writing a type graph out as bytes and reading it back.

	The format's tags and singletons live in `lye-doc.serial.format`; the writer and the reader are
	`lye-doc.serial.write` and `lye-doc.serial.read`. This module is the face a caller uses, so a
	require of `lye-doc.serial` keeps answering `write`, `read`, the singletons and the magic.
]]

local format = require("lye-doc.serial.format")
local write = require("lye-doc.serial.write")
local read = require("lye-doc.serial.read")

local serial = {
	write = write.write,
	read = read.read,
	SINGLETONS = format.SINGLETONS,
	MAGIC = format.MAGIC,
}

return serial
