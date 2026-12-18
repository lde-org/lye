require("lye-lexer.testing.setup")
local test = require("lde-test")
local json = require("lye-json")
local null = json.null
---@class lye.test.NestedNode
---@field b lye.json.null
---@class lye.test.NestedJson
---@field a { number, number, lye.test.NestedNode }
---@field c table<unknown, unknown>
---@class lye.test.WhitespaceJson
---@field a number
---@field b { number }
---@class lye.test.InitializeParams
---@field clientInfo { name: string, version: string }
---@field capabilities { general: { positionEncodings: { string } } }
---@field workspaceFolders { { uri: string, name: string } }
---@class lye.test.InitializeMessage
---@field jsonrpc string
---@field id integer
---@field method string
---@field params lye.test.InitializeParams
---@class lye.test.ContentRange
---@field start { line: integer, character: integer }
---@field ["end"] { line: integer, character: integer }
---@class lye.test.ContentChange
---@field range lye.test.ContentRange
---@field text string
---@class lye.test.DidChangeParams
---@field textDocument { uri: string, version: integer }
---@field contentChanges { lye.test.ContentChange }
---@class lye.test.DidChangeMessage
---@field jsonrpc string
---@field method string
---@field params lye.test.DidChangeParams
---@class lye.test.DiagnosticsMessage
---@field diagnostics string[]
test.it("decodes primitives", function()
	test.equal(json.decode("null"), null)
	test.equal(json.decode("true"), true)
	test.equal(json.decode("false"), false)
	test.equal(json.decode("42"), 42)
	test.equal(json.decode("-7"), -7)
	test.equal(json.decode("1.5"), 1.5)
	test.equal(json.decode("-1.25e2"), -125)
	test.equal(json.decode('"hi"'), "hi")
end)
test.it("decodes nested structures", function()
	local v = json.decode('{"a":[1,2,{"b":null}],"c":{}}')
	---@cast v lye.test.NestedJson
	test.equal(v.a[1], 1)
	test.equal(v.a[2], 2)
	test.equal(v.a[3].b, null)
	test.equal(type(v.c), "table")
	test.equal(next(v.c), nil)
end)
test.it("decodes the empty array as an array, not an object", function()
	local v = json.decode('{"changes":[]}')
	test.equal(json.encode(v), '{"changes":[]}')
end)
test.it("keeps array order and 1-based indexing", function()
	local v = json.decode("[10,20,30]")
	---@cast v { number, number, number }
	test.equal(#v, 3)
	test.equal(v[1], 10)
	test.equal(v[3], 30)
end)
test.it("handles whitespace and CRLF between tokens", function()
	local v = json.decode('{\r\n\t"a" : 1 ,\r\n\t"b" : [ 2 ]\r\n}')
	---@cast v lye.test.WhitespaceJson
	test.equal(v.a, 1)
	test.equal(v.b[1], 2)
end)
test.it("decodes escapes", function()
	local v = json.decode('"a\\"b\\\\c\\/d\\be\\ff\\ng\\rh\\ti"')
	test.equal(v, 'a"b\\c/d\be\ff\ng\rh\ti')
end)
---@type { name: string, cases: string[][] }[]
local unicodeGroups = {
	{
		name = "decodes \\u escapes to UTF-8",
		cases = {
			{ '"\\u0041"', "A" },
			{ '"\\u00e9"', "\195\169" },
			{ '"\\u20ac"', "\226\130\172" },
			{ '"\226\130\172"', "\226\130\172" }
		}
	},
	{
		name = "decodes empty and escape-containing strings exactly",
		cases = { { '""', "" }, { '"\\n"', "\n" }, { '" "', " " }, { '"\\u0000"', "\0" } }
	}
}
---@param group { name: string, cases: string[][] }
local function runUnicodeGroup(group)
	test.it(group.name, function()
		for _, case in ipairs(group.cases) do
			test.equal(json.decode(case[1]), case[2])
		end
	end)
end
for _, group in ipairs(unicodeGroups) do
	runUnicodeGroup(group)
end
test.it("refuses surrogate-pair escapes instead of half-decoding them", function()
	local ok, err = pcall(json.decode, '"\\ud83d\\ude00"')
	test.equal(ok, false)
	test.truthy(tostring(err):match("surrogate"))
end)
test.it("decodes a realistic initialize request", function()
	local msg = json.decode([[
	{"jsonrpc":"2.0","id":1,"method":"initialize","params":{
		"processId":1234,"rootUri":"file:///home/u/proj","capabilities":{
			"general":{"positionEncodings":["utf-8","utf-16"]},
			"textDocument":{"synchronization":{"dynamicRegistration":true}}
		},"clientInfo":{"name":"Neovim","version":"0.10.0"},
		"workspaceFolders":[{"uri":"file:///home/u/proj","name":"proj"}]}}
	]])
	---@cast msg lye.test.InitializeMessage
	test.equal(msg.jsonrpc, "2.0")
	test.equal(msg.id, 1)
	test.equal(msg.method, "initialize")
	test.equal(msg.params.clientInfo.name, "Neovim")
	test.equal(msg.params.capabilities.general.positionEncodings[1], "utf-8")
	test.equal(msg.params.workspaceFolders[1].name, "proj")
end)
test.it("encodes primitives", function()
	test.equal(json.encode(null), "null")
	test.equal(json.encode(true), "true")
	test.equal(json.encode(1), "1")
	test.equal(json.encode("x"), '"x"')
end)
test.it("encodes integral floats without a decimal point", function()
	test.equal(json.encode(1.0), "1")
	test.equal(json.encode(-0.0), "0")
	test.equal(json.encode(1234.0), "1234")
	test.equal(json.encode(1.5), "1.5")
end)
test.it("refuses to encode non-finite numbers", function()
	for _, v in ipairs({ math.huge, -math.huge, 0 / 0 }) do
		local ok = pcall(json.encode, v)
		test.equal(ok, false)
	end
end)
test.it("escapes strings that need it", function()
	test.equal(json.encode('a"b'), '"a\\"b"')
	test.equal(json.encode("a\\b"), '"a\\\\b"')
	test.equal(json.encode("a\nb"), '"a\\nb"')
	test.equal(json.encode("\0"), '"\\u0000"')
	test.equal(json.encode("\127"), '"\\u007f"')
	test.equal(json.encode("\226\130\172"), '"\226\130\172"')
end)
test.it("encodes empty containers by tag", function()
	test.equal(json.encode(json.array()), "[]")
	test.equal(json.encode(json.object()), "{}")
	test.equal(json.encode({}), "{}")
end)
test.it("infers array vs object", function()
	test.equal(json.encode({ 1, 2, 3 }), "[1,2,3]")
	test.equal(json.encode({ a = 1 }), '{"a":1}')
end)
test.it("round-trips a document change notification", function()
	local original = {
		jsonrpc = "2.0",
		method = "textDocument/didChange",
		params = {
			textDocument = { uri = "file:///a.lua", version = 2 },
			contentChanges = json.array({
				{ range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 5 } }, text = "local" }
			})
		}
	}
	local encoded = json.encode(original)
	local decoded = json.decode(encoded)
	---@cast decoded lye.test.DidChangeMessage
	test.equal(decoded.params.textDocument.uri, "file:///a.lua")
	test.equal(decoded.params.contentChanges[1].text, "local")
	test.equal(decoded.params.contentChanges[1]["range"]["end"].character, 5)
	---@param t table<unknown, unknown>
	local function keycount(t)
		local n = 0
		for _ in pairs(t) do n = n + 1 end
		return n
	end
	test.equal(keycount(original), keycount(decoded))
	test.equal(keycount(original.params), keycount(decoded.params))
	test.equal(keycount(original.params.textDocument), keycount(decoded.params.textDocument))
	test.equal(decoded.jsonrpc, "2.0")
	test.equal(decoded.method, "textDocument/didChange")
	test.equal(decoded.params.textDocument.version, 2)
	local again = json.decode(json.encode(decoded))
	---@cast again lye.test.DidChangeMessage
	test.equal(again.params.contentChanges[1]["range"]["start"].line, 0)
	test.equal(again.params.contentChanges[1].text, "local")
	test.equal(keycount(again), keycount(original))
