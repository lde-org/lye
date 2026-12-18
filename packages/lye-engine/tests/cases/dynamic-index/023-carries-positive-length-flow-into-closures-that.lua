---@class R.Shelf
---@field items number[]
---@return number[]
local function make() return {} end
local list = make()
assert(list[1])
---@param i integer
---@return number
local function top(i) return list[(i % #list) + 1] + 1 end
---@param shelf R.Shelf
local function maker(shelf)
	assert(shelf.items[1])
	---@param i integer
	---@return number
	local function inner(i) return shelf.items[(i % #shelf.items) + 1] + 1 end
	return inner
end
top(1)
return maker
