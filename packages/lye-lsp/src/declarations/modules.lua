--[[
	The modules a `require` may name, in the layout the workspace builds, and the file a
module name resolves to.
]]

local fs = require("fs")
local plugin = require("lye-plugin")
local Parser = require("lye-parser")
local doc = require("lye-doc")
local analyzerNames = require("lye-analyzer.names")
local sourceHelpers = require("lye-lsp.declarations.source")
local features = require("lye-lsp.features")

local modules = {}

--- What a file's plugins declare for the workspace, read the way the analyzer reads the same
--- document. The index calls this for each file it records, so a type a plugin contributes is a
--- type another file can name, exactly like a `---@class` the file wrote.
---@param self lye.Declarations
---@param path string
---@param source string
---@param annotations lye.doc.File?
---@return lye.doc.File[]?
function modules.pluginDeclarations(self, path, source, annotations)
	local lye = self.lye
	if not lye or type(lye.plugins) ~= "function" then return nil end
	local uri = "file://" .. path
	local ok, specs = pcall(lye.plugins, lye, uri)
	if not ok or type(specs) ~= "table" or #specs == 0 then return nil end
	local hasTypes = false
	for _, spec in ipairs(specs) do
		-- The list comes back through `pcall`, so it is a plain table to the checker and a plugin
		-- that answered with something other than a table of hooks is not a reason to parse.
		if type(spec) == "table" and spec.types then hasTypes = true break end
	end
	if not hasTypes then return nil end
	local parsedOk, tree = pcall(function() return Parser.new(source):parse() end)
	if not parsedOk then return nil end
	---@cast tree lye.Tree
	local file = annotations
	if not file then
		local docOk, held = pcall(doc.parse, source)
		if not docOk then return nil end
		file = held --[[@as lye.doc.File]]
	end
	---@cast file lye.doc.File
	local context = {
		uri = uri,
		source = source,
		text = source,
		parsed = tree,
		annotations = file,
	}
	---@param node lye.Node
	function context.callName(node) return analyzerNames.callName(tree, node:index()) end
	return plugin.declarations(specs, context, function() end)
end

--- A fresh index for a root. A test injects a factory that counts what is read; a session gets
--- the one the cache backs.

