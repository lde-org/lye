--# defer
--# query-first
--- file: defs/math.d.lua
---@meta math
---@class mathlib
---@field huge number
---@field pi number
---@type mathlib
math = {}
---Returns the absolute value of `x`.
---@nodiscard
function math.abs(x: number): number end
---Returns the arc cosine of `x`.
---@nodiscard
function math.acos(x: number): number end
---Returns the arc tangent of `y/x`.
---@nodiscard
function math.atan2(y: number, x: number): number end
---Returns the smallest integral value larger than or equal to `x`.
---@nodiscard
function math.ceil(x: number): integer end
---Returns the remainder of `x` divided by `y`.
---@nodiscard
function math.fmod(x: number, y: number): number end
---Returns two numbers `m` and `e`.
---@return number m
---@return integer e
---@nodiscard
function math.frexp(x: number) end
---A stub whose parameters are read from the call site.
function math.untyped(a, b) end
---One annotated and one call-site parameter.
function math.mixed(a: number, b) end
---@param left number
---@param right number
---@return number
function math.add(left, right) end
--- edit: 1 defs/math.d.lua
@@ -9,1 +9,1 @@
 function math.abs(x: number): number end --? x@19: number
@@ -12,1 +12,1 @@
 function math.acos(x: number): number end --? x@20: number
@@ -15,1 +15,1 @@
 function math.atan2(y: number, x: number): number end --? y@21: number --? x@32: number
@@ -18,1 +18,1 @@
 function math.ceil(x: number): integer end --? x@20: number
@@ -21,1 +21,1 @@
 function math.fmod(x: number, y: number): number end --? x@20: number --? y@31: number
@@ -26,1 +26,1 @@
-function math.frexp(x: number) end
+function math.frexp(x: number)  end --? x@21: number
@@ -28,1 +28,1 @@
 function math.untyped(a, b) end --? a@23: any --? b@26: any
@@ -30,1 +30,1 @@
 function math.mixed(a: number, b) end --? a@21: number --? b@32: any
@@ -34,1 +34,1 @@
 function math.add(left, right) end --? left@19: number --? right@25: number
