--- workspace: m8
--- file: engine-test.lua
local p = jit.os
---@return number
local function f()
	return 1
end
return f
--- edit: 1 engine-test.lua
@@ -4,0 +4,3 @@
+	if p == "Windows" then
+		return "s" --! error[type]@3: expected `number`, found `"s"`
+	end
