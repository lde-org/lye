--- workspace: m4
--- file: closure.lua
---@class EngineSourceClosure
---@field last number
local C = {}
function C:init()
	self.last = 0
	local function read()
		return self.last --? self@10: EngineSourceClosure
	end
	return read
end
return C
--- edit: 1 closure.lua
-	self.last = 0
+	self.~last = 0
--- edit: 2 closure.lua
@@ -5,1 +5,1 @@
-	self.~last = 0
+	self.last = 0
@@ -7,1 +7,1 @@
 		return self.last --? self@10: EngineSourceClosure
