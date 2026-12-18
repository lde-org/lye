--[[
	Feature flags: what a package's `lde.json` gated, and which of those gates the analysis target
	has open. The rule is lde's (`lde-core.package.features`), read for an editor rather than for a
	build: a flag names dependency aliases to enable and `<pkgname>.<module.path>` entries it claims.
	A claimed module is inactive unless a flag that claims it is on, and a dependency alias named by
	some flag but by no active flag is disabled. Platform flags are always active for the target, and
	a manifest's `default` list and a `lye.json` `features` list add to them.

	Inactive and disabled are resolution answers, not build ones: a `require` of either resolves as
	not found, and a source file that is an inactive module is not checked at all.
]]

local fs = require("fs")
local json = require("lye-json")
local config = require("lye-lsp.config")
local Uri = require("lye-resolve.uri")

local features = {}

--- Platform flag by the `jit.os` name the target is written with; Android is `jit.os`'s
--- `Linux` with a different dependency set, so it is a target of its own.
---@type table<string, string>
local OS_FLAGS = {
	Windows = "windows",
	Linux = "linux",
	OSX = "macos",
	BSD = "bsd",
	Android = "android",
}

--- LuaJIT processor names `jit.arch` compares against. A guard on one pins the architecture the
--- same way an OS comparison pins the operating system.
local ARCH_VALUES = {
	"x86", "x64", "arm", "arm64", "arm64be", "ppc", "ppc64", "ppc64le",
	"mips", "mipsel", "mips64", "mips64el",
}

---@class lye.Features.Manifest
---@field name string?
---@field defaults string[]
---@field claims table<string, string[]> module path -> the flags claiming it
---@field deps table<string, string[]> alias -> the flags enabling it
---@field declares boolean whether the manifest has a `features` block at all
---@field flagNames string[] every flag the manifest declares, `default` excepted
---@field declaredFlags table<string, true> the same names, for a lookup

---@class lye.Features.State
---@field dir string
---@field name string?
---@field flags table<string, true> the flags active for the target and this package
---@field claims table<string, string[]>
---@field disabledDeps table<string, string[]>

local manifestByDir = {} ---@type table<string, { text: string, value: lye.Features.Manifest|false }>

--- The state a package was resolved to, by package root and then by the workspace root its
--- `lye.json` was read under. An entry stands while the manifest it was read from and the
--- configuration generation are the same; a watched event empties the table.
---@class lye.Features.Cached
---@field manifest lye.Features.Manifest
---@field generation integer
---@field state lye.Features.State
---@type table<string, table<string, lye.Features.Cached>>
local stateByDir = {}

--- Drop every manifest and state read. A changed, created or deleted `lde.json`/`lye.json` is
--- the caller's evidence that a package's flags may now be different.
---@return nil
function features.clear()
	manifestByDir = {}
	stateByDir = {}
end

--- The flags the target always has, by lde's rule: Windows alone, the BSDs and macOS with `unix`,
--- and Android either its own flag or, for a package that only knows `linux`, the Linux one.
---@param osName string?
---@param declared table<string, unknown>?
---@return string[]
function features.platformFlags(osName, declared)
	local flag = osName and OS_FLAGS[osName] or nil
	if not flag then return {} end
	if flag == "windows" then return { flag } end
	if flag ~= "android" then return { flag, "unix" } end
	-- Android runs Linux, but not every Linux dependency is an Android one. A package that names an
	-- `android` flag chooses there and gets no Linux one; a package that only knows `linux` gets it.
	if declared and declared.android == nil and declared.linux ~= nil then
		return { "linux", "unix" }
	end
	return { "android", "unix" }
