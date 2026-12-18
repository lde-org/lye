--- workspace: m13
--- file: engine-test.lua
local raw = jit.os == "Windows" ? "win" : "linux" --? raw@10: string
return raw
--- edit: 1 engine-test.lua
local raw = jit.os == "Windows" ? "win" : "linux" --? raw@9: string
return raw
