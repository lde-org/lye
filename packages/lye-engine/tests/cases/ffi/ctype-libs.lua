--- workspace: m1
--- file: main.lua
local ffi = require("ffi")
ffi.cdef[[ typedef struct { int x; } PointA; ]]
local pointTypeA = ffi.typeof("PointA") --? pointTypeA: ffi.ctype<PointA>
local pointA = pointTypeA() --? pointA: PointA
local xA = pointA.x --? xA: number
local intsTypeA = ffi.typeof("int[?]") --? intsTypeA: ffi.ctype<ffi.array<ffi.int>>
local intsA = intsTypeA(4) --? intsA: ffi.array<ffi.int>
local firstA = intsA[0] --? firstA: ffi.int
ffi.cdef[[ typedef struct { int x; } PointB; ]]
local pointTypeB = ffi.typeof("PointB")
local madeB = ffi.new(pointTypeB) --? madeB: PointB
local initializedB = ffi.new(pointTypeB, { x = 1 }) --? initializedB: PointB
local intsTypeB = ffi.typeof("int[?]")
local intsB = ffi.new(intsTypeB, 4) --? intsB: ffi.array<ffi.int>
local fromStringB = ffi.new("PointB") --? fromStringB: PointB
local stringIntsB = ffi.new("int[4]") --? stringIntsB: ffi.array<ffi.int, 4>
ffi.cdef[[ typedef struct { int x; } PointC; ]]
local pointPointerTypeC = ffi.typeof("PointC*")
local pointerC = ffi.cast(pointPointerTypeC, nil) --? pointerC: ffi.ptr<PointC>
local fromStringC = ffi.cast("PointC*", nil) --? fromStringC: ffi.ptr<PointC>
local intPointerC = ffi.cast("int*", nil) --? intPointerC: ffi.ptr<ffi.int>
ffi.cdef[[ typedef struct { int x; } PointD; ]]
---@param value unknown
local function readPointType(value)
	local pointType = ffi.typeof("PointD")
	if ffi.istype(pointType, value) then
		local x = value.x --? x: number
		return x
	end
	return 0
end
---@type unknown
local unknownValue
local isPointD = ffi.istype("PointD", unknownValue) --? isPointD: boolean
ffi.cdef[[ typedef struct { int x; double y; } PointE; ]]
local pointTypeE = ffi.typeof("PointE")
local sizeE = ffi.sizeof(pointTypeE) --? sizeE: integer
local alignE = ffi.alignof(pointTypeE) --? alignE: integer
local offsetE = ffi.offsetof(pointTypeE, "y") --? offsetE: integer
local stringSizeE = ffi.sizeof("PointE")
local stringAlignE = ffi.alignof("PointE")
local stringOffsetE = ffi.offsetof("PointE", "y")
local totalE = sizeE + alignE + offsetE + stringSizeE + stringAlignE + stringOffsetE
ffi.cdef[[ typedef struct { int x; } PointF; ]]
---@class PointClassF: PointF
---@field x number
---@field label string
local PointClassF = {}
local baseTypeF = ffi.typeof("PointF")
local directF = ffi.metatype("PointF", PointClassF) --? directF: ffi.ctype<PointClassF>
local fromDirectF = directF() --? fromDirectF: PointClassF
local nestedF = ffi.metatype(ffi.typeof("PointF"), PointClassF) --? nestedF: ffi.ctype<PointClassF>
local fromNestedF = nestedF() --? fromNestedF: PointClassF
local fromVariableF = ffi.metatype(baseTypeF, PointClassF) --? fromVariableF: ffi.ctype<PointClassF>
local fromVarF = fromVariableF() --? fromVarF: PointClassF
local labelF = fromDirectF.label --? labelF: string
ffi.cdef[[ typedef struct { int x; } PointG; ]]
---@class PointClassG: PointG
---@field x number
---@field label string
local PointClassG = {}
local baseTypeG = ffi.typeof("PointG")
local RefG = ffi.metatype(baseTypeG, PointClassG) --? RefG: ffi.ctype<PointClassG>
local madeG = RefG() --? madeG: PointClassG
local labelG = madeG.label --? labelG: string
ffi.cdef[[ typedef struct { int x; } PointH; ]]
---@type table<string, string>
local defsH = { point = "PointH" }
---@type table<string, string>
local formattedH = { point = "PointH", other = "PointH*" }
local literalDefsH = { point = "PointH", other = "PointH*" }
---@param name string
local function useDynamicCType(name)
	local ctype = ffi.typeof(name)
	local made = ffi.new(name)
	local defName = defsH[name]
	assert(defName)
	local casted = ffi.cast(defName, nil)
	local formattedName = formattedH[name]
	assert(formattedName)
	local formattedCast = ffi.cast(formattedName, nil)
	local alsoName = defsH[name]
	assert(alsoName)
	local also = ffi.typeof(alsoName)
	local concat = ffi.typeof("Vk" .. name)
	local byLiteral
	for _, funcType in pairs(literalDefsH) do
		byLiteral = ffi.typeof(funcType)
	end
	return ctype, made, casted, formattedCast, also, concat, byLiteral
