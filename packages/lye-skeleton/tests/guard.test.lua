require("lye-lexer.testing.setup")
local test = require("lde-test")
local guard = require("lye-lexer.testing.guard")
local columns = require("lye-skeleton.columns")
local sources = require("lye-lexer.testing.sources")
---@param message string
---@return string
local function keepMessage(message) return message end
test.it("builds skeletons for the corpus and lde files with guarded arrays", function()
	guard.install()
	local ok, err = pcall(function()
		local parser = require("lye-parser")
		local skeleton = require("lye-skeleton")
		local files = sources.all()
		test.truthy(#files >= 1, "a source to build")
		for _, file in ipairs(files) do
			local tree = parser.new(file.text):parse()
			local built = skeleton.build(file.text, tree)
			test.truthy(#built.functions > 0, "functions in " .. file.path)
			for index = 1, #built.functions do
				local record = built.functions[index]
				test.truthy(record.start >= 0 and record.stop >= 0, "function span")
				test.truthy(columns.paramCount(record) >= 0, "parameters")
			end
		end
	end, keepMessage)
	guard.restore()
	test.truthy(guard.count() > 0, "the guard saw allocations")
	test.truthy(ok, "skeleton with guarded arrays: " .. tostring(err))
end)
