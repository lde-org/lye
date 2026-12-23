--# strict
-- A captured literal keeps its integer positions, and a list of rows with different shapes is
-- open to a field only some of them have, as it is in the body that writes it.
local styles = { [0] = "a", [10] = "b" }
local rows = { { a = 1 }, { a = 2, b = "x" } }
local nested = { [1] = { [1] = 32 }, [2] = { [1] = 64 } }
---@param key integer
---@return string
local function style(key) return styles[key] or styles[0] end
---@param isFirst boolean
---@return number
local function pick(isFirst) return nested[isFirst and 1 or 2][1] end
local function read()
	for _, row in ipairs(rows) do
		local b = row.b --? b: any
		if b then return b end
	end
end
return { style, pick, read }
