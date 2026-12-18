--- workspace: m21
--- file: engine-test.lua
local function f()
	return 1
end
local function g()
	return 2
end
return f, g
--- edit: 1 engine-test.lua
@@ -2,0 +2,1 @@
+local a = 2
--- edit: 2 engine-test.lua
@@ -4,0 +4,1 @@
+local b = 3
--- edit: 3 engine-test.lua
@@ -3,0 +3,1 @@
+__x. --! warning[undefined-global]@1: undefined global `__x`
