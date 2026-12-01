--[[
	The definitions' prepared prelude, built once for every document and module lookup.
]]

local analyzer = require("lye-analyzer")
local doc = require("lye-doc")

local PRELUDE = analyzer.prelude(require("lye-defs"))
local PRELUDE_NS = PRELUDE
local PRELUDE_RESOLVE = doc.classes.resolver(PRELUDE_NS)

return { PRELUDE = PRELUDE, PRELUDE_NS = PRELUDE_NS, PRELUDE_RESOLVE = PRELUDE_RESOLVE }
