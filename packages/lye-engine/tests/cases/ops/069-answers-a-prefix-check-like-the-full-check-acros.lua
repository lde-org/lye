--- workspace: m2
--- file: main.lua
local function f(cond)
	local x = 1
	::top::
	local y = x
	x = "s"
	if cond then goto top end
	return y
end
