require("lye-lexer.testing.setup")
local test = require("lde-test")
local position = require("lye-framework.position")
local spans = require("lye-lsp.language.tokens_spans")
local COMMENT = 3
---@param source string
---@param from integer 1-based byte offset
---@param to integer inclusive byte offset
---@return { line: integer, character: integer, length: integer, kind: integer }[]
local function encode(source, from, to)
	local index = position.buildLineIndex(source)
	local write, finish = spans.tokenEncoder(source, index, "utf-16")
	write(from, to, COMMENT, 0)
	local data, count = finish()
	local out = {}
	for at = 0, count - 1, 5 do
		out[#out + 1] = { line = data[at], character = data[at + 1], length = data[at + 2], kind = data[at + 3] }
	end
	return out
end
---@param times integer
---@param text string
local function repeatText(times, text)
	return string.rep(text, times)
end
test.it("counts a wide comment ending at a CRLF line", function()
	local line = "-- " .. repeatText(4, "─")
	local source = line .. "\r\nx\r\n"
	local decoded = encode(source, 1, #line + 2)
	test.equal(assert(decoded[1]).length, 7)
	local second = encode(source, #line + 3, #source - 2)
	test.equal(assert(second[1]).length, 1)
end)
