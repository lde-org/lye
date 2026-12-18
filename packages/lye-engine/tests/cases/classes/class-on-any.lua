local dyn = require(os.getenv("X") or "y")
---@class ClassAny.LocalK
---@field new fun(): ClassAny.LocalK
local LocalK = dyn.K
local made = LocalK.new() --? made: ClassAny.LocalK
---@class R.Backend
---@field EventLoop R.EventLoop
---@class R.EventLoop
---@field new fun(): R.EventLoop
local backendApi = ... --[[@as R.Backend]]
local EventLoop = backendApi.EventLoop
local eventLoopMade = EventLoop.new()
return made, eventLoopMade
