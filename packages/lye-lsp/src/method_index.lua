--[[
Method names a file declares, without its body: `function Owner:method` and
`function Owner.method` are the fields a class gains, and a reader in another file needs their
names before it can read a package whose source is not open.

The scan is lexical, like the workspace's — the declaration index keeps annotations, and a
method is not an annotation. The class each owner table declares is found the same way the
workspace finds it: ` ---@class pkg.Thing` over `local Thing = {}` makes `Thing:method` a
method of `pkg.Thing`.
]]

local lexer = require("lye-lexer")
local doc = require("lye-doc")
local types = require("lye-doc.type")

local KIND = lexer.KIND
local TYPE_KIND = types.KIND
local TYPE_FLAG = types.FLAG

local methods = {}

--- The class each table name declares, from the class annotations in a file.
---@param source string
---@param annotations lye.doc.Annotation[]
local function classOfTable(source, annotations)
	local found = {}
	for _, annotation in ipairs(annotations) do
		if annotation.tag == "class" then
			local className = (annotation.text or annotation.name or ""):match("^([^%s:<]+)")
			local rest = source:sub((annotation.stop or annotation.start) + 1)
			for line in rest:gmatch("([^\n]*)\n") do
				if not line:match("^%s*$") and not line:match("^%s*%-%-") then
					local global = line:match("^%s*([%w_%.]+)%s*=%s*{%s*}%s*$")
					-- `const` is the other spelling the dialect this checker reads declares a
					-- table with, and it survives lowering as written.
					local localName = line:match("^%s*local%s+([%w_%.]+)%s*=%s*{%s*}%s*$")
						or line:match("^%s*const%s+([%w_%.]+)%s*=%s*{%s*}%s*$")
					-- A constructor's result is the same link: `---@class App` over
					-- `local App = wonderland.app()` makes `function App:view` a method of the
					-- class, the same rule the analyzer reads a table literal by.
					local called = line:match("^%s*local%s+([%w_%.]+)%s*=%s*[%w_%.:]+%s*%b()%s*$")
						or line:match("^%s*const%s+([%w_%.]+)%s*=%s*[%w_%.:]+%s*%b()%s*$")
					if className and (global or localName or called) then
						found[global or localName or called] = className
					end
					break
				end
			end
		end
	end
	return found
end

--- The annotations written immediately above a declaration, from its own comment block.
---@param source string
---@param annotations lye.doc.Annotation[]
---@param at integer
---@return lye.doc.Annotation[]
local function blockOf(source, annotations, at)
	local block, next_ = {}, at
	for index = #annotations, 1, -1 do
		local annotation = annotations[index]
		if annotation.stop and annotation.stop < next_ then
			-- The block ends at the first line of code between it and the declaration. A prose
			-- line between two annotations — `--- resolves within` under a long parameter — is
			-- part of the same block; only code ends it, so the annotations above the prose line
			-- are not dropped from the signature a reader in another file is handed.
			local between = source:sub(annotation.stop + 1, next_ - 1):gsub("%-%-[^\n]*", "")
			if not between:match("^%s*$") then break end
			table.insert(block, 1, annotation)
			next_ = annotation.start
		end
	end
	return block
end

