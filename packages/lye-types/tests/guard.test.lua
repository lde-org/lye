require("lye-lexer.testing.setup")
local test = require("lde-test")
local guard = require("lye-lexer.testing.guard")
local sources = require("lye-lexer.testing.sources")
local PATTERNS = {
	"%-%-%-@type%s+([^\n]+)",
	"%-%-%-@return%s+([^\n]+)",
	"%-%-%-@param%s+[^%s]+%s+([^\n]+)",
	"%-%-%-@field%s+[^%s]+%s+([^\n]+)",
	"%-%-%-@cast%s+([^\n]+)"
}
test.it("parses the corpus annotations with guarded type columns", function()
	guard.install()
	---@param message unknown
	local function onError(message)
		return message
	end
	local ok, err = pcall(function()
		local types = require("lye-types")
		local store = types.global
		local resolver = || -> store:anyType()
		local files = sources.all()
		test.truthy(#files >= 1, "a source to read")
		local ids = {}
		local parsed = 0
		for _, file in ipairs(files) do
			for _, pattern in ipairs(PATTERNS) do
				for text in file.text:gmatch(pattern) do
					local id = store:parse(text, resolver)
					if id then
						parsed = parsed + 1
						ids[#ids + 1] = id
					end
				end
			end
		end
		test.truthy(parsed > 0, "annotation types were parsed")
		for index = 1, #ids - 1 do
			local left = ids[index] --[[@as integer]]
			local right = ids[index + 1] --[[@as integer]]
			local members = { left, right }
			local union = store:union(members, #members)
			test.truthy(union > 0, "union id")
			test.truthy(store:structuralKey(union) ~= nil, "structural key")
			test.truthy(store:isAssignable(left, union), "member is assignable")
		end
		for index = 1, math.min(#ids, 32) do
			local id = ids[index] --[[@as integer]]
			test.truthy(store:display(id) ~= nil, "display")
			test.truthy(store:kindOf(id) > 0, "kind")
		end
	end, onError)
	guard.restore()
	test.truthy(guard.count() > 0, "the guard saw allocations")
	test.truthy(ok, "types with guarded columns: " .. tostring(err))
end)
