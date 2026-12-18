--# requirePaths ?.lua
--- file: openmod.lua
local config = { API_URL = "https://api.example" }
for _, name in ipairs({ "load", "save" }) do
	config[name] = name
end
--- file: main.lua
const config = require("openmod")
