--- workspace: m3
--- file: main.lua
---@class Msg
---@field type string
---@type { string, string, Msg }[]
local ENTRIES = { { "a", "b", { type = "x" } } }
local entry = ENTRIES[1]
local firstEntry = entry[1] --? firstEntry: string
local secondEntry = entry[2] --? secondEntry: string
local thirdEntry = entry[3] --? thirdEntry: Msg
local homogeneous = { 1, 2, 3 }
local oneHomogeneous = homogeneous[1] --? oneHomogeneous: number
---@param list (number|string)[]
---@return number
local function takeTypedList(list) return #list end
local tupleArray = { 1, "a" }
local tupleCount = #tupleArray
for index, value in ipairs(tupleArray) do
	tupleCount = tupleCount + index
end
for index = 1, #tupleArray do
	local value = tupleArray[index]
	tupleCount = tupleCount + 1
end
table.insert(tupleArray, 2)
tupleArray[#tupleArray + 1] = "z"
takeTypedList(tupleArray)
takeTypedList({ 1, "a" })
local stringsArray = { "a", "b" }
local joinedStrings = table.concat(stringsArray)
local unpackedA, unpackedB = unpack(tupleArray)
---@type (number|string)[]
local heterogeneousList = { 1, "a" }
local heterogeneousCount = #heterogeneousList
local SPIRV = {
	{ tool = "glslc", command = "a" },
	{ tool = "v", command = "b" },
	{ tool = "g", command = "c" },
	{ tool = "h", command = "d" },
	{ tool = "i", command = "e" },
}
for _, cEntry in ipairs(SPIRV) do
	local upper = cEntry.tool:upper()
	print(upper)
end
local firstSpirv = SPIRV[1]
local spirvTool = firstSpirv.tool --? spirvTool: string
---@param ... number
local function varargPositions(...)
	local first, second = ...
	local secondCheck = second --? secondCheck: number
	return first + secondCheck
end
local IDS = { Linux = 1, OSX = 6 }
---@param os string
local function computedRecordKey(os)
	local x = IDS[os] or 0 --? x: number
	return x
end
---@param list { [integer]: string }
local function takeIntegerList(list) return list end
local function explicitStringKey()
	return takeIntegerList({ ["1"] = "x" }) --! error[type]: argument to `takeIntegerList`
end
---@type { number, number, number }
local REST = { 0.35, 0.75, 0.52 }
local function tupleCapturedLoop()
	local total = 0
	for index = 1, 3 do
		total = total + REST[index]
	end
	for index = 1, #REST do
		total = total + REST[index]
	end
	return total
end
local listBit = require("bit")
---@param values number[]
local function takesNumbers(values) end
local function arrayCallLiteral()
	takesNumbers({ 1, listBit.lshift(5, 24), 2 })
end
return { firstEntry, secondEntry, thirdEntry, oneHomogeneous, tupleCount, joinedStrings,
	unpackedA, unpackedB, heterogeneousCount, spirvTool, varargPositions, computedRecordKey,
	explicitStringKey, tupleCapturedLoop, arrayCallLiteral }