--- The modules a `require("...")` could name, in the layout the workspace uses. The listing is
--- the workspace index's file manifest, so a completion does not walk the tree a third time.
---@param prefix string what has been typed inside the quotes so far
---@param from string? the document the completion is for, which says which layout it uses
---@return { name: string, path: string?, detail: string? }[] a workspace file has a path, a module of the engine a detail
---@param self lye.Declarations
function modules.moduleNames(self, prefix, from)
	local root = from and sourceHelpers.rootFor(self.lye.server, from) or self.lye.server.rootPath
	---@type { name: string, path: string?, detail: string? }[]
	local found = {}
	---@type table<string, boolean>
	local seen = {}
	---@param name string
	---@param path string?
	---@param detail string?
	local function addModule(name, path, detail)
		found[#found + 1] = { name = name, path = path, detail = detail }
	end
	-- A project lde built resolves through `<package>/target/`, and listing every file of the
	-- workspace beside it offers the same modules twice under names lde does not use. The target
	-- scan is the require plugin's job; here only the engine's own modules remain.
	local usesLde = from ~= nil and self.lye:packageRoot(from) ~= nil
	if not usesLde and root and root ~= "" then
		usesLde = fs.exists(root .. "/lde.json")
	end
	if root and root ~= "" and not usesLde then
		local index = self:ensureWorkspace(root)
		if index then
			for path in pairs(index:files()) do
				---@cast path string
				local name = sourceHelpers.moduleName(root, path)
				if name and name:sub(1, #prefix) == prefix and not seen[name] then
					seen[name] = true
					addModule(name, path, nil)
				end
			end
		end
	end

	-- The modules the engine ships are named the same way and are not files here, so they are
	-- listed from the definitions. A workspace module of the same name was added first and wins,
	-- which is the order `require` itself resolves in.
	for name in pairs(self.lye:definitionIndex().modules) do
		---@cast name string
		if name:sub(1, #prefix) == prefix and not seen[name] then
			seen[name] = true
			addModule(name, nil, "LuaJIT")
		end
	end

	table.sort(found, function(left, right) return left.name < right.name end)
	return found
end

--- The harness `lde test` injects as `package.preload["lde-test"]` (and, for older runners,
--- `lpm-test`). It is not one of the package's dependencies, so a test file's `require` is valid
--- even when nothing in the workspace declares it. A package that does list it resolves through
--- its `target/` first, as any dependency does; otherwise the harness comes from the lde
--- installation — `LDE_HOME`, or `~/.lde` — and the newest installed checkout is the one the
--- runner was built from.
---@param name string
---@return string?
local ldeTestByHome = {}
local function installedLdeTest(name)
	if name ~= "lde-test" and name ~= "lpm-test" then return nil end
	local home = os.getenv("LDE_HOME")
	if home == nil or home == "" then
		local user = os.getenv("HOME")
		if user == nil then return nil end
		home = user .. "/.lde"
	end
	local cached = ldeTestByHome[home]
	if cached ~= nil then return cached ~= false and cached or nil end
	local found, foundTime = nil, -1
	local git = home .. "/git"
	if fs.isdir(git) then
		for path in fs.scan(git, "lde-*/packages/lde-test/src/init.lua", {
			absolute = true, followSymlinks = true,
		}) do
			local stat = fs.stat(path)
			local time = stat and stat.modifyTime or 0
			if found == nil or time > foundTime or (time == foundTime and path < found) then
				found, foundTime = path, time
			end
		end
	end
	ldeTestByHome[home] = found or false
	return found
end

--- The modules a `require("...")` could name, in the layout the workspace uses. The layouts
--- tried in turn: beside the root, under `src/`, and inside the package directory lde builds a
--- module from — `require("lye-doc.type")` is `packages/lye-doc/src/type.lua` there. A name a
--- feature flag disabled, or one that only names an inactive module, resolves as not found.
---@param name string
---@param from string? the document the require is written in
---@param self lye.Declarations
---@return string? the file the name resolves to, when this workspace has one
function modules.moduleFile(self, name, from)
	local found = modules.moduleFileCandidate(self, name, from)
	if not found then return nil end
	local workspaceRoot = from and self.lye.server:rootFor(from) or self.lye.server.rootPath
	if features.disabledDependency(from and self.lye:packageRoot(from), name, workspaceRoot) then
		return nil
	end
	if features.isInactiveFile(found, workspaceRoot) then return nil end
	return found
end

--- Why a name that resolves to a file still reads as not found, when a feature flag is the reason.
---@param self lye.Declarations
---@param name string
---@param from string? the document the require is written in
---@return string? message
function modules.unavailableMessage(self, name, from)
	local workspaceRoot = from and self.lye.server:rootFor(from) or self.lye.server.rootPath
	local owner = from and self.lye:packageRoot(from)
	local reason = features.unavailableMessage(owner, name, workspaceRoot)
	if reason then return reason end
	local found = modules.moduleFileCandidate(self, name, from)
	if not found then return nil end
	local flags = features.inactiveFileFlags(found, workspaceRoot)
	if not flags then return nil end
	return features.message(name, flags)
end

---@param self lye.Declarations
---@param name string
---@param from string? the document the require is written in
---@return string?
function modules.moduleFileCandidate(self, name, from)
	local root = from and sourceHelpers.rootFor(self.lye.server, from) or self.lye.server.rootPath

	-- A `lye.json` beside a package or workspace adds search paths of its own, in the shape
	-- `package.path` uses. Asked first, because a project that says where its modules are wins.
	for _, pattern in ipairs(self.lye:requirePaths(from)) do
		local path = pattern:gsub("%?", (name:gsub("%%.", "/")))
		local handle = io.open(path, "rb")
		if handle then
			handle:close()
			return path
		end
	end

	if root then
		local tail = (name:gsub("%.", "/"))
		local candidates = {
			root .. "/" .. tail .. ".lua",
			root .. "/" .. tail .. "/init.lua",
			root .. "/src/" .. tail .. ".lua",
		}
		local head, rest = name:match("^([%w_]+)%.(.+)$")
		if head then
			local under = (rest:gsub("%.", "/"))
			candidates[#candidates + 1] = root .. "/packages/" .. head .. "/src/" .. under .. ".lua"
			candidates[#candidates + 1] = root .. "/packages/" .. head .. "/src/" .. under .. "/init.lua"
		end

		-- What lde itself resolves against: `<package>/target/?.lua` and `<package>/target/?/init.lua`,
		-- where `target/` holds a link per dependency, so one rule answers a sibling and its own modules.
		local owner = self.lye:packageRoot(from)
		if owner then
			candidates[#candidates + 1] = owner .. "/target/" .. tail .. ".lua"
			candidates[#candidates + 1] = owner .. "/target/" .. tail .. "/init.lua"
		end

		for _, path in ipairs(candidates) do
			local handle = io.open(path, "rb")
			if handle then
				handle:close()
				return path
			end
		end
	end

	-- A module the engine ships is not a file in this workspace: `ffi`, `jit` and `string.buffer` name
	-- the definitions, whose text is written to the cache for a client to open. The workspace is first.
	-- `lde test` preloads its own harness; a package that does not list it still requires it.
	local installed = installedLdeTest(name)
	if installed then return installed end

	local builtin = self.lye:definitionIndex().modules[name]
	if builtin then return builtin.path end
end


return modules
