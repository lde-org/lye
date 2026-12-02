--[[
	The declaration phase: what each name of the batch stands for.

	The batch's annotations are read against everything its packages link into their `target/`
	first, because a class's field may name a dependency's alias, and the batch's own annotations
	alone leave that name unresolved everywhere the class is used. One namespace is built for the
	whole batch, then a scope per package: the package's links with the batch's names on top.
]]

local classes = require("lye-doc.class")
local methodIndex = require("lye-lsp.method_index")
local timing = require("lye-lsp.timing")
local shared = require("lye-lsp.check.shared")
local farm = require("lye-lsp.check.farm")
local interface = require("lye-lsp.check.interface")

local declare = {}

---@class lye.check.Declared
---@field prelinked table<string, table<string, boolean|lye.Type>>
---@field elsewhere table<string, boolean|lye.Type>
---@field declared table<string, boolean|lye.Type>
---@field scopes table<string, table<string, boolean|lye.Type>>

---@param paths string[]
---@param parsedFiles lye.doc.File[]
---@param methodLists lye.WorkspaceMethod[][]
---@param filesByRoot table<string, lye.doc.File[]>? the batch's files, by package
---@param methodsByRoot table<string, lye.WorkspaceMethod[][]>? each package's method lists
---@return lye.check.Declared
function declare.run(paths, parsedFiles, methodLists, filesByRoot, methodsByRoot)
	-- The definitions are prepared here rather than before the batch was read: by now the parser,
	-- the doc reader and the type tables have all been used, and the same preparation is a
	-- fraction of what it costs in a process that has done nothing yet.
	shared.prelude()
	local startedLinked = timing.detailed() and timing.now() or nil
	local prelinked = {} ---@type table<string, table<string, boolean|lye.Type>>
	local elsewhere = {} ---@type table<string, boolean|lye.Type>
	local linkedSeen = {}
	for _, path in ipairs(paths) do
		local root = shared.packageOf(path)
		if root and not linkedSeen[root] then
			linkedSeen[root] = true
			for name, held in pairs(farm.linkedDeclarations(root, prelinked)) do
				if elsewhere[name] == nil then elsewhere[name] = held end
			end
		end
	end
	if startedLinked then timing.detail("check-linked", startedLinked) end
	local startedDeclare = timing.detailed() and timing.now() or nil
	---@type table<string, boolean|lye.Type>
	local declared
	-- The batch's scopes, merged once before any worker thread starts: a scope is what a package's
	-- linked names add to the batch's declarations, and every process reads the same table.
	local scopes = {} ---@type table<string, table<string, boolean|lye.Type>>
	if filesByRoot ~= nil and methodsByRoot ~= nil then
		-- Each package declares the classes its own files write, read against its own links. A
		-- class another package of the batch declares is not in this answer: the package reads
		-- what its `target/` links, so the batch around it cannot change the type.
		for root, held in pairs(prelinked) do
			if filesByRoot[root] == nil then
				local scope = {}
				for name, value in pairs(held) do scope[name] = value end
				scopes[root] = scope
			end
		end
		-- The names a non-package file reads through `elsewhere`: the batch's own classes as one
		-- table, the same fallback every run had. Package scopes never read it.
		---@type table<string, boolean|lye.Type>
		local plain = {}
		declared = {}
		for root, files in pairs(filesByRoot) do
			local links = prelinked[root] or {}
			-- Only a file that declares a class, alias or enum contributes a name; the rest are
			-- read by their own analysis, not by the batch namespace.
			local declaring = {}
			for _, file in ipairs(files) do
				if farm.declares(file) then declaring[#declaring + 1] = file end
			end
			local own = classes.declare(declaring, shared.prelude(), links)
			for _, list in ipairs(methodsByRoot[root] or {}) do methodIndex.add(own, list, false, links) end
			local scope = {}
			for name, value in pairs(links) do scope[name] = value end
			for name, value in pairs(own) do
				local linked = scope[name]
				-- One name in one package scope is one handle: the class the file's analysis reads
				-- is the declaration merged with the package's links, not the declaration alone.
				local scoped = linked ~= nil and farm.mergeDeclared(value, linked) or value
				scope[name] = scoped
				-- A distinct name per package: two packages may both declare `lua.State`, and an
				-- interface must not resolve one package's class to the other's handle.
				declared[root .. "|" .. name] = scoped
				local previous = plain[name]
				plain[name] = previous ~= nil and farm.mergeDeclared(previous, value) or value
			end
			scopes[root] = scope
		end
		for name, value in pairs(plain) do declared[name] = value end
	else
		local declaring = {}
		for _, file in ipairs(parsedFiles) do
			if farm.declares(file) then declaring[#declaring + 1] = file end
		end
		declared = classes.declare(declaring, shared.prelude(), elsewhere)
		for _, list in ipairs(methodLists) do methodIndex.add(declared, list, nil, elsewhere) end
		for root, held in pairs(prelinked) do
			local scope = {}
			for name, value in pairs(held) do scope[name] = value end
			-- The batch is read on top of the package's links, but a class the two both declare is
			-- one class: the batch's fields win and the link's fill the rest. Replacing the link
			-- made a minimal `---@class lua.State` in one package hide `lua-sys`'s fields in every
			-- package that links the full one.
			for name, value in pairs(declared) do
				local linked = scope[name]
				scope[name] = linked ~= nil and farm.mergeDeclared(value, linked) or value
			end
			scopes[root] = scope
		end
	end
	-- From here on an interface names the batch's declarations rather than embedding them. Set
	-- after every `classes.declare` this run makes, so the handles an interface holds are the ones
	-- these names resolve to in every process of the run.
	interface.useBatch(declared)
	if startedDeclare then timing.detail("check-declared", startedDeclare, "names=%d", #parsedFiles) end
	return {
		prelinked = prelinked, elsewhere = elsewhere, declared = declared, scopes = scopes,
	}
end

return declare
