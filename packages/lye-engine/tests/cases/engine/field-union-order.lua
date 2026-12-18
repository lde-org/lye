--- workspace: ab
--- file: A.lua
---@class A
---@field x string?
local A = {}
--- file: B.lua
---@class B
local B = {}
--- file: main.lua
---@param v A|B
local function f(v)
	return v.x --? v@9: A|B --? field v.x@9: string?
end
--- workspace: ba
--- file: B.lua
---@class B
---@field x string?
local B = {}
--- file: A.lua
---@class A
local A = {}
--- file: main.lua
---@param v B|A
local function f(v)
	return v.x --? v@9: A|B --? field v.x@9: string?
end
