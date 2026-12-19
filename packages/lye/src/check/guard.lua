--[[
	Reads callback guard rules from declarations. A function annotated with
	`---@guard parameter truth` returns a registrar callable whose function-literal arguments run
	only when the named parameter has that truth value. The LSP diagnostics and the CLI check both
	resolve the registrar's callee through the signature layer's own module and declaration maps.
]]

local names = require("lye-parser.names")
local columns = require("lye-skeleton.columns")
local module = require("lye-signature.module")
local soft = require("lye-signature.soft")

local guard = {}

--- The dotted spelling of the callee of a call: `test.skipIf`, `skipUnless`, `M:method`.
---@param tree lye.Tree
---@param call integer
---@return string?
local function calleeName(tree, call)
	local target = tree:target(call)
	local field = tree:field(call)
	if field ~= nil then
		local owner = target ~= nil and names.writtenNameOf(tree, target) or nil
		return owner and (owner .. "." .. field) or field
	end
	return target ~= nil and names.writtenNameOf(tree, target) or nil
end

---@param record lye.skeleton.Function
---@return lye.platform.GuardRule?
local function ruleOf(record)
	local parameter, truth = columns.annotationGuard(record)
	if parameter == nil then return nil end
	for index = 1, columns.paramCount(record) do
		if columns.paramName(record, index) == parameter then
			return { argument = index, truth = truth }
		end
	end
	return nil
end

---@param record lye.sig.File
---@param index integer?
---@return lye.platform.GuardRule?
local function ruleFromIndex(record, index)
	if not index or index == 0 then return nil end
	local functionRecord = record.skeleton.functions[index]
	if functionRecord == nil then return nil end
	return ruleOf(functionRecord)
end

---@param ws lye.sig.Workspace
---@param record lye.sig.File
---@return string?
local function exportedLocal(ws, record)
	local returned = record.skeleton.returnExpr
	local root = returned and returned.expr
	if not root or root == 0 then return nil end
	if soft.exprKind(ws, record.index, root, 1) ~= soft.EXPR.name then return nil end
	return soft.exprText(ws, record.index, root, 1)
end

--- The function declaration a dotted callee names on a file's declaration maps. `owner` is the
--- local a required module returns, when the importing file calls it by another spelling.
---@param record lye.sig.File
---@param parts string[]
---@param owner string?
---@return lye.platform.GuardRule?
local function ruleFromRecord(record, parts, owner)
	local full = table.concat(parts, ".")
	local rule = ruleFromIndex(record, record.fnByName and record.fnByName[full])
	if rule then return rule end
	local field = parts[#parts]
	---@param name string?
	---@return lye.platform.GuardRule?
	local function lookupOwner(name)
		if name == nil then return nil end
		local localIndex = record.localByName and record.localByName[name]
		if localIndex then
			local map = record.methodsByOwnerLocal and record.methodsByOwnerLocal[localIndex]
			local found = map and ruleFromIndex(record, map[field])
			if found then return found end
		end
		local tableIndex = record.tableByName and record.tableByName[name]
		if tableIndex then
			local map = record.methodsByTable and record.methodsByTable[tableIndex]
			local found = map and ruleFromIndex(record, map[field])
			if found then return found end
		end
		local globalMap = record.methodsByOwnerGlobal and record.methodsByOwnerGlobal[name]
		local found = globalMap and ruleFromIndex(record, globalMap[field])
		if found then return found end
		local classMap = record.methodsByClassName and record.methodsByClassName[name]
		return classMap and ruleFromIndex(record, classMap[field]) or nil
	end
	rule = lookupOwner(owner)
	if rule then return rule end
	if owner ~= parts[1] then return lookupOwner(parts[1]) end
	return nil
end

---@param file lye.sig.File
---@param skeleton lye.skeleton.Skeleton
---@param base string
---@return string?
local function requiredName(file, skeleton, base)
	local localIndex = file.localByName and file.localByName[base]
	if not localIndex or localIndex > columns.fileLocalCount(skeleton) then return nil end
	if columns.fileLocalValueKind(skeleton, localIndex) ~= "require" then return nil end
	return columns.fileLocalRequireName(skeleton, localIndex)
end

---@param ws lye.sig.Workspace
---@param file lye.sig.File
---@param name string
---@param parts string[]
---@return lye.platform.GuardRule?
local function moduleRule(ws, file, name, parts)
	local target = module.requiredFile(ws, file.index, name)
	if target == nil then return nil end
	return ruleFromRecord(target, parts, exportedLocal(ws, target))
end

--- A resolver for the platform guard walk. `file` and `skeleton` describe the document whose
--- tree is being walked.
---@param ws lye.sig.Workspace?
---@param file lye.sig.File?
---@param skeleton lye.skeleton.Skeleton?
---@return (fun(tree: lye.Tree, call: integer): lye.platform.GuardRule?)
function guard.resolver(ws, file, skeleton)
	if ws == nil or file == nil or skeleton == nil then return function() return nil end end
	return function(tree, call)
		local callee = calleeName(tree, call)
		if callee == nil then return nil end
		local parts = {}
		for part in callee:gmatch("[^%.]+") do parts[#parts + 1] = part end
		if #parts == 0 then return nil end
		if #parts > 1 then
			local required = requiredName(file, skeleton, parts[1])
			if required then
				local rule = moduleRule(ws, file, required, parts)
				if rule then return rule end
			end
		end
		return ruleFromRecord(file, parts, nil)
	end
end

return guard
