--[[
	Transfer handlers for global reads and writes, and the parser binding a global name can
	refer to when a definition file declares it.
]]

local types = require("lye-types")
local sig = require("lye-signature")
local sigFields = require("lye-signature.fields")
local diag = require("lye-check.diag")

local KIND = types.KIND
local FLAG = types.FLAG
local CODE = diag.CODE
local globals = {}

---@param setResult fun(ctx: lye.check.Context, instruction: integer, id: integer): nil
---@param nameOf fun(ctx: lye.check.Context, nameId: integer): string
---@return fun(ctx: lye.check.Context, instruction: integer): nil transferGlobal
---@return fun(ctx: lye.check.Context, instruction: integer): nil transferSetGlobal
function globals.build(setResult, nameOf)
	---@param ctx lye.check.Context
	---@param node integer
	---@return integer
	local function parserBinding(ctx, node)
		if not ctx.tree or node == 0 then return 0 end
		local binding = ctx.tree:bindingOf(node)
		if binding ~= 0 then return binding end
		local ast = require("lye-parser.ast")
		if ctx.tree:kind(node) == ast.KIND["function"] then
			for index = 1, ctx.tree:childCount(node) do
				local child = ctx.tree:childAt(node, index)
				if ctx.tree:kind(child) == ast.KIND.prefix then
					binding = ctx.tree:bindingOf(child)
					if binding ~= 0 then return binding end
				end
			end
		end
		return 0
	end

	---@param ctx lye.check.Context
	---@param instruction integer
	---@return nil
	local function transferGlobal(ctx, instruction)
		local ir = ctx.ir
		local store = ctx.store
		local nameId = ir.a[instruction]
		local name = nameOf(ctx, nameId)
		local globals = ctx.globalTypes
		if globals == nil then globals = {}; ctx.globalTypes = globals end
		local written = globals[nameId]
		if written ~= nil then
			setResult(ctx, instruction, written)
			if name == "type" then ctx.isTypeCall[ir.dst[instruction]] = 1 end
			ctx.nameSlot[ir.dst[instruction]] = nameId
			ctx.nameOwner[ir.dst[instruction]] = 0
			ctx.nameField[ir.dst[instruction]] = 0
			return
		end
		local prelude = ctx.ws.prelude.globals
		local found = prelude ~= 0 and store:fieldOf(prelude, name) or nil
		if not found then found = ctx.ws.prelude.modules[name] end
		if not found then
			-- A global function this document writes is typed by its own declaration: its call
			-- sites are checked like a local function's, including a definition file's stubs.
			local fileRecord = ctx.ws.files[ctx.file]
			local fnIndex = fileRecord.fnByName and fileRecord.fnByName[name]
			if fnIndex then found = sig.signatureOf(ctx.ws, ctx.file, fnIndex) end
		end
		if not found and sig.globalOf then
			local global = sig.globalOf(ctx.ws, name)
			if global and global ~= 0 then found = global end
		end
		if not found then
			-- A `---@class P` with no table declaration still names the class the file's methods
			-- are written on (`function P:run`): the global read is that class value.
			local class = sigFields.classOf(ctx.ws, ctx.file, name)
			if class ~= 0 then found = class end
		end
		if not found then
			local node = ir.node[instruction]
			local binding = parserBinding(ctx, node)
			if binding == 0 then
				diag.emit(ctx, CODE["undefined-global"], node, 0, nameId)
			end
			setResult(ctx, instruction, store:unknownType())
			return
		end
		if store:kindOf(found) == KIND.fn and store:hasFlag(found, FLAG.DEPRECATED) then
			diag.emit(ctx, CODE.deprecated, ir.node[instruction], 1, found)
		end
		setResult(ctx, instruction, found)
		if name == "type" then ctx.isTypeCall[ir.dst[instruction]] = 1 end
		ctx.nameSlot[ir.dst[instruction]] = nameId
		ctx.nameOwner[ir.dst[instruction]] = 0
		ctx.nameField[ir.dst[instruction]] = 0
	end

	---@param ctx lye.check.Context
	---@param instruction integer
	---@return nil
	local function transferSetGlobal(ctx, instruction)
		local ir = ctx.ir
		local store = ctx.store
		local nameId = ir.a[instruction]
		local name = nameOf(ctx, nameId)
		local value = ctx.cur[ir.b[instruction]]
		local fileRecord = ctx.ws.files[ctx.file]
		-- A definition file's assignments are stubs for the declaration, not values a reader may
		-- type a global from.
		if value ~= 0 and (fileRecord == nil or fileRecord.tier ~= "dependency") then
			local written = store:widenLiterals(value)
			local globals = ctx.globalTypes
			if globals == nil then globals = {}; ctx.globalTypes = globals end
			local held = globals[nameId]
			globals[nameId] = held == nil and written or store:union({ held, written }, #({ held, written }))
		end
		local prelude = ctx.ws.prelude.globals
		local wanted = prelude ~= 0 and store:fieldOf(prelude, name) or nil
		if wanted then
			if value ~= 0 and not store:isAssignable(value, wanted) then
				diag.emit(ctx, CODE.type, ir.node[instruction], 5, nameId, wanted, value)
			end
		elseif sig.globalOf then
			local global = sig.globalOf(ctx.ws, name)
			local node = ir.node[instruction]
			local binding = parserBinding(ctx, node)
			if (not global or global == 0) and binding == 0 then
				diag.emit(ctx, CODE["undefined-global"], node, 0, nameId)
			end
		end
	end

	return transferGlobal, transferSetGlobal
end

return globals
