--- workspace: m1
--- file: main.lua
-- `getmetatable(v) == Class` proves `v` is an instance of the class: the class table's type is
-- the type of what `setmetatable(..., Class)` makes. The other edge proves nothing.
---@class Box
---@field size integer
local Box = {}
Box.__index = Box

---@class Crate
---@field label string
local Crate = {}
Crate.__index = Crate

---@param value unknown
local function sizeOf(value)
	if type(value) == "table" and getmetatable(value) == Box then
		local box = value --? box: Box
		return box.size
	end
	local other = value --? other: unknown
	return 0
end

---@param value Box|Crate
local function describe(value)
	if Crate == getmetatable(value) then
		local crate = value --? crate: Crate
		return crate.label
	end
	return "box"
end

---@param value table
local function nested(value)
	-- The class table is a capture here, not a local of this function.
	---@param item table
	local function check(item)
		if getmetatable(item) == Box then
			local box = item --? box: Box
			return box.size
		end
		return 0
	end
	return check(value)
end

-- A bare metatable is not a class: the value is not given the metatable's own shape.
local MARK = { tag = "mark" }
---@param value table
local function marked(value)
	if getmetatable(value) == MARK then
		local plain = value --? plain: table
		return plain
	end
end

---@param value unknown
local function shadowed(value)
	local getmetatable = function(_) return Box end
	if getmetatable(value) == Box then
		local still = value --? still: unknown
		return still
	end
end

return { sizeOf, describe, nested, marked, shadowed }
