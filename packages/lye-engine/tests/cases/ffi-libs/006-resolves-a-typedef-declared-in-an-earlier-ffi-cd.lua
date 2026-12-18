--# strict
--# severity unsafe-any=hint
--# hide no-any,plain-table,opaque-cdata,untyped-param
--- workspace: m1
--- file: main.lua
local ffi = require("ffi")
ffi.cdef[[
  typedef int CURLcode;
  typedef struct CURL CURL;
  CURLcode first_fn(void);
]]
ffi.cdef[[
  CURLcode second_fn(void);
  typedef struct {
    CURLcode result;
    int plain;
    CURL *handle;
  } S;
]]
local code = ffi.C.second_fn()
local s = ffi.new("S")
local result = s.result
local handle = s.handle
return code, s, result, handle
--?    ^ number
--?             ^ number
--?                     ^ ffi.ptr<CURL>
