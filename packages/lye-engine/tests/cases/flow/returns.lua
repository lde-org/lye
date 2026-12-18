--- workspace: m3
--- file: main.lua
---@param s string?
local function nilReceiver(s)
	return s:upper() --! error[nil-read]
end
---@param s string?
local function chainReceiver(s)
	return s:upper():lower() --! error[nil-read]
end
---@class ContextA
---@field type "a"
---@field width number
---@class ContextB
---@field type "b"
---@field height number
---@alias ContextMsg ContextA|ContextB
---@return fun(size: number): ContextMsg
local function resizeContext()
	return size -> { type = "a", width = size / 2 }
end
---@param f fun(n: number): ContextMsg
local function takeContext(f) end
takeContext(function(n) return { type = "a", width = n } end)
---@class ContextProps
---@field onClick fun(value: number): ContextMsg
local ContextProps = {}
---@type ContextProps
local propsA = { onClick = function(value) return { type = "b", height = value } end }
local propsB = {}
propsB.onClick = function(value) return { type = "b", height = value } end
---@class CallbackMessage2
---@field type "toggle"
---@class CallbackTag2
---@field id number
---@class CallbackProps2
---@field action (fun(tag: CallbackTag2): CallbackMessage2)?
---@param props CallbackProps2
local function viewCallback(props) end
local pills = viewCallback({
	action = |tag| -> { type = "toggle", id = tag.id }
})
---@class R.Key
---@class R.Value
---@class R.Styles
---@field draws table<R.Key, R.Value>
---@type table<number, R.Styles>
local stylesBy = {}
local function emptyMapField()
	---@type R.Styles?
	local kept = stylesBy[1]
	if kept == nil then
		kept = { draws = {} }
		stylesBy[1] = kept
	end
	---@type R.Key
	local key = {}
	local value = kept.draws[key] --? value: R.Value?
	return value
end
---@class lde.Lockfile
---@field path string
local Lockfile = {}
Lockfile.__index = Lockfile
---@param p string
function Lockfile.new(p)
	return setmetatable({ path = p }, Lockfile)
end
---@return string
function Lockfile:save()
	return self.path
end
---@param p string
local function lockfileUse(p)
	local lock = Lockfile.new(p)
	return lock:save()
end
---@class RetPlan
---@field dir string
---@field tarball string?
---@overload fun(value: false|nil): never
---@param value unknown
local function retTruthy(value) end
---@param plan RetPlan
local function planUse(plan)
	retTruthy(plan.tarball)
	return plan.dir
end
---@return string?, integer, string?
local function retSend() return nil, 1, nil end
local function tailForward()
	return retSend()
end
---@return string?, integer?, string?
local function optionalTrailing()
	return "a"
end
---@alias ValueType table|number|string|boolean|nil
---@return boolean, ValueType
local function aliasTrailing(present)
	if not present then return true end
	return true, 1
end
---@class RetThing
---@field n number
---@field label string?
local function retMake()
	---@type RetThing
	local thing = { n = 1 }
	return thing
end
local retMade = retMake()
local retLabel = retMade.label
local function retBlockLocal()
	do
		---@class FuzzConfigLocal
		---@field name string
		---@field weight number?
		---@type FuzzConfigLocal
		local config = { name = "item" }
		local weight = config.weight --? weight: number?
		return weight
	end
end
local function noTypeLeak()
	do
		local count = 0
		local total = 1
		while count < 3 do
			count = count + 1
			total = total * 2
		end
	end
	do
		---@type "on" | "off"
		local mode = "on"
		mode = "off"
	end
end
---@class IntLeft
---@field x number
---@class IntRight
---@field x string
---@field y boolean
---@type IntLeft & IntRight
local intValue
local intX = intValue.x --? intX: number & string
local intY = intValue.y --? intY: boolean
---@class IntOnlyLeft
---@field held number
---@class IntOnlyRight
---@field other string
---@type IntOnlyLeft & IntOnlyRight
local intOnlyValue
local intHeld = intOnlyValue.held --? intHeld: number
---@class CastQ
---@field n number
local CastQ = {}
CastQ.__index = CastQ
---@return CastQ
function CastQ:cur() return self end
---@param q CastQ
local function castMethodRead(q)
	local n = q:cur() --[[@as CastQ]].n
	--? n: number
	return n
