--- workspace: m5
--- file: main.lua
---@class SelfBase
---@field base number
local SelfBase = {}
---@return Self
function SelfBase:clone()
	return self
end
---@class SelfSub: SelfBase
---@field extra string
local SelfSub = {}
---@param s SelfSub
local function useClone(s)
	local again = s:clone() --? again: SelfSub
	local text = again.extra --? text: string
	return text
end
---@class SelfBuilder
---@field value number
---@field add fun(self: Self, amount: number): Self
---@field clone fun(self: Self): Self
local SelfBuilder = {}
---@return Self
function SelfBuilder:clone()
	return self
end
---@class SelfExtra: SelfBuilder
---@field label string
local SelfExtra = {}
---@param b SelfExtra
local function useAdd(b)
	local nextBuilder = b:add(1) --? nextBuilder: SelfExtra
	local text = nextBuilder.label --? text: string
	return text
end
---@param b SelfBuilder
local function useDeclaredClone(b)
	return b:clone()
end
---@class SelfBox<T>
---@field value T
local SelfBox = {}
---@return Self
function SelfBox:copy()
	return self
end
---@class SelfNumberBox: SelfBox<number>
local SelfNumberBox = {}
---@param b SelfNumberBox
local function useGenericCopy(b)
	local copied = b:copy() --? copied: SelfNumberBox
	local n = copied.value
	return n
end
---@class SelfParamBase
---@field base number
local SelfParamBase = {}
---@param self SelfParamBase
---@return Self
function SelfParamBase:clone()
	return self
end
---@class SelfParamSub: SelfParamBase
---@field extra string
local SelfParamSub = {}
---@param s SelfParamSub
local function useExplicitSelf(s)
	local again = s:clone() --? again: SelfParamSub
	local text = again.extra --? text: string
	return text
end
---@class SelfOptBase
---@field value number
local SelfOptBase = {}
---@class SelfOptExtra: SelfOptBase
---@field label string
---@field maybe? fun(self: Self, n: number): Self
local SelfOptExtra = {}
---@param b SelfOptExtra
local function useOptionalMethod(b)
	if b.maybe then
		local nextBuilder = b:maybe(1)
		local text = nextBuilder.label --? text: string
		return text
	end
end
return { useClone, useAdd, useDeclaredClone, useGenericCopy, useExplicitSelf, useOptionalMethod }
