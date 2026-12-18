--[[
	The prelude snapshot is generated from lye-defs' built definition text and embedded as one
	Lua long string. lye-prelude sits above both packages, so this step has no dependency cycle.
]]

-- The package build's guest state exposes the builder as `lde-build`
-- (Instance.setup installs it in package.preload); there is no other API or fallback.
local build = require("lde-build")
local defs = require("lye-defs")
-- Load the facade first: the signature modules resolve lazy upward calls through the state table
-- the facade registers, and the prelude builder is one of those upward callers.
require("lye-signature")
local prelude = require("lye-signature.prelude")

local bytes = prelude.build(defs)
-- Lua source normalizes line endings in long strings, which would corrupt a 0x0d byte in the
-- snapshot. A decimal-escaped string literal preserves every byte exactly.
local escaped = {}
for index = 1, #bytes do escaped[index] = string.format("\\%03d", bytes:byte(index)) end
build:write("prelude.lua", "return \"" .. table.concat(escaped) .. "\"\n")
