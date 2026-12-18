--- workspace: m1
--- file: main.lua
---@class vk.RawEnums
local vk = {}
---@enum vk.Result
vk.Result = {
	SUCCESS = 0,
	NOT_READY = 1,
	ERROR_OUT_OF_HOST_MEMORY = -1,
	ERROR_OUT_OF_DEVICE_MEMORY = -2,
	ERROR_FEATURE_NOT_PRESENT = -8,
	ERROR_OUT_OF_DATE_KHR = -1000001004,
}
---@param code vk.Result
local function takeResult(code) end
takeResult(vk.Result.ERROR_OUT_OF_HOST_MEMORY)
---@class vk2.RawEnums
local vk2 = {}
---@enum vk2.BlendFactor
vk2.BlendFactor = {
	ZERO = 0b0,
	ONE = 0b1,
	MASK = 0x1_f,
	THOUSAND = 1_000,
	IMAG = 1i,
	WIDE = 1ULL,
}
---@param f vk2.BlendFactor
local function takeBlend(f) end
takeBlend(vk2.BlendFactor.ZERO)
takeBlend(vk2.BlendFactor.MASK)
takeBlend(vk2.BlendFactor.THOUSAND)
takeBlend(vk2.BlendFactor.WIDE)
---@class gl.RawEnums
local gl = {}
---@enum gl.DataType
gl.DataType = {
	Float = 0x1406,
	UnsignedInt = 0x1405,
	UnsignedShort = 0x1403,
	Int = 0x1404,
	UnsignedByte = 0x1401,
	Byte = 0x1400,
	Short = 0x1402,
	HalfFloat = 0x140B,
}
local byByte = gl.DataType.Byte
return { vk, vk2, gl, byByte }
