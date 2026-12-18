require("lye-lexer.testing.setup")
local test = require("lde-test")
local timing = require("lye-lsp.trace")
local Lye = require("lye-lsp.language") --[[@as { gcDecision: fun(grown: number, force: boolean): boolean, boolean }]]
test.it("steps at 2 MiB of growth, collects fully at 8 MiB, and always on a close", function()
	---@param grown number
	---@param force boolean
	---@return boolean
	---@return boolean
	local function decide(grown, force)
		return Lye.gcDecision(grown * 1024, force)
	end
	local collect, full = decide(0, false)
	test.equal(collect, false, "an unchanged heap is left to the pause")
	test.equal(full, false)
	collect, full = decide(2048 - 1, false)
	test.equal(collect, false, "under 2 MiB, an idle pass collects nothing")
	collect, full = decide(2048, false)
	test.equal(collect, true, "2 MiB of growth earns a step")
	test.equal(full, false)
	collect, full = decide(8 * 1024 - 1, false)
	test.equal(collect, true, "under 8 MiB it is still a step")
	test.equal(full, false)
	collect, full = decide(8 * 1024, false)
	test.equal(collect, true, "8 MiB of growth earns a full collection")
	test.equal(full, true)
	collect, full = decide(0, true)
	test.equal(collect, true, "a close collects whatever the growth")
	test.equal(full, true)
end)
test.it("reports the resident set and the heap from the running process", function()
	local rss = timing.rss()
	test.truthy(rss and rss > 0, "the resident set is a positive number of KiB: " .. tostring(rss))
	test.truthy(rss and rss < 64 * 1024 * 1024, "and a plausible one: " .. tostring(rss))
	local heap = timing.heap()
	test.truthy(heap > 0, "the heap count is positive: " .. tostring(heap))
	local before = timing.heap()
	local held = {}
	for index = 1, 50000 do held[index] = { index } end
	test.truthy(timing.heap() > before, "the heap count follows an allocation")
	held = nil
	collectgarbage("collect")
	test.truthy(timing.heap() <= before + 1024, "and a collection gives it back")
end)
return true
