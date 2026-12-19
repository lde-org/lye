---@class vp.Handle<R...>
---@field private produce fun(): R...
local Handle = {}
---@return R...
function Handle:join() return self.produce() end

---@generic A..., R...
---@param fn fun(...: A...): R...
---@param ... A...
---@return vp.Handle<R...>
local function spawn(fn, ...) return setmetatable({}, { __index = Handle }) end

-- The rest arguments bind A, the callback's returns bind R.
local handle = spawn(function(a, b) return a + b, "x" end, 20, 22) --? handle: vp.Handle<number, string>
local sum, label = handle:join()
local _ = sum --? sum: number
local _ = label --? label: string
local handleJoin = handle.join --? handleJoin: fn(vp.Handle) -> number, string

-- The callback's parameters are typed from the arguments passed beside it.
spawn(function(a, b)
	local _ = a --? a: number
	local _ = b --? b: string
end, 1, "s")

-- A callback that does not take what is passed is an argument error.
---@param a string
local function wantsString(a) end
spawn(wantsString, 5) --! error[type]: argument to `spawn`: expected `fn(number)`, found `fn(string)`
spawn(function(a) end, 5)

-- No arguments and no returns: an empty pack.
local empty = spawn(function() end) --? empty: vp.Handle<>
local emptyJoin = empty.join --? emptyJoin: fn(vp.Handle)
---@type vp.Handle<>
local writtenEmpty = empty
---@type vp.Handle<number, string>
local writtenPair = handle
local _ = writtenEmpty --? writtenEmpty: vp.Handle<>
local _ = writtenPair --? writtenPair: vp.Handle<number, string>

-- A pack passed straight through.
---@generic A...
---@param ... A...
---@return A...
local function identity(...) return ... end
local one, two, three = identity(1, "two", true)
local _ = one --? one: number
local _ = two --? two: string
local _ = three --? three: boolean

-- A pack beside an ordinary generic.
---@generic T, R...
---@param value T
---@param fn fun(value: T): R...
---@return T, vp.Handle<R...>
local function mixed(value, fn) return value, spawn(fn, value) end
local kept, mixedHandle = mixed(3, function(v) return tostring(v), v end)
local _ = kept --? kept: number
local _ = mixedHandle --? mixedHandle: vp.Handle<string, number>

-- An inline generic signature declares a pack.
---@type fun<A...>(...: A...): vp.Handle<A...>
local wrap = function(...) return spawn(identity, ...) end
local wrapped = wrap(1, "a") --? wrapped: vp.Handle<number, string>

-- The homogeneous `T...` of the prelude is unchanged.
local list = { 1, 2, 3 }
local u1, u2 = unpack(list)
local _ = u1 --? u1: number
local _ = u2 --? u2: number
local s1 = select(2, "a", "b") --? s1: "b"

-- A class holding two packs: what its runner takes and what it answers.
---@class vp.Pool<A..., R...>
---@field private fn fun(...: A...): R...
local Pool = {}
---@param ... A...
---@return vp.Handle<R...>
function Pool:run(...) return spawn(self.fn, ...) end
---@generic A..., R...
---@param fn fun(...: A...): R...
---@return vp.Pool<A..., R...>
local function pool(fn) return setmetatable({ fn = fn }, { __index = Pool }) end
---@param x integer
---@param y string
local function work(x, y) return y, x end
local workers = pool(work) --? workers: vp.Pool<(integer, string), (string, integer)>
local job = workers:run(1, "a") --? job: vp.Handle<string, integer>
workers:run("no", "a") --! error[type]: argument to `workers:run`: expected `integer`, found `"no"`
