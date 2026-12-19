require("lye-lexer.testing.setup")
local test = require("lde-test")
local fs = require("fs")
local harness = require("tests.harness")
local Uri = require("lye-resolve.uri")
local TESTS_DIR = assert((debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$"))
local SCRATCH = require("tests.scratch")(assert(TESTS_DIR:match("^(.*)/tests$")))

local LIBRARY = "local M = {}\nfunction M.greet() return 1 end\nreturn M\n"
local MAIN = "local lib = require(\"lib\")\nlib.greet()\nlocal n: number = \"text\"\nreturn n\n"

-- VS Code escapes a space in the URI it keys a document by. Every URI lye names that document by
-- has to be that string: a path read from it has to open the file, and a publication under any
-- other spelling is a second document the client never shows.
test.it("answers a workspace whose path has a space in the URIs the client sent", function()
	local root = SCRATCH .. "/uri space/my proj"
	fs.rmdir(SCRATCH .. "/uri space")
	harness.write(root .. "/lib.lua", LIBRARY)
	harness.write(root .. "/main.lua", MAIN)
	local rootUri = Uri.fromPath(root)
	local mainUri, libUri = rootUri .. "/main.lua", rootUri .. "/lib.lua"
	local session = harness.session(root)
	session.initialize({ rootUri = rootUri, capabilities = {} })
	test.equal(session.server.rootPath, Uri.toPath(rootUri), "the root is the decoded path")
	session.open(mainUri, MAIN)
	session.idle()

	local published
	for _, note in ipairs(session.notes) do
		if note.method == "textDocument/publishDiagnostics" and note.params.uri then
			test.equal(note.params.uri, mainUri, "published to the URI the client opened")
			if #(note.params.diagnostics or {}) > 0 then published = true end
		end
	end
	test.truthy(published, "the mismatched assignment is reported")

	local definition = session.request("textDocument/definition", {
		textDocument = { uri = mainUri }, position = { line = 1, character = 5 },
	})
	test.equal(definition and definition.uri, libUri, "the jump names the escaped URI of an unopened file")

	session.open(libUri, LIBRARY)
	local references = session.request("textDocument/references", {
		textDocument = { uri = mainUri }, position = { line = 1, character = 5 },
		context = { includeDeclaration = true },
	})
	local uris = {}
	for _, location in ipairs(references or {}) do uris[assert(assert(location).uri)] = true end
	test.truthy(uris[libUri], "the declaration in the escaped URI")
	test.truthy(uris[mainUri], "the use in the escaped URI")
	for uri in pairs(uris) do
		test.truthy(uri == libUri or uri == mainUri, "no unescaped spelling: " .. uri)
	end
	fs.rmdir(SCRATCH .. "/uri space")
end)

return true
