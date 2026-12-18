--[[
	The shapes the warm skeleton patch used to hash differently from a cold build: a return that
	holds a function literal as a call argument, a closure with no `return`, an arrow body, a
	never-returning local called from a tail, and a table-field function that never returns.
	Reproduced from the wonderland interaction suite without reading it.
]]

local test = require("test")
local div = function() return {} end
local aScreen = function(body) return { body = body } end

local function aPane(onScroll)
	return { onScroll = onScroll }
end

local function fail(message)
	error(message)
end

local function requireOk(ok)
	if not ok then fail("not ok") end
	fail("never")
end

local Cursor = {
	raise = function(message)
		error(message)
	end,
}

local function edge()
	Cursor.raise("bad edge")
end

local function moveEdge(edge)
	if edge == nil then fail("no edge") end
	Cursor.raise("bad edge")
end

test.it("a wheel over a box", function()
	local said = {}

	local screen = aScreen(function()
		return div():style({ fill = true }):children({
			aPane(function(by, to)
				local message = { type = "scroll", by = by, to = to }

				said[#said + 1] = message

				return message
			end),
		})
	end)

	test.equal(#said, 0)
	screen:close()
end)

test.it("an edge with no cursor", function()
	local asked = {}

	local screen = aScreen(function()
		return div():children(
			div():resize({
				edge = "bottom",
				onchange = function(size) return { type = "resized", size = size } end,
			})
		)
	end)

	asked[#asked + 1] = screen
	moveEdge("bottom")
	screen:close()
end)

test.it("a handler that never returns", function()
	local function stop()
		error("stopped")
	end

	local handler = function()
		stop()
	end

	handler()
end)

local double = |x| -> x * 2
local increment = x -> x + 1

return { double = double, increment = increment }
