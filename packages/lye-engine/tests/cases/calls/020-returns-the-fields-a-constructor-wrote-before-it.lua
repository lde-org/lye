--- workspace: m9
--- file: main.lua
local function make()
	local instance = {}
	instance.save = function() return true end
	instance.load = function() return 1 end
	return instance
end
local made = make()
return made.save
--?    ^ { load: fn() -> 1, save: fn() -> true }
