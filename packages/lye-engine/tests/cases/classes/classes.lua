--- workspace: m1
--- file: main.lua
---@class FlowBase
---@field id number
---@class FlowChild: FlowBase
---@field extra string
---@return FlowChild
local function makeFlowChild() return {} end
---@type FlowBase?
local flowObj
flowObj = makeFlowChild()
flowObj.extra = "x"
local flowGot = flowObj.extra --? flowGot: string
local function classFlowWrong()
	---@type FlowBase?
	local obj
	obj = makeFlowChild()
	obj.extra = 1 --! error[type]: expected `string`
	return obj
end
local function buildDevice()
	---@class vk.Device
	---@field handle number
	local Device = {}
	Device.__index = Device
	---@param v number
	function Device:set(v)
		self.value = v
	end
	---@return number
	function Device:get()
		return self.value
	end
	---@param handle number
	function Device:init(handle)
		self.handle = handle
		self.value = 0
	end
	---@param handle number
	---@return vk.Device
	function Device.new(handle)
		return setmetatable({ handle = handle }, Device)
	end
	return Device
end
local Device = buildDevice()
local deviceInstance = Device.new(7)
deviceInstance:init(7)
deviceInstance:set(3)
local deviceGot = deviceInstance:get()
--? deviceInstance: vk.Device
--? deviceGot: number
local function buildBoxClass()
	---@class SimpleBox
	---@field value number
	local Box = {}
	Box.__index = Box
	---@param v number
	function Box:put(v) self.value = v end
	---@return number
	function Box:get() return self.value end
	return Box
end
local SimpleBox = buildBoxClass()
---@type SimpleBox
local simpleBox = {}
simpleBox:put(2)
local simpleBoxValue = simpleBox:get()
local dyn = require(os.getenv("X") or "y")
---@class ClassAnyK
---@field new fun(): ClassAnyK
local ClassAnyK = dyn.K
local classAnyMade = ClassAnyK.new()
--? ClassAnyK: ClassAnyK
--? classAnyMade: ClassAnyK
---@class R.Backend
---@field EventLoop R.EventLoop
---@class R.EventLoop
---@field new fun(): R.EventLoop
local backendApi = ... --[[@as R.Backend]]
local EventLoop = backendApi.EventLoop
local eventLoopMade = EventLoop.new()
---@class StoreBox<T>
---@field value T
local StoreBox = {}
---@generic T
---@param v T
---@return StoreBox<T>
function StoreBox.new(v) return setmetatable({ value = v }, { __index = StoreBox }) end
---@generic U
---@param f fun(v: T): U
---@return StoreBox<U>
function StoreBox:map(f) return StoreBox.new(f(self.value)) end
local function classStoreBody()
	local b = StoreBox.new(2):map(function(v) return tostring(v) end)
	return b.value
end
local storeResult = classStoreBody()
local V
---@class R.V
---@field h any
V = {}
V.__index = V
---@return boolean
function V:is() return true end
---@type R.V
local vInstance = setmetatable({ h = 1 }, V)
local vIs = vInstance:is() --? vIs: boolean
---@class BoxPublic
---@field public value number
local BoxPublic = {}
function BoxPublic.new() return setmetatable({ value = 1 }, BoxPublic) end
local boxPublic = BoxPublic.new()
local readPublic = boxPublic.value
---@class BoxPrivate
---@field private secret number
local BoxPrivate = {}
local boxPrivate = setmetatable({ secret = 1 }, BoxPrivate)
local readPrivate = boxPrivate.secret --! error[visibility]
return { flowGot, classFlowWrong, deviceGot, simpleBoxValue, classAnyMade, eventLoopMade,
	storeResult, vIs, readPublic, readPrivate }
