--- workspace: m2
--- file: main.lua
local ffi = require("ffi")
ffi.cdef[[ typedef struct { uint64_t n; } FfiCallS; ]]
---@param p ffi.cdata*
local function cnumNumber(p)
	local value = tonumber(p.n) --? value: number
	return value
end
---@param p ffi.cdata*
local function intptrNumber(p)
	local q = p --[[@as ffi.intptr_t]]
	local value = tonumber(q) --? value: number
	return value
end
ffi.cdef[[
  typedef struct { int msg; int *data; } CURLMsg;
  int use_msg(int clock, CURLMsg *msg);
]]
---@param p ffi.ptr<CURLMsg>
local function readStruct(p)
	return p.msg, p.data
end
local structArray = ffi.new("CURLMsg[1]")
ffi.C.use_msg(1, structArray[0])
return { cnumNumber, intptrNumber, readStruct, structArray }
