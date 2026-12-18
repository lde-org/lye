--# defer-drain
--# query-first
--- file: r1-recovered.lua
local function g(id)
	if id == 0 then --? node@5: any
		return function()
		end
	end
end
local primary = g(0) --? node@17: fn(any) -> (fn())?
---@return number
function now() --! warning[undefined-global]: undefined global `now`
	if primary ~= nil then --? node@5: (fn())?
	end
	return 1
end
--- edit: 1 r1-recovered.lua
@@ -2,1 +2,1 @@
 	if id == 0 then --? node@5: any
@@ -7,1 +7,1 @@
 local primary = g(0) --? node@17: fn(any) -> (fn())?
@@ -9,2 +9,2 @@
 function now() --! warning[undefined-global]: undefined global `now`
-	if primary ~= nil then
+	local x = if primary ~= nil then --? node@12: "" --? node@15: (fn())?
--- edit: 2 r1-recovered.lua
@@ -2,1 +2,1 @@
 	if id == 0 then --? node@5: any
@@ -7,1 +7,1 @@
 local primary = g(0) --? node@17: fn(any) -> (fn())?
@@ -9,2 +9,2 @@
 function now() --! warning[undefined-global]: undefined global `now`
-	local x = if primary ~= nil then
+	if primary ~= nil then --? node@5: (fn())?
