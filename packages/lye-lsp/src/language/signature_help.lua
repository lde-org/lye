--[[
	Signature help over overloads.
]]

local json = require("lye-json")
local ast = require("lye-parser.ast")
local AST_KIND, AST_FLAG = ast.KIND, ast.FLAG
local types = require("lye-doc.type")
local TYPE_KIND = types.KIND
local preludeModule = require("lye-lsp.language.prelude")
local PRELUDE_RESOLVE = preludeModule.PRELUDE_RESOLVE
local syntax = require("lye-lsp.language.names")
local expressions = require("lye-lsp.language.expressions")
local sigText = require("lye-lsp.language.sig_text")
local positions = require("lye-lsp.language.positions")


local signature_help = {}

local function callAt(result, offset)
	local found
	for id = 1, result:nodeCount() do
		if result:kind(id) == AST_KIND.call
			and result:start(id) <= offset and offset <= result:stop(id) + 1 then
			if not found or result:start(id) > result:start(found) then found = id end
		end
	end
	return found
end

--- Whether a call argument satisfies an overload parameter. A parameter written as a literal names
--- one value, and the text typed at the call is what says whether that overload is still possible.
---@param wanted lye.Type
---@param actual lye.Type
local function overloadMismatch(wanted, actual)
	if wanted:is(TYPE_KIND.union) then
		for index = 1, wanted:memberCount() do
			if not overloadMismatch(wanted:memberAt(index), actual) then return false end
		end
		return true
	end
	local kind = wanted:kind()
	local exact = (kind == TYPE_KIND.number and wanted:value() ~= nil)
		or (kind == TYPE_KIND.boolean and wanted:value() ~= nil)
	if not exact and kind == TYPE_KIND.extern then
		local name = wanted:name()
		exact = name ~= nil and name:match("^[\"']") ~= nil and name:match("[\"']$") ~= nil
	end
	if exact then return types.display(wanted) ~= types.display(actual) end
	return types.mismatch(wanted, actual, "argument") ~= nil
end

--- The type of one argument as the call wrote it. A string literal is the one string it spells,
--- which is what an overload's `"*a"` names; a name keeps the type the analysis gave it.
---@param names lye.analyzer.Result
---@param node integer
---@param offset integer
local function argumentTypeAt(names, node, offset)
	local tree = names.parser
	if tree:kind(node) == AST_KIND.string then
		local value = tree:value(node)
		return types.stringValue(type(value) == "string" and value or "")
	end
	return expressions.typeOfExpression(names, node, offset) or types.UNKNOWN_TYPE
end

--- The overloads still possible after the arguments already written, with the index of the first
--- parameter that is not the receiver. Returns nil when the callee has no usable overloads.
---@param names lye.analyzer.Result
---@param node integer
---@param offset integer
---@param signature lye.analyzer.Signature
---@param completed integer how many arguments are wholly before the cursor
local function remainingOverloads(names, node, offset, signature, completed)
	local tree = names.parser
	---@type string[]
	local overloads = signature.overloads
	if #overloads == 0 then return nil end
	---@type lye.Type?
	local receiver = tree:is(node, AST_FLAG.METHOD)
		and expressions.typeOfExpression(names, tree:target(node), offset) or nil
	if receiver ~= nil then receiver = types.narrowTruthiness(receiver, true) or receiver end

	local kept = {}
	local written = tree:argCount(node)
	if written < 0 then written = 0 end
	for _, overload in ipairs(overloads) do
		local shape = types.parse(overload, PRELUDE_RESOLVE)
		if shape and shape:is(TYPE_KIND.fn) then
			local first, fits = 1, true
			if receiver ~= nil then
				local wanted = shape:paramAt(1)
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
					local wanted = shape:paramAt(index + first - 1)
					if not wanted and shape:variadic() and index + first - 1 > shape:paramCount() then
						wanted = shape:variadic()
					end
					if argIdx and wanted
					and overloadMismatch(wanted, argumentTypeAt(names, argIdx, offset)) then
						fits = false
						break
					end
				end
			end
			if fits and not shape:variadic() then
				local available = shape:paramCount() - first + 1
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
---@param names lye.analyzer.Result
---@param node integer
---@param text string
---@param kept { shape: lye.Type, first: integer }[]
---@return { label: string, parameters: { label: string }[], count: integer }
local function narrowedSignature(names, node, text, kept)
	local count = 0
	for _, entry in ipairs(kept) do
		count = math.max(count, entry.shape:paramCount() - entry.first + 1)
	end
	local parts, parameters = {}, json.array()
	---@cast parameters { label: string }[]
	for index = 1, count do
		---@type lye.Type[]
		local members = {}
		for _, entry in ipairs(kept) do
			local wanted = entry.shape:paramAt(entry.first + index - 1)
			if wanted then
				members[#members + 1] = wanted
			end
		end
		local shown = members[1] and types.display(types.union(members)) or "any"
		parts[#parts + 1] = shown
		parameters[#parameters + 1] = { label = shown }
	end
	---@type lye.Type[]
	local returns = {}
	for _, entry in ipairs(kept) do
		local one = entry.shape:returns()
		if one then
			returns[#returns + 1] = one
		end
	end
	local returned = returns[1] and types.display(types.union(returns)) or nil
	return {
		label = syntax.writtenName(names, node, text) .. "(" .. table.concat(parts, ", ") .. ")"
		.. (returned and (" -> " .. returned) or ""),
		parameters = parameters,
		count = count,
	}
end

--- The help for one call with `completed` arguments wholly before the cursor.
---@param names lye.analyzer.Result
---@param text string
---@param node integer
---@param offset integer
---@param completed integer
---@return lye.lsp.SignatureHelp?
local function helpAt(names, text, node, offset, completed)
	---@type lye.analyzer.Signature?
	local signature = sigText.signatureFor(names, node, offset)
	if not signature then return nil end
	---@cast signature lye.analyzer.Signature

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
	for id = 1, tree:nodeCount() do
		if tree:kind(id) == AST_KIND.call then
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

	local node = callAt(result, offset)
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
