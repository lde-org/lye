--# defer
--# query-first
--- file: e4b.lua
local function new()
	local this = {}
	return function() return this end
end
return new
--- edit: 1 e4b.lua
@@ -2,2 +2,1 @@
-	local this = {}
 	return function() return this end --? node@27: unknown --! warning[undefined-global]: undefined global `this`
--- edit: 2 e4b.lua
@@ -2,0 +2,1 @@
+	local this = {}
