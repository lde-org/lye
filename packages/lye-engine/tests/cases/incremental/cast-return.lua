--# requirePaths ?.lua
--- file: m.lua
---@class Foo
---@field fooOnly number
---@class Bar
---@field barOnly number
---@type any?
local anything
function M.make()
	return anything --[[@as Foo]]
end
--- file: user.lua
local m = require("m")
local x = m.make()
--- edit: 1 m.lua
-	return anything --[[@as Foo]]
+	return anything --[[@as Bar]]
--- edit: 2 m.lua
-	return anything --[[@as Bar]]
+	return anything --[[@as Foo]]
