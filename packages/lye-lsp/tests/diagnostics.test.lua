require("lye-lexer.testing.setup")
local test = require("lde-test")

test.it("adds notes as related information, or appends them to the message", function()
	local diagnosticsModule = require("lye-lsp.language.diagnostics")
	local uri = "file:///tmp/lye-session.lua"
	---@return lye.lsp.Diagnostic
	local function item()
		return {
			range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 3 } },
			message = "unused local `a`",
			code = "unused-local",
			notes = { { kind = "help", text = "prefix it with `_` if it is intentional" } }
		}
	end
	local related = { item() }
	diagnosticsModule.attachNotes(related, uri, true)
	test.equal(related[1].message, "unused local `a`", "the message stays one line")
	test.equal(assert(assert(assert(related[1]).relatedInformation)[1]).message, "help: prefix it with `_` if it is intentional")
	test.equal(assert(assert(assert(related[1]).relatedInformation)[1]).location.uri, uri)
	local plain = { item() }
	diagnosticsModule.attachNotes(plain, uri, false)
	test.equal(plain[1].message, "unused local `a`\nhelp: prefix it with `_` if it is intentional")
	test.falsy(plain[1].relatedInformation, "and a client that does not gets them in the message")
	local wants = { textDocument = { publishDiagnostics = { relatedInformation = true } } }
	test.truthy(diagnosticsModule.relatedInformationSupported({ clientCapabilities = wants }))
	test.truthy(diagnosticsModule.relatedInformationSupported({ server = { clientCapabilities = wants } }))
	test.falsy(diagnosticsModule.relatedInformationSupported({ server = { clientCapabilities = {} } }))
end)

return true
