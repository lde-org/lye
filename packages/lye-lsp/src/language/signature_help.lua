--[[
	Signature help over overloads.
]]

local json = require("lye-json")
local ast = require("lye-parser.ast")
local AST_KIND, AST_FLAG = ast.KIND, ast.FLAG
local types = require("lye-types")
local engineTypes = require("lye-engine")
local TYPE_KIND = types.KIND
local syntax = require("lye-lsp.language.semantic_map")
local sigText = require("lye-lsp.language.sig_text")
local positions = require("lye-lsp.language.positions")


local signature_help = {}

--- Whether a call argument satisfies an overload parameter. A parameter written as a literal names
--- one value, and the text typed at the call is what says whether that overload is still possible.
---@param wanted integer
---@param actual integer
local function overloadMismatch(wanted, actual)
	if engineTypes.isKind(wanted, TYPE_KIND.union) then
		for index = 1, engineTypes.memberCount(wanted) do
			if not overloadMismatch(engineTypes.memberAt(wanted, index), actual) then return false end
		end
		return true
	end
	local shown = engineTypes.display(wanted)
	local exact = shown ~= nil and (shown:match('^".*"$') ~= nil
		or shown:match("^%-?%d") ~= nil or shown == "true" or shown == "false")
	if exact then return shown ~= engineTypes.display(actual) end
	if engineTypes.isAssignable(actual, wanted) then return false end
	-- A signature that came from a definition may hold its class types in another declaration
	-- universe than the document's analysis (a prelude snapshot and a workspace prelude mint
	-- one id each for a written name). The written name is the identity that matters here.
	local wantedOwner = engineTypes.ownerOf(wanted)
	local actualOwner = engineTypes.ownerOf(actual)
	return wantedOwner == nil or wantedOwner ~= actualOwner
end

--- The type of one argument as the call wrote it. A string literal is the one string it spells,
--- which is what an overload's `"*a"` names; a name keeps the type the analysis gave it.
---@param names lye.engine.Result
---@param node integer
---@param offset integer
local function argumentTypeAt(names, node, offset)
	local tree = names.parser
	if tree:kind(node) == AST_KIND.string then
		local literal = syntax.typeOfExpression(names, node, offset)
		if literal then return literal end
	end
	return syntax.typeOfExpression(names, node, offset) or engineTypes.unknownType()
end

