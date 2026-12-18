---@class O
---@field url string?
---@class T
---@field url string
---@field opts O
---@field buf string.buffer?
---@param url string
---@param opts O?
---@return T
local function add(url, opts)
	opts = opts or {}
	opts.url = opts.url or url
	---@type T
	local state = { url = url, opts = opts }
	local function read()
		return state.buf
--?      ^ T
	end
	read()
	return state
end
return add
