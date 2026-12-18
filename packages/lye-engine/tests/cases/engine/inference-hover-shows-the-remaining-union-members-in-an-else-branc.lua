--- file: m.lua
---@alias Event "keyPress" | "scroll" | "quit" | "resize"
---@param event Event
local function remaining(event)
	if event == "quit" then
		return
	else
		local chosen = event --? node@18: "keyPress"|"resize"|"scroll"
		return chosen
	end
end
