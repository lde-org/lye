--- workspace: m1
--- file: main.lua
-- `table.insert` is its two signatures and nothing in between: `(list, value)` appends, and
-- `(list, pos, value)` takes an integer position. Neither mixes a position with a value.
---@type string[]
local names = {}
table.insert(names, "a")
table.insert(names, 1, "b")
table.insert(names, 5) --! error[type]: argument to `table.insert`: expected `string`, found `5`
table.insert(names, 1, 5) --! error[type]: argument to `table.insert`: expected `string`, found `5`
table.insert(names, "a", "b") --! error[type]: argument to `table.insert`: expected `integer`, found `"a"`
return names
