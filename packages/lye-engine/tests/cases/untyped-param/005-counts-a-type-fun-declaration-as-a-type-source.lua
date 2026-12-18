--# strict
--# severity untyped-param=error
--# hide no-any,plain-table,unsafe-any,opaque-cdata
---@type fun(path: string)
local readAsset = function(path) return path end
return readAsset
