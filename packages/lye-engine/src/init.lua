--[[
	Public entry point of the query layer.

	`engine.workspace(opts)` is the persistent editor workspace. `engine.analyze(source, opts)` is
	the test-friendly one-shot form: it builds a workspace, opens the document, and returns the
	result the facade functions read. `open/change/close` drive a default workspace for callers that
	hold a URI rather than a workspace.
]]

-- Rule 11: the query layer's entry point must raise the trace limits before anything it loads.
-- Loading this engine without that first is a startup error, not a slow run.
local jit = require("jit")
assert(jit._lyeTraceLimits,
	"lye-engine: require(\"lye-lexer.jit\") before requiring the engine or any entry point that uses it")

local fs = require("fs")
local ffi = require("ffi")
local types = require("lye-types")
local defs = require("lye-defs")
local sigApi = require("lye-signature")
local sigModule = require("lye-signature.module")
local sigFields = require("lye-signature.fields")
local sigPersist = require("lye-signature.persist")
local sigFfi = require("lye-signature.ffi")
local sigPrelude = require("lye-signature.prelude")
local preludeBytes = require("lye-prelude")
local columns = require("lye-skeleton.columns")
local skeletonHash = require("lye-skeleton.hash")
local lexer = require("lye-lexer")
local ops = require("lye-lower.ops")
local resolve = require("lye-resolve")
local Uri = require("lye-resolve.uri")
local env = require("env")
local doc = require("lye-doc")
local checkResult = require("lye-check.result")

local engine = {}

-- The workspace implementation is large and a caller that only uses the engine for its entry
-- points (the cache version, a test harness listing functions) does not need it. The first
-- workspace query loads it and installs the hooks it shares with the engine.
local workspaceHooks
local workspacePrepared = false

---@class lye.engine.WorkspaceModule
---@field new fun(opts: lye.engine.Options?): lye.engine.Workspace
---@field setFacade fun(hooks: lye.engine.FacadeHooks): nil
---@field setForget fun(hook: fun(workspace: lye.engine.Workspace): nil): nil
---@field compact fun(): boolean
---@field prepare fun(result: lye.engine.Result): lye.engine.Result
---@field ensureMetadata fun(result: lye.engine.Result): lye.engine.Result
---@field lookup fun(result: lye.engine.Result, name: string, offset: integer): lye.engine.Variable?
---@field visible fun(result: lye.engine.Result, offset: integer): lye.engine.Variable[]
---@field typeOf fun(result: lye.engine.Result, variable: lye.engine.Variable, offset: integer): integer
---@field fieldType fun(result: lye.engine.Result, base: integer, field: string, offset: integer?): integer
---@field bodyIR fun(file: lye.engine.File, body: lye.engine.BodyCheck): lye.lower.Body
---@field typeAtNode fun(result: lye.engine.Result, node: integer): integer
---@field variables fun(result: lye.engine.Result): lye.engine.Variable[]
---@field variableAssignments fun(file: lye.engine.File, variable: lye.engine.Variable): { at: integer }[]
---@field moduleOf fun(result: lye.engine.Result): integer

---@return lye.engine.WorkspaceModule
local function workspace()
	local loaded = require("lye-engine.workspace")
	if not workspacePrepared then
		workspacePrepared = true
		loaded.setForget(engine.forget)
		if workspaceHooks ~= nil then loaded.setFacade(workspaceHooks) end
	end
	return loaded
end

-- Workspaces this process has made; the file queries below find a URI across them.
---@type lye.engine.Workspace[]
local live = {}

--- The generation the analyzer switch checks.
---@type string
engine.ENGINE = "v3"

---@type lye.types.Store?
local activeStore = types.global

local oneShot = 0

-- This process's id, which keeps the one-shot workspaces of two processes apart. Windows' C
-- runtime exports only `_getpid`; the POSIX name does not resolve there.
local PID = 0
if ffi.os == "Windows" then
	pcall(ffi.cdef, "int _getpid(void);")
	local ok, value = pcall(function() return ffi.C._getpid() end)
	if ok then PID = value end
else
	pcall(ffi.cdef, "int getpid(void);")
	local ok, value = pcall(function() return ffi.C.getpid() end)
	if ok then PID = value end
end

--- The text of a type id. A missing id (`nil` from an absent answer, `0` for a row that holds
--- no type) displays as `"unknown"`/`"nil"` rather than addressing row 0.
---@param id integer?
---@return string
function engine.display(id)
	if id == nil then return "unknown" end
	if id == 0 then return "nil" end
	local store = activeStore or types.global
	-- `error` is the checker's internal "this had no type" state, not a type a writer can name.
	-- It must never reach a hover or a diagnostic message.
	if store:kindOf(id) == types.KIND.error then return "unknown" end
	return store:display(id)
end

---@class lye.engine.Prelude
---@field bytes string

