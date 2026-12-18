local function stop() error("x") end
local function f()
	stop()
	local a = 1
	return a
end
return f
