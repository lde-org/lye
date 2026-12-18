--- workspace: m1
--- file: main.lua
---@class KeyA
---@field a number
---@class KeyB
---@field b string
---@class KeyMap
---@field menu KeyA
---@field queue KeyB
---@class KeyInst<S>
---@field state S
---@class KeyApp
---@overload fun(self: KeyApp, name: string): KeyInst<unknown>?
---@generic K: keyof KeyMap
---@param name K
---@return KeyInst<KeyMap[K]>?
function KeyApp:overlay(name) end
do
	---@type KeyApp
	local app = {}
	local queue = app:overlay("queue") --? queue: KeyInst<KeyB>?
	local menu = app:overlay("menu") --? menu: KeyInst<KeyA>?
end
---@class PlainA
---@field a number
---@class PlainB
---@field b string
---@class PlainMap
---@field menu PlainA
---@field queue PlainB
---@class PlainInst<S>
---@field state S
---@class PlainApp
---@generic K: keyof PlainMap
---@param name K
---@return PlainInst<PlainMap[K]>?
function PlainApp:overlay(name) end
do
	---@type PlainApp
	local app = {}
	local queue = app:overlay("queue") --? queue: PlainInst<PlainB>?
end
---@class FnA
---@field a number
---@class FnB
---@field b string
---@class FnMap
---@field one FnA
---@field two FnB
---@overload fun(name: string): unknown?
---@generic K: keyof FnMap
---@param name K
---@return FnMap[K]
local function lookup(name) end --! error[missing-return]
do
	local one = lookup("one") --? one: FnA
	local two = lookup("two") --? two: FnB
end
---@class BareA
---@field a number
---@class BareB
---@field b string
---@class BareMap
---@field one BareA
---@field two BareB
---@generic K: keyof BareMap
---@param name K
---@return BareMap[K]
local function lookupBare(name) end --! error[missing-return]
do
	local one = lookupBare("one") --? one: BareA
end
---@class LayoutPlugin<M>
---@field message M
---@class QueuePlugin<M>
---@field message M
---@class Plugins<M>
---@field layout LayoutPlugin<M>
---@field queue QueuePlugin<M>
---@class Screen<M>
---@overload fun(self: Screen<M>, name: string): unknown?
---@generic M = unknown, K: keyof Plugins<M>
---@param name K
---@return Plugins<M>[K]?
---@param self Screen<M>
function Screen:getPlugin(name) end
do
	---@type Screen<string>
	local screen = {}
	local layout = screen:getPlugin("layout") --? layout: LayoutPlugin<string>?
end
return { KeyApp, PlainApp, lookup, lookupBare, Screen }
