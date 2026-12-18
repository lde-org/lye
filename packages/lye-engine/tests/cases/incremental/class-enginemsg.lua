--- workspace: m2
--- file: app.lua
---@class EngineMsg
---@field at number
---@class EngineBase
---@field update (fun(self: EngineBase, message: any, window: any): number?)?
---@return EngineBase
local function make() return {} end
---@class EngineThing
---@field rows string[]
---@field at number
local Foo = make()
---@param message EngineMsg
function Foo:update(message, window)
	local picked = assert(self.rows[self.at]) --? self@24: EngineThing
	return picked, message
end
return Foo
--- edit: 1 app.lua
@@ -7,1 +7,1 @@
----@class EngineThing
+---@class EngineRenamed
@@ -13,1 +13,1 @@
 	local picked = assert(self.rows[self.at]) --? self@24: EngineRenamed
--- edit: 2 app.lua
@@ -7,1 +7,1 @@
----@class EngineRenamed
+---@class EngineThing
@@ -13,1 +13,1 @@
 	local picked = assert(self.rows[self.at]) --? self@24: EngineThing
