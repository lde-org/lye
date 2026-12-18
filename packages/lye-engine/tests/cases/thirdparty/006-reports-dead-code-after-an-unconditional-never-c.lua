--- workspace: m1
--- file: main.lua
local function f(token, ordered, tokens)
	if type(token) ~= "string" then
		error("bad token")
	end
	if ordered then
		return tokens[1]
	end
	return nil
end
