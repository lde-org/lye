---@opaque OpaqueNodeId integer
local id = 1 --[[@as OpaqueNodeId]]
---@type integer
local raw = id
local sum = id + 1
local twice = id + id
local same = id == 1
local less = id < 2
return id, raw, sum, twice, same, less
--?    ^ OpaqueNodeId
--?        ^ integer
--?             ^ number
--?                  ^ integer
--?                         ^ boolean
--?                               ^ boolean
