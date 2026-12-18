--- workspace: w2
--- file: set.lua
local utils = require 'utils'
local stdmt = utils.stdmt --! error[missing-field]: no field `stdmt` on `{ Set: { _name: string } }`
local Set = stdmt.Set
function Set.values(self) return {} end
function Set.union(self, other) return Set.values(self) end
local function show(s) return Set.values(s) end
return Set
--- file: utils.lua
local utils = {}
utils.Set = {_name='Set'}
return utils
