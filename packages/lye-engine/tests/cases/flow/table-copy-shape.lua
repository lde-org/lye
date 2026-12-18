---@class CopyHeader
---@field start integer
---@field stop integer
---@field name string
---@param declared CopyHeader
---@return CopyHeader
local function shifted(declared)
	local record = {}
	for key, value in pairs(declared) do record[key] = value end
	record.start = 1
	record.stop = 2
	return record
end

---@param declared CopyHeader
---@return boolean
local function extend(declared)
	local record = {}
	for key, value in pairs(declared) do record[key] = value end
	record.extra = true
	if record.extra then return true end
	return false
end

return shifted, extend
