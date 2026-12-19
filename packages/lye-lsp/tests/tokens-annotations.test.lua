require("lye-lexer.testing.setup")
local test = require("lde-test")
local doc = require("lye-doc")
local tokenComments = require("lye-lsp.language.tokens_comments")
---@param source string
---@return { start: integer, stop: integer, kind: string }[]
local function tokensOf(source)
	local file = doc.parse(source)
	local out = {}
	local emit = tokenComments.emitter(source, file.annotations, function(from, stop, kind)
		out[#out + 1] = { start = from, stop = stop, kind = kind }
	end)
	emit({ start = 1, stop = #source }, source)
	return out
end
---@param source string
---@param needle string
---@param nth integer
---@return integer
local function findNeedle(source, needle, nth)
	local from = 1
	for _ = 1, nth do
		local found
		while true do
			local at = source:find(needle, from, true)
			assert(at, "the source writes " .. needle)
			local before = source:sub(at - 1, at - 1)
			local after = source:sub(at + #needle, at + #needle)
			local word = needle:match("[%w_]") ~= nil
			if not word or (not before:match("[%w_]") and not after:match("[%w_]")) then
				found = at
				break
			end
			from = at + 1
		end
		if _ == nth then return found end
		from = found + #needle
	end
	error("unreachable")
end
---@param source string
---@param tokens { start: integer, stop: integer, kind: string }[]
---@param needle string
---@param nth integer?
---@return string
local function kindOf(source, tokens, needle, nth)
	local at = findNeedle(source, needle, nth or 1)
	for _, span in ipairs(tokens) do
		if at >= span.start and at <= span.stop then
			if span.kind ~= "comment" then
				test.equal(source:sub(span.start, span.stop), needle, "the token covers the whole " .. needle)
			end
			return span.kind
		end
	end
	return "none"
end
test.it("colours comma lists on type, field, generic and param annotations", function()
	local cases = {
		{ "---@type A, B", { A = "type", B = "type" } },
		{ "---@field x A, B", { x = "property", A = "type", B = "type" } },
		{ "---@generic T, U", { T = "type", U = "type" } },
		{
			"---@generic T: A|B, U: table<string, integer>|nil",
			{
				T = "type",
				A = "type",
				B = "type",
				U = "type",
				table = "type",
				string = "type",
				integer = "type",
				["nil"] = "keyword"
			}
		},
		{ "---@param x A|B", { x = "parameter", A = "type", B = "type" } },
		{
			"---@param x table<string, integer>|nil",
			{ x = "parameter", table = "type", string = "type", integer = "type", ["nil"] = "keyword" }
		},
		{ "---@field private ptr Item", { private = "keyword", ptr = "property", Item = "type" } },
		{ "---@field protected const size integer", { protected = "keyword", const = "keyword", size = "property" } },
		{ "---@field public name string", { public = "keyword", name = "property" } },
		{ "---@param noescape visit fun(item: Item)", { noescape = "keyword", visit = "parameter", Item = "type" } },
		{ "---@param noescape string", { noescape = "parameter", string = "type" } },
		{ "---@generic K: keyof Types", { K = "type", keyof = "keyword", Types = "type" } },
	}
	for _, case in ipairs(cases) do
		local source = case[1]
		local tokens = tokensOf(source)
		for word, kind in pairs(case[2]) do
			test.equal(kindOf(source, tokens, word), kind, source .. ": " .. word)
		end
	end
end)
