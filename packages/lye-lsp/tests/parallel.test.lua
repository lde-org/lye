require("lye-lexer.testing.setup")
local test = require("lde-test")
local parallel = require("lye-lsp.parallel")
test.it("runs a failed child's slice here", function()
	if not parallel.canFork() then return end
	local slices = { { files = { "a" }, bytes = 0, out = "" }, { files = { "b" }, bytes = 0, out = "" } }
	local parentRuns = 0
	local workers, fellBack = parallel.dispatch(slices, function(_, _, isChild)
		if isChild then error("slice failed") end
		parentRuns += 1
		return true
	end)
	test.equal(workers, 2, "the child was started")
	test.equal(fellBack, 1, "the failed slice was handed to this process")
	test.equal(parentRuns, 2, "this process ran its own slice and the failed one")
end)
test.it("caps a default check by the machine, eight, and the memory budget", function()
	if os.getenv("LYE_WORKERS") ~= nil then return end
	local budget = tonumber(os.getenv("LYE_CHECK_MEMORY_MB") or "") or 600
	local perWorker = tonumber(os.getenv("LYE_CHECK_WORKER_MB") or "") or 250
	local budgeted = math.max(1, math.floor(budget / math.max(perWorker, 1)))
	local expected = parallel.canFork() and math.min(parallel.cores(), 8, budgeted) or 1
	test.equal(parallel.checkWorkers(1000), expected, "a large batch uses every default cap")
	test.equal(parallel.checkWorkers(1), 1, "a batch still bounds its workers")
end)
