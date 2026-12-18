---@overload fun(value: false|nil, msg?: string)
---@param value unknown
---@param msg string?
---@return never
local function falsy(value, msg) end

---@param item unknown
local function coverPath(item)
	local path = item.coverPath
	falsy(path, "no cover path")
	return path
end

return coverPath
