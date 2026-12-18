require("lye-lexer.testing.setup")
local test = require("lde-test")
local pos = require("lye-framework.position")
test.it("counts utf-16 code units for multibyte characters", function()
	local text = "a\195\169b"
	local index = pos.buildLineIndex(text)
	test.equal(pos.utf16Length("a\195\169b", 3), 2)
	test.equal(pos.toPosition(text, index, 4, pos.UTF16), 0, "line 0")
	test.equal(pos.toOffset(text, index, 0, 2, pos.UTF16), 4)
end)
test.it("counts an astral character as two utf-16 units", function()
	local text = "a\240\159\152\128b"
	local index = pos.buildLineIndex(text)
	test.equal(pos.utf16Length(text, #text), 4)
	test.equal(pos.toOffset(text, index, 0, 3, pos.UTF16), 6)
	test.equal(pos.toPosition(text, index, 6, pos.UTF16), 0, "line 0")
end)
test.it("round-trips a position through both encodings", function()
	local text = "local s = \"caf\195\169\240\159\152\128\"\nreturn s"
	local index = pos.buildLineIndex(text)
	for _, encoding in ipairs({ pos.UTF8, pos.UTF16 }) do
		for _, offset in ipairs({ 1, 5, 11, 15, #text }) do
			local line, character = pos.toPosition(text, index, offset, encoding)
			test.equal(pos.toOffset(text, index, line, character, encoding), offset, encoding .. " offset " .. offset)
		end
	end
end)
return true
