---@class GenericBase<T>
---@field id T
---@class GenericChild<T>: GenericBase<T>
---@field name string
---@type Partial<GenericChild<integer>>
local partial = {}
local id = partial.id
local name = partial.name
return partial, id, name
--?    ^ { id: integer?, name: string? }
--?             ^ integer?
--?                 ^ string?
