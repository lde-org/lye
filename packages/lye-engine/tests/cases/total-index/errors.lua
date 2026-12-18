---@opaque NodeId integer
---@class Total
---@field [NodeId]! string
---@param indexed Total
---@param key NodeId
---@param value string?
local function writeClass(indexed, key, value)
	indexed[key] = "ok"
	indexed[key] = value --! error[total-write]: cannot write nil into a total index signature
end

---@param map { [NodeId]!: string }
---@param key NodeId
---@param value string?
local function writeMap(map, key, value)
	map[key] = "ok"
	map[key] = value --! error[total-write]: cannot write nil into a total index signature
end

---@class BadInteger
---@field [integer]! string --! error[total-key]: a total index signature requires an opaque key type, not `integer`
local BadInteger = {}
---@param bad { [string]!: number } --! error[total-key]: a total index signature requires an opaque key type, not `string`
local function useBad(bad) return bad end

---@param raw { [NodeId]!: string }
local function writeRaw(raw)
	raw[1] = "ok" --! error[type]: table key: expected `NodeId`, found `1`
end

return writeClass, writeMap, BadInteger, useBad, writeRaw