end)
test.it("round-trips every escape and a surrogate pair", function()
	for _, s in ipairs({
		"",
		"plain",
		'q"q',
		"back\\slash",
		"\n\r\t\b\f",
		"\0\1\31\127",
		"\226\130\172",
		"\240\159\152\128",
		"mixed \195\169 and \240\159\152\128 end"
	}) do
		test.equal(json.decode(json.encode(s)), s)
	end
end)
test.it("round-trips an empty diagnostics array", function()
	local msg = { uri = "file:///a.lua", diagnostics = json.array() }
	local back = json.decode(json.encode(msg))
	---@cast back lye.test.DiagnosticsMessage
	test.equal(#back.diagnostics, 0)
	test.equal(json.encode(back.diagnostics), "[]")
end)
---@param src string
---@param label string?
local function rejects(src, label)
	local v, err = json.tryDecode(src)
	test.equal(v, nil, "should reject " .. string.format("%q", label or src))
	test.truthy(err, "should explain " .. string.format("%q", label or src))
end
test.it("rejects malformed input", function()
	rejects("")
	rejects("{")
	rejects("[")
	rejects('{"a"}')
	rejects('{"a":}')
	rejects("[1,]")
	rejects('"unterminated')
	rejects("tru")
	rejects("nul")
	rejects("01")
	rejects("1 2") -- trailing data would be a dropped message
	rejects("{} {}")
	rejects('"\\q"') -- invalid escape
	rejects('"\\u12"') -- short \u
	rejects('"\\ud801"') -- unpaired high surrogate
	rejects('"\\udc00"') -- unpaired low surrogate
	local raw_newline = '"raw' .. string.char(10) .. 'control"'
	rejects(raw_newline, "string containing a raw newline")
	local _, err = json.tryDecode(raw_newline)
	assert(err, "a raw newline is refused")
	test.truthy(err:match("control character"))
end)
test.it("accepts valid JSON numbers", function()
	for _, s in ipairs({
		"0",
		"-0",
		"1",
		"-1",
		"42",
		"1234567890",
		"0.5",
		"-0.5",
		"1.25",
		"1e5",
		"1E5",
		"1e+5",
		"1e-5",
		"1.5e-3",
		"0e0",
		"1.0"
	}) do
		test.equal(json.decode(s), tonumber(s), "should accept " .. s)
	end
end)
test.it("rejects invalid JSON numbers that tonumber would accept", function()
	for _, s in ipairs({ "01", "007", "1.", ".5", "1e", "1e+", "+1", "0x10", "1.2.3", "1e1e1", "-", "1 2" }) do
		rejects(s)
	end
end)
test.it("reports a byte position in the error", function()
	local _, err = json.tryDecode('{\n  "a": 1,\n  "b": bad\n}')
	assert(err, "a bare word is refused")
	test.truthy(err:match("byte 20"))
	test.truthy(err:match("0x62")) -- the offending byte, 'b'
end)
return true
