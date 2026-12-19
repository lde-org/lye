--- workspace: m10
--- file: engine-test.lua
---@return number
local function f()
	return 1
end
return f
--- edit: 1 engine-test.lua
---@return number
local function f() --! error[missing-return]: missing return value of type `number`
	rreturn 1 --! warning[undefined-global]: undefined global `rreturn`
end
return f --? rechecked: 1 --? relowered: 1
--- edit: 2 engine-test.lua
@@ -2,2 +2,2 @@
 local function f() --! error[missing-return]@1: missing return value of type `number`
-	rreturn 1
+	rereturn 1 --! warning[undefined-global]@2: undefined global `rereturn`
--- edit: 3 engine-test.lua
@@ -2,2 +2,2 @@
 local function f() --! error[missing-return]@1: missing return value of type `number`
-	rereturn 1
+	retreturn 1 --! warning[undefined-global]@2: undefined global `retreturn`
--- edit: 4 engine-test.lua
@@ -2,2 +2,2 @@
 local function f() --! error[missing-return]@1: missing return value of type `number`
-	retreturn 1
+	retureturn 1 --! warning[undefined-global]@2: undefined global `retureturn`
--- edit: 5 engine-test.lua
@@ -2,2 +2,2 @@
 local function f() --! error[missing-return]@1: missing return value of type `number`
-	retureturn 1
+	returreturn 1 --! warning[undefined-global]@2: undefined global `returreturn`
--- edit: 6 engine-test.lua
@@ -2,2 +2,2 @@
 local function f() --! error[missing-return]@1: missing return value of type `number`
-	returreturn 1
+	returnreturn 1 --! warning[undefined-global]@2: undefined global `returnreturn`
--- edit: 7 engine-test.lua
-	returnreturn 1
+	return return 1 --! error[type]@2: expected `number`, found `""`
--- edit: 8 engine-test.lua
-	return return 1
+	return jreturn 1 --! warning[undefined-global]@9: undefined global `jreturn`
--- edit: 9 engine-test.lua
-	return jreturn 1
+	return jireturn 1 --! warning[undefined-global]@9: undefined global `jireturn`
--- edit: 10 engine-test.lua
-	return jireturn 1
+	return jitreturn 1 --! warning[undefined-global]@9: undefined global `jitreturn`
--- edit: 11 engine-test.lua
-	return jitreturn 1
+	return jit.return 1
--- edit: 12 engine-test.lua
-	return jit.return 1
+	return jit.oreturn 1 --! error[missing-field]@13: no field `oreturn` on `jitlib`
--- edit: 13 engine-test.lua
-	return jit.oreturn 1
+	return jit.osreturn 1 --! error[missing-field]@13: no field `osreturn` on `jitlib`
--- edit: 14 engine-test.lua
-	return jit.osreturn 1
+	return jit.os return 1 --! error[type]@2: expected `number`, found `"BSD"|"Linux"|"OSX"| …`
--- edit: 15 engine-test.lua
-	return jit.os return 1
+	return jit.os =return 1 --! error[type]@2: expected `number`, found `"BSD"|"Linux"|"OSX"| …`
--- edit: 16 engine-test.lua
-	return jit.os =return 1
+	return jit.os ==return 1 --! error[type]@2: expected `number`, found `boolean` --! error[type]@9: the other operand can never be `""`
--- edit: 17 engine-test.lua
-	return jit.os ==return 1
+	return jit.os == return 1 --! error[type]@2: expected `number`, found `boolean` --! error[type]@9: the other operand can never be `""`
--- edit: 18 engine-test.lua
-	return jit.os == return 1
+	return jit.os == "return 1 --! error[type]@2: expected `number`, found `boolean` --! error[type]@9: the other operand can never be `"return "`
--- edit: 19 engine-test.lua
-	return jit.os == "return 1
+	return jit.os == "Wreturn 1 --! error[type]@2: expected `number`, found `boolean` --! error[type]@9: the other operand can never be `"Wreturn "`
--- edit: 20 engine-test.lua
---@return number
local function f()
	return jit.os == "Wireturn 1 --! error[type]: expected `number`, found `boolean` --! error[type]: the other operand can never be `"Wireturn "`
