local ffi = require("ffi")
ffi.cdef[[
struct curl_blob {
  void *data;
  size_t len;
  unsigned int flags;
};
]]
local caBlob ---@type ffi.cdata*?
local pem = os.getenv("X") or ""
caBlob = ffi.new("struct curl_blob")
caBlob.len = #pem
local plainBlob = ffi.new("struct curl_blob")
plainBlob.len = 1
---@type ffi.cdata*?
local typedBlob
typedBlob = ffi.new("struct curl_blob")
typedBlob.len = 2
local badBlob = ffi.new("struct curl_blob")
badBlob.bogus = 1 --! error[missing-field]: bogus
local function inlineFunctionPointer(x)
	local cb = ffi.cast("int (*)(int)", function(value) return value end)
	cb:free()
	cb:set(function(value) return value end)
	local n = cb(1) --? n: number
	local m = n + 1 --? m: number
	return cb, m, x
end
local callbackBad = ffi.cast("int32_t(*)(int32_t)", nil)
local status = callbackBad(1)
local wrong = callbackBad("x") --! error[type]: number
ffi.cdef[[
struct OpsA { int32_t (*Count)(void *); };
struct EnvA { const struct OpsA *ops; };
]]
---@param env ffi.ptr<EnvA>
local function readOpsA(env)
	local n = env.ops.Count(env) --? n: number
	local sum = n + 1 --? sum: number
	return sum
end
ffi.cdef[[
typedef int32_t (*count_fnB)(void *);
struct OpsB {
	count_fnB Count;
	count_fnB Counts[2];
	int32_t (*Inline[2])(void *);
};
struct EnvB { const struct OpsB *ops; };
]]
---@param env ffi.ptr<EnvB>
local function readOpsB(env)
	local a = env.ops.Count(env) --? a: number
	local b = env.ops.Counts[0](env) --? b: number
	local c = env.ops.Inline[0](env) --? c: number
	return a + b + c
end
---@param env ffi.ptr<EnvB>
local function readOpsBBad(env)
	return env.ops.Count("not a pointer") --! error[type]
end
ffi.cdef[[ struct REnvC { void **functions; }; ]]
local function readVoidStar(jni)
	local env = ffi.cast("struct REnvC*", jni)
	local functions = env.functions --? functions: ffi.ptr<ffi.ptr<unknown>>
	local raw = functions[0] --? raw: ffi.ptr<unknown>
	local fn = ffi.cast("void*(*)(void*, int32_t, void*, void*)", raw)
	return fn(env, 1, raw, nil), functions, raw
end
ffi.cdef[[
typedef struct { int sType; int flags; } VkThingD;
]]
---@enum EDyn
local EDyn = { A = 1, B = 2 }
local function dynamicConstructor(ffiName, structureType)
	local cons = ffi.typeof("VkThingD" .. ffiName) or error("missing")
	local info = cons()
	info.sType = structureType
	info.sType = EDyn.A
	local arrayCons = ffi.typeof("VkThingD" .. ffiName .. "[?]")
	local array = arrayCons(2)
	array[0].sType = structureType
	array[0].sType = EDyn.A
	return info, array
end
local function dynamicCast(ptr)
	local defs = { f = "int(*)(int)" }
	local cached
	return function()
		if cached then return cached(1) end
		local fn = ffi.cast(defs.f, ptr)
		if fn == nil then error("missing function pointer") end
		cached = fn
		return fn(1)
	end
end
local bit = require("bit")
local vk = {}
vk.WHOLE_SIZE = bit.bnot(0ULL)
local x = vk.WHOLE_SIZE --? x: ffi.cnum*
local raw64 = 0ULL --? raw64: ffi.cnum*
ffi.cdef[[ typedef char GLcharD; ]]
local buf = ffi.new("GLcharD[?]", 4) --? buf: ffi.array<ffi.char>
local ptr = ffi.cast("GLcharD*", buf) --? ptr: ffi.ptr<ffi.char>
local text = ffi.string(buf)
local text2 = ffi.string(ptr)
ffi.cdef[[ typedef unsigned int GLuintD; ]]
local values = ffi.new("GLuintD[?]", 2) --? values: ffi.array<number>
---@param p ffi.ptr<number>
local function takeNumberPtr(p) end
---@param p ffi.ptr<ffi.uint32_t>
local function takeU32Ptr(p) end
takeNumberPtr(values)
takeU32Ptr(values)
return { caBlob, badBlob, inlineFunctionPointer, callbackBad, status, wrong, readOpsA,
	readOpsB, readOpsBBad, readVoidStar, dynamicConstructor, dynamicCast, x, raw64,
	text, text2, values }