--- The overloads still possible after the arguments already written, with the index of the first
--- parameter that is not the receiver. Returns nil when the callee has no usable overloads.
---@param names lye.engine.Result
---@param node integer
---@param offset integer
---@param signature lye.engine.Signature
---@param completed integer how many arguments are wholly before the cursor
local function remainingOverloads(names, node, offset, signature, completed)
	local tree = names.parser
	---@type string[]
	-- A new-engine signature carries only the overloads it has; none is the common case.
	local overloads = signature.overloads or {}
	if #overloads == 0 then return nil end
	---@type integer?
	local receiver = tree:is(node, AST_FLAG.METHOD)
		and syntax.typeOfExpression(names, tree:target(node), offset) or nil
	if receiver ~= nil then receiver = engineTypes.narrowTruthy(receiver) end

	local kept = {}
	local written = tree:argCount(node)
	if written < 0 then written = 0 end
	for _, overload in ipairs(overloads) do
		local shape = engineTypes.typeOfText(names, overload)
		if shape and engineTypes.isFn(shape) then
			local first, fits = 1, true
			if receiver ~= nil then
				local wanted = engineTypes.paramAt(shape, 1)
				if wanted then
					if overloadMismatch(wanted, receiver) then
						fits = false
					else
						first = 2
					end
				end
			end
			if fits then
				for index = 1, completed do
					local argIdx = index <= written and tree:argAt(node, index) or nil
					local wanted = engineTypes.paramAt(shape, index + first - 1)
					if not wanted and engineTypes.isVariadic(shape) and index + first - 1 > engineTypes.paramCount(shape) then
						wanted = engineTypes.variadicType(shape)
					end
					if argIdx and wanted
					and overloadMismatch(wanted, argumentTypeAt(names, argIdx, offset)) then
						fits = false
						break
					end
				end
			end
			if fits and not engineTypes.isVariadic(shape) then
				local available = engineTypes.paramCount(shape) - first + 1
				if written > available then fits = false end
			end
			if fits then kept[#kept + 1] = { shape = shape, first = first } end
		end
	end
	if #kept == 0 then return nil end
	return kept
end

--- One signature whose parameter types are the union still possible at each position. As the
--- writer types an argument, the overloads it rules out disappear and the next parameter narrows;
--- when one shape is left it is that shape's exact signature.
---@param names lye.engine.Result
---@param node integer
---@param text string
---@param kept { shape: integer, first: integer }[]
---@return { label: string, parameters: { label: string }[], count: integer }
local function narrowedSignature(names, node, text, kept)
	local count = 0
	for _, entry in ipairs(kept) do
		count = math.max(count, engineTypes.paramCount(entry.shape) - entry.first + 1)
	end
	local parts, parameters = {}, json.array()
	---@cast parameters { label: string }[]
	for index = 1, count do
		---@type integer[]
		local members = {}
		for _, entry in ipairs(kept) do
			local wanted = engineTypes.paramAt(entry.shape, entry.first + index - 1)
			if wanted then
				members[#members + 1] = wanted
			end
		end
		local shown = members[1] and engineTypes.display(engineTypes.union(members, #(members))) or "any"
		parts[#parts + 1] = shown
		parameters[#parameters + 1] = { label = shown }
	end
	---@type integer[]
	local returns = {}
	for _, entry in ipairs(kept) do
		local one = engineTypes.returnsOf(entry.shape)
		if one then
			returns[#returns + 1] = one
		end
	end
	local returned = returns[1] and engineTypes.display(engineTypes.union(returns, #(returns))) or nil
	return {
		label = syntax.writtenName(names, node, text) .. "(" .. table.concat(parts, ", ") .. ")"
		.. (returned and (" -> " .. returned) or ""),
		parameters = parameters,
		count = count,
	}
end

--- The help for one call with `completed` arguments wholly before the cursor.
---@param names lye.engine.Result
---@param text string
---@param node integer
---@param offset integer
---@param completed integer
---@return lye.lsp.SignatureHelp?
local function helpAt(names, text, node, offset, completed)
	---@type lye.engine.Signature?
	local signature = sigText.signatureFor(names, node, offset)
	if not signature then return nil end
	---@cast signature lye.engine.Signature

	local parts, params_ = {}, json.array()
	for _, annotation in ipairs(signature.params) do
		local held = annotation.type or "any"
		---@type string?
		local name = annotation.name
		local one = (name and name ~= "") and (name .. ": " .. held) or held
		parts[#parts + 1] = one
		params_[#params_ + 1] = { label = one }
	end
	local returned = signature.returns and signature.returns.type
	local label = syntax.writtenName(names, node, text) .. "(" .. table.concat(parts, ", ") .. ")"
	.. (returned and (" -> " .. returned) or "")

	local kept = remainingOverloads(names, node, offset, signature, completed)
	local active = completed

	if kept then
		local narrowed = narrowedSignature(names, node, text, kept)
		label = narrowed.label
		params_ = narrowed.parameters
		active = math.min(completed, math.max(narrowed.count - 1, 0))
	elseif #signature.params > 0 then
		active = math.min(completed, #signature.params - 1)
	end

	return {
		signatures = json.array({ {
				label = label,
				parameters = params_,
				documentation = signature.doc and { kind = "markdown", value = signature.doc } or nil,
			} }),
		activeSignature = 0,
		activeParameter = active,
	}
end

--- Every argument-list region of a file with the help that applies there, in the analysis text's
--- offsets. This is what the record writer runs; the handler answers a live analysis.
---@param env lye.ExtractEnv
---@return { start: integer, stop: integer, help: lye.lsp.SignatureHelp }[]
function signature_help.compute(env)
	local names, text = env.names, env.text
	if not names or not text then return {} end
	local tree = names.parser
	local out = {}
	for _, id in ipairs(syntax.calls(tree)) do
		local written = tree:argCount(id)
		if written < 0 then written = 0 end
		local callStart, callStop = tree:start(id), tree:stop(id)
		for completed = 0, written do
			local low = completed == 0 and callStart
				or (tree:stop(tree:argAt(id, completed)) + 1)
			local high = completed == written and (callStop + 1)
				or tree:stop(tree:argAt(id, completed + 1))
			local help = helpAt(names, text, id, low, completed)
			if help then out[#out + 1] = { start = low, stop = high, help = help } end
		end
	end
	return out
end

---@param server lye.Server
---@param params lye.lsp.Params
---@return unknown
function signature_help.onSignatureHelp(server, params)
	local _, text, _, names, offset = positions.resolvePosition(server, params)
	local result = names and names.parser
	if not names or not result or not text or not offset then return nil end

	local node = syntax.callAt(result, offset)
	if not node then return nil end

	-- How many arguments are wholly written before the cursor. The one being typed is left out:
	-- its overload is not decided until the literal is complete.
	local completed = 0
	local written = result:argCount(node)
	if written < 0 then written = 0 end
	for index_ = 1, written do
		if result:stop(result:argAt(node, index_)) < offset then completed = index_ else break end
	end
	return helpAt(names, text, node, offset, completed)
end

return signature_help
