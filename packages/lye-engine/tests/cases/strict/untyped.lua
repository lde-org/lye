--# strict
--# severity untyped-param=error
local function readAsset(path) --! error[untyped-param]: parameter `path` has no type
	return path
end
---@param path string
local function readAssetAnnotated(path) return path end
---@type fun(path: string)
local readAssetType = function(path) return path end
---@type fun(path: string)
local readAssetLater
readAssetLater = function(path) return path end
---@param path any # --! error[no-any]: `any` disables type checking
local function readAssetAny(path) return path end
---@class StrictReader
---@field readAsset fun(path: string)
---@type StrictReader
local strictReader = {}
strictReader.readAsset = function(path) return path end
---@class StrictReaderIf
---@field readAsset fun(path: string)
local StrictReaderIf = {}
function StrictReaderIf.readAsset(path) return path end
---@param cb fun(path: string)
local function whenReady(cb) end
whenReady(function(path) return path end)
---@return fun(path: string)
local function makeReader()
	return function(path) return path end
end
---@class StrictReaderTable
---@field readAsset fun(path: string)
---@type StrictReaderTable
local readerTable = { readAsset = function(path) return path end }
local function ignore(_unused, _) return 1 end
---@class StrictSelfReader
local StrictSelfReader = {}
---@param self StrictSelfReader
---@param path string
function StrictSelfReader:readAsset(path) return path end
---@class StrictColonReader
local StrictColonReader = {}
---@param path string
function StrictColonReader:readAsset(path) return path end
local function collect(...)
	return ...
end
local function collectUsed(...)
	local count = select("#", ...)
	local packed = { ... }
	local first = ...
	do return count, packed, first end
end
local function consume(...)
	local first = ...
	return first.field --! error[unknown]
end
---@param ... string
local function collectAnnotated(...)
	return ...
end
local function unusedBody()
	return 1 + "s" --! error[operator]
end
return { readAsset, readAssetAnnotated, readAssetType, readAssetLater, readAssetAny,
	strictReader, StrictReaderIf, whenReady, makeReader, readerTable, ignore, StrictSelfReader,
	StrictColonReader, collect, collectUsed, consume, collectAnnotated, unusedBody }
