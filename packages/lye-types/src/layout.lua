--[[
	The payload layout of every kind.

	A row's payload is a run of uint32 words. Each word is one of five things: a type id (`ID`, 0
	for none), a name id (`NAME`), a plain number (`UINT`), a declaration id (`DECL`), or a template
	part (`PART`: a type id, or `TEXT_BIT` plus a name id). A layout is a fixed prefix followed by
	groups that repeat as many times as a prefix word says.

	The layout is what lets one routine hash a row, rewrite its ids on compaction, re-intern it on
	export and write it on serialization. The constructors write the same words and hash them the
	same way, without reading this table.
]]

local kind = require("lye-types.kind")

local KIND = kind.KIND

local CODE = {
	ID = 1,
	NAME = 2,
	UINT = 3,
	DECL = 4,
	PART = 5,
}

--- A template part that is text, not a type: `TEXT_BIT + nameId`.
local TEXT_BIT = 2 ^ 31

---@class lye.types.LayoutGroup
---@field countAt integer
---@field codes integer[]
---@field isSet boolean

---@class lye.types.Layout
---@field fixed integer[]
---@field groups lye.types.LayoutGroup[]

local ID, NAME, UINT, DECL, PART = CODE.ID, CODE.NAME, CODE.UINT, CODE.DECL, CODE.PART

---@param countAt integer
---@param codes integer[]
---@param isSet boolean
---@return lye.types.LayoutGroup
local function group(countAt, codes, isSet)
	return { countAt = countAt, codes = codes, isSet = isSet }
end

---@type table<integer, lye.types.Layout>
local LAYOUT = {}

for name in pairs(kind.SIMPLE) do
	local typeKind = KIND[name] --[[@as integer]]
	LAYOUT[typeKind] = { fixed = {}, groups = {} }
end
LAYOUT[KIND.booleanLiteral] = { fixed = {}, groups = {} }
LAYOUT[KIND.numberLiteral] = { fixed = { NAME, UINT, UINT }, groups = {} }
LAYOUT[KIND.stringLiteral] = { fixed = { NAME }, groups = {} }
LAYOUT[KIND.extern] = { fixed = { NAME }, groups = {} }
LAYOUT[KIND.infer] = { fixed = { NAME }, groups = {} }
LAYOUT[KIND.generic] = { fixed = { ID, NAME }, groups = {} }
LAYOUT[KIND.array] = { fixed = { ID }, groups = {} }
LAYOUT[KIND.length] = { fixed = { ID }, groups = {} }
LAYOUT[KIND.keyof] = { fixed = { ID }, groups = {} }
LAYOUT[KIND.indexed] = { fixed = { ID, ID }, groups = {} }
LAYOUT[KIND.operation] = { fixed = { ID, ID, NAME }, groups = {} }
LAYOUT[KIND.mapped] = { fixed = { ID, ID, NAME }, groups = {} }
LAYOUT[KIND.conditional] = { fixed = { ID, ID, ID, ID, NAME, NAME }, groups = {} }
LAYOUT[KIND.union] = { fixed = { UINT }, groups = { group(0, { ID }, true) } }
LAYOUT[KIND.intersection] = { fixed = { UINT }, groups = { group(0, { ID }, true) } }
LAYOUT[KIND.template] = { fixed = { UINT }, groups = { group(0, { PART }, false) } }
LAYOUT[KIND.object] = { fixed = { UINT, NAME, ID, ID }, groups = { group(0, { NAME, ID }, false) } }
LAYOUT[KIND.class] = { fixed = { DECL, UINT }, groups = { group(1, { ID }, false) } }
LAYOUT[KIND.alias] = {
	fixed = { DECL, UINT },
	groups = { group(1, { NAME }, false), group(1, { ID }, false) },
}
LAYOUT[KIND.fn] = {
	fixed = { UINT, UINT, UINT, ID, UINT, UINT },
	groups = {
		group(0, { ID }, false),
		group(1, { ID }, false),
		group(2, { ID }, false),
		group(4, { NAME, ID, UINT }, false),
		group(5, { UINT, ID, UINT, UINT }, false),
	},
}

--- Write the code of each payload word into `codes[0 .. length - 1]`, and whether the word is a
--- member of an unordered set into `isSet[0 .. length - 1]`. Returns the word count.
---@param typeKind integer
---@param words integer[]|ffi.array<ffi.uint32_t>
---@param offset integer
---@param codes integer[]
---@param isSet boolean[]
---@return integer
local function codesOf(typeKind, words, offset, codes, isSet)
	local spec = LAYOUT[typeKind] --[[@as lye.types.Layout]]
	local fixed = spec.fixed
	local count = #fixed
	for index = 1, count do
		codes[index - 1] = fixed[index]
		isSet[index - 1] = false
	end
	local groups = spec.groups
	for groupIndex = 1, #groups do
		local held = groups[groupIndex]
		local groupCodes = held.codes
		local width = #groupCodes
		for _ = 1, words[offset + held.countAt] do
			for index = 1, width do
				codes[count] = groupCodes[index]
				isSet[count] = held.isSet
				count = count + 1
			end
		end
	end
	return count
end

return {
	CODE = CODE,
	TEXT_BIT = TEXT_BIT,
	LAYOUT = LAYOUT,
	codesOf = codesOf,
}
