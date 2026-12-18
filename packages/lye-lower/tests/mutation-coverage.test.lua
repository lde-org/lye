require("lye-lexer.testing.setup")
local test = require("lde-test")
local parser = require("lye-parser")
local lower = require("lye-lower")
local dump = require("lye-lower.dump")
---@param source string
---@return lye.lower.Body
local function chunk(source)
	local tree = parser.new(source):parse()
	test.equal(#tree.diagnostics, 0, "source parses")
	return lower.body(tree, 0)
end
---@param source string
---@param needle string
local function dumpHas(source, needle)
	local text = dump.body(chunk(source))
	test.truthy(text:find(needle, 1, true) ~= nil, "dump contains " .. needle)
end
test.it("renders unary operators with their separator", function()
	dumpHas("local x = 1\nlocal y = -x\nlocal z = not x\nreturn y, z\n", "UNARY     s6 <- -s5")
	dumpHas("local x = 1\nlocal y = -x\nlocal z = not x\nreturn y, z\n", "UNARY     s8 <- not s7")
end)
test.it("marks only blocks that need a saved environment", function()
	local text = dump.body(chunk("local a, b = true, false\nif a then x = 1 elseif b then x = 2 else x = 3 end\n"))
	test.truthy(text:find("  b2 [7,9] liveTop=5 loopEnd=2 succs: b6/jump preds: b1", 1, true) ~= nil, "straight-line branch block has no env")
	test.truthy(text:find("  b6 [18,18] liveTop=9 loopEnd=6 env join succs: preds: b2 b4 b5", 1, true) ~= nil, "join block keeps env")
end)
test.it("reads compound assignment targets through prefix slots", function()
	local text = dump.body(chunk("local x = 1\nx += 2\nx ..= \"s\"\nx <<= 1\nlocal t = {}\nt.k -= 2\nt[1] |= 4\n"))
	for _, line in ipairs({
		"   17 GETLOCAL  s14 <- s2(t)",
		"   18 GETFIELD  s15 <- s14.k",
		"   21 SETFIELD  s14.k <- s17",
		"   22 GETLOCAL  s18 <- s2(t)",
		"   24 GETINDEX  s20 <- s18[s19]",
		"   27 SETINDEX  s18[s19] <- s22"
	}) do
		test.truthy(text:find(line, 1, true) ~= nil, "compound line " .. line)
	end
end)
return true
