--[[
	Structural encoding. The writer and the reader are separate modules; this is the face a caller
	uses, so `require("lye-types.serial")` answers `encode` and `decode`.
]]

local store = require("lye-types.store")
local encodeModule = require("lye-types.serial.encode")
local decodeModule = require("lye-types.serial.decode")
local format = require("lye-types.serial.format")

local Methods = store.Methods
Methods.encode = encodeModule.encode
Methods.decode = decodeModule.decode
Methods.encodeRoots = encodeModule.encodeRoots
Methods.decodeRoots = decodeModule.decodeRoots

return {
	encode = encodeModule.encode,
	decode = decodeModule.decode,
	encodeRoots = encodeModule.encodeRoots,
	decodeRoots = decodeModule.decodeRoots,
	MAGIC = format.MAGIC,
}
