---@opaque NodeId integer
---@class Indexed
---@field [NodeId]! string
---@type Indexed
local indexed = {}
---@type NodeId
local id = 1 --[[@as NodeId]]
---@type string
local fromClass = indexed[id]
indexed[id] = "a"

---@type { [NodeId]!: string }
local map = {}
---@type string
local fromMap = map[id]
map[id] = "b"

---@type { [NodeId]: string }
local nullableMap = {}
---@type string?
local maybe = nullableMap[id]
nullableMap[id] = "c"

---@type string?
local rawRead = map[1]
---@type NodeId?
local maybeId = id
---@type string?
local maybeRead = map[maybeId]

return fromClass, fromMap, maybe, indexed, map, nullableMap, rawRead, maybeRead
