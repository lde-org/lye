--- workspace: m1
--- file: main.lua
-- Classes that declare their fields close a union the way declared shapes do: reading a field
-- only one member carries is a branch mistake until the union is narrowed.
---@class UA
---@field kind "a"
---@field a number
---@class UB
---@field kind "b"
---@field b string
---@param v UA|UB
local function read(v)
	if v.a then return 1 end --! error[missing-field]: no field `a` on `UA|UB`
	return 0
end
---@param v UA|UB
local function narrowed(v)
	if v.kind == "a" then
		return v.a + 1
	end
	return #v.b
end
return read, narrowed
