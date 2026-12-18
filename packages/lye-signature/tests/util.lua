--[[
	Shared setup for the signature tests. No global parser or kernel state is reset: files are
	registered in memory and each workspace owns its memo and holders.
]]

local fs = require("fs")
local sig = require("lye-signature")
local sigWorkspace = require("lye-signature.workspace")
local resolve = require("lye-resolve")
local types = require("lye-types")
local prelude = require("lye-signature.prelude")

local util = {}

local TESTS_DIR = (debug.getinfo(1, "S").source:sub(2):gsub("\\", "/")):match("^(.*)/[^/]+$") --[[@as string]]
local PACKAGE_DIR = assert(TESTS_DIR:match("^(.*)/tests$"))
---@type string
util.SCRATCH = require("lye-lexer.testing.scratch")(PACKAGE_DIR)

---@return string
function util.preludeBytes()
	return prelude.encode(types.global, {}, 1, { types.global:anyType() })
end

---@param cacheDir string?
---@param root string?
---@return lye.sig.Workspace
function util.workspace(cacheDir, root)
	root = root or util.SCRATCH .. "/signature-root"
	fs.mkdirAll(root)
	local config = resolve.config(root)
	return sigWorkspace.new(config, util.preludeBytes(), cacheDir)
end

---@param ws lye.sig.Workspace
---@param path string
---@param source string
---@param tier lye.resolve.Tier?
---@return lye.sig.File
function util.add(ws, path, source, tier)
	return sigWorkspace.setFile(ws, path, source, require("lye-skeleton").build(source), tier or "owned")
end

---@param path string
---@param source string
function util.write(path, source)
	local dir = path:match("^(.*)[/\\][^/\\]+$")
	if dir then fs.mkdirAll(dir) end
	local handle = assert(io.open(path, "wb"), "open " .. path)
	handle:write(source)
	handle:close()
end

---@param id integer
---@return string
function util.display(id)
	return types.global:display(id)
end

return util
