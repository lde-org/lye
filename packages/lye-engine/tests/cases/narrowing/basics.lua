--# severity unsafe-any=hint
---@class ShapeA
---@field kind string
---@field a number
---@class ShapeB
---@field kind number
---@param v string?
local function truthyName(v)
	local inside
	if v then
		inside = v
		local checked = v --? checked: string
	end
	local outside = v
	--? outside: string?
	return inside, outside
end
---@param b { value: string? }
local function truthyField(b)
	local inside
	if b.value then
		inside = b.value
		local checked = b.value --? checked: string
	end
	local outside = b.value
	--? outside: string?
	return inside, outside
end
---@param v string?
local function nilCompare(v)
	local inside
	if v ~= nil then
		inside = v
		local checked = v --? checked: string
	end
	local outside = v
	--? outside: string?
	return inside, outside
end
---@param v number|string
local function typeCompare(v)
	local inside
	if type(v) == "number" then
		inside = v
		local checked = v --? checked: number
	end
	local outside = v
	--? outside: number|string
	return inside, outside
end
---@param v boolean|nil
local function literalCompare(v)
	local inside
	if v == true then
		inside = v
		local checked = v --? checked: true
	end
	local outside = v
	--? outside: false|nil|true
	return inside, outside
end
---@param x { kind: "a" }|{ kind: "b" }
local function discriminant(x)
	local inside
	if x.kind == "a" then
		inside = x
		local checked = x --? checked: { kind: "a" }
	end
	local outside = x
	--? outside: { kind: "a" }|{ kind: "b" }
	return inside, outside
end
---@param v string|number|nil
local function conjunction(v)
	if v and type(v) == "string" then
		local checked = v --? checked: string
		return checked
	end
	return nil
end
---@param v boolean|number|string
local function disjunction(v)
	if type(v) == "number" or type(v) == "string" then
		local checked = v --? checked: number|string
		return checked
	end
	return nil
end
---@param v number|string|nil
local function negation(v)
	if not v then
		return nil
	end
	local checked = v --? checked: number|string
	return checked
end
---@param v string?
local function conditionName(v)
	local inside
	local ok = v ~= nil
	if ok then
		inside = v
		local checked = v --? checked: string
	end
	local outside = v
	--? outside: string?
	return inside, outside
end
---@param v string?
local function earlyReturn(v)
	if not v then return end
	local after = v
	--? after: string
	return after
end
---@param v string?
local function asserted(v)
	assert(v)
	local after = v
	--? after: string
	return after
end
---@param v string?
local function whileCond(v)
	local inside
	while v do
		inside = v
		local checked = v --? checked: string
		break
	end
	local outside = v
	--? outside: string?
	return inside, outside
end
local function platformFold()
	if jit.os == "Windows" then
		local n = 1
		return n
	end
	return nil
end
---@param t ShapeA|ShapeB
local function fieldTypeUnion(t)
	if type(t.kind) == "string" then
		local z = t
		--? z: ShapeA
		return z
	end
	return nil
end
