--[[
	Per-file declarations: every class and alias is declared as a named kernel type before any
	body is parsed, so mutual references and self-referential aliases never form a declaration
	cycle.
]]

local types = require("lye-types")
local query = require("lye-signature.query")
local fields = require("lye-signature.fields")
local signatureState = require("lye-signature.state")

---@class lye.sig.DeclareApi
local declare = {}

---@param ws lye.sig.Workspace
---@param file integer
---@param subKey number
---@return integer
local function compute(ws, file, subKey)
	local record = ws.files[file] --[[@as lye.sig.File]]
	local skeleton = record.skeleton
	local path = record.path
	local declIds = ws.declIds
	for index = 1, #skeleton.classes do
		local class = skeleton.classes[index]
		-- A table grown from a plain local (`local C = {}`, then methods) is not a written
		-- declaration: another file's `---@class C` names a different value in a different scope.
		-- Its class row lives in a per-file namespace so the two never become one declaration.
		local declared = class.declaredBy == "annotation" or class.annotatedLocal ~= nil
		class.classNameKeyed = fields.classNameKeyed(ws, path, class.name, declared)
		local classFile = declared and ws.classNamespace
			or (ws.classNamespace .. ":" .. signatureState.get("workspace").declPath(ws, path))
		local id = ws.store:classType(class.name, {}, nil, nil, classFile, nil, class.interface == true)
		if skeleton.definition == true then fields.reportPreludeRestatement(ws, file, class) end
		record.classId[index] = id
		declIds[#declIds + 1] = ws.store:declOf(id)
		-- A class name declared in several files is one declaration with a set of declaring files;
		-- the set is ordered by path, so no lookup depends on which file won the row.
		fields.addClassSource(ws, id, file * 65536 + index)
	end
	for index = 1, #skeleton.aliases do
		local alias = skeleton.aliases[index]
		-- An alias name is one declaration in the workspace, the way a declared class name is:
		-- build copies under `target/` are artifacts of the same module and must not mint their
		-- own identity. The namespace keeps the packed cache's path-only name out of it.
		local id = ws.store:alias(alias.name, ws.classNamespace, alias.opaque == true)
		record.aliasId[index] = id
		declIds[#declIds + 1] = ws.store:declOf(id)
	end
	ws.holders[#ws.holders + 1] = types.registerHolder(record.classId)
	ws.holders[#ws.holders + 1] = types.registerHolder(record.aliasId)
	query.get(ws, query.I_DECLS, file, 0)
	return 1
end

query.register(query.Q_DECLS, compute, true)

return declare
