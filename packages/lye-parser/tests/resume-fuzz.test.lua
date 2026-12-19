require("lye-lexer.testing.setup")
local test = require("lde-test")
local lexer = require("lye-lexer")
local Parser = require("lye-parser")
---@type string[]
local FILES = { "src/resume.lua", "../lye-lexer/src/scan.lua", "../lye-skeleton/src/hash.lua" }
---@type string[]
local SNIPPETS = {
	"x",
	"42",
	"\"str\"",
	"--c\n",
	"local z = 1\n",
	"end\n",
	"[[",
	"\n",
	"function g() end\n",
	",",
	"(",
	")",
	"---@type number\n",
	"return 1\n",
	"\"unclosed\n",
	"--[[\n",
	"...",
	" + "
}
---@param path string
---@return string
local function read(path)
	local h = assert(io.open(path, "rb"), path)
	local text = assert(h:read("*a"))
	h:close()
	return text
end
---@param seed integer
---@return fun(limit: integer): integer
local function random(seed)
	local state = seed
	return function(limit)
		state = (state * 1103515245 + 12345) % 2147483648
		return (state % limit) + 1
	end
end
---@param text string
---@param at integer
---@param stop integer
---@param insert string
---@return string
local function splice(text, at, stop, insert)
	return text:sub(1, at - 1) .. insert .. text:sub(stop + 1)
end
---@param a string
---@param b string
---@return integer
local function commonPrefix(a, b)
	local limit = math.min(#a, #b)
	local i = 0
	while i < limit and a:byte(i + 1) == b:byte(i + 1) do i = i + 1 end
	return i
end
---@param label string
---@param fresh lye.lexer.Tokens
---@param resumed lye.lexer.Tokens
local function compareTokens(label, fresh, resumed)
	test.equal(resumed.count, fresh.count, label .. " count")
	for i = 1, math.min(resumed.count, fresh.count) do
		local a, b = assert(fresh.arena[i]), assert(resumed.arena[i])
		test.equal(b.kind, a.kind, label .. " token " .. i .. " kind")
		test.equal(b.start, a.start, label .. " token " .. i .. " start")
		test.equal(b.stop, a.stop, label .. " token " .. i .. " stop")
		test.equal(b.extra, a.extra, label .. " token " .. i .. " extra")
		test.equal(resumed.texts[i], fresh.texts[i], label .. " token " .. i .. " text")
	end
	---@type lye.lexer.Problem[]
	local fp = fresh.problems or {}
	---@type lye.lexer.Problem[]
	local rp = resumed.problems or {}
	test.equal(#rp, #fp, label .. " problem count")
	for i = 1, math.min(#rp, #fp) do
		local a, b = assert(rp[i]), assert(fp[i])
		test.equal(a.message, b.message, label .. " problem " .. i)
		test.equal(a.start, b.start, label .. " problem start " .. i)
		test.equal(a.stop, b.stop, label .. " problem stop " .. i)
	end
end
---@param tree lye.Tree
---@return string
local function treeSnapshot(tree)
	---@type string[]
	local parts = { tostring(tree:nodeCount()) }
	for node = 1, tree:nodeCount() do
		parts[#parts + 1] = table.concat({
			tostring(tree:kind(node)),
			tostring(tree:start(node)),
			tostring(tree:stop(node)),
			tostring(tree:depth(node)),
			tostring(tree:bindingOf(node)),
			tostring(tree:nameId(node))
		}, ",")
	end
	parts[#parts + 1] = tostring(tree:declarationCount())
	for i = 1, tree:declarationCount() do
		local d = tree:declarationAt(i)
		parts[#parts + 1] = table.concat(
			{ tostring(d:name()), tostring(d:start()), tostring(d:stop()), tostring(d:depth()) },
			","
		)
	end
	for _, d in ipairs(tree.diagnostics) do
		parts[#parts + 1] = table.concat({ tostring(d.start), tostring(d.stop), d.message }, "|")
	end
	return table.concat(parts, ";")
end
---@param tokens lye.lexer.Tokens
---@param source string
---@param position integer
---@param rand fun(limit: integer): integer
---@return integer
local function safeCut(tokens, source, position, rand)
	local starts, low, high = tokens.starts, 1, tokens.count
	while low <= high do
		local mid = math.floor((low + high) / 2)
		if starts[mid] <= position then
			low = mid + 1
		else
			high = mid - 1
		end
	end
	---@type integer[]
	local candidates = {}
	for i = high, 1, -1 do
		local at = starts[i]
		if at > 0 and (at == 1 or source:sub(at - 1, at - 1):match("%s")) then
			candidates[#candidates + 1] = at
			if #candidates == 6 then break end
		end
	end
	return #candidates > 0 and candidates[rand(#candidates)] or 1
end
test.it("resumes lexer and parser edits over in-repo sources", function()
	-- Both line endings, whatever the checkout wrote: a Windows editor saves `\r\n`, and it moves
	-- every offset an edit lands on.
	local sources = {}
	for _, path in ipairs(FILES) do
		local text = read(path):gsub("\r\n", "\n")
		sources[#sources + 1] = { path = path, text = text }
		sources[#sources + 1] = { path = path .. " (crlf)", text = (text:gsub("\n", "\r\n")) }
	end
	for fileIndex, source in ipairs(sources) do
		local path, base = source.path, source.text
		for seed = 1, 8 do
			local rand = random(fileIndex * 100003 + seed * 7919)
			local position = rand(#base + 1)
			local operation = rand(3)
			local width = rand(16) - 1
			local stop = math.min(#base, position + width - 1)
			local snippet = assert(SNIPPETS[rand(#SNIPPETS)])
			local edited
			if operation == 1 then
				edited = splice(base, position, position - 1, snippet)
			elseif operation == 2 then
				edited = splice(base, position, stop, "")
			else
				edited = splice(base, position, stop, snippet)
			end
			if edited ~= base then
				local label = string.format("%s seed %d", path, seed)
				local oldTokens = lexer.tokenize(base)
				local cut = safeCut(oldTokens, base, position, rand)
				local resumedTokens = lexer.resume(edited, cut, oldTokens)
				if resumedTokens ~= nil then
					compareTokens(label .. " lexer", lexer.tokenize(edited), resumedTokens)
				end
				local previous = Parser.new(base):parse()
				local from = commonPrefix(base, edited) + 1
				local resume = Parser.resumeAt(previous, from)
				local fresh = Parser.new(edited):parse()
				local resumed = Parser.new(edited, resume):parse()
				test.equal(treeSnapshot(resumed), treeSnapshot(fresh), label .. " parser")
				if resume ~= nil then
					test.equal(resumed.resumeStats.nodes, resume.nodeCount, label .. " kept nodes")
					test.equal(resumed.resumeStats.tokens, resume.tokenIndex - 1, label .. " kept tokens")
				end
			end
		end
	end
end)
return true
