--- workspace: m2
--- file: main.lua
local ffi = require("ffi")
---@type ffi.ptr<string> # --! error[type]: does not satisfy constraint --! error[type]: does not satisfy constraint
local badPointer
---@type ffi.array<table> # --! error[type]: does not satisfy constraint --! error[type]: does not satisfy constraint
local badArray
---@type ffi.ptr<unknown>
local voidPointer
---@type ffi.ptr<ffi.byte>
local bytePointer
---@type ffi.array<ffi.int, 4>
local intsType
---@type ffi.ptr<unknown>
local voidIndex
local hole = voidIndex[0] --! error[index]: cannot index `ffi.ptr<unknown>`
voidIndex[1] = 2 --! error[index]: cannot index `ffi.ptr<unknown>`
---@type ffi.ptr<ffi.int>
local typedIndex
local far = typedIndex[400]
typedIndex[401] = 3
---@type ffi.ptr<unknown>
local voidConvert
---@type ffi.ptr<ffi.int>
local typedConvert
voidConvert = typedConvert
typedConvert = voidConvert
---@type ffi.array<ffi.int, 4>
local intArray
---@type ffi.ptr<ffi.int>
local intPointer
intPointer = intArray
---@type ffi.ptr<ffi.double>
local doublePointer
doublePointer = intArray --! error[type]: expected `ffi.ptr<ffi.double>`
---@type ffi.array<ffi.float>
local floatArray
---@type ffi.ptr<ffi.float>?
local optionalFloat
---@type ffi.ptr<ffi.float>
local floatPointer
floatPointer = optionalFloat or floatArray
---@type ffi.array<ffi.int, 4>
local intBounds
local inRangeBounds = intBounds[3]
local highBounds = intBounds[4] --! warning[index-out-of-bounds]
local negativeBounds = intBounds[-1] --! warning[index-out-of-bounds]
intBounds[9] = 1 --! warning[index-out-of-bounds]
local uncheckedBounds = typedIndex[900]
---@type ffi.array<ffi.int>
local vlaBounds
local vlaRead = vlaBounds[900]
---@type ffi.array<ffi.int>
local vla
local firstVla = vla[0]
local farVla = vla[9999]
ffi.cdef[[
	typedef struct { int x; } VecConvert;
	typedef struct { long sec; } wl_timespec_convert;
	int take_convert(int n, bool b, const char *s, void *p, VecConvert *v, wl_timespec_convert *ts);
]]
---@type ffi.int
local nConvert = 5
---@type ffi.bool
local flagConvert = true
---@type ffi.ptr<ffi.char>
local textConvert = "abc"
local vecConvert = ffi.new("VecConvert")
local tsConvert = ffi.new("wl_timespec_convert")
ffi.C.take_convert(nConvert, flagConvert, "abc", vecConvert, vecConvert, tsConvert)
ffi.C.take_convert(1, true, textConvert, nil, nil, tsConvert)
---@param v VecConvert
local function mkConvert(v) end
mkConvert({ x = 1 })
ffi.cdef[[ typedef struct { int x; } VecCopy; ]]
local structCopy = ffi.new("VecCopy")
local bytesCopy = ffi.new("uint8_t[16]")
local typedCopy = ffi.cast("int*", ffi.new("int[4]"))
local otherCopy = ffi.cast("double*", ffi.new("double[2]"))
local voidCopy = ffi.cast("void*", nil)
local bytePtrCopy = ffi.cast("uint8_t*", nil)
local structPtrCopy = ffi.cast("VecCopy*", nil)
ffi.copy(bytesCopy, structCopy, 4)
ffi.copy(structCopy, bytesCopy, 4)
ffi.copy(bytePtrCopy, structPtrCopy, 4)
ffi.copy(structPtrCopy, bytePtrCopy, 4)
ffi.copy(typedCopy, voidCopy, 4)
ffi.copy(voidCopy, typedCopy, 4)
ffi.copy(typedCopy, otherCopy, 4) --! error[type]: `ffi.ptr<ffi.int>`
ffi.cdef[[
	typedef struct { long sec; long nsec; } wl_timespec2;
	int take_ts(wl_timespec2 *ts);
	int memcmp_ts(const void *a, const void *b, size_t n);
]]
---@class TimeValue: wl_timespec2
---@field sec integer
---@field nsec integer
---@type TimeValue
local timespec2 = ffi.new("wl_timespec2")
ffi.C.take_ts(timespec2)
ffi.C.memcmp_ts(timespec2, timespec2, 8)
local otherTs = ffi.new("wl_timespec2")
ffi.fill(timespec2, 8, 0)
ffi.copy(otherTs, timespec2, 8)
ffi.cdef[[ typedef struct wl_node { int x; } wl_node; ]]
---@class BaseNodeX: wl_node
---@field x number
---@type ffi.ptr<BaseNodeX>
local baseNodePtr
---@type ffi.ptr<wl_node>
local basePtr = baseNodePtr
ffi.copy(basePtr, baseNodePtr, 4)
ffi.cdef[[ typedef int (*cb_t)(int); ]]
local cbCast = ffi.cast("cb_t", function(x) return x end)
cbCast:free()
cbCast:set(function(x) return x end)
local cbOk = cbCast(3)
local cbBad = cbCast("text") --! error[type]: expected `number`
ffi.cdef[[ typedef struct wl_node2 { int x; } wl_node2; ]]
---@class BaseNode2: wl_node2
---@field x number
---@class DerivedNode2: BaseNode2
---@type ffi.ptr<BaseNode2>
local baseNode2
---@type ffi.ptr<DerivedNode2>
local derivedNode2 = baseNode2 --! error[type]: expected `ffi.ptr<DerivedNode2>`
local offsetValues = ffi.new("uint32_t[4]")
local offset = offsetValues[1]
local moved = offsetValues + offset
local otherMoved = ffi.cast("uint32_t*", nil) + offsetValues[2]
ffi.copy(offsetValues + offset, offsetValues, 4)
ffi.cdef[[ typedef struct { int x; } wl_node3; ]]
---@class NodeMeta: wl_node3
---@field x number
local NodeMeta = {}
local ctypeArray = ffi.typeof("wl_node3[?]")
ffi.metatype("wl_node3", NodeMeta)
local metaArray = ffi.new("wl_node3[?]", 2)
local laterArray = ctypeArray(2)
---@type ffi.ptr<NodeMeta>
local metaPtr = metaArray
---@type ffi.ptr<NodeMeta>
local laterMetaPtr = laterArray
local oneNode = ffi.new("wl_node3")
---@type NodeMeta
local nodeValue = oneNode
local castedNode = ffi.cast("wl_node3*", nil)
---@type ffi.ptr<NodeMeta>
local castMetaPtr = castedNode
return { badPointer, badArray, voidPointer, bytePointer, intsType, hole, far, intPointer,
	doublePointer, floatPointer, inRangeBounds, highBounds,
	negativeBounds, uncheckedBounds, vlaRead, firstVla, farVla, vecConvert, structCopy,
	bytesCopy, typedCopy, otherCopy, timespec2, otherTs, baseNodePtr, basePtr, cbOk, cbBad,
	derivedNode2, moved, otherMoved, metaPtr, laterMetaPtr, nodeValue, castMetaPtr }
