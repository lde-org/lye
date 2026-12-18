--- workspace: m3
--- file: main.lua
---@overload fun(x: nil): never
---@param x number?
local function truthy(x) end
---@param v number?
local function stmtPredicate(v)
	truthy(v)
	local after = v + 1
	--? after: number
	return after
end
local t = {}
---@overload fun(value: false|nil): never
---@param value unknown
t.truthy = function(value) end
---@class PResult
---@field portfile { name: string }?
---@type PResult
local result = { portfile = nil }
t.truthy(result.portfile)
local built = result.portfile
--? built: { name: string }
local name = built.name
--? name: string
---@class Guard
local Guard = {}
---@overload fun(self: Guard, v: nil): never
---@param v number?
function Guard:truthy(v) end
---@param guard Guard
---@param v number?
local function methodPredicate(guard, v)
	guard:truthy(v)
	local after = v + 1
	--? after: number
	return after
end
---@overload fun(format: "*t"): "table" # --! error[overload-mismatch]: overload return 1
---@param format? string
---@return "plain"
local function render(format) return "plain" end
local plain = render() --? plain: "plain"
local tab = render("*t") --? tab: "table"
---@class Tool
local Tool = {}
---@field run (fun(a: string): string) | (fun(a: number): number)
---@type Tool
local tool = {}
local text = tool.run("x") --? text: string
local count = tool.run(1) --? count: number
---@param u unknown
local function genericConstraint(u)
	for _ in ipairs(u) do --! error[type]: argument to `ipairs`: expected `table`, found `unknown`
	end
end
---@class Store
---@field take fun<T>(self: Store, value: T, flag?: boolean): T
---@param store Store
local function inlineGeneric(store)
	local r = store:take("a")
	--? r: string
	return r
end
local table = {}
---@param t2 table
---@param v2 string
function table.insert(t2, v2) end
local function localTableInsert()
	table.insert({}, 1) --! error[type]: argument to `table.insert`: expected `string`, found `1`
end
local function ipairs(t2) return 1 end
local a, b = ipairs({})
--? a: 1
---@type fn<const A: string, const B: string>(a: A, b: B) -> A .. B
local function concat(a, b)
	return a .. b
end
local text2 = concat("bar", "baz")
---@type number
local bad = text2 --! error[type]: "barbaz"
---@generic T...
---@param list { [integer]: T }
---@param i? integer
---@return T...
function unpack(list, i) end
---@type number[]
local list = {}
local first = unpack(list)
--? first: number
return { truthy, stmtPredicate, t, result, name, Guard, methodPredicate, render, plain, tab,
	Tool, tool, text, count, genericConstraint, inlineGeneric, table, a, b, concat, text2,
	bad, unpack, list, first }
