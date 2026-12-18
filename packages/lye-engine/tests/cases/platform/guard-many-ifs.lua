--# repeat 40 \tif jit.os == "Windows" then local w{i} = {i} end
--[[repeat]]
local linux
if jit.os == "Windows" then
	local windows = require("missing.windows")
else
	linux = require("missing.unavailable") --! error[unresolved-module]: cannot find module `missing.unavailable`
end
return linux
