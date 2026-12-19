--- workspace: m1
--- file: main.lua
-- A local table that never leaves the function has every write in view, so a name none of them
-- wrote is a misspelling.
local t = { name = "a", age = 1 }
print(t.nmae) --! error[missing-field]: no field `nmae` on `{ age: 1, extra: number?, name: "a" }`
t.extra = 2
print(t.extra)
-- A table handed to a function may gain fields there, so its unknown reads stay open.
local passed = { name = "b" }
local function fill(target) target.later = 1 end
fill(passed)
print(passed.later)
-- A nil operand is reported where it is, not as the whole expression.
---@param user { name: string, age: integer? }
local function describe(user)
	return user.name .. " is " .. user.age --! error[nil-read]@32: `user.age` is possibly nil
end
---@param n integer?
local function negate(n)
	return -n --! error[nil-read]@10: `n` is possibly nil
end
return describe, negate
