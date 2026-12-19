--- workspace: m1
--- file: main.lua
-- A class this file builds as a metatable has its method table in view: a colon call naming no
-- method is missing, while a method a `self` write installs stays callable.
local A = {}
A.__index = A
function A:foo() return 1 end
function A:init() self.run = function() end end
local a = setmetatable({}, A)
a:foo()
a:init()
a:run()
a:bar() --! error[missing-field]: no field `bar` on `A`
