--- workspace: m9
--- file: engine-test.lua
local list = { 1, 2, 3 }
for i, item in ipairs(list) do
	-- @obs:0 item --? item@1: number
end
