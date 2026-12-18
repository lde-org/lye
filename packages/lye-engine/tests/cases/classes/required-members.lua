--- workspace: m4
--- file: main.lua
---@class ReqWin
---@field width number
---@field title string
---@field destroy fun(self: ReqWin)
---@type ReqWin
local requiredWin = { width = 1 } --! error[type]: missing
---@param w ReqWin
local function useReqWin(w) end
useReqWin({ width = 1 }) --! error[type]: argument to `useReqWin`
---@interface Surface
---@field width number
---@field draw fun(self: Surface)
---@param s Surface
local function paintSurface(s) end
paintSurface({ width = 1 }) --! error[type]: `draw`
---@class SurfaceWidget
---@field width number
local SurfaceWidget = {}
function SurfaceWidget:draw() end
---@param w SurfaceWidget
local function paintWidget(w) end
local widgetValue = setmetatable({ width = 1 }, { __index = SurfaceWidget })
paintWidget(widgetValue)
---@interface OverrideParent
---@field flag boolean
---@field tick fun(self: OverrideParent): number
---@interface OverrideChild: OverrideParent # --! error[type]: field `flag` --! error[type]: field `tick`
---@field flag boolean?
---@field tick (fun(self: OverrideChild): number)?
---@interface WideParent
---@field value number
---@interface WideChild: WideParent # --! error[type]: field `value` is incompatible
---@field value number|string
---@class GenericOpts<T>
---@field oninput fun(value: string): T
---@field onsubmit? fun(value: string): T
---@generic T
---@param opts GenericOpts<T>
local function useGenericOpts(opts) end
useGenericOpts({ oninput = function(value) return value end })
---@class ReceiverOpts<T>
---@field oninput fun(value: string): T
---@field onsubmit? fun(value: string): T
---@class ReceiverBox<T>
---@field input fun(self: ReceiverBox<T>, opts: ReceiverOpts<T>)
local ReceiverBox = {}
---@return ReceiverBox
local function makeBox()
	return {} --[[@as ReceiverBox]]
end
makeBox():input({ oninput = function(value) return value end })
return { paintWidget, useGenericOpts, makeBox }
