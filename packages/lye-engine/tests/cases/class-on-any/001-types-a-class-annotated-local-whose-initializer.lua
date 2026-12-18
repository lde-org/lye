local dyn = require(os.getenv("X") or "y")
---@class K
---@field new fun(): K
local K = dyn.K
local made = K.new()
--?          ^ K
return made
--?    ^ K
