--# strict
--# severity unsafe-any=hint
---@class R.C
---@field x number
local C = {}
C.__index = C
function C:m() end
local o = setmetatable({ x = 1, m = function() end }, C)
local v = o.x
--? v: number
---@class R.D
---@field x number
local D = {}
D.__index = D
function D:m() end
local badD = setmetatable({ x = 1, other = 2 }, D) --! error[missing-field]: other
---@class R.G
---@field value number
local G = {}
G.__index = G
function G.new() return setmetatable({ value = 1 }, G) end
function G:get() return self.value end
local function getMeta()
	local object = G.new()
	local metatable = assert(getmetatable(object))
	local index = assert(metatable.__index)
	local method = index.get
	return method(object)
end
---@class R.G2
---@field value number
local G2 = {}
G2.__index = G2
function G2.new() return setmetatable({ value = 1 }, G2) end
function G2:get() return self.value end
local function getMetaAlias()
	local object = G2.new()
	local gm = getmetatable
	local direct = assert(gm(object)).__index.get
	local throughDebug = assert(debug.getmetatable(object)).__index.get
	return direct(object), throughDebug(object)
end
---@class R.Methods
---@field __index R.Methods
local methods = {}
methods.__index = methods
---@class R.Item: R.Methods
---@field value number
---@field version number
---@return R.Item
local function makeItem()
	return setmetatable({ value = 0, version = 0 }, methods)
end
---@param self Self
---@return Self
function methods:bump()
	self.version = self.version + 1
	return self
end
local item = makeItem()
item:bump()
---@type table<string, number>
local weak = setmetatable({}, { __mode = "k" })
weak["a"] = 1
---@class R.M
---@field __index R.M
local methodsM = {}
methodsM.__index = methodsM
function methodsM:m() return 1 end
local oM = setmetatable({}, methodsM)
local nM = oM:m()
--? nM: 1
return { getMeta, getMetaAlias, item, weak, nM }
