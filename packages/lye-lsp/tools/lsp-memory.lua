--[[
	Memory breakdown of one LSP session over an ordinary workspace.

	    lde run -C packages/lye-lsp tools/lsp-memory.lua [file-count]

	Builds the full language state in this process, opens the same first N files the soak opens,
	answers one hover/completion/definition per file, then reports Lua heap, RSS and reachable FFI
	bytes by owner. The soak measures the real protocol server's RSS; this tool names what that
	RSS is made of.
]]

require("lye-lexer.jit")

local ffi = require("ffi")
local fs = require("fs")
local rpc = require("lye-rpc")
local framework = require("lye-framework")
local language = require("lye-lsp.language")
local document = require("lye-lsp.language.document")
local types = require("lye-types")

local ROOT = "/home/once/Projects/Personal/lye"
local COUNT = tonumber(arg[1]) or 30

---@param path string
---@return string?
local function read(path)
	local handle = io.open(path, "rb")
	if not handle then return nil end
	local text = handle:read("*a")
	handle:close()
	return text
end

---@param root string
---@return string[]
local function discover(root)
	local out = {}
	---@param name string
	local function ignored(name) return name:sub(1, 1) == "." or name == "target" end
	for relative in fs.scan(root, "**", { ignore = ignored }) do
		if type(relative) == "string" and relative:sub(-4) == ".lua" then
			out[#out + 1] = root .. "/" .. relative
		end
	end
	table.sort(out)
	return out
end

---@return integer
local function rssBytes()
	local handle = io.open("/proc/self/status", "rb")
	if not handle then return 0 end
	for line in handle:lines() do
		local kb = line:match("^VmRSS:%s+(%d+)")
		if kb then
			local value = tonumber(kb)
			handle:close()
			if value ~= nil then return value * 1024 end
			return 0
		end
	end
	handle:close()
	return 0
end

local lye
---@param label string
---@return nil
local function stage(label)
	collectgarbage("collect")
	collectgarbage("collect")
	local held
	for _, result in pairs(lye.names or {}) do held = result; break end
	local extra = ""
	if held and held.file and held.file.ws then
		extra = " engineFiles=" .. tostring(#held.file.ws.fileOrder) .. " sigFiles=" .. tostring(held.file.ws.sig.fileCount)
	end
	print(string.format("stage %-12s lua=%.1fMiB rss=%.1fMiB%s", label,
		collectgarbage("count") / 1024, rssBytes() / 1048576, extra))
end

---@param roots unknown
---@param seen table<unknown, boolean>
---@return integer bytes
local function ffiBytes(roots, seen)
	local bytes = 0
	if type(roots) ~= "table" then return bytes end
	---@type unknown[]
	local stack = {}
	local top = 0
	for _, value in pairs(roots) do top = top + 1; stack[top] = value end
	while top > 0 do
		local value = stack[top]
		top = top - 1
		local kind = type(value)
		if kind == "table" then
			if not seen[value] then
				seen[value] = true
				for _, child in pairs(value) do top = top + 1; stack[top] = child end
			end
		elseif kind == "cdata" then
			if not seen[value] then
				seen[value] = true
				local ctype = tostring(ffi.typeof(value))
				if ctype:sub(-1) ~= "*" then bytes = bytes + ffi.sizeof(value) end
			end
		end
	end
	return bytes
end

--- First identifier on a line, for a position that answers something.
---@param text string
---@param line integer 0-based
---@return integer line
---@return integer character
local function question(text, line)
	local at = 1
	for _ = 0, line do at = (text:find("\n", at, true) or #text) + 1 end
	local stop = (text:find("\n", at, true) or (#text + 1)) - 1
	local column = text:sub(at, stop):find("[%a_][%w_]*")
	return line, column and (column - 1) or 0
end

local connection = rpc.Connection.new()
connection.respond = function() end
connection.respondError = function() end
connection.notify = function() end
connection.request = function() return 1 end
local server = framework.Server.new(connection, { name = "lye", version = "memory" })
server:installDefaults()
server.rootPath = ROOT
server.rootPaths = { ROOT }
lye = language.attachServer(server)
require("lye-rpc.stdio").readable = function() return false end
server:handle({ jsonrpc = "2.0", method = "initialize", id = 0,
	params = { capabilities = {}, rootUri = "file://" .. ROOT,
		workspaceFolders = { { uri = "file://" .. ROOT, name = "memory" } } } })

stage("initialize")
local files = discover(ROOT)
local docs = {}
for index = 1, math.min(COUNT, #files) do
	local path = files[index]
	if path ~= nil then
		local text = read(path)
		if text ~= nil and #text < 2 * 1024 * 1024 then
			local uri = "file://" .. path
			local message = {
				jsonrpc = "2.0", method = "textDocument/didOpen", id = #docs + 1,
				params = { textDocument = { uri = uri, languageId = "lua", version = 1, text = text } },
			}
			server:handle(message)
			docs[#docs + 1] = { uri = uri, text = text }
		end
	end
end
document.onIdle(lye, true, false, false)
stage("open")
for _, doc in ipairs(docs) do
	local line, character = question(doc.text, math.min(10, select(2, doc.text:gsub("\n", "\n")) - 1))
	for _, method in ipairs({ "textDocument/hover", "textDocument/completion", "textDocument/definition" }) do
		server:handle({ jsonrpc = "2.0", method = method, id = 2,
			params = { textDocument = { uri = doc.uri }, position = { line = line, character = character } } })
	end
	server:handle({ jsonrpc = "2.0", method = "textDocument/diagnostic", id = 3,
		params = { textDocument = { uri = doc.uri } } })
end
stage("queries")
pcall(function() lye:checkpoint(true) end)
collectgarbage("collect")
collectgarbage("collect")
local luaBytes = collectgarbage("count") * 1024
local rss = rssBytes()

local storeRoots, treeRoots, sigRoots, captureRoots, irRoots, checkRoots, lspRoots = {}, {}, {}, {}, {}, {}, {}
storeRoots[#storeRoots + 1] = types.global
for _, uri in pairs(lye.names or {}) do
	local result = uri
	local file = result.file
	if file ~= nil then
		storeRoots[#storeRoots + 1] = file.store
		treeRoots[#treeRoots + 1] = file.tree
		treeRoots[#treeRoots + 1] = file.tokens
		for at = 1, #file.checks do
			local body = file.checks[at]
			if body ~= nil then
				checkRoots[#checkRoots + 1] = body
				local res = body.result
				if res ~= nil then
					captureRoots[#captureRoots + 1] = { res.captureRow, res.captureColumn,
						res.captureSlot, res.captureFirst, res.captureLast, res.captureValues }
					if res.ir ~= nil then irRoots[#irRoots + 1] = res.ir end
				end
				if body.instructionBlock ~= nil then irRoots[#irRoots + 1] = body.instructionBlock end
			end
		end
		if file.chunkCheck ~= nil then checkRoots[#checkRoots + 1] = file.chunkCheck end
	end
end
local ok, sig = pcall(function() return lye.names and next(lye.names) and select(2, next(lye.names)) end)
if ok and sig and sig.file then sigRoots[#sigRoots + 1] = sig.file.ws.sig.files end
	lspRoots[#lspRoots + 1] = lye.cache
	local definitions = lye.definitions
	if definitions ~= nil then lspRoots[#lspRoots + 1] = definitions.modules end
	lspRoots[#lspRoots + 1] = lye.definitions
	lspRoots[#lspRoots + 1] = lye.workspaceIndex
	lspRoots[#lspRoots + 1] = lye.prelude
	lspRoots[#lspRoots + 1] = lye.server.documents

local seen = {}
local categories = {
	{ "type stores", storeRoots }, { "parsed trees", treeRoots }, { "sig.files", sigRoots },
	{ "captures", captureRoots }, { "lowered IR", irRoots }, { "check columns", checkRoots },
	{ "lsp state", lspRoots },
}
local counted, parts = 0, {}
for _, entry in ipairs(categories) do
	local bytes = ffiBytes(entry[2], seen)
	counted = counted + bytes
	parts[#parts + 1] = { entry[1], bytes }
end
local total = ffiBytes({ lye }, seen)
parts[#parts + 1] = { "other FFI", math.max(0, total - counted) }
print(string.format("session files=%d lua=%.1fMiB rss=%.1fMiB ffi=%.1fMiB",
	#docs, luaBytes / 1048576, rss / 1048576, total / 1048576))
print("owner                     MiB")
for _, entry in ipairs(parts) do print(string.format("%-24s %7.2f", entry[1], entry[2] / 1048576)) end
