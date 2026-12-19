--- workspace: m1
--- file: main.lua
-- A field a branch writes before the table is returned may be absent: the returned shape
-- carries it as optional instead of dropping it.
local function make(flag)
	local t = { a = 1 }
	if flag then
		t.b = 2
	end
	return t
end
local b = make(true).b --? b: number?
return b
