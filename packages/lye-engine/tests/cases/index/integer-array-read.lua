---@param values integer[]
---@param index integer
local function pick(values, index)
	local value = values[index] --? value: integer?
	return value
end

---@class ReadRecord
---@field name string
---@class ReadStore
---@field items ReadRecord[]
---@param store ReadStore
---@param index integer
local function pickField(store, index)
	local item = store.items[index] --? item: ReadRecord?
	return item
end

---@type ReadRecord[]
local list = {}
local first = list[1] --? first: ReadRecord?

---@param values integer[]
---@param index number
local function maybe(values, index)
	local value = values[index] --? value: integer?
	return value
end

return pick, pickField, first, maybe
