--- workspace: m9
--- file: engine-test.lua
local x = 1
local function f()
	x = 2
	return x
end
return f
--- edit: 1 engine-test.lua
-	x = 2
+	ix = 2
--- edit: 2 engine-test.lua
-	ix = 2
+	ifx = 2
--- edit: 3 engine-test.lua
-	ifx = 2
+	if x = 2
--- edit: 4 engine-test.lua
-	if x = 2
+	if jx = 2 --! warning[undefined-global]@5: undefined global `jx`
--- edit: 5 engine-test.lua
-	if jx = 2
+	if jix = 2 --! warning[undefined-global]@5: undefined global `jix`
--- edit: 6 engine-test.lua
-	if jix = 2
+	if jitx = 2 --! warning[undefined-global]@5: undefined global `jitx`
--- edit: 7 engine-test.lua
-	if jitx = 2
+	if jit.x = 2 --! error[missing-field]@9: no field `x` on `jitlib`
--- edit: 8 engine-test.lua
-	if jit.x = 2
+	if jit.ox = 2 --! error[missing-field]@9: no field `ox` on `jitlib`
--- edit: 9 engine-test.lua
-	if jit.ox = 2
+	if jit.osx = 2 --! error[missing-field]@9: no field `osx` on `jitlib`
--- edit: 10 engine-test.lua
-	if jit.osx = 2
+	if jit.os x = 2
--- edit: 11 engine-test.lua
-	if jit.os x = 2
+	if jit.os =x = 2
--- edit: 12 engine-test.lua
-	if jit.os =x = 2
+	if jit.os ==x = 2
--- edit: 13 engine-test.lua
-	if jit.os ==x = 2
+	if jit.os == x = 2
--- edit: 14 engine-test.lua
-	if jit.os == x = 2
+	if jit.os == "x = 2 --! error[type]@5: the other operand can never be `"x = "`
--- edit: 15 engine-test.lua
-	if jit.os == "x = 2
+	if jit.os == "Wx = 2 --! error[type]@5: the other operand can never be `"Wx = "`
--- edit: 16 engine-test.lua
-	if jit.os == "Wx = 2
+	if jit.os == "Wix = 2 --! error[type]@5: the other operand can never be `"Wix = "`
--- edit: 17 engine-test.lua
-	if jit.os == "Wix = 2
+	if jit.os == "Winx = 2 --! error[type]@5: the other operand can never be `"Winx = "`
--- edit: 18 engine-test.lua
-	if jit.os == "Winx = 2
+	if jit.os == "Windx = 2 --! error[type]@5: the other operand can never be `"Windx = "`
--- edit: 19 engine-test.lua
-	if jit.os == "Windx = 2
+	if jit.os == "Windox = 2 --! error[type]@5: the other operand can never be `"Windox = "`
--- edit: 20 engine-test.lua
-	if jit.os == "Windox = 2
+	if jit.os == "Windowx = 2 --! error[type]@5: the other operand can never be `"Windowx = "`
--- edit: 21 engine-test.lua
-	if jit.os == "Windowx = 2
+	if jit.os == "Windowsx = 2 --! error[type]@5: the other operand can never be `"Windowsx = "`
--- edit: 22 engine-test.lua
-	if jit.os == "Windowsx = 2
+	if jit.os == "Windows"x = 2
--- edit: 23 engine-test.lua
-	if jit.os == "Windows"x = 2
+	if jit.os == "Windows" x = 2
--- edit: 24 engine-test.lua
-	if jit.os == "Windows" x = 2
+	if jit.os == "Windows" tx = 2
--- edit: 25 engine-test.lua
-	if jit.os == "Windows" tx = 2
+	if jit.os == "Windows" thx = 2
--- edit: 26 engine-test.lua
-	if jit.os == "Windows" thx = 2
+	if jit.os == "Windows" thex = 2
--- edit: 27 engine-test.lua
-	if jit.os == "Windows" thex = 2
+	if jit.os == "Windows" thenx = 2
--- edit: 28 engine-test.lua
-	if jit.os == "Windows" thenx = 2
+	if jit.os == "Windows" then x = 2
--- edit: 29 engine-test.lua
-	if jit.os == "Windows" then x = 2
+	if jit.os == "Windows" then xx = 2
--- edit: 30 engine-test.lua
-	if jit.os == "Windows" then xx = 2
+	if jit.os == "Windows" then x x = 2
--- edit: 31 engine-test.lua
-	if jit.os == "Windows" then x x = 2
+	if jit.os == "Windows" then x =x = 2
--- edit: 32 engine-test.lua
-	if jit.os == "Windows" then x =x = 2
+	if jit.os == "Windows" then x = x = 2
--- edit: 33 engine-test.lua
-	if jit.os == "Windows" then x = x = 2
+	if jit.os == "Windows" then x = "x = 2
--- edit: 34 engine-test.lua
-	if jit.os == "Windows" then x = "x = 2
+	if jit.os == "Windows" then x = "sx = 2
--- edit: 35 engine-test.lua
-	if jit.os == "Windows" then x = "sx = 2
+	if jit.os == "Windows" then x = "s"x = 2
--- edit: 36 engine-test.lua
-	if jit.os == "Windows" then x = "s"x = 2
+	if jit.os == "Windows" then x = "s" x = 2
--- edit: 37 engine-test.lua
-	if jit.os == "Windows" then x = "s" x = 2
+	if jit.os == "Windows" then x = "s" ex = 2
--- edit: 38 engine-test.lua
-	if jit.os == "Windows" then x = "s" ex = 2
+	if jit.os == "Windows" then x = "s" enx = 2
--- edit: 39 engine-test.lua
-	if jit.os == "Windows" then x = "s" enx = 2
+	if jit.os == "Windows" then x = "s" endx = 2
--- edit: 40 engine-test.lua
-	if jit.os == "Windows" then x = "s" endx = 2
+	if jit.os == "Windows" then x = "s" end
+x = 2
