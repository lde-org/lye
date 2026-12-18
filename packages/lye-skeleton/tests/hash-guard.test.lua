require("lye-lexer.testing.setup")
local test = require("lde-test")
local guard = require("lye-lexer.testing.guard")
---@param message string
---@return string
local function keepMessage(message) return message end
test.it("hashes a body whose many children close before one token", function()
	guard.install()
	local ok, err = pcall(function()
		local ffi = require("ffi")
		local hash = require("lye-skeleton.hash")
		local starts = ffi.new("uint32_t[?]", 2)
		local kinds = ffi.new("uint8_t[?]", 2)
		starts[1] = 5
		kinds[1] = 1
		local tokens = { starts = starts, kinds = kinds, texts = { "x" }, count = 1 } --[[@as lye.lexer.Tokens]]
		local childCount = 1000
		local children = {}
		for index = 1, childCount do
			children[index] = { bodyStart = 1000, bodyStop = 0, sigHash = 7919 * index }
		end
		local digest = hash.tokenDigest(tokens, 1, 5, children, childCount)
		test.truthy(type(digest) == "number" and digest >= 0, "a body digest")
	end, keepMessage)
	guard.restore()
	test.truthy(guard.count() > 0, "the guard saw the word buffer")
	test.truthy(ok, "many children before one token: " .. tostring(err))
end)
