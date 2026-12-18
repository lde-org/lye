--- workspace: m16
--- file: engine-test.lua
local base = { n = 0 }
local alias = base
alias.n = 3 --? alias@12: { n: number }
