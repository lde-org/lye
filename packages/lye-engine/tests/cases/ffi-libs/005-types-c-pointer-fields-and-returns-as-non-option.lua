--# strict
--# severity unsafe-any=hint
--# hide no-any,plain-table,opaque-cdata,untyped-param
local ffi = require("ffi")
ffi.cdef[[
  typedef struct S S;
  S *get_s(void);
  typedef struct {
    S *handle;
    int plain;
  } Holder;
]]
local p = ffi.C.get_s()
local holder = ffi.new("Holder")
local handle = holder.handle
local nullCheck = p == nil
local fieldNull = handle == nil
return p, holder, handle, nullCheck, fieldNull
--?    ^ ffi.ptr<S>
--?               ^ ffi.ptr<S>