end
---@class CastR
---@field n number
---@return CastR
local function castBuild() return { n = 1 } end
local function castPlainCall()
	local r = castBuild() --[[@as CastR]]
	--? r: CastR
	return r.n
end
---@class InitApp
---@field plugins table
---@field title string
local castApp = {} --[[@as InitApp]]
function castApp:init()
	local count = #self.plugins
	self.title = "app"
	return count
end
---@class BaseCast<T>
---@field plugins T[]
local function castInsideFunction()
	---@class InitApp2: BaseCast
	local app = {} --[[@as InitApp2]]
	function app:init()
		return #self.plugins
	end
	return app
end
---@class Base9
---@field plugins string[]
local function castParentInside()
	---@class App9: Base9
	local app = {} --[[@as App9]]
	function app:init()
		return #self.plugins
	end
	return app
end
local function setupCastApp()
	local function it(_, body) body() end
	it("init", function()
		local seen = {}
		---@class ProbeApp
		---@field plugins string[]
		---@field clicks number
		local app = {} --[[@as ProbeApp]]
		function app:init()
			seen.first = #self.plugins
			self.clicks = 7
		end
	end)
end
---@class CastTable
---@field mark number
---@field go fun(self: CastTable): number
local function castParenthesizedTable()
	local value = ({ mark = 1 } --[[@as CastTable]])
	return value:go()
end
---@class CastAssert
---@field go fun(self: CastAssert): number
local function castRaw() return 1 end
local function castAssertResult()
	local value = (assert(castRaw()) --[[@as CastAssert]])
	return value:go()
end
local function castReturnSource(flag)
	if flag then return "x" end
end
local function castReturnValue()
	return castReturnSource(true) --[[@as string]]
end
local castedValue = castReturnValue()
local castedLength = #castedValue
---@class Svc
---@field x number
---@class Services
---@field library Svc
---@class AppServices
---@field services Services
---@param app AppServices
---@param byName table<string, Svc>
local function fieldAssignUncast(app, byName)
	app.services = byName --! error[type]
end
---@param app AppServices
---@param byName table<string, Svc>
local function fieldAssignCast(app, byName)
	app.services = byName --[[@as Services]]
end
---@alias CountCast number
local function mkUncast()
	local value = "x"
	return value
end
local function mkCasted()
	local value = "x"
	return value --[[@as CountCast]]
end
local uncastTotal = mkUncast() + 1 --! error[operator]
local castedTotal = mkCasted() + 1
---@class ReturnA
---@class ReturnB
---@param a unknown
---@param b unknown
---@return ReturnA, ReturnB
local function returnListCasts(a, b)
	return a --[[@as ReturnA]], b --[[@as ReturnB]]
end
---@type number
local upvalueValue = 1
local function setUpvalue()
	upvalueValue = "s" --! error[type]: expected `number`, found `"s"`
end
local function bitClosure()
	local SHIFT = 1 << 21
	local MASK = 1 | 2
	local function fill() return SHIFT + MASK end
	return fill
end
---@class R.Marker
local Marker = {}
---@type R.Marker
local fmt = Marker
local scratchTable = {}
---@param value number
local function setScratch(value)
	local first = value
	local second = first + 1
	scratchTable.width = second
end
setScratch(1)
local scratchRead = scratchTable.width --? scratchRead: number?
local function foldChain()
	local tmp = jit.os == "Windows" and (os.getenv("TEMP") or os.getenv("TMP")) or (os.getenv("TMPDIR") or "/tmp")
	return ("x"):find(tmp, 1, true)
end
return { nilReceiver, chainReceiver, resizeContext, takeContext, propsA, propsB, pills,
	emptyMapField, Lockfile, lockfileUse, planUse, tailForward, optionalTrailing,
	aliasTrailing, retLabel, retBlockLocal, noTypeLeak, intX, intY, intHeld, castMethodRead,
	castPlainCall, castApp, castInsideFunction, castParentInside, setupCastApp,
	castParenthesizedTable, castAssertResult, castedLength, fieldAssignUncast, fieldAssignCast,
	uncastTotal, castedTotal, returnListCasts, setUpvalue, bitClosure, fmt, scratchRead, foldChain }
