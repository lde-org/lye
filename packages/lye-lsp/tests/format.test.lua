require("lye-lexer.testing.setup")
local test = require("lde-test")
local formatter = require("lye-lsp.format")
local Parser = require("lye-parser")
---@param source string
---@param settings table<string, string|number>?
local function format(source, settings)
	local parsed = Parser.new(source):parse()
	return formatter.text(source, parsed, settings)
end
local SPACE = { indent_style = "space", indent_size = "2" }
---@param name string
---@param source string
---@param expected string
---@param settings table<string, string|number>?
local function same(name, source, expected, settings)
	test.it(name, function() test.equal(format(source, settings or SPACE), expected) end)
end
same(
	"lays out indentation and token spacing",
	"local x=1+2\nif x then\nreturn x\nend\n",
	"local x = 1 + 2\nif x then\n  return x\nend\n",
	nil
)
same(
	"indents a loop body once, not once per scope",
	"for i = 1, 2 do\nprint(i)\nend\nfor _, item in ipairs(items) do\nprint(item)\nend\n",
	"for i = 1, 2 do\n  print(i)\nend\nfor _, item in ipairs(items) do\n  print(item)\nend\n",
	nil
)
same(
	"writes an inline table with one space inside its braces",
	"local t = { a = 1 }\nlocal u = {a=1}\nlocal v = {}\nreturn t,u,v\n",
	"local t = { a = 1 }\nlocal u = { a = 1 }\nlocal v = {}\nreturn t, u, v\n",
	nil
)
test.it("round-trips a safe method call", function()
	local source = 'local d = instance:requestAdapter({ powerPreference = "high-performance" })?.:requestDevice()\n'
	test.equal(format(source, { indent_style = "space", indent_size = "2" }), source)
	test.equal(format("local x = a?.:m(1)?.k\n"), "local x = a?.:m(1)?.k\n")
end)
test.it("keeps a literal and a long string exactly as written", function()
	local source = "local s=  \"a  b\"\nlocal t=[[\n  keep  this\n]]\nreturn s,t\n"
	local out = format(source, { indent_style = "space", indent_size = "2" })
	test.includes(out, "local s = \"a  b\"")
	test.includes(out, "  keep  this", "the long string keeps its own indentation and spaces")
end)
same(
	"keeps a short function's parameter bars tight",
	"local f=|x| ->x+1\nlocal g=|a,b| -> a+b\nlocal h=|| -> 5\nlocal i = |x| -> x | 1\n",
	"local f = |x| -> x + 1\nlocal g = |a, b| -> a + b\nlocal h = || -> 5\nlocal i = |x| -> x | 1\n",
	nil
)
same(
	"keeps comments and collapses a run of blank lines",
	"local x=1 -- trailing\n-- leading\n\n\nlocal y=2\n",
	"local x = 1 -- trailing\n-- leading\n\nlocal y = 2\n",
	nil
)
test.it("keeps a blank line above the first function or comment", function()
	local settings = { indent_style = "space", indent_size = "2" }
	test.equal(format("\nlocal function f()\n  return 1\nend\n", settings), "\nlocal function f()\n  return 1\nend\n", "one blank above a function is kept")
	test.equal(format("\n---@return number\nlocal function g() return 2 end\n", settings), "\n---@return number\nlocal function g() return 2 end\n", "one blank above an annotation is kept")
	test.equal(format("\n\n\nlocal function h()\n  return 3\nend\n", settings), "\nlocal function h()\n  return 3\nend\n", "a run above a function collapses to one")
	test.equal(format("do\n\nlocal function i() end\nend\n", settings), "do\n\n  local function i() end\nend\n", "the same holds inside a block")
end)
same(
	"keeps a group and a unary operator where they change the value",
	"local a,b=(f())\nlocal y=-2^2\nlocal z=(-2)^2\nreturn a,b,y,z\n",
	"local a, b = (f())\nlocal y = -2 ^ 2\nlocal z = (-2) ^ 2\nreturn a, b, y, z\n",
	nil
)
same("keeps a compound assignment's operator", "x+=1\nt..=\"a\"\n", "x += 1\nt ..= \"a\"\n", nil)
same(
	"writes a table's fields in the order they were read",
	"local t = { z=1, [k]=2, 3 }\n",
	"local t = { z = 1, [k] = 2, 3 }\n",
	nil
)
test.it("honours the table separator a project asks for", function()
	local source = "local t = {\na = 1,\nb = 2\n}\n"
	local expected = "local t = {\n\ta = 1;\n\tb = 2;\n}\n"
	test.equal(format(source, {
		indent_style = "tab",
		table_separator_style = "semicolon",
		trailing_table_separator = "always",
		max_line_length = 20
	}), expected)
end)
same(
	"lays out a block's statements from the tree",
	"do local x=1 end\n::top::\ngoto top\nfor i=1,3 do continue end\n",
	"do local x = 1 end\n::top::\ngoto top\nfor i = 1, 3 do continue end\n",
	nil
)
same(
	"keeps a method's implicit self out of its parameter list",
	"local function f(a,b,...) return a end\nfunction M:m(x) return x end\n",
	"local function f(a, b, ...) return a end\nfunction M:m(x) return x end\n",
	nil
)
same(
	"copies a comment inside an expression and formats around it",
	"local x=1\nlocal a=f(1) --[[why]]+2\nlocal y=2\n",
	"local x = 1\nlocal a = f(1) --[[why]] + 2\nlocal y = 2\n",
	nil
)
same(
	"continues after a line comment inside an expression",
	"local a=b -- why\n+ c\n",
	"local a = b -- why\n  + c\n",
	nil
)
test.it("packs a long call chain onto continuation lines", function()
	local source = "div():foo():bar():baz():qux():bar()\n"
	local expected = "div()\n  :foo():bar():baz()\n  :qux():bar()\n"
	test.equal(format(source, { indent_style = "space", indent_size = "2", max_line_length = 25 }), expected)
end)
test.it("breaks a call with many arguments when it does not fit", function()
	local source = "local x = foo(a, b, c)\n"
	local expected = "local x = foo(\n  a,\n  b,\n  c\n)\n"
	test.equal(format(source, { indent_style = "space", indent_size = "2", max_line_length = 10 }), expected)
end)
test.it("writes a single-return anonymous function as an arrow", function()
	local source = "local f=function(x,y,z) return x+y+z end\n" .. "local g=function(x) return x+1 end\n" .. "local h=function() return 5 end\n"
	local expected = "local f = |x, y, z| -> x + y + z\n" .. "local g = x -> x + 1\n" .. "local h = || -> 5\n"
	test.equal(format(source, { indent_style = "tab", indent_size = 4 }), expected)
end)
test.it("keeps a function that is not one return expression", function()
	local source = "local f=function(x) return x,x+1 end\n" .. "local g=function(x) y() return x end\n" .. "local h=function(...) return ... end\n" .. "local function i(x) return x end\n"
	local expected = "local f = function(x) return x, x + 1 end\n" .. "local g = function(x)\n\ty()\n\treturn x\nend\n" .. "local h = function(...) return ... end\n" .. "local function i(x) return x end\n"
	test.equal(format(source, { indent_style = "tab", indent_size = 4 }), expected)
end)
test.it("groups a converted arrow when it is an operand", function()
	local source = "local a = 1 + function(x) return x end\n" .. "local b = flag ? function() return 1 end : 2\n" .. "local c = not function() return true end\n"
	local expected = "local a = 1 + (x -> x)\n" .. "local b = flag ? (|| -> 1) : 2\n" .. "local c = not (|| -> true)\n"
	test.equal(format(source, { indent_style = "tab", indent_size = 4 }), expected)
end)
test.it("breaks a table when a function field spans lines", function()
	local source = 'return beat.plugin({ name = "lastfm", version = "1.0.0", ' .. 'requires = { core = "^1.0.0", playback = "^1.0.0" }, setup = function(handle)\n' .. '   handle.service("lastfm", lastfm)\nend })\n'
	local expected = 'return beat.plugin({\n' .. '\tname = "lastfm",\n' .. '\tversion = "1.0.0",\n' .. '\trequires = { core = "^1.0.0", playback = "^1.0.0" },\n' .. '\tsetup = function(handle)\n' .. '\t\thandle.service("lastfm", lastfm)\n' .. '\tend\n' .. '})\n'
	test.equal(format(source, { indent_style = "tab", indent_size = 4, max_line_length = 180 }), expected)
end)
test.it("keeps a call that fits within the line limit on one line", function()
	local source = "local function f(job)\n\ttest.truthy(\n\t\tjob:isDone(), \"the worker has already said it is done\")\nend\n"
	local expected = "local function f(job)\n\ttest.truthy(job:isDone(), \"the worker has already said it is done\")\nend\n"
	test.equal(format(source, { indent_style = "tab", indent_size = 4, max_line_length = 180 }), expected)
end)
same(
	"keeps a table's comments between its members",
	"local t = { -- head\na = 1, -- one\n-- note\nb = 2\n}\n",
	"local t = {\n  -- head\n  a = 1, -- one\n  -- note\n  b = 2\n}\n",
	nil
)
return true
