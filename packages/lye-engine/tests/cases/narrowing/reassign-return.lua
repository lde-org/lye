--- workspace: m4
--- file: main.lua
---@class R.M
---@field text string
---@class R.E
---@field message (fun(x: number): R.M?)|R.M|nil
---@param e R.E
local function reassignNarrowBranch(e)
	local message = e.message
	if type(message) == "function" then message = message(1) end
	return message
end
local function incompatibleClosureWrite()
	local h = function() return 1 end
	h = function() return "x" end --! error[type]
	return h
end
---@param x unknown
local function narrowedReturn(x)
	if type(x) == "string" then return x end
	return "fallback"
end
local narrowedReturnValue = narrowedReturn(1) --? narrowedReturnValue: string
local narrowedReturnLength = #narrowedReturnValue
---@class ForwardRangeMap
local ForwardRangeMap = {}
---@param from integer
---@param to integer
---@return integer from
---@return integer to
function ForwardRangeMap:toOriginalRange(from, to)
	return from, to
end
---@param map ForwardRangeMap
---@param from integer
---@param to integer
---@return integer from
---@return integer to
local function forwardOriginalRange(map, from, to)
	return map:toOriginalRange(from, to)
end
---@param x unknown
local function narrowedReturnMaybe(x)
	if type(x) == "string" then return x end
end
local maybeString = narrowedReturnMaybe(1) --? maybeString: string?
return { reassignNarrowBranch, incompatibleClosureWrite, narrowedReturn,
	narrowedReturnLength, forwardOriginalRange, maybeString }
