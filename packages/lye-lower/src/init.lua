--[[
	The lowering package: `lower.body` turns one function (or the main chunk) into flat IR with
	basic blocks, condition facts, field pseudo-slots and capture information. `lower.file`
	lowers every body and is what tests and the bench use. `lower.dump` renders a body for tests
	and inspection. `lower.ops` is the numeric vocabulary consumers read.
]]

-- Lowering is thousands of short loops over one scan function; the default trace cache flushes
-- and refills the whole trace set. Rule 11's shared module raises the limits process-wide.
require("lye-lexer.jit")

local lower = require("lye-lower.lower")
local dump = require("lye-lower.dump")
local ops = require("lye-lower.ops")

local api = {
	body = lower.body,
	chunk = lower.chunk,
	file = lower.file,
	resetState = lower.resetState,
	reserveCapacity = lower.reserveCapacity,
	dump = dump.body,
	ops = ops,
}
api["function"] = lower["function"]

return api
