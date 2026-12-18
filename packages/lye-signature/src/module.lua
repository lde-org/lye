--[[
	Module exports and `require` resolution.
]]

local resolve = require("lye-resolve")
local names = require("lye-types.names")
local columns = require("lye-skeleton.columns")
local fmt = require("lye-types.format")
local EXPR = require("lye-skeleton.expr").EXPR

local TEST_SETUP = package.loaded["lye-lexer.testing.setup"]
local CHECK = TEST_SETUP ~= nil and (TEST_SETUP --[[@as { checkIds: boolean? }]]).checkIds == true
local query = require("lye-signature.query")
local soft = require("lye-signature.soft")
local fields = require("lye-signature.fields")
local signatureState = require("lye-signature.state")

---@class lye.sig.ModuleApi
local module = {}

--- Build a table type with its fields in name order. Encoding the prelude writes the type
--- graph, so a `pairs`-ordered object would make two runs of the generator differ in bytes.
---@param store lye.types.Store
---@param values table<string, integer>
---@param index { key: string, keyType: integer?, type: integer }?
---@return integer
local function sortedObject(store, values, index)
	local names = {}
	for name in pairs(values) do names[#names + 1] = name end
	table.sort(names)
	---@type integer[]
	local nameIds = {}
	---@type integer[]
	local typeIds = {}
	for position = 1, #names do
		nameIds[position] = store:nameId(names[position])
		typeIds[position] = values[names[position]]
	end
	return store:objectOf(#names, nameIds, typeIds, index)
end


---@param ws lye.sig.Workspace
---@param file integer
---@param name string
---@return lye.sig.File?
function module.requiredFile(ws, file, name)
	local record = ws.files[file]
	if not record or record.removed then return nil end
	local path = resolve.module(ws.config, name, record.path)
	if not path then return nil end
	local persist = signatureState.get("persist")
	local held = persist.ensureFile(ws, path)
	if held ~= nil then return held end
	-- A module only a callback knows: read it into the same signature workspace, so its cdefs
	-- and classes are declaration inputs like any other file's.
	local text = ws.config.modules and ws.config.modules(name)
	if type(text) ~= "string" then return nil end
	local canonical = resolve.canonical(path, ws.config)
	local built = persist.sharedSkeleton(canonical, text)
	if built == nil then
		local parser = require("lye-parser")
		local skeleton = require("lye-skeleton")
		local tree = parser.new(text):parse()
		built = skeleton.build(text, tree)
		persist.rememberShared(canonical, text, built)
	end
	return signatureState.get("workspace").setFile(ws, path, text, built, "dependency")
end

---@param text string
---@return string
local function functionFieldName(text)
	return text:match("[.:]([^.:]+)$") or text
end

---@param skeletonTable lye.skeleton.Skeleton
---@param name string
---@return boolean
local function hasMembers(skeletonTable, name)
	if skeletonTable.tables and skeletonTable.tables[1] then
		for _, tableRecord in ipairs(skeletonTable.tables) do
			if tableRecord.name == name then return true end
		end
	end
	for _, fnRecord in ipairs(skeletonTable.functions) do
		if fnRecord.className == name then return true end
	end
	return false
end

---@param ws lye.sig.Workspace
---@param file integer
---@param baseName string
---@param skipFunctions boolean?
---@return integer
function module.tableType(ws, file, baseName, skipFunctions)
	local record = ws.files[file] --[[@as lye.sig.File]]
	local tableIndex = record.tableByName[baseName]
	local names, seen = {}, {}
	if tableIndex then
		local tableRecord = record.skeleton.tables[tableIndex] --[[@as lye.skeleton.Table]]
		for _, name in ipairs(tableRecord.fields) do
			if name ~= "__index" and not seen[name] then seen[name] = true; names[#names + 1] = name end
		end
		for index = 1, #tableRecord.writes do
			local name = tableRecord.writes[index]
			local root = tableRecord.writeExprs[index]
			if name and name ~= "__index" and not (skipFunctions and root and signatureState.get("soft").exprKind(ws, file, root, 1)
				== EXPR.functionLiteral) and not seen[name] then
				seen[name] = true
				names[#names + 1] = name
			end
		end
		local localName = tableRecord.name:match("([^%.]+)$")
		for _, class in ipairs(record.skeleton.classes) do
			local className = class.name:match("([^%.]+)$")
			if class.name == tableRecord.name or className == localName then
				for _, write in ipairs(class.selfWrites) do
					if write.field ~= "__index" and not seen[write.field] then
						seen[write.field] = true
						names[#names + 1] = write.field
					end
				end
			end
		end
	end
	for _, export in ipairs(record.skeleton.exports or {}) do
		if export.base == baseName and not seen[export.field] then
			seen[export.field] = true
			names[#names + 1] = export.field
		end
	end
	-- A module table commonly has a `---@class <name>lib` declaration for the fields the
	-- functions do not spell out (`jit.os`, `ffi.arch`, `io.stdout`). A class block written
	-- above the local itself names the same table even when the class and the local differ.
	local classIndex = record.classByName[baseName]
	if not classIndex then
		-- The class block above the local names the table even when the local gets its table
		-- from a later assignment and so has no table record of its own.
		local localIndex = record.localByName and record.localByName[baseName]
		if localIndex then
			for index = 1, #record.skeleton.classes do
				if record.skeleton.classes[index].annotatedLocal == localIndex then
					classIndex = index
					break
				end
			end
		end
	end
	local className = classIndex and (record.skeleton.classes[classIndex] --[[@as lye.skeleton.Class]]).name
	-- A named method (`function t.f()`) is the table's field whatever `skipFunctions` says: only
	-- a function literal written as a value is left out there, so a capture of the table keeps
	-- the method and the predicates its declaration carries. A method of the class the table
	-- backs keeps the class's name after the skeleton links the two.
	for _, fnRecord in ipairs(record.skeleton.functions) do
		if (fnRecord.className == baseName or (className ~= nil and fnRecord.className == className))
			and fnRecord.name then
			local name = functionFieldName(fnRecord.name)
			if not seen[name] then seen[name] = true; names[#names + 1] = name end
		end
	end
	if classIndex then
		local binding = fields.classFieldsFor(ws, file, classIndex)
		for position = 1, ws.store:fieldCount(binding) do
			local name = ws.store:fieldNameAt(binding, position)
			if not seen[name] then seen[name] = true; names[#names + 1] = name end
		end
		-- The binding carries the declared shape only; fields the class learns from its own
		-- writes are materialised per name through Q_FIELD here.
		local class = record.skeleton.classes[classIndex] --[[@as lye.skeleton.Class]]
		for index = 1, #class.selfWrites do
			local name = class.selfWrites[index].field
			if name and not seen[name] then seen[name] = true; names[#names + 1] = name end
		end
	end
	table.sort(names)
	local values = {}
	for index = 1, #names do
		local name = names[index]
		local id = tableIndex and fields.tableFieldOf(ws, file, tableIndex, name) or 0
		if id == 0 and tableIndex then
			local tableRecord = record.skeleton.tables[tableIndex] --[[@as lye.skeleton.Table]]
			local localName = tableRecord.name:match("([^%.]+)$")
			for _, class in ipairs(record.skeleton.classes) do
				local className = class.name:match("([^%.]+)$")
				if class.name == tableRecord.name or className == localName then
					for _, write in ipairs(class.selfWrites) do
						if write.field == name then
							if write.functionIndex and write.functionIndex ~= 0 then
								query.get(ws, query.I_FN, file, write.functionIndex)
							end
							id = ws.store:widenLiterals(signatureState.get("soft").eval(ws, file, write.functionIndex, write.expr))
							break
						end
					end
				end
				if id ~= 0 then break end
			end
		end
		if id == 0 and classIndex then
			-- The class may resolve the field through its backing table or its methods, which
			-- carries the declaration's predicates; the declared-field scan is the fallback.
			id = fields.fieldOf(ws, file, classIndex, name)
			if id == 0 then
				local binding = fields.classFieldsFor(ws, file, classIndex)
				for position = 1, ws.store:fieldCount(binding) do
					if ws.store:fieldNameAt(binding, position) == name then
						id = ws.store:fieldTypeAt(binding, position)
						break
					end
				end
			end
		end
		if id == 0 and not skipFunctions then
			-- A direct `function M.f` is a skeleton function, not a table write. Resolve it by the
			-- module owner too: a bare field name can be shared by an unrelated class method
			-- (`buffer.encode` and `buf:encode`), and taking the first name match hands a dot call
			-- the method's `self` parameter.
			local fn
			if tableIndex then
				local byName = record.methodsByTable and record.methodsByTable[tableIndex]
				fn = byName and byName[name] or nil
			end
			if not fn then
				local localIndex = record.localByName and record.localByName[baseName]
				local byName = localIndex and record.methodsByOwnerLocal and record.methodsByOwnerLocal[localIndex]
				fn = byName and byName[name] or nil
			end
			if fn then id = query.get(ws, query.Q_SIG, file, fn) else id = ws.store:anyType() end
		end
		values[name] = id
	end
	-- A table written through a computed key (`t[name] = f`) carries fields no record names.
	-- Its shape is open, like `table`'s: a read of a member the scan did not see is not a
	-- missing field, it is the write that a loop over names made.
	local dynamic = tableIndex ~= nil and (record.skeleton.tables[tableIndex] --[[@as lye.skeleton.Table]]).dynamicWrites
	local index
	if dynamic then
		index = { key = "string", keyType = ws.store:stringType(), type = ws.store:anyType() }
	end
	return sortedObject(ws.store, values, index)
end

--- A module table with a class of the same name (or `<name>lib`) exports that class: `bit`
--- returns `bitlib`, and a table module `fs` returns its class when one is declared.
---@param ws lye.sig.Workspace
---@param file integer
---@param name string
---@return integer?
local function classExport(ws, file, name)
	local record = ws.files[file]
	local classIndex = record and record.classByName[name]
	if classIndex then return fields.classFieldsFor(ws, file, classIndex) end
end

---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number
---@return integer
local function computeExport(ws, file, subKey)
	local record = ws.files[file]
	if not record or record.removed then return ws.held[ws.errorUnknown] --[[@as integer]] end
	-- A require boundary is a resolution input: a newly loaded module can change which file a
	-- name names, and the file's own declarations must be materialized before its export is read.
	query.get(ws, query.I_RESOLVE, 0, 0)
	query.get(ws, query.I_MODULE, file, 0)
	query.get(ws, query.I_DECLS, file, 0)
	for classIndex = 1, #record.skeleton.classes do
		local class = record.skeleton.classes[classIndex]
		query.get(ws, query.Q_CLASSFIELDS, 0, ws.store:nameId(class.name))
	end
	local returned = record.skeleton.returnExpr
	if returned then
		local returnExpr = returned.expr
		if soft.exprKind(ws, file, returnExpr, 1) == EXPR.name then
			local name = soft.exprText(ws, file, returnExpr, 1) or ""
			-- A definition file returns the global table a class block directly above the
			-- assignment describes (`---@class bitlib` + `bit = {}` + `return bit`). The link
			-- wins over a same-named class synthesized from `function bit.tobit` below it.
			for classIndex = 1, #record.skeleton.classes do
				local class = record.skeleton.classes[classIndex]
				if class.annotatedGlobal == name then
					return fields.classFieldsFor(ws, file, classIndex)
				end
			end
			local exportedClass = classExport(ws, file, name)
			if exportedClass then return exportedClass end
			local localIndex = record.localByName[name]
			if localIndex and localIndex <= columns.fileLocalCount(record.skeleton) then
				-- A class block above the returned local is the module's declared export type;
				-- the annotation is the link, not the spelling of the class's name.
				for classIndex = 1, #record.skeleton.classes do
					local class = record.skeleton.classes[classIndex]
					if class.annotatedLocal == localIndex and record.classId[classIndex] then
						local id = fields.classFieldsFor(ws, file, classIndex)
						return id
					end
				end
				if columns.fileLocalValueKind(record.skeleton, localIndex) == "table" then
					local id = module.tableType(ws, file, name)
					return id
				end
			end
			if hasMembers(record.skeleton, name) then
				local id = module.tableType(ws, file, name)
				return id
			end
		end
		-- A returned table's fields come from the skeleton's AST pass, not the expression
		-- summary, which caps a large literal at 32 nodes and drops the rest of its fields.
		if returned.kind == "table" then
			local values = {}
			for _, export in ipairs(record.skeleton.exports or {}) do
				if export.base == "" and export.field then
					-- A signature keeps the field's writable type, not the fresh literal the
					-- constructor wrote: `{ x = 1 }` exports `number`.
					values[export.field] = ws.store:widenLiterals(soft.eval(ws, file, 0, export.expr))
				end
			end
			if next(values) then
				local id = sortedObject(ws.store, values)
				return id
			end
		end
		local exported = soft.eval(ws, file, 0, returnExpr)
		-- A module whose exported local has no settled shape exports an unknown value, which at a
		-- `require` boundary is the same unconstrained value as `any`; keeping `unknown` here made
		-- every consumer of class-library modules report false positives.
		if ws.store:kindOf(exported) == require("lye-types").KIND.unknown then
			return ws.store:anyType()
		end
		return exported
	end
	-- No `return`: the module exports whatever it assigned to module-level names.
	local values, seen = {}, {}
	for _, export in ipairs(record.skeleton.exports or {}) do
		if not seen[export.base] then
			seen[export.base] = true
			local id = module.tableType(ws, file, export.base)
			values[export.base] = id
		end
	end
	for _, global in ipairs(record.skeleton.globals or {}) do
		if hasMembers(record.skeleton, global.name) then
			values[global.name] = module.tableType(ws, file, global.name)
		else
			values[global.name] = soft.globalField(ws, file, global.name)
		end
	end
	return sortedObject(ws.store, values)
end

query.register(query.Q_EXPORT, computeExport, true)

---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number
---@return integer
local function computeModule(ws, file, subKey)
	local record = ws.files[file]
	if not record or record.removed then return ws.held[ws.errorUnknown] --[[@as integer]] end
	local name = ws.store:nameText(subKey) or names.nameText(subKey)
	query.get(ws, query.I_MODULE, file, 0)
	query.get(ws, query.I_RESOLVE, 0, 0)
	if name == nil then
		-- A key the name table cannot read back is a bug in whoever minted it, not a module that
		-- happens not to resolve; do not report a module named nil.
		if CHECK then
			error("signature query: module name id " .. tostring(subKey) .. " does not resolve", 0)
		end
		return ws.held[ws.errorUnknown]
	end
	local builtin = ws.prelude.modules[name]
	if builtin then return builtin end
	local target = module.requiredFile(ws, file, name)
	if not target then
		local start = 0
		local guarded = false
		for _, require in ipairs(record.skeleton.requires or {}) do
			if require.name == name then
				start = require.start
				guarded = require.guarded == true
				break
			end
		end
		-- A module load the writer already wrapped in `pcall` is not a fault: the failure is
		-- caught where it happens, and the value is the `any` returned below.
		if not guarded then
			query.report(ws, file, "unresolved-module", start, start,
				"cannot find module " .. fmt.code(name), query.Q_MODULE, subKey)
		end
		-- At a require boundary an unresolved module is unconstrained, not the poison value:
		-- callers still index and call it (an external C module, a test harness). Reporting the
		-- module separately keeps the missing file visible without cascading unknown indexes.
		return ws.store:anyType()
	end
	query.get(ws, query.Q_DECLS, target.index, 0)
	return query.get(ws, query.Q_EXPORT, target.index, 0)
end

query.register(query.Q_MODULE, computeModule, true)

---@param ws lye.sig.Workspace
---@param file integer
---@return integer
function module.exportOf(ws, file)
	return query.get(ws, query.Q_EXPORT, file, 0)
end

---@param ws lye.sig.Workspace
---@param file integer
---@param name string
---@return integer
function module.moduleType(ws, file, name)
	-- The key outlives the request store: intern the name in the global table even when `ws` was
	-- handed a per-file store, so a local name id never becomes a signature query key.
	return query.get(ws, query.Q_MODULE, file, names.nameId(name))
end

return module