end
return f --? rechecked: 1 --? relowered: 1
--- edit: 21 engine-test.lua
-	return jit.os == "Wireturn 1
+	return jit.os == "Winreturn 1 --! error[type]@2: expected `number`, found `boolean` --! error[type]@9: the other operand can never be `"Winreturn "`
--- edit: 22 engine-test.lua
-	return jit.os == "Winreturn 1
+	return jit.os == "Windreturn 1 --! error[type]@2: expected `number`, found `boolean` --! error[type]@9: the other operand can never be `"Windreturn "`
--- edit: 23 engine-test.lua
-	return jit.os == "Windreturn 1
+	return jit.os == "Windoreturn 1 --! error[type]@2: expected `number`, found `boolean` --! error[type]@9: the other operand can never be `"Windoreturn "`
--- edit: 24 engine-test.lua
-	return jit.os == "Windoreturn 1
+	return jit.os == "Windowreturn 1 --! error[type]@2: expected `number`, found `boolean` --! error[type]@9: the other operand can never be `"Windowreturn "`
--- edit: 25 engine-test.lua
-	return jit.os == "Windowreturn 1
+	return jit.os == "Windowsreturn 1 --! error[type]@2: expected `number`, found `boolean` --! error[type]@9: the other operand can never be `"Windowsreturn "`
--- edit: 26 engine-test.lua
-	return jit.os == "Windowsreturn 1
+	return jit.os == "Windows"return 1 --! error[type]@2: expected `number`, found `boolean`
--- edit: 27 engine-test.lua
-	return jit.os == "Windows"return 1
+	return jit.os == "Windows" return 1 --! error[type]@2: expected `number`, found `boolean`
--- edit: 28 engine-test.lua
-	return jit.os == "Windows" return 1
+	return jit.os == "Windows" areturn 1 --! error[type]@2: expected `number`, found `boolean`
--- edit: 29 engine-test.lua
-	return jit.os == "Windows" areturn 1
+	return jit.os == "Windows" anreturn 1 --! error[type]@2: expected `number`, found `boolean`
--- edit: 30 engine-test.lua
-	return jit.os == "Windows" anreturn 1
+	return jit.os == "Windows" andreturn 1 --! error[type]@2: expected `number`, found `boolean`
--- edit: 31 engine-test.lua
-	return jit.os == "Windows" andreturn 1
+	return jit.os == "Windows" and return 1 --! error[type]@2: expected `number`, found `boolean`
--- edit: 32 engine-test.lua
-	return jit.os == "Windows" and return 1
+	return jit.os == "Windows" and "return 1 --! error[type]@2: expected `number`, found `boolean`
--- edit: 33 engine-test.lua
-	return jit.os == "Windows" and "return 1
+	return jit.os == "Windows" and "sreturn 1 --! error[type]@2: expected `number`, found `boolean`
--- edit: 34 engine-test.lua
-	return jit.os == "Windows" and "sreturn 1
+	return jit.os == "Windows" and "s"return 1 --! error[type]@2: expected `number`, found `boolean`
--- edit: 35 engine-test.lua
-	return jit.os == "Windows" and "s"return 1
+	return jit.os == "Windows" and "s" return 1 --! error[type]@2: expected `number`, found `boolean`
--- edit: 36 engine-test.lua
-	return jit.os == "Windows" and "s" return 1
+	return jit.os == "Windows" and "s" oreturn 1 --! error[type]@2: expected `number`, found `boolean`
--- edit: 37 engine-test.lua
-	return jit.os == "Windows" and "s" oreturn 1
+	return jit.os == "Windows" and "s" orreturn 1 --! error[type]@2: expected `number`, found `boolean`
--- edit: 38 engine-test.lua
-	return jit.os == "Windows" and "s" orreturn 1
+	return jit.os == "Windows" and "s" or return 1 --! error[type]@2: expected `number`, found `""`
--- edit: 39 engine-test.lua
-	return jit.os == "Windows" and "s" or return 1
+	return jit.os == "Windows" and "s" or 1return 1
--- edit: 40 engine-test.lua
---@return number
local function f()
	return jit.os == "Windows" and "s" or 1
return 1
end
return f --? rechecked: 0 --? relowered: 0
