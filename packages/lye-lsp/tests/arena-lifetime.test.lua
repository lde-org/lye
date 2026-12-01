--[[
	Repeated edits of one document must not grow the type arena without end.

	The language server re-analyses a document on every change, and each analysis allocates rows,
	slab slices and field maps. The previous analysis is dropped, so those rows are unreachable
	from Lua when the next change arrives, but a struct-of-arrays arena does not see them the way
	the collector does: only a collection at a safe point frees them. This test analyses the same
	document eight times with the checkpoint's growth trigger after each pass and proves the row,
	slab and map counts stop moving; four further passes without a collection show what the same
	loop costs without one.
]]

local test = require("lde-test")
local analyzer = require("lye-analyzer")
local arena = require("lye-doc.arena")

local A = arena.global()
local PRELUDE = analyzer.prelude(require("lye-defs"))

--- A document with enough shapes that an analysis allocates thousands of rows: classes with
--- fields, methods with parameters and returns, and literals.
local function source()
	local parts = {}
	for index = 1, 40 do
		parts[#parts + 1] = string.format([[
---@class LifetimeClass%d
---@field value number
---@field label string
local LifetimeClass%d = {}

---@param input string
---@param times integer
---@return string
function LifetimeClass%d:repeatText(input, times)
  local out = {}
  for at = 1, times do out[at] = input .. tostring(at) end
  return table.concat(out, ",")
end
]], index, index, index)
	end
	return table.concat(parts, "\n")
end

local DOCUMENT = source()

--- One keystroke's worth of work: analyse, then drop the result as the cache eviction does. The
--- collection is the checkpoint's, run between passes, where no analysis holds a raw id. The
--- growth trigger is what makes it cheap: the caller does not decide when to pause.
---@param text string
local function pass(text)
	local result = analyzer.analyze(text, PRELUDE)
	result = nil
	collectgarbage("collect")
end

test.it("holds the arena flat across repeated edits of one document", function()
	local rows = {}
	for edit = 1, 8 do
		pass(DOCUMENT .. "\n-- steady " .. edit .. "\nlocal extra = " .. edit)
		A:maybeCollect()
		rows[edit] = A:stats()
	end
	-- A collection runs when an analysis has allocated half again the live set, so the counts
	-- move between a collected pass and the one after it; what they must not do is climb. The
	-- largest count after the warm-up is the bound every later pass stays under.
	local bound = { rows = 0, slab = 0, fieldSlab = 0, maps = 0, capacity = 0 }
	for edit = 3, 4 do
		for key in pairs(bound) do bound[key] = math.max(bound[key], rows[edit][key]) end
	end
	for edit = 5, 8 do
		for key, limit in pairs(bound) do
			test.truthy(rows[edit][key] <= limit,
				"edit " .. edit .. " kept " .. key .. " within the warmed-up bound: "
					.. rows[edit][key] .. " > " .. limit)
		end
	end

	-- The same edits with the trigger never reaching a collection: the arena grows with every
	-- analysis, which is what a lifetime that never reclaims costs.
	local grown = {}
	for edit = 1, 4 do
		pass(DOCUMENT .. "\n-- growing " .. edit .. "\nlocal old = " .. edit)
		grown[edit] = A.count
	end
	test.truthy(grown[4] > grown[1] + 1000,
		"without a collection the arena grows with every analysis: "
			.. grown[1] .. " -> " .. grown[3] .. " -> " .. grown[4])
end)