end
local function untypedCType(ffiName)
	return ffi.typeof("Vk" .. ffiName)
end
ffi.cdef[[ typedef struct { int x; } PointI; ]]
---@type fun(...): PointI
local ctorI = ffi.typeof("PointI")
local pointI = ctorI()
local pointIX = pointI.x --? pointIX: number
ffi.cdef[[ typedef struct { int x; } PointJ; ]]
local pointTypeJ = ffi.typeof("PointJ")
---@param ct ffi.ct*
local function sizeOfCt(ct)
	return ffi.sizeof(ct)
end
local sizeJ = sizeOfCt(pointTypeJ) --? sizeJ: integer
ffi.cdef[[
  typedef struct { int x; double y; } SFields;
  SFields *get_s_fields(void);
]]
local pf = ffi.C.get_s_fields()
local px = pf.x --? px: number
local py = pf.y --? py: number
local pz = pf[0].x + 1 --? pz: number
---@class ShapeO
---@field url string?
---@class ShapeT
---@field url string
---@field opts ShapeO
---@field buf string.buffer?
---@param t ShapeT
local function takeShapeT(t) end
---@param url string
---@param opts ShapeO?
---@return ShapeT
local function addShape(url, opts)
	opts = opts or {}
	opts.url = opts.url or url
	---@type ShapeT
	local state = { url = url, opts = opts }
	local function readShape()
		local stateCheck = state --? stateCheck: ShapeT
		return stateCheck.buf
	end
	readShape()
	takeShapeT(state)
	return state
end
---@class BatchRun
local BatchRun = {}
BatchRun.__index = BatchRun
---@return integer
function BatchRun:run()
	while true do
		local x = 1
		if x == nil then break end
	end
	return 1
end
ffi.cdef[[
  typedef struct SPtr SPtr;
  SPtr *get_s_ptr(void);
  typedef struct {
    SPtr *handle;
    int plain;
  } SPtrHolder;
]]
local sp = ffi.C.get_s_ptr() --? sp: ffi.ptr<SPtr>
local spHolder = ffi.new("SPtrHolder")
local spHandle = spHolder.handle --? spHandle: ffi.ptr<SPtr>
local spNull = sp == nil
local fieldNull = spHandle == nil
ffi.cdef[[
  typedef int CURLcodeX;
  typedef struct CURLX CURLX;
  CURLcodeX first_fn_x(void);
]]
ffi.cdef[[
  CURLcodeX second_fn_x(void);
  typedef struct {
    CURLcodeX result;
    int plain;
    CURLX *handle;
  } SX;
]]
local codeX = ffi.C.second_fn_x() --? codeX: number
local sX = ffi.new("SX")
local resultX = sX.result --? resultX: number
local handleX = sX.handle --? handleX: ffi.ptr<CURLX>
return { pointA, intsA, madeB, initializedB, intsB, pointerC, readPointType, totalE,
	PointClassF, PointClassG, useDynamicCType, untypedCType, ctorI, sizeJ, px, py, pz,
	addShape, BatchRun, sp, spHolder, spHandle, spNull, fieldNull, codeX, sX, resultX, handleX }