--- The fields a file's code writes on a class, from `Name.field = ...` and `self.field = ...`.
---
--- The scan is lexical, like the method scan, because the declaration phase runs before any body
--- is analysed: a reader in another file has to find a field the class's own file gives it. The
--- value is read to the annotation text a writer would have given it — a literal or a table
--- constructor says what it holds, a `function` value says its parameters and result — so a read
--- in another file is typed by the write rather than by nothing. `unknown` is the fallback for a
--- call or a name the scan cannot type: a value nothing is known about, never `any`.
---@param source string
---@param annotations lye.doc.Annotation[]
---@param tokens lye.lexer.Tokens
---@param classes table<string, string>
---@param methods lye.WorkspaceMethod[] the methods the same file declares, for their annotations
---@return lye.WorkspaceMethod[]
local function scanFields(source, annotations, tokens, classes, methods)
	local arena, texts = tokens.arena, tokens.texts
	local tokenCount = tokens.count
	local found = {}
	-- The writes already found for a class's field, so a second write joins the first instead of
	-- repeating the field.
	---@type table<string, lye.WorkspaceMethod>
	local byField = {}
	---@param at integer
	local function afterComments(at)
		while at <= tokenCount do
			local token = arena[at]
			if not token or token.kind ~= KIND.comment then break end
			at += 1
		end
		return at
	end
	-- What each method declares, by the offset of its name, so a write inside a body finds the
	-- `---@param` lines that type what it stores.
	---@type table<integer, lye.WorkspaceMethod>
	local methodByNameStart = {}
	for _, method in ipairs(methods) do methodByNameStart[method.start] = method end
	-- Blocks pair with `end`, and a `for`/`while` writes the `do` that opens its body, so that one
	-- is not counted twice. A function keeps the class its receiver belongs to: `self` is whichever
	-- function of a class holds it.
	---@type { depth: integer, class: string?, declaresSelf: boolean, record: lye.WorkspaceMethod? }[]
	local frames = {}
	-- The module-level locals the scan can name. A top-level `local name = "x"` is what a write
	-- later in the file stores, and the type of that name is the type of the local.
	---@type table<string, string>
	local moduleLocals = {}
	local depth, pendingDo = 0, false
	-- A value the scan can name, as annotation text, or nil when the write stores nil.
	---@type fun(at: integer, statementStart: integer): string?
	local valueText
	-- The offset just past a `function` value's body, so a table constructor holding one is walked
	-- past rather than into.
	---@param at integer
	local function afterFunction(at)
		local depth, pendingDo = 0, false
		while at <= tokenCount do
			local token, written = arena[at], texts[at]
			if token.kind == KIND.keyword then
				if written == "function" or written == "if" or written == "for"
				or written == "while" or written == "repeat" then
					depth += 1
					pendingDo = written == "for" or written == "while"
				elseif written == "do" then
					if pendingDo then pendingDo = false else depth += 1 end
				elseif written == "end" or written == "until" then
					depth -= 1
					if depth == 0 then return at + 1 end
				end
			end
			at += 1
		end
		return at
	end
	-- The annotation block of the statement a function value is assigned on, as the signature a
	-- `---@type` there or its `---@param`/`---@return` lines write. A literal with no block says
	-- its parameters by name and its result as unknown.
	---@param at integer the `function` token
	---@param statementStart integer
	local function functionText(at, statementStart)
		local params, returns, variadic = {}, nil, nil
		local readBlock = blockOf(source, annotations, statementStart)
		for _, annotation in ipairs(readBlock) do
			if annotation.tag == "type" and annotation.type then return annotation.type end
			if annotation.tag == "param" then
				local name = annotation.name
				if name == "..." then
					variadic = annotation.type or "unknown"
				elseif name then
					params[#params + 1] = name .. ": " .. (annotation.type or "unknown")
				end
			elseif annotation.tag == "return" and annotation.type then
				local written = annotation.values or types.splitValues(annotation.type)
				if written then
					returns = returns or {}
					for _, one in ipairs(written) do returns[#returns + 1] = one end
				end
			end
		end
		if #params == 0 and variadic == nil then
			-- The literal's own parameter names, untyped: `C.f = function(a, b) ... end`.
			local openAt = afterComments(at + 1)
			if openAt <= tokenCount and texts[openAt] == "(" then
				local nameAt = afterComments(openAt + 1)
				while nameAt <= tokenCount and texts[nameAt] ~= ")" do
					local kind, word = arena[nameAt].kind, texts[nameAt]
					if word == "..." then
						variadic = "unknown"
					elseif kind == KIND.name then
						params[#params + 1] = word .. ": unknown"
					end
					nameAt += 1
				end
			end
		end
		local signature = "fun(" .. table.concat(params, ", ") .. ")"
		if variadic then
			signature = signature:sub(1, -2) .. (#params > 0 and ", " or "") .. "...: " .. variadic .. ")"
		end
		if returns and #returns > 0 then return signature .. ": " .. table.concat(returns, ", ") end
		return signature .. ": unknown"
	end
	-- The token just past a value, so a constructor's field can be walked past: a table or a
	-- function has a body, everything else is one token or a signed number.
	---@param at integer
	local function afterValue(at)
		local token, written = arena[at], texts[at]
		if token.kind == KIND.symbol then
			if written == "{" then
				local braceDepth, index = 0, at
				while index <= tokenCount do
					if arena[index].kind == KIND.symbol then
						local one = texts[index]
						if one == "{" then
							braceDepth += 1
						elseif one == "}" then
							braceDepth -= 1
							if braceDepth == 0 then return index + 1 end
						end
					end
					index += 1
				end
				return index
			end
			if written == "-" then
				local nextAt = afterComments(at + 1)
				if nextAt <= tokenCount and arena[nextAt].kind == KIND.number then return nextAt + 1 end
			end
			return at + 1
		end
		if token.kind == KIND.keyword and written == "function" then return afterFunction(at) end
		return at + 1
	end
	-- The shape a table constructor writes, or `table` when it holds an array, a computed key or
	-- an expression the scan cannot name: a shape that leaves a field out would report a read of
	-- what is written there.
	---@param at integer the `{` token
	local function tableText(at)
		local closeAt, braceDepth = nil, 0
		local index = at
		while index <= tokenCount do
			if arena[index].kind == KIND.symbol then
				local written = texts[index]
				if written == "{" then
					braceDepth += 1
				elseif written == "}" then
					braceDepth -= 1
					if braceDepth == 0 then
						closeAt = index
						break
					end
				end
			end
			index += 1
		end
		if not closeAt then return "table" end
		local fields = {}
		index = afterComments(at + 1)
		while index < closeAt do
			local token, written = arena[index], texts[index]
			local equalsAt = afterComments(index + 1)
			if token.kind ~= KIND.name or equalsAt > closeAt or texts[equalsAt] ~= "=" then
				return "table"
			end
			local valueAt = afterComments(equalsAt + 1)
			local after = afterValue(valueAt)
			local separator = after <= tokenCount and texts[after] or nil
			if separator ~= "," and separator ~= "}" then return "table" end
			local text = valueText(valueAt, arena[index].start)
			if text ~= nil then fields[#fields + 1] = written .. ": " .. text end
			if separator == "," then
				index = afterComments(after + 1)
			else
				index = closeAt
			end
		end
		if #fields == 0 then return "table" end
		return "{ " .. table.concat(fields, ", ") .. " }"
	end
	---@param at integer
	---@param statementStart integer
	local function valueTextOf(at, statementStart)
		at = afterComments(at)
		if at > tokenCount then return "unknown" end
		local token, written = arena[at], texts[at]
		if token.kind == KIND.string then return "string" end
		if token.kind == KIND.number then return "number" end
		if token.kind == KIND.keyword then
			if written == "true" or written == "false" then return "boolean" end
			if written == "nil" then return nil end
			if written == "function" then return functionText(at, statementStart) end
			return "unknown"
		end
		if token.kind == KIND.symbol then
			if written == "{" then return tableText(at) end
			if written == "-" or written == "#" then
				local nextAt = afterComments(at + 1)
				if nextAt <= tokenCount and arena[nextAt].kind == KIND.number then return "number" end
			end
			return "unknown"
		end
		if token.kind == KIND.name then
			local nextAt = afterComments(at + 1)
			local following = nextAt <= tokenCount and texts[nextAt] or nil
			-- A name on its own is what that name holds: a parameter of the method the write is
			-- in, or a module-level local the scan typed. A call or a field read is not read.
			if following == nil or following == "," or following == ";" or following == ")" then
				local frame = #frames > 0 and frames[#frames] or nil
				local record = frame and frame.record or nil
				if record then
					for _, param in ipairs(record.params or {}) do
						if param.name == written then return param.type or "unknown" end
					end
				end
				local localText = depth == 0 and moduleLocals[written] or nil
				if localText then return localText end
			end
		end
		return "unknown"
	end
	valueText = valueTextOf
	local index = 1
	while index <= tokenCount do
		local token, written = arena[index], texts[index]
		if token.kind == KIND.keyword then
			if written == "function" then
				local first = afterComments(index + 1)
				local last, className = index, nil
				if first <= tokenCount and arena[first].kind == KIND.name then
					local parts = { texts[first] }
					last = first
					while true do
						local separator = afterComments(last + 1)
						local text = separator <= tokenCount and texts[separator]
						if text ~= "." and text ~= ":" then break end
						local nameAt = afterComments(separator + 1)
						if nameAt > tokenCount or arena[nameAt].kind ~= KIND.name then break end
						parts[#parts + 1] = texts[nameAt]
						last = nameAt
					end
					if #parts > 1 then
						className = classes[table.concat(parts, ".", 1, #parts - 1)]
					end
				end
				local openAt = afterComments(last + 1)
				local declaresSelf = false
				if openAt <= tokenCount and texts[openAt] == "(" then
					local paramAt = afterComments(openAt + 1)
					declaresSelf = paramAt <= tokenCount and texts[paramAt] == "self"
				end
				local record = last ~= index and methodByNameStart[arena[last].start] or nil
				depth += 1
				frames[#frames + 1] = {
					depth = depth, class = className, declaresSelf = declaresSelf, record = record,
				}
			elseif written == "if" or written == "for" or written == "while" then
				if written ~= "if" then pendingDo = true end
				depth += 1
			elseif written == "do" then
				if pendingDo then pendingDo = false else depth += 1 end
			elseif written == "repeat" then
				depth += 1
			elseif written == "end" or written == "until" then
				depth -= 1
				while #frames > 0 and frames[#frames].depth > depth do frames[#frames] = nil end
			elseif (written == "local" or written == "const") and depth == 0 then
				-- `local name = value`: the module-level names a later write can store.
				local nameAt = afterComments(index + 1)
				if nameAt <= tokenCount and arena[nameAt].kind == KIND.name then
					local equalsAt = afterComments(nameAt + 1)
					if equalsAt <= tokenCount and texts[equalsAt] == "=" then
						local text = valueText(afterComments(equalsAt + 1), arena[nameAt].start)
						if text then moduleLocals[texts[nameAt]] = text end
					end
				end
			end
			index += 1
		elseif token.kind == KIND.name then
			-- `Name.field = value` and `self.field = value`, one level deep: a field of a field
			-- belongs to the value written there, not to the class of the table.
			local dotAt = afterComments(index + 1)
			if dotAt <= tokenCount and texts[dotAt] == "." then
				local nameAt = afterComments(dotAt + 1)
				if nameAt <= tokenCount and arena[nameAt].kind == KIND.name then
					local equalsAt = afterComments(nameAt + 1)
					if equalsAt <= tokenCount and texts[equalsAt] == "=" then
						local field = texts[nameAt]
						local previous = index
						while previous > 1 do
							previous -= 1
							if arena[previous].kind ~= KIND.comment then break end
						end
						local before = texts[previous]
						if field:sub(1, 2) ~= "__" and before ~= "." and before ~= ":" then
							local className
							if written == "self" then
								for at = #frames, 1, -1 do
									local frame = frames[at]
									if frame.class then
										className = frame.class
										break
									end
									-- A `function f(self)` is that function's own receiver, not a
									-- class method's.
									if frame.declaresSelf then break end
								end
							else
								className = classes[written]
							end
							if className then
								local text = valueText(afterComments(equalsAt + 1), arena[index].start)
								if text ~= nil then
									-- Two writes to one field are two possible values, as they
									-- are for any mutable location. A callable written twice is
									-- left as the first: a union of two signatures is not a
									-- spelling the declaration phase can hand on, and the file's
									-- own analysis types it exactly.
									local key = className .. "\0" .. field
									local known = byField[key]
									if known then
										if known.typeText and known.typeText ~= text
										and not known.typeText:find("fun(", 1, true)
										and not text:find("fun(", 1, true) then
											known.typeText = known.typeText .. "|" .. text
										end
									else
										-- A function written on the class table is a method, not a
										-- field that may be absent: it is there once the file has
										-- run, and a reader in another file calls it. A function
										-- written through `self` is an instance's field, and that
										-- one is as optional as any other write.
										local isMethod = written ~= "self" and text:sub(1, 4) == "fun("
										local write = {
											owner = written,
											name = field,
											start = arena[nameAt].start,
											stop = arena[nameAt].stop,
											class = className,
											isField = not isMethod,
											typeText = text,
										}
										byField[key] = write
										found[#found + 1] = write
									end
								end
							end
						end
					end
				end
			end
			index += 1
		else
			index += 1
		end
	end
	return found
end

--- The type each class field is written with, by class name and field name. `---@field deps
---table<string, boolean>` is what a reader of the class sees, and what a method that hands the
---field back should be summarised as returning.
---@param annotations lye.doc.Annotation[]
local function classFieldTexts(annotations)
	local namespace = doc.classes.read({ annotations = annotations })
	---@type table<string, table<string, string>>
	local byClass = {}
	for name, class in pairs(namespace.classes) do
		local fields = {}
		-- A parent's fields are the class's too: a method of an extending class returns what the
		-- parent declares, and the file that reads it knows the base under the same name.
		for fieldName, field in pairs(doc.classes.fieldsOf(namespace, name)) do
			local written = field.type
			if written then
				-- A field written in the class's own parameters reads as `unknown` when no argument
				-- is given: `Box` hands back `unknown` where `Box<number>` would name a type.
				-- Substituting it is the resolver's work, so the method that hands it back stays
				-- without a summary rather than naming a settled unknown.
				if not written:find("%f[%w_]unknown%f[^%w_]") then
					-- `---@field x? T` is a field that may be absent. The marker belongs to the
					-- type, and a function type is bracketed first so the `?` is not its result.
					if field.optional then
						written = written:match("^fun%s*%(") and ("(" .. written .. ")?") or (written .. "?")
					end
					fields[fieldName] = written
				end
			end
		end
		byClass[name] = fields
		byClass[class.name] = fields
	end
	return byClass
end

--- The result types an annotation block writes, as one list per position. A predicate
--- (`---@return v is -nil`) proves something about an argument rather than a result.
---@param block lye.doc.Annotation[]
local function writtenReturns(block)
	local returns
	for _, annotation in ipairs(block) do
		if annotation.tag == "return" then
			local isPredicate = (annotation.type or ""):match("^(%w+)%s+is%s+") ~= nil
			if not isPredicate then
				local written = annotation.values or (annotation.type and types.splitValues(annotation.type))
				if written then
					returns = returns or {}
					for _, one in ipairs(written) do returns[#returns + 1] = one end
				end
			end
		end
	end
	return returns
end

--- The result an unannotated method hands back, read lexically. Two bodies say what it is: one
--- that returns `self.field` — the field is the class's, so `self` is the class a reader in
--- another file sees — and one that returns a call to a local function whose `---@return` is
--- written. A method with no written result otherwise reaches another file as a callable that
--- returns nothing known, and a value read through `self`, the way most Lua methods return a
--- field, is unknown there even though the class declares it.
---
--- Both spellings of a method are read: `function Class:name()` and `Class.name = function(self)`.
--- A body whose returns are anything else — `self:other()`, an expression, a call to a function
--- with no written result — says nothing, and its result stays the placeholder it was.
---@param source string
---@param annotations lye.doc.Annotation[]
---@param tokens lye.lexer.Tokens
---@param classes table<string, string>
---@param found lye.WorkspaceMethod[]
local function inferReturns(source, annotations, tokens, classes, found)
	local arena, texts = tokens.arena, tokens.texts
	local tokenCount = tokens.count
	local fieldTexts = classFieldTexts(annotations)
	---@type table<integer, lye.WorkspaceMethod>
	local byStart = {}
	---@type table<string, lye.WorkspaceMethod>
	local byField = {}
	for _, method in ipairs(found) do
		if method.class and method.name and method.typeText then
			local fields = fieldTexts[method.class]
			if not fields then
				fields = {}
				fieldTexts[method.class] = fields
			end
			-- A `---@field` is the promise the class makes; a write only fills one it does not
			-- declare. A function written for the field is its type for a reader of the class.
			if fields[method.name] == nil then fields[method.name] = method.typeText end
			byField[method.class .. "\0" .. method.name] = method
		end
		if not method.isField then byStart[method.start] = method end
	end
	---@param at integer
	local function afterComments(at)
		while at <= tokenCount do
			local token = arena[at]
			if not token or token.kind ~= KIND.comment then break end
			at += 1
		end
		return at
	end
	---@param at integer
	local function beforeComments(at)
		while at >= 1 do
			local token = arena[at]
			if not token or token.kind ~= KIND.comment then break end
			at -= 1
		end
		return at
	end

	-- The result each local function writes above it. A method that hands its own fields to a
	-- helper and returns the helper's answer — `return merged(self, self.deps)` — is summarised
	-- by the helper's `---@return`, which is the type the file's own analysis reads.
	---@type table<string, string[]>
	local localReturns = {}
	for at = 1, tokenCount do
		local token, word = arena[at], texts[at]
		if token.kind == KIND.keyword and word == "local" then
			local nextAt = afterComments(at + 1)
			local name
			if nextAt <= tokenCount then
				if texts[nextAt] == "function" then
					local nameAt = afterComments(nextAt + 1)
					if nameAt <= tokenCount and arena[nameAt].kind == KIND.name then
						name = texts[nameAt]
					end
				elseif arena[nextAt].kind == KIND.name then
					local equalsAt = afterComments(nextAt + 1)
					local valueAt = equalsAt <= tokenCount and afterComments(equalsAt + 1) or nil
					if valueAt and equalsAt <= tokenCount and texts[equalsAt] == "="
					and texts[valueAt] == "function" then
						name = texts[nextAt]
					end
				end
			end
			if name then
				local declared = writtenReturns(blockOf(source, annotations, token.start))
				if declared then localReturns[name] = declared end
			end
		elseif token.kind == KIND.keyword and word == "function" then
			-- A plain `function name(...)` is a named function too; a method or field spells a
			-- `.`/`:` and has its own record.
			local nameAt = afterComments(at + 1)
			if nameAt <= tokenCount and arena[nameAt].kind == KIND.name then
				local separator = afterComments(nameAt + 1)
				if separator > tokenCount
				or (texts[separator] ~= "." and texts[separator] ~= ":") then
					local declared = writtenReturns(blockOf(source, annotations, token.start))
					if declared then localReturns[texts[nameAt]] = declared end
				end
			end
		end
	end

	---@class lye.lsp.MethodFrame
	---@field depth integer
	---@field class string?
	---@field record lye.WorkspaceMethod?
	---@field receiverSelf boolean
	---@field returns string[][] the result list each return makes
	---@field isUnknown boolean

	--- What a frame's body said, once its `end` is reached. A method with a written result keeps
	--- it. Otherwise every return must say the same result list — `self.field`, or a helper's
	--- written `---@return` — and that list is the method's result. Any other return, or two that
	--- disagree, leave the method without one.
	---@param frame lye.lsp.MethodFrame
	local function finish(frame)
		local record = frame.record
		if not record or frame.isUnknown or #frame.returns == 0 then return end
		local written = frame.returns[1]
		local joined = table.concat(written, "\0")
		for index = 2, #frame.returns do
			if table.concat(frame.returns[index], "\0") ~= joined then return end
		end
		if record.typeText then
			-- The member holds a function literal, and its result is the unknown the scan started
			-- with. A member written with `---@type fun(...): T` already names its result.
			local head = record.typeText:match("^(fun%b())%s*:%s*unknown$")
			if head then record.typeText = head .. ": " .. table.concat(written, ", ") end
		elseif record.returns == nil then
			record.returns = written
		end
	end

	---@type lye.lsp.MethodFrame[]
	local frames = {}
	local depth, pendingDo = 0, false
	local index = 1
	while index <= tokenCount do
		local token, written = arena[index], texts[index]
		if token.kind == KIND.keyword then
			if written == "function" then
				---@type lye.WorkspaceMethod?
				local record
				---@type string?
				local className
				local receiverSelf = false
				local first = afterComments(index + 1)
				if first <= tokenCount and arena[first].kind == KIND.name then
					local parts = { texts[first] }
					local last, isMethod = first, false
					while true do
						local separator = afterComments(last + 1)
						local separatorText = separator <= tokenCount and texts[separator]
						if separatorText ~= "." and separatorText ~= ":" then break end
						local nameAt = afterComments(separator + 1)
						if nameAt > tokenCount or arena[nameAt].kind ~= KIND.name then break end
						isMethod = separatorText == ":"
						parts[#parts + 1] = texts[nameAt]
						last = nameAt
					end
					if #parts > 1 then
						className = classes[table.concat(parts, ".", 1, #parts - 1)]
						record = byStart[arena[last].start]
						if record then className = record.class or className end
					end
					receiverSelf = isMethod
					local openAt = afterComments(last + 1)
					local paramAt = openAt <= tokenCount and texts[openAt] == "("
						and afterComments(openAt + 1) or nil
					if paramAt and paramAt <= tokenCount and texts[paramAt] == "self" then
						receiverSelf = true
					end
				else
					-- The assignment form has no name after `function`: `Class.field = function`.
					local equalsAt = beforeComments(index - 1)
					if equalsAt >= 1 and texts[equalsAt] == "=" then
						local fieldAt = beforeComments(equalsAt - 1)
						local dotAt = fieldAt >= 1 and beforeComments(fieldAt - 1) or nil
						if dotAt and dotAt >= 1 and texts[dotAt] == "."
						and arena[fieldAt].kind == KIND.name then
							local baseAt = beforeComments(dotAt - 1)
							if baseAt >= 1 and arena[baseAt].kind == KIND.name then
								className = classes[texts[baseAt]]
								if className then
									record = byField[className .. "\0" .. texts[fieldAt]]
								end
							end
						end
					end
					local openAt = afterComments(index + 1)
					local paramAt = openAt <= tokenCount and texts[openAt] == "("
						and afterComments(openAt + 1) or nil
					if paramAt and paramAt <= tokenCount and texts[paramAt] == "self" then
						receiverSelf = true
					end
				end
				depth += 1
				frames[#frames + 1] = {
					depth = depth, class = className, record = record,
					receiverSelf = receiverSelf, returns = {}, isUnknown = false,
				}
			elseif written == "if" or written == "for" or written == "while" then
				if written ~= "if" then pendingDo = true end
				depth += 1
			elseif written == "do" then
				if pendingDo then pendingDo = false else depth += 1 end
			elseif written == "repeat" then
				depth += 1
			elseif written == "return" then
				local frame = frames[#frames]
				if frame and frame.record then
					local at = afterComments(index + 1)
					local fields = frame.class and fieldTexts[frame.class] or nil
					---@type string[]?
					local frameReturns
					if frame.receiverSelf and at <= tokenCount and texts[at] == "self" then
						local dotAt = afterComments(at + 1)
						if dotAt <= tokenCount and texts[dotAt] == "." then
							local fieldAt = afterComments(dotAt + 1)
							if fieldAt <= tokenCount and arena[fieldAt].kind == KIND.name then
								local field = fields and fields[texts[fieldAt]] or nil
								local restAt = afterComments(fieldAt + 1)
								local rest = restAt <= tokenCount and texts[restAt] or nil
								local endsHere = rest == nil or rest == "," or rest == ";" or rest == "end"
									or rest == "else" or rest == "elseif" or rest == "until"
									or rest == ")" or rest == "}"
								if field and endsHere then frameReturns = { field } end
							end
						end
					elseif at <= tokenCount and arena[at].kind == KIND.name then
						-- `return merged(self, self.deps)` hands back the helper's written result.
						local callAt = afterComments(at + 1)
						if callAt <= tokenCount and texts[callAt] == "(" then
							frameReturns = localReturns[texts[at]]
						end
					end
					if frameReturns then
						frame.returns[#frame.returns + 1] = frameReturns
					else
						frame.isUnknown = true
					end
				end
			elseif written == "end" or written == "until" then
				depth -= 1
				while #frames > 0 and frames[#frames].depth > depth do
					local frame = frames[#frames]
					frames[#frames] = nil
					finish(frame)
				end
			end
			index += 1
		else
			index += 1
		end
	end
	for _, frame in ipairs(frames) do finish(frame) end
end

--- Every method a file declares, in source order, and every field its writes add to a class.
---@param source string
---@param annotations lye.doc.Annotation[]
---@param tokens lye.lexer.Tokens? the file's tokens, when the caller already read them
---@return lye.WorkspaceMethod[]
function methods.scan(source, annotations, tokens)
	tokens = tokens or lexer.tokenize(source)
	local arena, texts = tokens.arena, tokens.texts
	local tokenCount = tokens.count
	local classes = classOfTable(source, annotations)
	local found = {}
	---@param at integer
	local function afterComments(at)
		while at <= tokenCount do
			local token = arena[at]
			if not token or token.kind ~= KIND.comment then break end
			at += 1
		end
		return at
	end
	for index = 1, tokenCount do
		local token = arena[index]
		if token.kind == KIND.keyword and texts[index] == "function" then
			local first = afterComments(index + 1)
			if first <= tokenCount and arena[first].kind == KIND.name then
				local parts = { texts[first] }
				local last, isMethod = first, false
				while true do
					local separator = afterComments(last + 1)
					local text = separator <= tokenCount and texts[separator]
					if text ~= "." and text ~= ":" then break end
					local nameAt = afterComments(separator + 1)
					if nameAt > tokenCount or arena[nameAt].kind ~= KIND.name then break end
					isMethod = text == ":"
					parts[#parts + 1] = texts[nameAt]
					last = nameAt
				end
				if #parts > 1 then
					local owner = table.concat(parts, ".", 1, #parts - 1)
					local name = parts[#parts]
					-- The names the body's own parameter list declares, in the order the arguments
					-- arrive. An annotation names the type of one of them; it does not say where
					-- that one sits, so the list here is what puts the types in their places.
					local paramNames
					local open = afterComments(last + 1)
					if open <= tokenCount and texts[open] == "(" then
						paramNames = {}
						local depth, expectName = 0, true
						for at = open, tokenCount do
							local text = texts[at]
							if text == "(" then
								depth += 1
							elseif text == ")" then
								depth -= 1
								if depth == 0 then break end
							elseif depth == 1 then
								if expectName and arena[at].kind == KIND.name then
									paramNames[#paramNames + 1] = text
									expectName = false
								elseif expectName and text == "..." then
									paramNames[#paramNames + 1] = "..."
									expectName = false
								elseif text == "," then
									expectName = true
								end
							end
						end
					end
					---@type string?
					local typeText
					---@type { name: string, type: string? }[]?
					local params
					---@type string[]?
					local returns
					---@type { param: string, type: string, negated: boolean }[]?
					local predicates
					---@type string[]
					local generics = {}
					for _, annotation in ipairs(blockOf(source, annotations, token.start)) do
						if annotation.tag == "type" and annotation.type then
							typeText = annotation.type
						elseif annotation.tag == "param" then
							local name = annotation.name
							if name then
								params = params or {}
								params[#params + 1] = { name = name, type = annotation.type }
							end
						elseif annotation.tag == "return" then
							-- `---@return v is -nil` says what the call proves about a parameter
							-- rather than what it returns, exactly as the analyzer reads it.
							local param, rest = (annotation.type or ""):match("^(%w+)%s+is%s+(.+)$")
							if param then
								local negated = rest:sub(1, 1) == "-"
								predicates = predicates or {}
								predicates[#predicates + 1] = {
									param = param,
									type = ((negated and rest:sub(2) or rest):gsub("^%s+", "")),
									negated = negated,
								}
							else
								-- `---@return A a, B b` names several values on one line; the parser keeps
								-- the whole list beside the first, and every one is part of the signature.
								local written = annotation.values
								or (annotation.type and types.splitValues(annotation.type))
								if written then
									returns = returns or {}
									for _, one in ipairs(written) do returns[#returns + 1] = one end
								end
							end
						elseif annotation.tag == "generic" and type(annotation.text) == "string" then
							generics[#generics + 1] = annotation.text
						end
					end
					found[#found + 1] = {
						owner = owner,
						name = name,
						start = arena[last].start,
						stop = arena[last].stop,
						isMethod = isMethod,
						class = classes[owner],
						paramNames = paramNames,
						typeText = typeText,
						params = params,
						returns = returns,
						predicates = predicates,
						generics = generics,
					}
				end
			end
		end
	end
	for _, write in ipairs(scanFields(source, annotations, tokens, classes, found)) do
		found[#found + 1] = write
	end
	inferReturns(source, annotations, tokens, classes, found)
	return found
end

--- The definitions' resolver, built once. A method signature written `ffi.array<T>` names a
--- builtin class, and reading it without the definitions leaves an extern the value it is checked
--- against cannot fit.
---@type fun(text: string): lye.Type?
local preludeResolve

local function definitions()
	if preludeResolve then return preludeResolve end
	local analyzer = require("lye-analyzer")
	local defs = require("lye-defs")
	preludeResolve = doc.classes.resolver(analyzer.prelude(defs))
	return preludeResolve
end

--- The type a method was written with: its own `---@type fun(...)`, or the `@param`/`@return`
--- block above it. A method with neither is a placeholder whose parameters are left to the analysis
--- that reads the file; its result is the one its `return self.field` body gives when the scan
--- could read it, and unknown otherwise.
---@param method lye.WorkspaceMethod
---@param classes table<string, boolean|lye.Type>
---@param elsewhere table<string, boolean|lye.Type>? what the declaring package links into
--- `target/`, so a parameter naming a dependency's class is that class rather than an extern
---@return lye.Type
local function signatureOf(method, classes, elsewhere)
	-- A parameter written with a class's arguments — `beat.Instance<S>` — has to be read as that
	-- class with this method's own variables: the plain map has only the bare name, and handing
	-- the whole spelling to the definitions leaves a name nothing stands for.
	local rawNamespace
	---@type fun(text: string): lye.Type?
	local resolve
	---@param text string
	---@param base string
	---@param argsText string
	local function instantiate(text, base, argsText)
		local baseType = types.asType(classes[base])
			or (elsewhere and types.asType(elsewhere[base]))
		if not baseType then return nil end
		if not baseType:is(TYPE_KIND.class) or baseType:raw() == nil then return nil end
		local namespace = rawNamespace
		if not namespace then
			namespace = {
				classes = setmetatable({}, {
					__index = function(_, name)
						local held = types.asType(classes[name])
							or (elsewhere and types.asType(elsewhere[name]))
						if held then return held:raw() end
						return nil
					end,
				}),
				aliases = {},
			}
			rawNamespace = namespace
		end
		local argTypes = {}
		for index, arg in ipairs(types.splitAt(argsText, 44)) do
			arg = arg:gsub("^%s+", ""):gsub("%s+$", "")
			argTypes[index] = types.parse(arg, resolve) or types.UNKNOWN_TYPE
		end
		local classType = types.classType(baseType:name(), argTypes)
		classType:setRaw(types.asType(baseType:raw()))
		for name, field in pairs(doc.classes.fieldsOf(namespace, text)) do
			local held = types.parse(field.type, resolve) or types.UNKNOWN_TYPE
			if field.optional then held = types.union({ held, types.NIL_TYPE }) end
			local key = name:match("^%[([^%]]+)%]$")
			if key then
				classType:setIndexed(key, nil, held)
			else
				classType:setField(name, held)
			end
		end
		return classType
	end
	---@param text string
	---@return lye.Type?
	resolve = function(text)
		local named = types.asType(classes[text])
		if named then return named end
		if elsewhere then
			local foreign = types.asType(elsewhere[text])
			if foreign then return foreign end
		end
		local base, argsText = text:match("^([%w_%.]+)%s*<(.+)>$")
		if base then
			local instance = instantiate(text, base, argsText)
			if instance then return instance end
		end
		return definitions()(text)
	end
	-- A field a write adds is not a callable: its type is the value the write stores, read here
	-- to the type it was written as. `unknown` is the honest answer for a value the declaration
	-- phase could not name, and an unknown field still exists.
	if method.isField then
		local held = method.typeText and types.parse(method.typeText, resolve)
		if not held then return types.UNKNOWN_TYPE end
		-- A field a write adds is absent until the write runs: the value it is assigned to exists
		-- first, so one built without the field still fits the class. Only `---@field` makes a
		-- field required, and the declaration phase has no such declaration to read here.
		return types.union({ held, types.NIL_TYPE })
	end
	if method.typeText then
		local held = types.parse(method.typeText, resolve)
		if held and held:is(TYPE_KIND.fn) then return held end
	end
	local params = {}
	---@type table<string, integer>
	local positions = {}
	local variadic
	local isVariadic = false
	local names = method.paramNames
	if names ~= nil then
		-- The body says the order the arguments arrive in; a `---@param` only says what one of
		-- them takes. Reading the annotation lines in their own order shifted every argument
		-- whenever a writer (or a merge) put them out of the body's order.
		local byName = {}
		for _, param in ipairs(method.params or {}) do
			if param.name ~= nil and byName[param.name] == nil then byName[param.name] = param end
		end
		for index, name in ipairs(names) do
			local param = byName[name]
			if name == "..." then
				isVariadic = true
				if param and param.type then variadic = types.parse(param.type, resolve) end
			-- `self` in a `:` method is the receiver the colon supplies, not an argument.
			elseif not (method.isMethod and index == 1 and name == "self") then
				params[#params + 1] = param and param.type and types.parse(param.type, resolve)
					or types.ANY_TYPE
				positions[name] = #params
			end
		end
	else
		for _, param in ipairs(method.params or {}) do
			-- `---@param self T` above a `:` method names the receiver the colon already supplies
			-- (`implicitSelf`, below); kept as a parameter, it was counted twice and every argument
			-- was checked one position over.
			if not (method.isMethod and param.name == "self") then
				local held = param.type and types.parse(param.type, resolve) or types.UNKNOWN_TYPE
				if param.name == "..." then
					isVariadic = true
					variadic = held
				else
					params[#params + 1] = held
					if param.name and positions[param.name] == nil then
						positions[param.name] = #params
					end
				end
			end
		end
	end
	local values
	if method.returns and #method.returns > 0 then
		values = {}
		for index, text in ipairs(method.returns) do
			values[index] = types.parse(text, resolve) or types.UNKNOWN_TYPE
		end
	end
	local fn = types.fn(params, (values and values[1]) or types.mutable(), isVariadic, false, variadic)
	if values and #values > 1 then fn:setValues(values) end
	if method.isMethod then fn:setFlag(TYPE_FLAG.IMPLICIT_SELF, true) end
	-- `function A.f(self, x)` spells the receiver as its first parameter. A `:` call fills that
	-- position whatever the receiver's own type is, so the callable says the parameter is there
	-- rather than leaving the call site to guess from whether the receiver fits it.
	if names ~= nil and names[1] == "self" and not method.isMethod then
		fn:setFlag(TYPE_FLAG.RECEIVER, true)
	end
	-- The predicates travel with the callable, with the position of the parameter each names, so a
	-- call through the field in another file narrows what its declaration said it would.
	if method.predicates ~= nil then
		local indexed = {}
		for _, predicate in ipairs(method.predicates) do
			local position = positions[predicate.param]
			if position then
				indexed[#indexed + 1] = {
					param = predicate.param, index = position,
					type = predicate.type, negated = predicate.negated,
				}
			end
		end
		if #indexed > 0 then fn:setPredicates(indexed) end
	end
	-- A generic method's parameters are the class's own variables: `---@generic S` beside a
	-- `---@param which beat.Instance<S>` is what lets a caller bind S from the argument.
	for _, text in ipairs(method.generics or {}) do
		for _, part in ipairs(types.splitAt(text, 44)) do
			part = part:gsub("^%s+", ""):gsub("%s+$", "")
			local marked = part:match("^const%s+") ~= nil
			part = part:gsub("^const%s+", "")
			local colon = part:find(":", 1, true)
			local constraint
			if colon then
				constraint = (part:sub(colon + 1):gsub("^%s+", ""))
				part = (part:sub(1, colon - 1):gsub("%s+$", ""))
			end
			if part ~= "" then
				local generics = fn:generics()
				if not generics then
					generics = {}
					fn:setGenerics(generics)
				end
				generics[part] = true
				if constraint and constraint ~= "" then
					local constraints = fn:constraints()
					if not constraints then
						constraints = {}
						fn:setConstraints(constraints)
					end
					constraints[part] = constraint
				end
				if marked then
					local consts = fn:consts()
					if not consts then
						consts = {}
						fn:setConsts(consts)
					end
					consts[part] = true
				end
			end
		end
	end
	return fn
end
methods.signatureOf = signatureOf

--- Give the classes a method list names as their fields. A method declared with a signature above
--- it is read as that signature; one without one is a placeholder whose parameters are left to the
--- analysis that reads the file, and whose name is enough for another file not to call it missing.
--- Its result is the one a `return self.field` body gives, when the scan read one. A field a write
--- adds is typed by the value the write stores, and two writes to one field are two possible
--- values, as they are for any mutable location.
---@param classes table<string, boolean|lye.Type>
---@param found lye.WorkspaceMethod[]
---@param fromLinks boolean? the methods belong to modules linked into a package's
--- `target/`, not to the batch's own files: a definition module may write a namespace's method
--- as its last name (`function State:…` for `lua.State`) without declaring the table the class
--- is read from. A batch file's own methods are resolved by its own analysis.
---@param elsewhere table<string, boolean|lye.Type>? the declaring package's links, so a
--- parameter or result naming a dependency's class is that class
function methods.add(classes, found, fromLinks, elsewhere)
	for _, method in ipairs(found) do
		local owner = method.class or method.owner
		local classType = types.asType(classes[owner])
		if classType == nil and fromLinks == true and type(owner) == "string" then
			-- `---@class lua.State` beside `function State:heapSnapshot` is the namespaced class's
			-- method: the owner is the class's own last name, and a module-qualified definition
			-- file writes it that way. Attaching it keeps the class's whole surface for a reader
			-- of the dependency.
			local suffix = "." .. owner
			---@type string?
			local bestName
			---@type lye.Type?
			local bestValue
			for name, value in pairs(classes) do
				local candidate = types.asType(value)
				if type(name) == "string" and name:sub(-#suffix) == suffix
				and candidate ~= nil and candidate:kind() == TYPE_KIND.class then
					if bestName == nil or name < bestName then
						bestName, bestValue = name, candidate
					end
				end
			end
			if bestValue then classType = bestValue end
		end
		if classType and classType:is(TYPE_KIND.class) and classType:field(method.name) == nil then
			classType:setField(method.name, signatureOf(method, classes, elsewhere))
		end
	end
end

return methods
