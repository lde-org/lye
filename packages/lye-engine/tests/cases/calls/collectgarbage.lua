--- workspace: m1
--- file: main.lua
local count = collectgarbage("count") --? count: number
local step = collectgarbage("step", 1) --? step: boolean
local pause = collectgarbage("setpause", 100) --? pause: integer
local mul = collectgarbage("setstepmul", 100) --? mul: integer
local collect = collectgarbage("collect") --? collect: integer
local stop = collectgarbage("stop") --? stop: integer
local restart = collectgarbage("restart") --? restart: integer
local none = collectgarbage() --? none: integer
local unknownOption = collectgarbage("not an option") --? unknownOption: boolean|number --! error[type]: no overload of `collectgarbage` matches the arguments
return count, step, pause, mul, collect, stop, restart, none, unknownOption