end
--- The platform flags in effect at a guarded offset. When the configured target fits the guard
--- the target's own flags answer, as on an unguarded line. When it does not (the other arm, or
--- the code after an early exit for that arm), the guard names the platform instead: a flag
--- counts when every processor/OS combination the guard allows turns it on.
---@param guard lye.platform.Guard?
---@param target lye.Target
---@param declared table<string, unknown>?
---@return string[]
local function platformFlagsAt(guard, target, declared)
	if guard == nil then return features.platformFlags(target.os, declared) end
	local platform = require("lye-doc.platform")
	local arches = {}
	if target.arch ~= nil then arches[#arches + 1] = target.arch end
	for _, name in ipairs(ARCH_VALUES) do
		local present = false
		for index = 1, #arches do
			if arches[index] == name then present = true break end
		end
		if not present then arches[#arches + 1] = name end
	end
	local oses = { "Windows", "Linux", "OSX", "BSD", "Android" }
	if target.os ~= nil then
		local present = false
		for index = 1, #oses do
			if oses[index] == target.os then present = true break end
		end
		if not present then oses[#oses + 1] = target.os end
	end
	local allowed = {}
	for _, osName in ipairs(oses) do
		for _, archName in ipairs(arches) do
			if platform.guardAllows(guard, { os = osName, arch = archName }) then
				allowed[osName] = true
				break
			end
		end
	end
	if allowed[target.os] then return features.platformFlags(target.os, declared) end
	local found = false
	for _ in pairs(allowed) do found = true break end
	if not found then return features.platformFlags(target.os, declared) end
	local intersection
	for osName in pairs(allowed) do
		local list = features.platformFlags(osName, declared)
		if intersection == nil then
			intersection = {}
			for _, flag in ipairs(list) do intersection[flag] = true end
		else
			for flag in pairs(intersection) do
				local keep = false
				for _, candidate in ipairs(list) do
					if candidate == flag then keep = true break end
				end
				if not keep then intersection[flag] = nil end
			end
		end
	end
	local out = {}
	for flag in pairs(intersection or {}) do out[#out + 1] = flag end
	table.sort(out)
	return out
end

---@param list unknown
---@return string[]?
local function stringList(list)
	if type(list) ~= "table" then return nil end
	local out = {}
	for _, entry in ipairs(list) do
		if type(entry) == "string" then out[#out + 1] = entry end
	end
	return out
end

--- The manifest's feature declarations, read once per text. A flag whose value is not a list is
--- dropped here: lde refuses to build it, but an editor should still read the rest of the file.
---@param dir string
---@return lye.Features.Manifest?
local function manifestOf(dir)
	local text = fs.read(dir .. "/lde.json")
	if type(text) ~= "string" then
		manifestByDir[dir] = nil
		return nil
	end
	local held = manifestByDir[dir]
	if held and held.text == text then return held.value or nil end

	local ok, decoded = pcall(json.decode, text)
	local value = ok and type(decoded) == "table" and decoded or nil
	local manifest ---@type lye.Features.Manifest?
	if value then
		local name = type(value.name) == "string" and value.name or nil
		local declared = type(value.features) == "table" and value.features or nil
		manifest = { name = name, defaults = {}, claims = {}, deps = {}, flagNames = {}, declaredFlags = {}, declares = declared ~= nil }
		if declared then
			manifest.defaults = stringList(declared.default) or {}
			for flag, entries in pairs(declared) do
				if flag ~= "default" then
					manifest.flagNames[#manifest.flagNames + 1] = flag
					manifest.declaredFlags[flag] = true
					local list = stringList(entries)
					if list then
						local prefix = name and (name .. ".") or nil
						for _, entry in ipairs(list) do
							local rangePrefix = prefix
							if rangePrefix ~= nil and entry:sub(1, #rangePrefix) == rangePrefix and #entry > #rangePrefix then
								-- Only reachable with the prefix present, so the offset is in range.
								local modulePath = entry:sub(#rangePrefix + 1):gsub("%.", "/")
								local claimed = manifest.claims[modulePath]
								if not claimed then
									claimed = {}
									manifest.claims[modulePath] = claimed
								end
								claimed[#claimed + 1] = flag
							else
								local alias = manifest.deps[entry]
								if not alias then
									alias = {}
									manifest.deps[entry] = alias
								end
								alias[#alias + 1] = flag
							end
						end
					end
				end
			end
		end
	end
	manifestByDir[dir] = { text = text, value = manifest or false }
	return manifest
end

--- The flags a package has open: the target's platform flags, its manifest's `default` list, and
--- the `features` its `lye.json` asks for — a list of flags, or `all` for every flag it declares.
---@param dir string a package root, the directory holding its `lde.json`
---@param workspaceRoot string? the workspace whose `lye.json` is read after the package's
---@param guard lye.platform.Guard? platform assumptions at the query site
---@return lye.Features.State?
function features.of(dir, workspaceRoot, guard)
	local byRoot = stateByDir[dir]
	if not byRoot then
		byRoot = {}
		stateByDir[dir] = byRoot
	end
	local manifest = manifestOf(dir)
	if not manifest then
		byRoot[workspaceRoot or ""] = nil
		return nil
	end
	-- Without an explicit workspace root, the file's own tree answers: the nearest `lye.json`
	-- above the package, never the run's directory.
	local settings = workspaceRoot ~= nil and config.forPath(dir, workspaceRoot) or config.forFile(dir)
	local generation = config.generation
	local target = require("lye-doc.platform").target(settings and settings.target)
	local platformFlags = platformFlagsAt(guard, target, manifest.declaredFlags)
	local platformKey = {}
	for index = 1, #platformFlags do platformKey[index] = platformFlags[index] end
	table.sort(platformKey)
	local key = (workspaceRoot or "") .. "\0" .. table.concat(platformKey, ",")
	local held = byRoot[key]
	if held ~= nil and held.manifest == manifest and held.generation == generation then
		return held.state
	end
	local requested = settings and settings.features or nil

	local flags = {} ---@type table<string, true>
	---@param flag string
	local function on(flag) flags[flag] = true end
	for _, flag in ipairs(platformFlags) do on(flag) end
	for _, flag in ipairs(manifest.defaults) do on(flag) end
	if requested == "all" then
		for _, flag in ipairs(manifest.flagNames) do on(flag) end
	elseif type(requested) == "table" then
		for _, flag in ipairs(requested) do
			if type(flag) == "string" then on(flag) end
		end
	end

	local disabledDeps = {} ---@type table<string, string[]>
	for alias, enabling in pairs(manifest.deps) do
		local isOn = false
		for _, flag in ipairs(enabling) do
			if flags[flag] then isOn = true break end
		end
		if not isOn then disabledDeps[alias] = enabling end
	end

	local state = {
		dir = dir,
		name = manifest.name,
		flags = flags,
		claims = manifest.claims,
		disabledDeps = disabledDeps,
	}
	byRoot[key] = { manifest = manifest, generation = generation, state = state }
	return state
end

--- The module path a file would be `require`d by below a package's module dir, without the
--- `.lua`/`/init.lua` spelling. `src/raw/windows.lua`, `target/pkg/raw/windows.lua` and
--- `raw/windows/init.lua` all give `raw/windows`.
---@param relativePath string
local function modulePathOf(relativePath)
	local path = relativePath:gsub("\\", "/")
	path = path:gsub("%.[^./]+$", "")
	path = path:gsub("/init$", "")
	return path
end

--- The package whose modules a file belongs to, and the module path it has there. A file under
--- `target/<alias>/` is the dependency's, not the requiring package's: its manifest is the one
--- beside the module dir the link points at (`target/<alias>/../lde.json`, resolved by the file
--- system through the link). `target/<flat>.lua` is the requiring package's own rock module.
---@param path string
---@return string? dir
---@return string? modulePath
local function moduleLocation(path)
	local absolute = path
	if not Uri.isAbsolute(absolute) then
		local cwd = require("env").cwd()
		if cwd then absolute = cwd .. "/" .. absolute:gsub("^%./", "") end
	end

	-- The nearest package above the file, by its manifest.
	local at = absolute ---@type string?
	while at and at ~= "" and at ~= "/" do
		if fs.exists(at .. "/lde.json") then break end
		at = at:match("^(.*)/[^/]+$")
	end
	if not at or at == "" or at == "/" then return nil end
	local packageDir = at
	if absolute:sub(1, #packageDir + 1) ~= packageDir .. "/" then return nil end
	local relative = absolute:sub(#packageDir + 2)

	local rest = relative:match("^target/(.+)$")
	if rest then
		local alias, tail = rest:match("^([^/]+)/(.+)$")
		if alias and tail then
			local linkDir = packageDir .. "/target/" .. alias
			-- Resolved through the link by the file system, so a link to a package's `src/` finds
			-- that package's manifest one directory up. The directory named is the one a
			-- `lde.json`/`lye.json` is read from beside it, which is that package's own root.
			local linked = manifestOf(linkDir .. "/..")
			if linked then return linkDir .. "/..", modulePathOf(tail) end
			local inside = manifestOf(linkDir)
			if inside then return linkDir, modulePathOf(tail) end
			-- A directory with no manifest is the requiring package's own module dir.
			return packageDir, modulePathOf(tail)
		end
	end

	if relative:sub(1, 4) == "src/" then relative = relative:sub(5) end
	return packageDir, modulePathOf(relative)
end

--- The flags claiming the module a file is, when none of them is active. The file is then not
--- part of the program for this target, and nothing is reported from it.
---@param path string
---@param workspaceRoot string?
---@param guard lye.platform.Guard?
---@return string[]? flags
function features.inactiveFileFlags(path, workspaceRoot, guard)
	local dir, modulePath = moduleLocation(path)
	if not dir or not modulePath then return nil end
	local state = features.of(dir, workspaceRoot, guard)
	if not state then return nil end
	local claimed = state.claims[modulePath]
	if not claimed then return nil end
	for _, flag in ipairs(claimed) do
		if state.flags[flag] then return nil end
	end
	return claimed
end

---@param path string
---@param workspaceRoot string?
---@param guard lye.platform.Guard?
---@return boolean
function features.isInactiveFile(path, workspaceRoot, guard)
	return features.inactiveFileFlags(path, workspaceRoot, guard) ~= nil
end

--- The flags that would enable a dependency alias the package disabled, when `name` is one of
--- that dependency's modules.
---@param dir string? the requiring package's root
---@param name string the name written in `require`
---@param workspaceRoot string?
---@param guard lye.platform.Guard?
---@return string[]? flags
function features.disabledDependency(dir, name, workspaceRoot, guard)
	if not dir then return nil end
	local state = features.of(dir, workspaceRoot, guard)
	if not state then return nil end
	local alias = name:match("^([^.]+)")
	return alias and state.disabledDeps[alias] or nil
end

--- The flags that would enable a claimed module the package's own `lye.json` does not, when the
--- name written in `require` is a spelling of one of its modules (`pkg.raw.posix`, or
--- `raw.posix` from inside the package).
---@param dir string?
---@param name string
---@param workspaceRoot string?
---@param guard lye.platform.Guard?
---@return string[]? flags
function features.inactiveModuleNameFlags(dir, name, workspaceRoot, guard)
	if not dir then return nil end
	local state = features.of(dir, workspaceRoot, guard)
	if not state then return nil end
	local spellings = { name }
	if state.name and name:sub(1, #state.name + 1) == state.name .. "." then
		spellings[#spellings + 1] = name:sub(#state.name + 2)
	end
	for _, spelling in ipairs(spellings) do
		local modulePath = spelling:gsub("%.", "/")
		local claimed = state.claims[modulePath]
		if claimed then
			for _, flag in ipairs(claimed) do
				if state.flags[flag] then return nil end
			end
			return claimed
		end
	end
end

--- The reason a name resolves as not found, naming the flags that would turn it on.
---@param name string
---@param flags string[]
---@return string
function features.message(name, flags)
	local sorted = {}
	for _, flag in ipairs(flags) do sorted[#sorted + 1] = flag end
	table.sort(sorted)
	local quoted = {}
	for index = 1, #sorted do quoted[index] = "`" .. sorted[index] .. "`" end
	if #sorted == 1 then
		return string.format("module `%s` requires feature %s", name, quoted[1])
	end
	return string.format("module `%s` requires features %s", name, table.concat(quoted, ", "))
end

--- Why `require(name)` is not found in this package, when a feature flag is the reason. Nil when
--- the name is missing for an ordinary reason.
---@param dir string? the requiring package's root
---@param name string
---@param workspaceRoot string?
---@param guard lye.platform.Guard?
---@return string? message
function features.unavailableMessage(dir, name, workspaceRoot, guard)
	local flags = features.disabledDependency(dir, name, workspaceRoot, guard)
		or features.inactiveModuleNameFlags(dir, name, workspaceRoot, guard)
	if not flags then return nil end
	return features.message(name, flags)
end

--- What the flags open changes the answer an analysis gives, so it is part of the key an answer
--- is kept under.
---@param dir string?
---@param workspaceRoot string?
---@return string
function features.digest(dir, workspaceRoot)
	if not dir then return "" end
	-- A package that declares no feature flag has no module of its own to gate and no alias to
	-- disable, so its answers keep the keys they had and the definitions' reused analyses stay
	-- reused. A manifest with a `features` block takes part in the keys of the files it decides.
	local manifest = manifestOf(dir)
	if not manifest or not manifest.declares then return "" end
	local state = features.of(dir, workspaceRoot)
	if not state then return "" end
	local flags = {}
	for flag in pairs(state.flags) do flags[#flags + 1] = flag end
	table.sort(flags)
	-- The declarations take part too: editing a manifest so a module is claimed by a flag changes
	-- what a `require` of it means even when the flags themselves are unchanged.
	local claims, disabled = {}, {}
	for modulePath, claiming in pairs(state.claims) do
		local sorted = {}
		for _, flag in ipairs(claiming) do sorted[#sorted + 1] = flag end
		table.sort(sorted)
		claims[#claims + 1] = modulePath .. "=" .. table.concat(sorted, ",")
	end
	for alias, enabling in pairs(state.disabledDeps) do
		local sorted = {}
		for _, flag in ipairs(enabling) do sorted[#sorted + 1] = flag end
		table.sort(sorted)
		disabled[#disabled + 1] = alias .. "=" .. table.concat(sorted, ",")
	end
	table.sort(claims)
	table.sort(disabled)
	return table.concat(flags, ",") .. "\0" .. table.concat(claims, ";")
		.. "\0" .. table.concat(disabled, ";")
end

return features
