--- file: use.lua
local h = assert(io.open("x.txt"))
return h:read("*a") --? field h.read@8: fn(file*, ...) -> any, any
