--- workspace: m1
--- file: main.lua
local ffi = require("ffi")
local data = ffi.cast("const char*", "abc")
local nextData = data + 1 --? nextData: ffi.ptr<ffi.char>
local other = ffi.cast("const char*", "x")
local before = other < nextData
local distance = nextData - other --? distance: ffi.ptrdiff_t
ffi.cdef[[ typedef struct { int x; } Pair; ]]
---@alias PairPtr ffi.ptr<Pair>
---@alias BytePtr ffi.ptr<ffi.uint8_t>
---@param p PairPtr
---@return PairPtr
local function nextPair(p) return p + 1 end
---@param a PairPtr
---@param b PairPtr
---@return boolean
---@return ffi.ptrdiff_t
local function comparePair(a, b) return a < b, b - a end
---@param p BytePtr
---@return BytePtr
local function nextByte(p) return p + 1 end
ffi.cdef[[
	int callback_take(int x);
	typedef struct { int (*fp)(int); } CallbackBox;
]]
local box = ffi.new("CallbackBox")
box.fp = ffi.C.callback_take
local floatPointer = ffi.typeof("float*")
local source = ffi.cast(floatPointer, nil)
local value = source[0] --? value: ffi.float
local getEnv = ffi.cast("int32_t(*)(void*, void**, int32_t)", nil)
local statusEnv = getEnv(nil, nil, 0)
local call = ffi.cast("int32_t(*)(int32_t)", nil)
local status = call(1) --? status: number
local wrong = call("x") --! error[type]
local missing = call() --! warning[missing-argument]: missing argument
local function outerCapture(n)
	---@param n integer
	local bounds = {}
	for index = 1, n do bounds[index] = index * 2.0 end
	local function inner(key) return bounds[key] * 2 --! error[nil-read]
	end
	return inner(1)
end
---@class lt.L
---@field l integer
---@class lt.G
---@field g integer
---@return lt.L
---@return lt.G
local function makePair() return { l = 1 }, { g = 1 } end
local first, second = makePair() --? first: lt.L
--? second: lt.G
return { nextData, before, distance, nextPair, comparePair, nextByte, box, value, statusEnv,
	status, wrong, missing, outerCapture, first, second }