--- Definitions for a test document, as the generated snapshot is built. A table overrides one or
--- more library files by name; the rest come from lye-defs.
---@param sources table<string, string>?
---@return lye.engine.Prelude
function engine.prelude(sources)
	if sources == nil then return { bytes = preludeBytes } end
	---@type table<string, string>
	local input = {}
	for name, text in pairs(defs) do input[name] = text end
	---@type string[]
	local custom = {}
	for name, text in pairs(sources) do
		if input[name] ~= nil then
			input[name] = text
		else
			custom[#custom + 1] = text
		end
	end
	if #custom > 0 then
		-- A named library the snapshot has no module slot for contributes its globals and classes
		-- to the builtin definitions, which is the namespace a plain `---@meta` file extends.
		local builtin = assert(input.builtin)
		input.builtin = builtin .. "\n" .. table.concat(custom, "\n")
	end
	return { bytes = sigPrelude.build(input) }
end

---@param opts lye.engine.Options?
---@return lye.engine.Workspace
function engine.workspace(opts)
	local self = workspace().new(opts)
	live[#live + 1] = self
	return self
end

--- Stop holding a workspace the caller dropped. Its documents are closed and its signature holder
--- compacted, so the reference kept here would only pin the tables `drop` gave back.
---@param self lye.engine.Workspace
---@return nil
function engine.forget(self)
	for index = #live, 1, -1 do
		if live[index] == self then table.remove(live, index) end
	end
end

--- The workspace and file a query is about: a result names them explicitly; a URI names a
--- document of a workspace registered with `engine.workspace`/`open`/`change`. No process-global
--- "most recent" state decides the answer.
---@param ref lye.engine.Result|string
---@return lye.engine.Workspace?, lye.engine.File?
local function holderOf(ref)
	if type(ref) == "table" then
		local ws, file = ref.workspace, ref.file
		if ws ~= nil and file ~= nil then return ws, file end
		return nil, nil
	end
	for index = 1, #live do
		local ws = live[index]
		if ws ~= nil and ws:analysis(ref) ~= nil then return ws, ws.files[ref] end
	end
	return nil, nil
end

--- The type a `require(name)` written in `fromUri` returns, or nil when it does not resolve.
--- The names the definitions declare, for completion: their classes and modules, and the fields
--- of the globals table (`print`, `pairs`, `os`, ...). The prelude lives in the global store, so
--- the enumeration reads that store and puts the document's active store back afterwards.
---@param result lye.engine.Result?
---@return string[]
function engine.globalNames(result)
	local file = result and result.file
	local sig = file and file.ws and file.ws.sig
	local prelude = sig and sig.prelude
	if prelude == nil then return {} end
	local store = types.global
	local seen, names = {}, {}
	for name in pairs(prelude.decls or {}) do
		if type(name) == "string" then seen[name] = true; names[#names + 1] = name end
	end
	local root = prelude.globals
	if type(root) == "number" and root ~= 0 then
		for index = 1, store:fieldCount(root) do
			local name = store:fieldNameAt(root, index)
			if name ~= nil and not seen[name] then seen[name] = true; names[#names + 1] = name end
		end
	end
	table.sort(names)
	if file ~= nil then activeStore = file.store end
	return names
end

--- The type names an annotation may name: every declaration the workspace's type-name index
--- discovered (the project, a linked dependency under `target/`, and the definitions). A name a
--- file writes itself is patched into the index when that file is opened.
---@param result lye.engine.Result?
---@return string[]
function engine.typeNames(result)
	local file = result and result.file
	local sig = file and file.ws and file.ws.sig
	if sig == nil then return {} end
	local index = sigApi.buildNameIndex(sig)
	local seen, names = {}, {}
	for name in pairs(index or {}) do
		if type(name) == "string" and not seen[name] then seen[name] = true; names[#names + 1] = name end
	end
	local prelude = sig.prelude
	if prelude ~= nil then
		for name in pairs(prelude.decls or {}) do
			if type(name) == "string" and not seen[name] then seen[name] = true; names[#names + 1] = name end
		end
	end
	table.sort(names)
	return names
end

--- The declaration behind one annotation type name, without checking a body. The answer names the
--- completion kind and the detail a `completionItem/resolve` shows; the declaring skeleton is
--- loaded lazily when the name came from a dependency file discovery indexed.
---@param ref lye.engine.Result|string
---@param name string
---@return { kind: string, detail: string }?
function engine.typeNameInfo(ref, name)
	local ws, file = holderOf(ref)
	if ws == nil or file == nil or ws.sig == nil then return nil end
	local sigWs = ws.sig
	local store = sigWs.store
	local prelude = sigWs.prelude
	local index = sigApi.buildNameIndex(sigWs)
	local paths = index and index[name]
	if paths ~= nil then
		for pathIndex = 1, #paths do
			local path = paths[pathIndex]
			local fileIndex = sigWs.fileByPath[path]
			local record = fileIndex and sigWs.files[fileIndex] or nil
			if record == nil or record.removed then
				local ok, loaded = pcall(sigPersist.ensureFile, sigWs, path)
				record = ok and loaded or nil
			end
			if record ~= nil and not record.removed and record.skeleton ~= nil then
				local classIndex = record.classByName and record.classByName[name]
				if classIndex ~= nil then
					local class = record.skeleton.classes[classIndex]
					if class ~= nil then
						local kind = class.interface and "interface" or "class"
						local parent = class.parents and class.parents[1]
						if parent ~= nil then parent = parent:gsub("%s+%-%-.*$", "") end
						return { kind = kind, detail = parent and (kind .. ": " .. parent) or kind }
					end
				end
				local aliases = record.skeleton.aliases or {}
				for aliasIndex = 1, #aliases do
					local alias = assert(aliases[aliasIndex])
					if alias.name == name then
						local enum = record.typeEnumNames
						if enum == nil then
							enum = {}
							local text = record.text
							if text == nil then
								local handle = io.open(record.path, "rb")
								if handle ~= nil then text = handle:read("*a"); handle:close() end
							end
							if text ~= nil then
								local ok, parsed = pcall(doc.parse, text)
								if ok and parsed ~= nil then
									for annotationIndex = 1, #parsed.annotations do
										local annotation = parsed.annotations[annotationIndex]
										if annotation.tag == "enum" then
											local written = annotation.name
												or (annotation.text or ""):match("^%s*([%w_%.:%-%*]+)")
											if written ~= nil then enum[written] = true end
										end
									end
								end
							end
							record.typeEnumNames = enum
						end
						if enum[name] then return { kind = "enum", detail = "enum" } end
						local body = alias.typeText or ""
						if #body > 100 then body = body:sub(1, 97) .. "..." end
						return { kind = "alias", detail = "alias of " .. (body ~= "" and body or "unknown") }
					end
				end
			end
		end
	end
	local preludeId = prelude and prelude.decls and prelude.decls[name] or nil
	if preludeId ~= nil and preludeId ~= 0 then
		local typeKind = store:kindOf(preludeId)
		if typeKind == types.KIND.class then
			local interface = store:hasFlag(preludeId, types.FLAG.INTERFACE)
			local kind = interface and "interface" or "class"
			local def = store:classDef(preludeId)
			local parent = def and def.parentIds and def.parentIds[1] or 0
			local parentText = parent ~= 0 and store:display(parent) or nil
			return { kind = kind, detail = parentText and (kind .. ": " .. parentText) or kind }
		end
		if typeKind == types.KIND.alias then
			local body = store:display(preludeId)
			return { kind = "alias", detail = "alias of " .. body }
		end
	end
	return nil
end

---@param fromUri string
---@param name string
---@return integer?
function engine.moduleType(fromUri, name)
	local ws, file = holderOf(fromUri)
	if ws == nil or file == nil then return nil end
	-- A name that does not resolve is not a module, whatever the query answers for it. A builtin
	-- (`ffi`, `bit`, `jit.*`) has no file by construction: the prelude answers it, and the
	-- resolver's nil is not the answer to "is this a module".
	if resolve.module(ws.sig.config, name, file.path) == nil and not resolve.builtin(name) then
		return nil
	end
	local id = sigModule.moduleType(ws.sig, file.sigFile.index, name)
	return id ~= 0 and id or nil
end

--- Whether a canonical path lives under the root a workspace owns. The separator is part of the
--- comparison, so `/a/bb` is not inside `/a/b`.
---@param config lye.resolve.Config
---@param path string
---@return boolean
local function ownsRoot(config, path)
	local root = config.root
	if root == nil then return false end
	if root:sub(-1) ~= "/" then root = root .. "/" end
	return path == root:sub(1, -2) or path:sub(1, #root) == root
end

--- The type the module file at `path` returns, or nil when no workspace owns the path.
--- One workspace owns a file: reading it through the first workspace that happens to accept it
--- would analyse the file in whichever order `live` was built in and leave the other workspace
--- holding a record for a path outside its root.
---@param path string
---@return integer?
function engine.moduleTypeOfPath(path)
	if not Uri.isAbsolute(path) then
		-- The working directory is the OS's spelling; lye's own is the one `Uri.toPath` writes.
		path = Uri.toPath(env.cwd() or "/") .. "/" .. path
	end
	for index = 1, #live do
		local ws = live[index]
		if ws ~= nil and ws.sig ~= nil and ws.config ~= nil then
			local canonical = resolve.canonical(path, ws.config)
			if ownsRoot(ws.config, canonical) then
				local record = sigPersist.ensureFile(ws.sig, canonical)
				if record == nil then return nil end
				local id = sigApi.exportOf(ws.sig, record.index)
				return id ~= 0 and id or nil
			end
		end
	end
	return nil
end

--- The path `require(name)` written in `fromUri` resolves to, and its tier.
---@param fromUri string
---@param name string
---@return string? path
---@return string? tier
function engine.modulePath(fromUri, name)
	local ws, file = holderOf(fromUri)
	if ws == nil or file == nil then return nil end
	local path = resolve.module(ws.sig.config, name, file.path)
	if path == nil then return nil end
	local record = sigPersist.ensureFile(ws.sig, path)
	return path, record and record.tier or nil
end

--- The module names a completion written at `fromUri` may offer, filtered by `prefix`: the
--- prelude's own modules and the modules this file already requires.
---@param fromUri string
---@param prefix string?
---@return string[]
function engine.moduleNames(fromUri, prefix)
	local seen, names = {}, {}
	---@param name string
	local function add(name)
		if type(name) ~= "string" or seen[name] then return end
		if prefix ~= nil and prefix ~= "" and name:sub(1, #prefix) ~= prefix then return end
		seen[name] = true
		names[#names + 1] = name
	end
	local ws = holderOf(fromUri)
	if ws ~= nil and ws.sig ~= nil and ws.sig.prelude ~= nil then
		for name in pairs(ws.sig.prelude.modules or {}) do add(name) end
	end
	local _, file = holderOf(fromUri)
	if file ~= nil and file.skeleton ~= nil then
		for _, require in ipairs(file.skeleton.requires or {}) do add(require.name) end
	end
	table.sort(names)
	return names
end

--- The type of a class name in the workspace that owns the analysis: the file, its require
--- closure and the workspace's type index first, then the prelude. 0 when nothing declares it.
---@param ref lye.engine.Result|string a result (its own workspace) or a registered document URI
---@param name string
---@return integer
function engine.classByName(ref, name)
	local ws, file = holderOf(ref)
	if ws == nil or file == nil then return 0 end
	local id = sigFields.classOf(ws.sig, file.sigFile.index, name)
	if id ~= 0 then return id end
	-- The prelude's declarations are the definitions' classes and aliases.
	local prelude = ws.sig.prelude
	if prelude and prelude.decls then
		-- The prelude map is keyed by written names: marker spellings are normalised when it is
		-- built, and every value is a root integer.
		local held = prelude.decls[name]
		if held ~= nil and held ~= 0 then return held end
	end
	return 0
end

--- The declaration block of a class or alias: its name span and the comment and field lines,
--- from the declaring file's text. The block is built once per record and cached there (a
--- `setFile` replaces the record, so a rewritten file never answers with the old text).
---@param ref lye.engine.Result|string a result (its own workspace) or a registered document URI
---@param name string
---@return { uri: string, start: integer, stop: integer, lines: string }?
function engine.classBlock(ref, name)
	local ws, file = holderOf(ref)
	if ws == nil or ws.sig == nil then return nil end
	local sig = ws.sig
	local record = file ~= nil and file.sigFile or nil
	if record == nil then
		local list = sig.typeIndex and sig.typeIndex[name]
		local entry = list and list[1]
		record = entry and sig.files[entry] or nil
	end
	if record == nil or record.removed then return nil end
	local cache = record.classBlocks
	if cache == nil then cache = {}; record.classBlocks = cache end
	local held = cache[name]
	if held ~= nil then return held or nil end
	local text = file ~= nil and file.text or record.text
	if text == nil then
		local handle = io.open(record.path, "rb")
		if handle ~= nil then text = handle:read("*a"); handle:close() end
	end
	if text == nil then cache[name] = false; return nil end
	local annotations = file ~= nil and file.annotations and file.annotations.annotations or nil
	if annotations == nil then
		local ok, parsed = pcall(doc.parse, text)
		if not ok or parsed == nil then cache[name] = false; return nil end
		annotations = parsed.annotations
	end
	for at = 1, #annotations do
		local annotation = assert(annotations[at])
		if (annotation.tag == "class" or annotation.tag == "alias" or annotation.tag == "opaque")
			and annotation.name == name then
			local built = {
				uri = Uri.fromPath(record.path),
				start = annotation.nameStart or annotation.start,
				stop = annotation.nameStop or annotation.stop,
				lines = doc.declarationLines(text, annotations, at),
			}
			cache[name] = built
			return built
		end
	end
	cache[name] = false
	return nil
end

--- Where the class or alias a name stands for is declared: the workspace's own type index names
--- the file, and its skeleton recorded the annotation's span. A type hierarchy item or a
--- type-definition jump points here without an editor layer.
---@param ref lye.engine.Result|string a result (its own workspace) or a registered document URI
---@param name string
---@return { uri: string, start: integer, stop: integer }?
function engine.classLocation(ref, name)
	local ws, file = holderOf(ref)
	if ws == nil or ws.sig == nil then return nil end
	local sig = ws.sig
	local list = sig.typeIndex and sig.typeIndex[name]
	if list == nil or #list == 0 then
		-- The declaring file may not be registered yet: a definition for a name an annotation
		-- mentions must not wait for the file's bodies to be checked. Loading its skeleton is
		-- enough to find the `---@class`/`---@alias` line.
		if file ~= nil and ws.ensureAnnotationTypes ~= nil then ws:ensureAnnotationTypes(file, name) end
		list = sig.typeIndex and sig.typeIndex[name]
	end
	local entry = list and list[1]
	local record = entry and sig.files[entry]
	if record == nil or record.removed then return nil end
	local skeleton = record.skeleton
	if skeleton == nil then return nil end
	-- The skeleton records where a class starts, but an alias's span is the whole annotation
	-- text. Read the annotation's name span so a jump into an alias lands on its name.
	local nameStart, nameStop
	local text = record.text
	if text == nil and record.path ~= nil then
		local ok, read = pcall(function() return fs.read(record.path) end)
		if ok and type(read) == "string" then text = read end
	end
	if text ~= nil then
		local ok, parsed = pcall(doc.parse, text)
		if ok and parsed ~= nil then
			local annotations = parsed.annotations or {}
			for at = 1, #annotations do
				local annotation = annotations[at]
				if annotation.name == name
					and (annotation.tag == "class" or annotation.tag == "alias" or annotation.tag == "opaque") then
					nameStart = annotation.nameStart or annotation.start
					nameStop = annotation.nameStop or annotation.stop
					break
				end
			end
		end
	end
	for at = 1, #skeleton.classes do
		local class = skeleton.classes[at]
		if class.name == name then
			local start = nameStart or class.start
			if start ~= nil then
				local stop = nameStop or ((class.start or start) + #name - 1)
				return { uri = Uri.fromPath(record.path), start = start, stop = stop }
			end
		end
	end
	local aliases = skeleton.aliases or {}
	for at = 1, #aliases do
		local alias = aliases[at]
		if alias.name == name then
			local start = nameStart or alias.start
			local stop = nameStop or alias.stop
			return { uri = Uri.fromPath(record.path), start = start, stop = stop }
		end
	end
	return nil
end

--- Every file that writes the named class or alias, in workspace order. The caller uses this to
--- read the annotations and fields another file declares; a type mentioned only in an annotation
--- still has its declaring file loaded from the workspace name index first.
---@param ref lye.engine.Result|string
---@param name string
---@return { uri: string, path: string }[]
function engine.typeFiles(ref, name)
	local ws, file = holderOf(ref)
	if ws == nil or ws.sig == nil or type(name) ~= "string" or name == "" then return {} end
	local signatureWorkspace = ws.sig
	local list = signatureWorkspace.typeIndex and signatureWorkspace.typeIndex[name]
	if (list == nil or #list == 0) and file ~= nil and ws.ensureAnnotationTypes ~= nil then
		ws:ensureAnnotationTypes(file, name)
		list = signatureWorkspace.typeIndex and signatureWorkspace.typeIndex[name]
	end
	if list == nil or #list == 0 then
		local names = sigApi.buildNameIndex(signatureWorkspace)
		local paths = names and names[name]
		if paths ~= nil then
			for pathIndex = 1, #paths do sigPersist.ensureFile(signatureWorkspace, paths[pathIndex]) end
			list = signatureWorkspace.typeIndex and signatureWorkspace.typeIndex[name]
		end
	end
	local out, seen = {}, {}
	if list ~= nil then
		for index = 1, #list do
			local record = signatureWorkspace.files[list[index]]
			if record ~= nil and not record.removed and record.path ~= nil and not seen[record.path] then
				seen[record.path] = true
				out[#out + 1] = { uri = Uri.fromPath(record.path), path = record.path }
			end
		end
	end
	return out
end

--- The raw `ffi.cdef` blocks of every file the workspace knows, caller first. Each block keeps
--- the span of its Lua string literal and the literal's own bytes, so a definition query can
--- map a C declaration position back to the source that wrote it.
---@param ref lye.engine.Result|string
---@param discover boolean?
---@return { uri: string, path: string, blocks: { start: integer, stop: integer, raw: string }[] }[]
function engine.cdefBlocks(ref, discover)
	local ws, file = holderOf(ref)
	if ws == nil or ws.sig == nil then return {} end
	local signature = ws.sig
	if discover == true then
		pcall(sigFfi.discover, signature)
		local discovered = signature.cdefIndex and signature.cdefIndex.byPath or nil
		if discovered ~= nil then
			for path in pairs(discovered) do
				if signature.fileByPath[path] == nil then pcall(sigPersist.ensureFile, signature, path) end
			end
		end
	end
	---@param record lye.sig.File?
	local function blocksOf(record)
		if record == nil or record.removed or record.path == nil then return nil end
		local recordPath = record.path
		local skeleton = record.skeleton
		local spans = skeleton and skeleton.cdefs
		if spans == nil or #spans == 0 then return nil end
		local rawBlocks = record.cdefBlocks
		if rawBlocks == nil then
			local text = record.text
			if text == nil then
				local ok, read = pcall(function() return fs.read(recordPath) end)
				if ok and type(read) == "string" then text = read end
			end
			if text == nil then return nil end
			---@type string[]
			rawBlocks = {}
			for index = 1, #spans do
				local span = assert(spans[index])
				rawBlocks[index] = text:sub(span.start, span.stop)
			end
		end
		local blocks = {}
		for index = 1, #spans do
			if rawBlocks[index] ~= nil then
				blocks[index] = {
					start = spans[index].start, stop = spans[index].stop, raw = rawBlocks[index],
				}
			end
		end
		return blocks
	end
	local out, seen = {}, {}
	---@param record lye.sig.File?
	---@param uri string?
	local function add(record, uri)
		if record == nil or record.removed or record.path == nil or seen[record.path] then return end
		local blocks = blocksOf(record)
		if blocks == nil or #blocks == 0 then return end
		seen[record.path] = true
		out[#out + 1] = {
			uri = uri or Uri.fromPath(record.path), path = record.path, blocks = blocks,
		}
	end
	local caller = file and file.sigFile or nil
	if caller ~= nil then add(caller, assert(file).uri) end
	-- A cdef header may live in a module this document requires and the analysis has not loaded
	-- yet. Pull in the require closure so a cross-file C declaration is answerable without a
	-- workspace-wide scan.
	if caller ~= nil then
		local loaded = { [caller.index] = true }
		local queue = { caller }
		for depth = 1, 4 do
			local following = {}
			for _, record in ipairs(queue) do
				local skeleton = record.skeleton
				for _, required in ipairs(skeleton and skeleton.requires or {}) do
					local path = resolve.module(signature.config, required.name, record.path)
					if path ~= nil then
						local index = signature.fileByPath[path]
						local target = index and signature.files[index] or nil
						if target == nil then
							local ok, ensured = pcall(sigPersist.ensureFile, signature, path)
							if ok then target = ensured end
						end
						if target ~= nil and not target.removed and not loaded[target.index] then
							loaded[target.index] = true
							following[#following + 1] = target
						end
					end
				end
			end
			queue = following
			if #queue == 0 then break end
		end
	end
	local files = signature.files
	local order = {}
	for index = 1, signature.fileCount do
		local record = files[index]
		if record ~= nil and not record.removed and record.path ~= nil then order[#order + 1] = record end
	end
	table.sort(order, function(left, right) return left.path < right.path end)
	for _, record in ipairs(order) do add(record) end
	return out
end

--- Every file the workspace currently holds, for a definition that has to look beyond the
--- declaring file (a global written somewhere in the project, a table a module returns).
---@param ref lye.engine.Result|string
---@return { uri: string, path: string }[]
function engine.workspaceFiles(ref)
	local ws = holderOf(ref)
	if ws == nil or ws.sig == nil then return {} end
	local out, seen = {}, {}
	local files = ws.sig.files
	for index = 1, ws.sig.fileCount do
		local record = files[index]
		if record ~= nil and not record.removed and record.path ~= nil and not seen[record.path] then
			seen[record.path] = true
			out[#out + 1] = { uri = Uri.fromPath(record.path), path = record.path }
		end
	end
	return out
end

--- The names of the workspace's classes that declare `name` as a parent, in file order. A type
--- hierarchy request asks this once: it reads skeletons, never an analysis.
---@param ref lye.engine.Result|string a result (its own workspace) or a registered document URI
---@param name string
---@return string[]
function engine.subclassNames(ref, name)
	local ws = holderOf(ref)
	if ws == nil or ws.sig == nil then return {} end
	local out, seen = {}, {}
	local files = ws.sig.files
	for index = 1, #files do
		local record = files[index]
		local skeleton = record ~= nil and not record.removed and record.skeleton or nil
		if skeleton ~= nil then
			local classes = skeleton.classes
			for at = 1, #classes do
				local class = classes[at]
				for parentAt = 1, #class.parents do
					if class.parents[parentAt] == name and not seen[class.name] then
						seen[class.name] = true
						out[#out + 1] = class.name
						break
					end
				end
			end
		end
	end
	return out
end

--- Drop what every live workspace holds for `path`; the next query reads the file again.
---@param paths string[]
---@return nil
function engine.invalidatePaths(paths)
	for index = 1, #live do
		local ws = live[index]
		if ws ~= nil and ws.sig ~= nil and ws.invalidatePaths ~= nil then
			ws:invalidatePaths(paths)
		end
	end
end

---@param path string
---@return nil
function engine.invalidatePath(path)
	engine.invalidatePaths({ path })
end

---@class lye.engine.Facade
---@field ensure fun(result: lye.engine.Result, part: string): integer|table<string, unknown>|nil
---@field install fun(result: lye.engine.Result): lye.engine.Result
---@field enrich fun(result: lye.engine.Result): lye.engine.Result
---@field invalidate fun(result: lye.engine.Result): nil
---@field forget fun(result: lye.engine.Result, ...: string): nil
---@field signatureNames fun(table_: table<string, table>): string[]
---@type lye.engine.Facade
local facade = {}

---@class lye.engine.Signature
---@field params { name: string?, type: string?, optional: boolean?, noescape: boolean? }[]
---@field returns { type: string? }?
---@field values string[]?
---@field overloads string[]?
---@field doc string?
---@field deprecated boolean|string?
---@field nodiscard boolean|string?
---@field async boolean|string?
---@field generics table<string, string>?
---@field inferredValues integer[]?

local KIND = lexer.KIND

---@param file lye.engine.SignatureSource
---@param start integer
---@return lye.doc.Annotation[]
local function annotationsFor(file, start)
	local list = file.annotations and file.annotations.annotations or {}
	---@type lye.doc.Annotation[]
	local out = {}
	local nextStart = start
	local source = file.text or ""
	for index = #list, 1, -1 do
		local annotation = assert(list[index])
		if annotation.stop < nextStart then
			local between = source:sub(annotation.stop + 1, nextStart - 1)
			if not between:match("^[%s%-]*$") then break end
			local _, newlines = between:gsub("\n", "\n")
			if newlines > 1 then break end
			table.insert(out, 1, annotation)
			nextStart = annotation.start
		end
	end
	return out
end

---@param file lye.engine.SignatureSource
---@param start integer
---@return string?
local function documentationOf(file, start)
	local source = file.text
	if source == nil then return nil end
	local tokenSet = file.tokens
	if tokenSet == nil then
		-- A file no editor holds has no token stream; its prose is read the same way, once.
		tokenSet = lexer.tokenize(source)
		file.tokens = tokenSet
	end
	local tokens, texts = tokenSet.arena, tokenSet.texts
	local index = tokenSet.count
	local lowest = index - 10000
	if lowest < 1 then lowest = 1 end
	while index >= lowest and tokens[index].start >= start do index = index - 1 end
	local lines, first = {}, nil
	while index >= 1 and tokens[index].kind == KIND.comment do
		if first and not source:sub(tokens[index].stop + 1, tokens[first].start - 1):match("^[%s]*$") then
			break
		end
		first = index
		local written = assert(texts[index])
		if written:match("^%-%-%-[^%-@]") or written:match("^%-%-%-$") then
			table.insert(lines, 1, (written:gsub("^%-%-%-%s?", "")))
		end
		index = index - 1
	end
	if #lines == 0 then return nil end
	return table.concat(lines, "\n")
end

---@param store lye.types.Store
---@param id integer
---@return string
local function shown(store, id)
	if id == 0 then return "any" end
	return store:display(id)
end

--- What a signature is built from: the declaring file's facts and, for its prose, its text. An
--- open document hands over the tokens and annotations it already holds; a file no editor holds
--- has only the signature workspace's record, and its text is read when the prose is asked for.
---@class lye.engine.SignatureSource
---@field sig lye.sig.Workspace
---@field record lye.sig.File
---@field functions lye.skeleton.Function[]
---@field store lye.types.Store
---@field text string?
---@field tokens lye.lexer.Tokens?
---@field annotations lye.doc.File?

---@param file lye.engine.File
---@return lye.engine.SignatureSource?
local function documentSource(file)
	local ws = file.ws
	if ws == nil or file.sigFile == nil then return nil end
	return {
		sig = ws.sig, record = file.sigFile, functions = file.skeleton.functions, store = file.store,
		text = file.text, tokens = file.tokens, annotations = file.annotations,
	}
end

---@param source lye.engine.SignatureSource
---@param only integer?
---@return table<string, lye.engine.Signature>
local function buildSignatures(source, only)
	local store = source.store
	local records = source.functions
	---@type table<string, lye.engine.Signature>
	local out = {}
	for fn = only or 1, only or #records do
		local record = assert(records[fn])
		local name = record.name
		if type(name) == "string" and name ~= "" then
			local annotationParamCount = columns.annotationParamCount(record)
			local annotationReturnCount = columns.annotationReturnCount(record)
			local docParams, docReturns, docOverloads
			if annotationParamCount == 0 and annotationReturnCount == 0 then
				local list = annotationsFor(source, record.start)
				local foundParams, foundReturns, foundOverloads = {}, {}, {}
				for _, annotation in ipairs(list) do
					if annotation.tag == "param" and annotation.name and annotation.name ~= "..." then
						foundParams[#foundParams + 1] = {
							name = annotation.name,
							typeText = annotation.typeText or annotation.type,
							optional = type(annotation.type) == "string" and annotation.type:find("nil") ~= nil,
							noescape = annotation.noescape,
						}
					elseif annotation.tag == "return" then
						if annotation.values then
							for _, value in ipairs(annotation.values) do foundReturns[#foundReturns + 1] = value end
						elseif annotation.type then
							foundReturns[#foundReturns + 1] = annotation.type
						end
					elseif annotation.tag == "overload" then
						foundOverloads[#foundOverloads + 1] = annotation.text
					end
				end
				if #foundParams > 0 or #foundReturns > 0 or #foundOverloads > 0 then
					docParams, docReturns, docOverloads = foundParams, foundReturns, foundOverloads
				end
			end
			local signature = sigApi.signatureOf(source.sig, source.record.index, fn)
			local kernelParams = store:vecCount(1, signature)
			local writtenCount = columns.paramCount(record)
			local shownParams = {}
			local offset = record.isMethod and 1 or 0
			if docParams then
				for index = 1, #docParams do
					local annotation = docParams[index]
					local writtenIndex = index + offset
					local typeText = annotation.typeText
					if typeText == nil or typeText == "" then
						typeText = writtenIndex <= writtenCount
							and columns.paramTypeText(record, writtenIndex) or nil
					end
					if typeText == nil or typeText == "" then
						typeText = shown(store, writtenIndex <= kernelParams
							and store:vecAt(1, signature, writtenIndex) or 0)
					end
					shownParams[index] = {
						name = annotation.name, type = typeText, optional = annotation.optional,
						noescape = annotation.noescape,
					}
				end
			elseif annotationParamCount > 0 then
				for index = 1, annotationParamCount do
					local name, typeText, optional, noescape = columns.annotationParam(record, index)
					local writtenIndex = index + offset
					if typeText == nil or typeText == "" then
						typeText = writtenIndex <= writtenCount
							and columns.paramTypeText(record, writtenIndex) or nil
					end
					if typeText == nil or typeText == "" then
						typeText = shown(store, writtenIndex <= kernelParams
							and store:vecAt(1, signature, writtenIndex) or 0)
					end
					shownParams[index] = {
						name = name, type = typeText, optional = optional, noescape = noescape,
					}
				end
			else
				for index = 1, writtenCount do
					if index > offset then
						local typeText = columns.paramTypeText(record, index)
						if typeText == nil or typeText == "" then
							typeText = shown(store, index <= kernelParams
								and store:vecAt(1, signature, index) or 0)
						end
						shownParams[#shownParams + 1] = {
							name = columns.paramName(record, index), type = typeText,
							optional = columns.paramOptional(record, index),
							noescape = columns.paramNoescape(record, index),
						}
					end
				end
			end
			local values = {}
			if docReturns then
				for index = 1, #docReturns do values[index] = docReturns[index] end
			else
				for index = 1, annotationReturnCount do
					values[index] = columns.annotationReturn(record, index)
				end
			end
			if #values == 0 then
				local count = store:vecCount(2, signature)
				for index = 1, count do
					values[index] = shown(store, store:vecAt(2, signature, index))
				end
			end
			local overloads
			if docOverloads then
				if #docOverloads > 0 then overloads = docOverloads end
			else
				local overloadCount = columns.annotationOverloadCount(record)
				if overloadCount > 0 then
					overloads = {}
					for index = 1, overloadCount do
						overloads[index] = columns.annotationOverload(record, index)
					end
				end
			end
			local recordOut = {
				params = shownParams,
				returns = #values > 0 and { type = values[1] } or nil,
				values = #values > 0 and values or nil,
				overloads = overloads,
				doc = documentationOf(source, record.start),
				deprecated = columns.annotationDeprecated(record) or nil,
				nodiscard = columns.annotationNodiscard(record) or nil,
				async = columns.annotationAsync(record) or nil,
			}
			out[name] = recordOut
			local dot = name:match("^([^.]+)%.(.+)$")
			if dot then
				local owner, field = dot:match("^([^.]+)%.(.+)$")
				if owner ~= nil and field ~= nil then
					out[owner .. ":" .. field] = recordOut
				end
			end
		end
	end
	return out
end

local FILE_KEY, NAME_KEY, NAMES_KEY = {}, {}, {}
local SignatureTable = {}

---@param self table<string, table<string, unknown>>
---@param name string
---@return table<string, unknown>?
function SignatureTable.__index(self, name)
	local index = rawget(self, NAME_KEY) --[[@as table<string, integer>]]
	local fn = index[name]
	if fn == nil then return nil end
	local file = rawget(self, FILE_KEY) --[[@as lye.engine.SignatureSource]]
	local built = buildSignatures(file, fn)[name]
	rawset(self, name, built)
	return built
end

---@param file lye.engine.SignatureSource
---@return table<string, lye.engine.Signature>
local function lazySignatureTable(file)
	local index = {}
	local names = {}
	local records = file.functions
	for fn = 1, #records do
		local name = records[fn].name
		if type(name) == "string" and name ~= "" then
			index[name] = fn
			names[#names + 1] = name
			local owner, field = name:match("^([^.]+)%.(.+)$")
			if owner ~= nil then index[owner .. ":" .. field] = fn end
		end
	end
	local out = setmetatable({}, SignatureTable)
	rawset(out, FILE_KEY, file)
	rawset(out, NAME_KEY, index)
	rawset(out, NAMES_KEY, names)
	return out
end

---@param table_ table<string, table>
---@return string[]
local function signatureNames(table_)
	local listed = rawget(table_, NAMES_KEY)
	if listed ~= nil then return listed end
	local out = {}
	for name in pairs(table_) do
		if type(name) == "string" then out[#out + 1] = name end
	end
	return out
end

---@param result lye.engine.Result
---@param file lye.engine.File
---@return nil
local function enrichSignatures(result, file)
	local source = documentSource(file)
	if source == nil then
		result.signatures = {}
		return
	end
	result.signatures = lazySignatureTable(source)
end

--- The signature tables of files no editor holds, one per signature record: a record is replaced
--- when its file changes, so a stale table is never reached again.
---@type table<lye.sig.File, table<string, lye.engine.Signature>>
local recordSignatures = setmetatable({}, { __mode = "k" })

--- The declared signature of a class member, with its prose: `Builder:build` read from whichever
--- file declares it — this document first, then the files the class is declared in. Nil when no
--- file declares a function under that name.
---@param result lye.engine.Result
---@param owner string the class name
---@param field string
---@return lye.engine.Signature?
function engine.memberSignature(result, owner, field)
	local dotted, colon = owner .. "." .. field, owner .. ":" .. field
	local own = result.signatures
	local found = own and (own[dotted] or own[colon])
	if found ~= nil then return found end
	local ws = holderOf(result)
	if ws == nil or ws.sig == nil then return nil end
	for _, declaring in ipairs(engine.typeFiles(result, owner)) do
		local record = sigPersist.ensureFile(ws.sig, declaring.path)
		if record ~= nil and not record.removed then
			local table_ = recordSignatures[record]
			if table_ == nil then
				table_ = lazySignatureTable({
					sig = ws.sig, record = record, functions = record.skeleton.functions,
					store = record.store, text = record.text or fs.read(record.path) or nil,
				})
				recordSignatures[record] = table_
			end
			found = table_[dotted] or table_[colon]
			if found ~= nil then return found end
		end
	end
	return nil
end

---@param result lye.engine.Result
---@param file lye.engine.File
---@return nil
local function enrichCalls(result, file)
	local out = {}
	---@param body lye.engine.BodyCheck?
	local function take(body)
		if body == nil then return end
		local ir = workspace().bodyIR(file, body)
		for instruction = 1, ir.instrCount do
			local op = ir.op[instruction]
			if op == ops.OP_CALL or op == ops.OP_CALLM then
				local node = ir.node[instruction]
				local held = checkResult.typeOfAt(body.result, instruction)
				if node ~= nil and node ~= 0 and held ~= nil and held ~= 0 then out[node] = held end
			end
		end
	end
	take(file.chunkCheck)
	for index = 1, #file.skeleton.functions do take(file.checks[index]) end
	result.callTypes = out
end

---@param result lye.engine.Result
---@param file lye.engine.File
---@return nil
local function enrichScopes(result, file)
	local list = file.scopes
	if list == nil then return end
	for index = 1, #list do
		local scope = list[index]
		if scope.children == nil then scope.children = {} end
	end
	for index = 1, #list do
		local scope = list[index]
		local parent = scope.parent
		if parent ~= nil then
			local children = parent.children
			if children == nil then children = {}; parent.children = children end
			children[#children + 1] = scope
		end
	end
	result.scopes = list
end

---@param variable lye.engine.Variable
---@param key string
---@return unknown
local function variableField(variable, key)
	local result = rawget(variable, "_result")
	if result == nil then return nil end
	---@cast result lye.engine.Result
	local held = 0
	if key == "initializer" then
		local declaration = variable.declaration
		local value = declaration and declaration:valueIndex()
		if value ~= nil then held = workspace().typeAtNode(result, value) end
	elseif key == "evolvedType" then
		local declaration = variable.declaration
		if declaration ~= nil then
			held = workspace().typeOf(result, variable, declaration:stop())
		end
	else
		local base = rawget(variable, "_baseMeta") --[[@as { __index: fun(variable: lye.engine.Variable, key: string): unknown }?]]
		if base ~= nil and base.__index ~= nil then return base.__index(variable, key) end
		return nil
	end
	local value = held ~= 0 and held or false
	rawset(variable, key, value)
	return value or nil
end

local VARIABLE_META = { __index = variableField }

---@param assignment { at: integer, type: integer? }
---@param key string
---@return integer?
local function assignmentField(assignment, key)
	if key ~= "type" then return nil end
	local variable = rawget(assignment, "_variable")
	local result = rawget(assignment, "_result")
	if variable == nil or result == nil or assignment.at == nil then return nil end
	---@cast variable lye.engine.Variable
	---@cast result lye.engine.Result
	local held = workspace().typeOf(result, variable, assignment.at)
	local value = held ~= 0 and held or false
	rawset(assignment, "type", value)
	return value or nil
end

local ASSIGNMENT_META = { __index = assignmentField }

---@param result lye.engine.Result
---@param file lye.engine.File
---@return nil
local function enrichVariables(result, file)
	if file.store == nil then return end
	local list = file.variables
	if list == nil then return end
	for index = 1, #list do
		local variable = list[index]
		rawset(variable, "_result", result)
		local base = getmetatable(variable)
		if base ~= nil and base ~= VARIABLE_META then rawset(variable, "_baseMeta", base) end
		setmetatable(variable, VARIABLE_META)
		local assignments = workspace().variableAssignments(file, variable)
		if assignments ~= nil then
			for at = 1, #assignments do
				local assignment = assignments[at]
				rawset(assignment, "_variable", variable)
				rawset(assignment, "_result", result)
				setmetatable(assignment, ASSIGNMENT_META)
			end
		end
	end
end

local RESULT_META = {
	---@param result lye.engine.Result
	---@param key string
	__index = function(result, key)
		if key == "callTypes" or key == "signatures" or key == "scopes"
			or key == "variables" or key == "byStart" then
			return facade.ensure(result, key)
		end
		return nil
	end,
}

---@param result lye.engine.Result
---@param part string
---@return integer|table<string, unknown>|nil
function facade.ensure(result, part)
	local done = result.facadeParts
	local file = result.file
	if file == nil then return nil end
	if done == nil then
		facade.install(result)
		done = result.facadeParts
	end
	local parts = assert(done)
	if parts[part] then return rawget(result, part) end
	parts[part] = true
	if part == "variables" or part == "byStart" or part == "scopes" then
		workspace().ensureMetadata(result)
	end
	if part == "callTypes" then
		enrichCalls(result, file)
	elseif part == "signatures" then
		enrichSignatures(result, file)
	elseif part == "variables" then
		enrichVariables(result, file)
	elseif part == "scopes" then
		enrichScopes(result, file)
	end
	return rawget(result, part)
end

---@param result lye.engine.Result
---@return lye.engine.Result
function facade.install(result)
	result.facadeParts = {}
	setmetatable(result, RESULT_META)
	local file = result.file
	if file ~= nil then enrichVariables(result, file) end
	return result
end

---@param result lye.engine.Result
---@return nil
function facade.invalidate(result)
	result.facadeParts = nil
	result.variables, result.byStart, result.byId, result.scopes = nil, nil, nil, nil
	result.callTypes, result.signatures = nil, nil
end

---@param result lye.engine.Result
---@param ... string
---@return nil
function facade.forget(result, ...)
	local done = result.facadeParts
	local count = select("#", ...)
	for index = 1, count do
		local part = select(index, ...)
		if done ~= nil then done[part] = nil end
		rawset(result, part, nil)
	end
end

facade.signatureNames = signatureNames
workspaceHooks = facade
if workspacePrepared then require("lye-engine.workspace").setFacade(facade) end
engine.facade = facade

---@param self lye.engine.Workspace
---@param result lye.engine.Result
---@return lye.engine.Result
local function activate(self, result)
	activeStore = (assert(result.file)).store
	facade.install(result)
	return result
end

--- Prepare a result and add the editor metadata once per analysis.
---@param result lye.engine.Result
---@return lye.engine.Result
local function prepared(result)
	result = workspace().prepare(result)
	local file = result.file
	if file ~= nil then activeStore = file.store end
	if result.facadeParts == nil then facade.install(result) end
	return result
end

--- Drop the store an earlier facade call made active. A workspace that closes its last file
--- must not leave a pointer to a dropped local store for the next document's display.
---@return nil
function engine.resetActive()
	activeStore = types.global
end

---@param source string
---@param options lye.engine.Options?
---@return lye.engine.Result
function engine.analyze(source, options)
	options = options or {}
	if options.prelude ~= nil and type(options.prelude) == "table" then
		local prelude = options.prelude
		---@type lye.engine.Options
		local held = {}
		for key, value in pairs(options) do held[key] = value end
		held.prelude = prelude.bytes
		options = held
	end
	-- A one-shot analysis is its own workspace even when it names no root. Sharing the process'
	-- working directory made a class declared in one analysis keep the fields of the previous
	-- analysis of the same name.
	local root
	if options.root ~= nil then
		root = options.root
	else
		local tmp = os.tmpname()
		local dir = tmp:match("^(.*)[/\\]") or (os.getenv("TMPDIR") or "/tmp")
		os.remove(tmp)
		root = dir .. "/lye-engine-" .. tostring(PID) .. "-" .. tostring(oneShot + 1)
		pcall(fs.mkdirAll, root)
	end
	if options.root == nil then
		local isolated = {}
		for key, value in pairs(options) do isolated[key] = value end
		isolated.root = root
		isolated.private = true
		options = isolated
	end
	local self = workspace().new(options)
	oneShot = oneShot + 1
	local uri = options.uri or (root .. "/.lye-engine-" .. oneShot .. ".lua")
	local result = self:open(uri, source)
	result.workspace = self
	return activate(self, result)
end

-- Session workspaces: the editor's long-lived documents, one workspace per (root, strict,
-- target). `analyzeDocument` drives them and the URI operations below find the workspace that
-- holds a document. Every optional answer from this module is `nil` when absent.
---@type table<string, lye.engine.Workspace>
local workspaces = {}

---@param options lye.engine.DocumentOptions?
---@return string
local function rootOf(options)
	local root = options and options.root
	if type(root) == "string" and root ~= "" then return root end
	local uri = options and options.uri
	if type(uri) == "string" and uri:match("^[Ff][Ii][Ll][Ee]:") then
		local path = Uri.toPath(uri)
		local directory = path:match("^(.*)/[^/]+$")
		if directory and directory ~= "" then return directory end
	end
	return Uri.toPath(env.cwd() or "/")
end

---@param root string
---@param options lye.engine.DocumentOptions?
---@return lye.engine.Workspace
local function workspaceFor(root, options)
	local target = options and options.target
	local key = root .. "\0" .. tostring(options and options.strict) .. "\0"
		.. tostring(target and target.os) .. "\0" .. tostring(target and target.arch)
	local held = workspaces[key]
	if held then return held end
	---@type lye.engine.Options
	local opts = { root = root }
	if options then
		opts.target = target
		opts.strict = options.strict == true
		opts.severities = options.severities
		opts.prelude = options.enginePrelude
		opts.modules = options.engineModules
		opts.cacheDir = options.cacheDir
		opts.ffi = options.engineFFI ~= false
	end
	held = engine.workspace(opts)
	workspaces[key] = held
	return held
end

--- Give a result the fields language features read beyond its own record.
---@param result lye.engine.Result
---@param options lye.engine.DocumentOptions?
---@return lye.engine.Result
local function decorate(result, options)
	local file = result.file
	if file ~= nil then
		result.doc = file.annotations
		result.scopes = file.scopes
		result.source = file.text
	end
	if result.signatures == nil then result.signatures = {} end
	if result.declarationNames == nil then result.declarationNames = {} end
	if result.foreignNames == nil then result.foreignNames = {} end
	if result.requiredModules == nil then result.requiredModules = {} end
	if result.requires == nil then result.requires = {} end
	if result.declared == nil then result.declared = {} end
	if result.items == nil then result.items = {} end
	if result.stored == nil then result.stored = {} end
	if result.returnTypes == nil then result.returnTypes = {} end
	if result.isDefinition == nil then
		result.isDefinition = options ~= nil and options.isDefinition == true or false
	end
	return result
end

local EDIT_BLOCK = 64
---@param before string
---@param after string
---@return lye.engine.Edit
local function sourceEdit(before, after)
	local limit = #before < #after and #before or #after
	local prefix = 0
	while prefix + EDIT_BLOCK <= limit
		and before:sub(prefix + 1, prefix + EDIT_BLOCK) == after:sub(prefix + 1, prefix + EDIT_BLOCK) do
		prefix = prefix + EDIT_BLOCK
	end
	while prefix < limit and before:byte(prefix + 1) == after:byte(prefix + 1) do prefix = prefix + 1 end
	local suffixLimit = limit - prefix
	local suffix = 0
	while suffix + EDIT_BLOCK <= suffixLimit
		and before:sub(#before - suffix - EDIT_BLOCK + 1, #before - suffix)
			== after:sub(#after - suffix - EDIT_BLOCK + 1, #after - suffix) do
		suffix = suffix + EDIT_BLOCK
	end
	while suffix < suffixLimit and before:byte(#before - suffix) == after:byte(#after - suffix) do
		suffix = suffix + 1
	end
	return {
		start = prefix + 1,
		delete = #before - prefix - suffix,
		text = after:sub(prefix + 1, #after - suffix),
	}
end

--- Analyze one editor document in its root's persistent workspace. Options carry the
--- document's `uri` and `root`, plus the engine options (`strict`, `target`, `severities`,
--- `enginePrelude`, `engineModules`, `cacheDir`, `engineFFI`, `incremental`, `from`,
--- `deferChecks`, `isDefinition`, and the incremental `engineEdit`).
---@param source string
---@param options lye.engine.DocumentOptions?
---@return lye.engine.Result
function engine.analyzeDocument(source, options)
	local root = rootOf(options)
	local uri = options and options.uri
	if type(uri) ~= "string" or uri == "" then
		oneShot = oneShot + 1
		uri = root .. "/.lye-lsp-" .. oneShot .. ".lua"
	end
	local ws = workspaceFor(root, options)
	local result
	local edit = options and options.engineEdit
	local held = ws:analysis(uri)
	if held ~= nil then
		if edit == nil then
			local before = held.parser and held.parser.source
			if before ~= nil and before ~= source then edit = sourceEdit(before, source) end
		end
		local heldFile = ws.files and ws.files[uri]
		local heldText = heldFile and heldFile.text
		if options ~= nil and options.incremental == true and options.from == nil
			and heldText ~= nil and heldText ~= source then
			ws:close(uri)
			result = ws:open(uri, source, options.deferChecks == true)
		else
			result = ws:change(uri, edit ~= nil and edit or source,
				options ~= nil and options.deferChecks == true)
		end
	else
		result = ws:open(uri, source, options ~= nil and options.deferChecks == true)
	end
	return decorate(result, options)
end

--- The engine file an open document's uri resolves to, for tooling that measures what the
--- session holds. Nothing in the server reads this.
---@param uri string
---@return lye.engine.File?
function engine.fileOf(uri)
	for _, ws in pairs(workspaces) do
		local file = ws.files ~= nil and ws.files[uri] or nil
		if file ~= nil then return file end
	end
	return nil
end

--- The live engine workspaces, for a diagnostics or memory tool. Nothing in the server reads
--- this.
---@return lye.engine.Workspace[]
function engine.workspaceList()
	local out = {}
	for _, ws in pairs(workspaces) do out[#out + 1] = ws end
	return out
end

---@param uri string
---@param text string
---@param options lye.engine.DocumentOptions?
---@return lye.engine.Result
function engine.open(uri, text, options)
	local ws = workspaceFor(rootOf(options), options)
	local result = ws:open(uri, text)
	return decorate(result, options)
end

--- Check the next pending body in any live workspace, or finish a file whose last body was just
--- checked.
---@return string? completedUri
---@return boolean didWork
---@return string? phase
function engine.stepCheck()
	for _, ws in pairs(workspaces) do
		if ws.checkStep ~= nil then
			local uri, worked, phase = ws:checkStep()
			if worked then return uri, true, phase end
		end
	end
	return nil, false
end

--- Write one dependency file's signatures to the persisted cache.
---@return boolean didWork
function engine.persistStep()
	for _, ws in pairs(workspaces) do
		if ws.persistStep ~= nil and ws:persistStep() then return true end
	end
	return false
end

--- Warm every live workspace within a time budget.
---@param budgetUs integer?
---@return integer built
function engine.warm(budgetUs)
	local built = 0
	for _, ws in pairs(workspaces) do
		if ws.warm ~= nil then built = built + ws:warm(budgetUs) end
	end
	return built
end

---@param uri string
---@param edit lye.engine.Edit|string
---@return lye.engine.Result?
function engine.change(uri, edit)
	for _, ws in pairs(workspaces) do
		if ws:analysis(uri) ~= nil then
			return decorate(ws:change(uri, edit))
		end
	end
	return nil
end

--- Release the checked body columns of one live engine file, keeping its parse, skeleton and
--- signature records. A diagnostics pass or a body query rebuilds them.
---@param uri string
---@return boolean released
function engine.releaseBodies(uri)
	for _, ws in pairs(workspaces) do
		local file = ws.files[uri]
		if file ~= nil then return ws:releaseBodies(uri) end
	end
	return false
end

---@param uri string
---@return nil
function engine.close(uri)
	engine.resetActive()
	local empty = {}
	for key, ws in pairs(workspaces) do
		if ws:analysis(uri) ~= nil then ws:close(uri) end
		if next(ws.files) == nil and next(ws.retained) == nil then empty[#empty + 1] = key end
	end
	for index = 1, #empty do
		local key = empty[index]
		local ws = workspaces[key]
		workspaces[key] = nil
		if ws ~= nil then
			engine.forget(ws)
			ws:drop()
		end
	end
end

--- Park one open document.
---@param uri string
---@return boolean parked
function engine.park(uri)
	engine.resetActive()
	for _, ws in pairs(workspaces) do
		if ws:analysis(uri) ~= nil then return ws:park(uri) end
	end
	return false
end

--- Park every live document outside `keep`.
---@param keep table<string, boolean>
---@return integer parked
function engine.parkOutside(keep)
	local candidates = {}
	for _, ws in pairs(workspaces) do
		for uri in pairs(ws.files) do
			if not keep[uri] then candidates[#candidates + 1] = uri end
		end
	end
	local parked = 0
	for index = 1, #candidates do
		if engine.park(candidates[index]) then parked = parked + 1 end
	end
	return parked
end

--- Keep what an open document's completed checks read.
---@param uri string
---@return boolean retained
function engine.retain(uri)
	for _, ws in pairs(workspaces) do
		if ws:analysis(uri) ~= nil then return ws:retain(uri) end
	end
	return false
end

--- Whether a closed file's retained findings may have changed.
---@param uri string
---@param cache table<integer, table<integer, table<number, number|false>>>
---@return boolean
function engine.retainedChanged(uri, cache)
	for _, ws in pairs(workspaces) do
		if ws.retained[uri] ~= nil then return ws:retainedChanged(uri, cache) end
	end
	return true
end

---@param uri string
---@return nil
function engine.forgetRetained(uri)
	for _, ws in pairs(workspaces) do ws:forgetRetained(uri) end
end

--- The skeleton a live workspace already holds for a file, when it is this text's.
---@param path string absolute
---@param text string the file's text
---@return lye.skeleton.Skeleton?
function engine.heldSkeleton(path, text)
	local contentHash = skeletonHash.hash52(text)
	for _, ws in pairs(workspaces) do
		local index = ws.sig.fileByPath[resolve.canonical(path, ws.config)]
		local file = index and ws.sig.files[index]
		if file ~= nil and not file.removed and file.pendingPacked == nil
			and file.contentHash == contentHash then
			return file.skeleton
		end
	end
	return nil
end

--- The store type operations an editor reads through a result's ids. They answer over the store
--- the last facade call activated, so a caller asks `kindOf(id)` right after `typeAt`.
---@param id integer
---@return integer
function engine.kindOf(id)
	return (activeStore or types.global):kindOf(id)
end

---@param id integer
---@return boolean
function engine.isFn(id)
	return (activeStore or types.global):kindOf(id) == types.KIND.fn
end

---@param id integer
---@return integer
function engine.widenLiterals(id)
	return (activeStore or types.global):widenLiterals(id)
end

---@param members integer[]
---@param count integer?
---@return integer
function engine.union(members, count)
	if #members == 0 then return (activeStore or types.global):unknownType() end
	return (activeStore or types.global):union(members, count)
end

--- The type of `text` in `id`, or `nil` when `id` is `0` or names no such field.
---@param id integer
---@param text string
---@return integer?
function engine.fieldOf(id, text)
	if id == 0 then return nil end
	local found = (activeStore or types.global):fieldOf(id, text)
	if found == nil or found == 0 then return nil end
	return found
end

---@param id integer
---@return boolean
function engine.containsNil(id)
	return (activeStore or types.global):containsNil(id)
end

---@param id integer
---@return boolean
function engine.isMutable(id)
	local store = activeStore or types.global
	return (store:flagsOf(id) & types.FLAG.MUTABLE) ~= 0
end

---@param id integer
---@return boolean
function engine.isAny(id)
	return (activeStore or types.global):kindOf(id) == types.KIND.any
end

---@param id integer
---@return boolean
function engine.isUnknown(id)
	return (activeStore or types.global):kindOf(id) == types.KIND.unknown
end

--- The class name a type names, when it is a class row. An object or instance type answers the
--- same string; this answers the declared name. A union names an owner only when every member
--- that names one names the same, so the answer never depends on the row's member order.
---@param id integer
---@return string?
function engine.ownerOf(id)
	local store = activeStore or types.global
	local kind = store:kindOf(id)
	if kind == types.KIND.union then
		local found = nil
		for index = 1, store:vecCount(1, id) do
			local owner = engine.ownerOf(store:vecAt(1, id, index))
			if owner ~= nil then
				if found == nil then
					found = owner
				elseif found ~= owner then
					return nil
				end
			end
		end
		return found
	end
	if kind == types.KIND.string or kind == types.KIND.stringLiteral then return "string" end
	if kind ~= types.KIND.class then return nil end
	local declaration = store:declOf(id)
	if declaration == nil or declaration == 0 then return nil end
	return store:nameText(store:declNameOf(declaration))
end

--- The type an alias names, or `nil` when the id is not an alias.
---@param id integer
---@return integer?
function engine.aliasBody(id)
	local store = activeStore or types.global
	if store:kindOf(id) ~= types.KIND.alias then return nil end
	local body = store:aliasBody(id)
	if body == nil or body == 0 then return nil end
	return body
end

---@param id integer
---@param text string
---@return integer?
function engine.indexResult(id, text)
	local found = (activeStore or types.global):indexResult(id, text)
	if found == nil or found == 0 then return nil end
	return found
end

--- The declared type of a workspace global, or `nil` when no definition declares it.
---@param result lye.engine.Result
---@param name string
---@return integer?
function engine.globalType(result, name)
	result = prepared(result)
	local file = result.file
	if file == nil then return nil end
	activeStore = file.store
	local found = sigApi.globalOf(file.ws.sig, name)
	if found == nil or found == 0 then return nil end
	return found
end

---@param id integer
---@return integer?
function engine.returnsOf(id)
	local store = activeStore or types.global
	if store:kindOf(id) ~= types.KIND.fn then return nil end
	if store:vecCount(2, id) < 1 then return nil end
	local found = store:vecAt(2, id, 1)
	if found == 0 then return nil end
	return found
end

--- The signature vectors (1: parameters, 2: returns, 3: overloads) are only meaningful on a
--- function. A union keeps its members in vector 1 too, so a count read without the kind check
--- turns `A?` into a one-parameter function whose "parameter" is the union member.
---@param id integer
---@return integer
function engine.paramCount(id)
	local store = activeStore or types.global
	if store:kindOf(id) ~= types.KIND.fn then return 0 end
	return store:vecCount(1, id)
end

---@param id integer
---@param position integer
---@return integer
function engine.paramAt(id, position)
	local store = activeStore or types.global
	if store:kindOf(id) ~= types.KIND.fn then return 0 end
	return store:vecAt(1, id, position)
end

---@param id integer
---@return integer
function engine.overloadCount(id)
	local store = activeStore or types.global
	if store:kindOf(id) ~= types.KIND.fn then return 0 end
	return store:vecCount(3, id)
end

---@param id integer
---@param position integer
---@return integer
function engine.overloadAt(id, position)
	local store = activeStore or types.global
	if store:kindOf(id) ~= types.KIND.fn then return 0 end
	return store:vecAt(3, id, position)
end

--- The parameter names the prelude recorded for a written function name.
---@param result lye.engine.Result
---@param key string
---@return string[]?
function engine.paramNames(result, key)
	result = prepared(result)
	local file = result.file
	if file == nil then return nil end
	local prelude = file.ws.sig.prelude
	return prelude and prelude.params and prelude.params[key] or nil
end

---@param id integer
---@return boolean
function engine.isVariadic(id)
	return ((activeStore or types.global):flagsOf(id) & types.FLAG.VARIADIC) ~= 0
end

---@param id integer
---@return integer?
function engine.variadicType(id)
	local found = (activeStore or types.global):wordAt(id, 3)
	if found == 0 then return nil end
	return found
end

---@param id integer
---@param position integer
---@return integer
function engine.returnAt(id, position)
	local store = activeStore or types.global
	if store:kindOf(id) ~= types.KIND.fn then return 0 end
	return store:vecAt(2, id, position)
end

---@param id integer
---@return integer
function engine.returnCount(id)
	local store = activeStore or types.global
	if store:kindOf(id) ~= types.KIND.fn then return 0 end
	return store:vecCount(2, id)
end

---@param id integer
---@return integer
function engine.memberCount(id)
	return (activeStore or types.global):vecCount(1, id)
end

---@param id integer
---@param index integer
---@return integer
function engine.memberAt(id, index)
	return (activeStore or types.global):vecAt(1, id, index)
end

---@param id integer
---@return integer
function engine.unionOf(id)
	return id
end

---@param op string
---@param left integer
---@param right integer
---@return integer?
function engine.binaryResult(op, left, right)
	local found = (activeStore or types.global):binaryResult(op, left, right)
	if found == nil or found == 0 then return nil end
	return found
end

---@return integer
function engine.mutableType()
	return (activeStore or types.global):anyType()
end

---@param text string
---@return integer
function engine.stringType(text)
	local store = activeStore or types.global
	return store:stringLiteral(text)
end

---@param id integer
---@return integer
function engine.fieldCount(id)
	return (activeStore or types.global):fieldCount(id)
end

---@param id integer
---@param index integer
---@return string
---@return integer
function engine.fieldAt(id, index)
	local store = activeStore or types.global
	return store:fieldNameAt(id, index), store:fieldTypeAt(id, index)
end

---@param id integer
---@param name string
---@return string?
function engine.fieldVisibility(id, name)
	local store = activeStore or types.global
	local meta = store:fieldMetaOf(id, name)
	return meta and meta.visibility or nil
end

---@param id integer
---@return integer
function engine.parentCount(id)
	local store = activeStore or types.global
	if store:kindOf(id) ~= types.KIND.class then return 0 end
	local def = store:classDef(id)
	return def and #def.parentIds or 0
end

---@param id integer
---@param index integer
---@return integer
function engine.parentAt(id, index)
	local store = activeStore or types.global
	local def = store:classDef(id)
	return def and def.parentIds[index] or 0
end

---@param id integer
---@return string?
function engine.stringValueOf(id)
	return (activeStore or types.global):stringValueOf(id)
end

---@param id integer
---@return integer?
function engine.narrowTruthy(id)
	return (activeStore or types.global):narrowTruthy(id)
end

---@param left integer
---@param right integer
---@return boolean
function engine.isAssignable(left, right)
	return (activeStore or types.global):isAssignable(left, right)
end

---@param result lye.engine.Result
---@param name string
---@param offset integer
---@return lye.engine.Variable?
function engine.lookupAt(result, name, offset)
	result = prepared(result)
	activeStore = (assert(result.file)).store
	return workspace().lookup(result, name, offset)
end

---@param result lye.engine.Result
---@param variable lye.engine.Variable
---@param offset integer
---@return integer?
function engine.typeAt(result, variable, offset)
	result = prepared(result)
	activeStore = (assert(result.file)).store
	local found = workspace().typeOf(result, variable, offset)
	if found == nil or found == 0 then return nil end
	return found
end

---@param result lye.engine.Result
---@param base integer
---@param baseName string?
---@param field string
---@param offset integer
---@return integer?
function engine.fieldTypeAt(result, base, baseName, field, offset)
	result = prepared(result)
	activeStore = (assert(result.file)).store
	local found = workspace().fieldType(result, base, field, offset)
	if found == nil or found == 0 then return nil end
	return found
end

---@param result lye.engine.Result
---@return lye.engine.Variable[]
function engine.variables(result)
	result = prepared(result)
	activeStore = (assert(result.file)).store
	return workspace().variables(result)
end

---@param result lye.engine.Result
---@param offset integer
---@return lye.engine.Variable[]
function engine.visibleAt(result, offset)
	result = prepared(result)
	activeStore = (assert(result.file)).store
	return workspace().visible(result, offset)
end

--- Parse a written type in a result's file context, for an editor parsing `---@overload` text.
---@param result lye.engine.Result
---@param text string
---@return integer?
function engine.typeOfText(result, text)
	result = prepared(result)
	local file = result.file
	if file == nil then return nil end
	local found = sigApi.typeOfText(file.ws.sig, file.sigFile.index, text, 0)
	if found == nil or found == 0 then return nil end
	return found
end

---@param result lye.engine.Result
---@param node integer
---@return integer?
function engine.typeAtNode(result, node)
	result = prepared(result)
	activeStore = (assert(result.file)).store
	local found = workspace().typeAtNode(result, node)
	if found == nil or found == 0 then return nil end
	return found
end

--- Renumber the global type store now. Every answer keyed by a type id is invalidated or rewritten;
--- a host calls this between requests, never inside one. A document change compacts through the
--- same function on its own cadence.
---@return boolean
function engine.compact()
	return workspace().compact()
end

---@param result lye.engine.Result
---@return string?
function engine.moduleOf(result)
	result = prepared(result)
	local id = workspace().moduleOf(result)
	if id == nil or id == 0 then return nil end
	return engine.display(id)
end

---@param id integer
---@param kind integer lye.types.Kind
---@return boolean
function engine.isKind(id, kind)
	return engine.kindOf(id) == kind
end

---@return integer
function engine.unknownType()
	return types.UNKNOWN
end

---@param text string
---@return integer
function engine.base(text)
	if text == "string" then return types.STRING end
	if text == "number" then return types.NUMBER end
	if text == "boolean" then return types.BOOLEAN end
	if text == "table" then return types.TABLE end
	return types.UNKNOWN
end

--- The family name a type belongs to ("string", "number", "table", ...).
---@param id integer
---@return string
function engine.kindName(id)
	local kind = engine.kindOf(id)
	if kind == types.KIND.string or kind == types.KIND.stringLiteral then return "string" end
	if kind == types.KIND.number or kind == types.KIND.numberLiteral
		or kind == types.KIND.integer then return "number" end
	if kind == types.KIND.boolean or kind == types.KIND.booleanLiteral then return "boolean" end
	if kind == types.KIND.table or kind == types.KIND.object or kind == types.KIND.array then return "table" end
	if kind == types.KIND.fn then return "function" end
	return "unknown"
end

--- The type an editor shows for a visible name in a completion list.
---@param result lye.engine.Result
---@param variable lye.engine.Variable
---@param offset integer
---@return integer?
function engine.variableType(result, variable, offset)
	if variable.declaredType ~= nil then return variable.declaredType end
	local held = variable.initializer
	if held ~= nil and held ~= 0 then return held end
	if variable.node ~= nil and variable.node ~= 0 then
		held = engine.typeAtNode(result, variable.node)
		if held ~= nil and held ~= 0 then return held end
	end
	held = variable.evolvedType
	if held ~= nil and held ~= 0 then return held end
	return engine.typeAt(result, variable, offset)
end

--- The signature of a definition's function type, for completion and signature help.
---@param held integer
---@return lye.engine.Signature?
function engine.definitionSignature(held)
	if type(held) ~= "number" or held == 0 then return nil end
	if not engine.isFn(held) then return nil end
	local count = engine.paramCount(held)
	local returns = engine.returnCount(held)
	local params = {}
	for index = 1, count do
		params[index] = { type = engine.display(engine.paramAt(held, index)) }
	end
	if engine.isVariadic(held) then
		local variadic = engine.variadicType(held)
		if variadic == nil then variadic = engine.mutableType() end
		params[#params + 1] = { name = "...", type = engine.display(variadic) }
	end
	local values = {}
	for index = 1, returns do
		values[index] = engine.display(engine.returnAt(held, index))
	end
	local overloads = {}
	for index = 1, engine.overloadCount(held) do
		overloads[index] = engine.display(engine.overloadAt(held, index))
	end
	return {
		params = params,
		returns = #values > 0 and { type = values[1] } or nil,
		values = #values > 0 and values or nil,
		overloads = #overloads > 0 and overloads or nil,
		doc = nil,
	}
end

return engine
