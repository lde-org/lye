--[[
Classes and aliases, as their annotations declare them.

A field keeps the text it was written as; nothing here resolves a type.
]]

local docText = require("lye-doc.text")

local classes = {}

---@alias lye.doc.Visibility
--- | "public"
--- | "private"
--- | "protected"

---@class lye.doc.Alias
---@field params string[] the names it takes, `ArrayOfNumberLike<T>` written `<T>`
---@field body string the type it stands for, read where it is used
---@field defaults table<string, string>? the type a parameter takes when omitted
---@field recursive boolean? whether the body names the alias itself
---@field opaque boolean? a `---@opaque` nominal alias like `NodeId integer`

---@class lye.doc.Field
---@field name string
---@field total boolean? a total index signature's every key is present
---@field type string the declared type, as written, with the class's parameters substituted
---@field optional boolean? the field is one a value may leave out, written `name?`
---@field visibility lye.doc.Visibility
---@field ["const"] boolean? the field is readonly after construction
---@field comment string? the prose written after the type, as `# comment`
---@field deprecated boolean? the field's own `---@deprecated`

---@class lye.doc.Class
---@field consts table<string, boolean>? the parameters that take a value rather than a type
---@field constraints table<string, string>? what each parameter is limited to
---@field defaults table<string, string>? the type a parameter takes when omitted
---@field name string
---@field params string[] type parameters, empty when the class is not generic
---@field parent string? the first parent as written, `Foo<number>` included
---@field parents string[]? every parent as written; a class may extend more than one
---@field fields lye.doc.Field[]
---@field operators table<string, string>? the operators written under it, keyed by the LuaLS name
---@field sealed boolean? a class a plugin declared, whose fields the program does not add to
---@field interface boolean? a `---@interface`: class-shaped but fitted structurally

---@class lye.doc.Namespace
---@field classes table<string, lye.doc.Class>
---@field aliases table<string, lye.doc.Alias>

--- The index of the `>` closing the `<` at `from`, or nil when the angles do not balance.
---@param text string
---@param from integer
local function closeAngle(text, from)
	local depth, quote, template = 0, nil, false
	for index = from, #text do
		local char = text:sub(index, index)
		if template then
			if char == "`" then template = false end
		elseif quote then
			if char == "\\" then index += 1
			elseif char == quote then quote = nil end
		elseif char == "`" then template = true
		elseif char == '"' or char == "'" then quote = char
		elseif char == "<" then
			depth += 1
		elseif char == ">" then
			depth -= 1
			if depth == 0 then return index end
		end
	end
end

--- Split `Foo<A, B>` into its name and arguments. Angles nest, as `Map<K, List<V>>` shows.
---@param text string
---@return string name
---@return string? args
local function splitGeneric(text)
	local openAt = text:find("<", 1, true)
	if not openAt then return text, nil end
	local closeAt = closeAngle(text, openAt)
	if not closeAt then return text, nil end
	return text:sub(1, openAt - 1), text:sub(openAt + 1, closeAt - 1)
end

--- Read a parameter list, as `---@class Box<T: number, V>` and `---@alias X<T> T[]` both write
--- one. A parameter may be limited after a colon, and the name is what comes before it. `const`
--- in front of the name marks a parameter that takes a value — a literal — rather than a type.
---@param text string the text between the angle brackets
---@return string[] names
---@return table<string, string> constraints
---@return table<string, boolean> consts the names that must be given a value
---@return table<string, string> defaults the type a parameter takes when omitted
function classes.readParams(text)
	local names, constraints, consts, defaults = {}, {}, {}, {}
	for _, part in ipairs(classes.splitList(text)) do
		local name = (part:gsub("^%s+", ""):gsub("%s+$", ""))
		local marked = name:match("^const[%s]") ~= nil
		if marked then name = (name:sub(6):gsub("^%s+", "")) end
		local equals = name:find("=", 1, true)
		local default
		if equals then
			default = (name:sub(equals + 1):gsub("^%s+", ""))
			name = (name:sub(1, equals - 1):gsub("%s+$", ""))
		end
		local colon = name:find(":", 1, true)
		if colon then
			constraints[(name:sub(1, colon - 1):gsub("%s+$", ""))] = (name:sub(colon + 1):gsub("^%s+", ""))
			name = (name:sub(1, colon - 1):gsub("%s+$", ""))
		end
		if marked and name ~= "" then consts[name] = true end
		if name ~= "" then
			names[#names + 1] = name
			if default then defaults[name] = default end
		end
	end
	return names, constraints, consts, defaults
end

--- Split a comma-separated list, ignoring commas inside angles or braces.
---@param text string
---@return string[]
function classes.splitList(text)
	local parts = {}
	for _, part in ipairs(docText.splitAt(text, 44)) do
		local trimmed = (part:gsub("^%s+", ""):gsub("%s+$", ""))
		if trimmed ~= "" then parts[#parts + 1] = trimmed end
	end
	return parts
end

--- A `---@class` line: `Name<T, U>: Parent<X>`.
---@param text string
---@return string name
---@return string[] params
---@return string[]? parents
---@return table<string, boolean> consts
---@return table<string, string> constraints
---@return table<string, string> defaults
local function readClass(text)
	-- The colon that names a parent is the one outside the parameters. `Box<T: number>` has one
	-- inside them, so splitting at the first colon would name the class `Box<T`.
	local depth, colonAt = 0, nil
	for index = 1, #text do
		local char = text:sub(index, index)
		if char == "<" then
			depth += 1
		elseif char == ">" then
			depth -= 1
		elseif char == ":" and depth == 0 then
			colonAt = index
			break
		end
	end
	local head, parent = text, nil
	if colonAt then head, parent = text:sub(1, colonAt - 1), text:sub(colonAt + 1) end
	local name, args = splitGeneric((head:gsub("%s+$", "")))
	local params, consts, constraints, defaults = {}, {}, {}, {}
	if args then params, constraints, consts, defaults = classes.readParams(args) end
	-- `A: B, C` extends both: the parents are the list a comma splits at top level, so a
	-- `Foo<A, B>` parent keeps its own arguments together.
	local parents
	if parent then
		parents = classes.splitList(parent)
		if #parents == 0 then parents = nil end
	end
	return (name:gsub("%s+$", "")), params, parents, consts, constraints, defaults
end

--- The parameters and the body of an `---@alias`: `<T: number> T[]` is `T` and `T[]`.
---@param text string
---@return string[] params
---@return string body
---@return table<string, boolean> consts
---@return table<string, string> constraints
---@return table<string, string> defaults
local function readAlias(text)
	local trimmed = text:gsub("^%s+", "")
	local params, constraints, consts, defaults, body = {}, {}, {}, {}, trimmed
	if trimmed:sub(1, 1) == "<" then
		local closeAt = closeAngle(trimmed, 1)
		if closeAt then
			params, constraints, consts, defaults = classes.readParams(trimmed:sub(2, closeAt - 1))
			body = (trimmed:sub(closeAt + 1):gsub("^%s+", ""))
		end
	end
	-- LuaLS's definition templates mark the first alias member with `|>`: the `>` is a default
	-- marker, not part of the literal. The comments after members are prose, not values.
	body = body:gsub("%s*#[^|]*", ""):gsub("|>%s*", "|"):gsub("|%+%s*", "|")
		:gsub("^>%s*", ""):gsub("^%+%s*", "")
	return params, body, consts, constraints, defaults
end

--- The words a member's visibility is written with, as the type each names.
---@type table<string, lye.doc.Visibility>
local VISIBILITIES = { private = "private", protected = "protected", public = "public" }

--- A `---@field` line: `---@field [visibility] name[?] type`.
---@param annotation lye.doc.Annotation
---@param fallback lye.doc.Visibility
---@return lye.doc.Field?
local function readField(annotation, fallback)
	local name = annotation.name
	if not name then return nil end

	-- The inline form: `---@field private name type`, where the tag's own name slot holds the
	-- visibility and the field's name moves into the type text. The doc reader splits the common
	-- spelling, and this keeps a hand-built annotation working the same way.
	local inline = VISIBILITIES[name]
	local visibility = inline or annotation.visibility or fallback
	local typeText = annotation.type or "any"
	if inline then
		local rest = typeText
		local realName, remaining = rest:match("^([%w_%.%-]+)(.*)$")
		if type(realName) ~= "string" or type(remaining) ~= "string" then return nil end
		name, typeText = realName, (remaining:gsub("^%s+", ""))
		-- `---@field private data table<K, V>` carries the rest in the tag's text, which is where
		-- the doc reader keeps a field's type when it stopped at the first word.
		if typeText == "" then
			local after = (annotation.text or ""):match("^private%s+[%w_%.%-]+%s+(.*)$")
			typeText = after and (after:gsub("%s+$", "")) or "any"
		end
	end

	-- `---@field x? number` marks the field optional, which is what `?` means on the type: it is
	-- nil as well as what it says. Recorded here rather than appended to the text, because a
	-- function type ends in its own return: `__add? fun(a: T, b: T): T` would otherwise read as a
	-- function returning `T?`, which is a different thing entirely.
	local optional = false
	if name:sub(-1) == "?" then
		name = name:sub(1, -2)
		optional = true
	elseif typeText:sub(1, 1) == "?" then
		typeText = (typeText:sub(2):gsub("^%s+", ""))
		optional = true
	end

	return { name = name, type = typeText, optional = optional, visibility = visibility,
		const = annotation.const or nil, comment = annotation.comment }
end

--- A class or alias name without the marker an annotation may carry: `ffi.cdata*` is the class
--- `ffi.cdata`, and `file*` the class `file`. The marker says how a name is used rather than what it
--- is called, so a name written with it in one place and without it in another has to be one type —
--- which is how `ffi.gc` came to reject the very cdata it had been handed.
---@param name string
local function bareName(name)
	-- Most names carry no marker at all: `gsub` builds a fresh string even when it changes
	-- nothing, and this is asked for every class and alias name read.
	if name:byte(-1) ~= 42 then return name end
	return (name:gsub("%s*%*$", ""))
end

--- Read the classes and aliases a file declares.
---@param file lye.doc.File
---@return lye.doc.Namespace
function classes.read(file)
	---@type lye.doc.Namespace
	local namespace = { classes = {}, aliases = {} }
	---@type lye.doc.Class?
	local current
	---@type lye.doc.Visibility
	local visibility = "public"
	-- A `---@deprecated` marks the declaration below it rather than naming anything itself, so it
	-- is held here until that declaration is read.
	local pendingDeprecated = false
	-- An enum block may have aliases between its declarations, and those end `current`. The class
	-- that owns the enums is still the last class declared in the file.
	---@type lye.doc.Class?
	local enumOwner

	for _, annotation in ipairs(file.annotations) do
		if annotation.tag == "class" then
			-- The annotation reader already split the name from its parameters and parent, and
			-- dropped the prose that follows a class header; reading `annotation.text` again
			-- would put that prose in the name. The marker after a name — `file*` — is part of
			-- the spelling and the reader leaves it out of `name`, so it is read back from the
			-- text beside the parsed parameters.
			local header
			if annotation.name then
				local text = annotation.text or ""
				-- The marker follows the name itself, which may be preceded by a class
				-- modifier (`---@class (exact) file*`).
				local searchFrom = 1
				if annotation.classModifier then
					local close = text:find(")", 1, true)
					if close then searchFrom = close + 1 end
				end
				local at = text:find(annotation.name, searchFrom, true)
				local marker = at and text:sub(at + #annotation.name):match("^(%*+)") or ""
				header = annotation.name .. marker .. (annotation.type or "")
			else
				header = annotation.text or ""
			end
			local name, params, parents, consts, constraints, defaults = readClass(header)
			local key = bareName(name)
			local previous = namespace.classes[key]
			if previous then
				-- A class declared again augments it: LuaLS-style files add fields in a second
				-- block, and replacing the first declaration dropped everything it said. The
				-- fields already read stay; the new header fills what the first left out and
				-- unions the parents.
				if annotation.interface then previous.interface = true end
				if #params > 0 then previous.params = params end
				if parents then
					local mergedParents, seen = {}, {}
					for _, parent in ipairs(previous.parents or {}) do
						mergedParents[#mergedParents + 1] = parent
						seen[parent] = true
					end
					-- `previous.parent` is the first parent a single-parent header wrote.
					if previous.parent and not seen[previous.parent] then
						mergedParents[#mergedParents + 1] = previous.parent
						seen[previous.parent] = true
					end
					for _, parent in ipairs(parents) do
						if not seen[parent] then
							mergedParents[#mergedParents + 1] = parent
							seen[parent] = true
						end
					end
					previous.parents = mergedParents
					previous.parent = mergedParents[1]
				end
				local previousConsts = previous.consts or {}
				for name_, value in pairs(consts) do
					if previousConsts[name_] == nil then previousConsts[name_] = value end
				end
				previous.consts = previousConsts
				local previousConstraints = previous.constraints or {}
				for name_, value in pairs(constraints) do
					if previousConstraints[name_] == nil then previousConstraints[name_] = value end
				end
				previous.constraints = previousConstraints
				local previousDefaults = previous.defaults or {}
				for name_, value in pairs(defaults) do
					if previousDefaults[name_] == nil then previousDefaults[name_] = value end
				end
				previous.defaults = previousDefaults
				current = previous
			else
				---@type lye.doc.Class
				local created = {
					name = name, params = params, parents = parents,
					parent = parents and parents[1] or nil,
					fields = {}, consts = consts, constraints = constraints, defaults = defaults,
					interface = annotation.interface or nil,
				}
				current = created
				namespace.classes[key] = created
			end
			enumOwner = current
			visibility = "public"
			pendingDeprecated = false
		elseif annotation.tag == "deprecated" then
			pendingDeprecated = true
		elseif annotation.tag == "operator" then
			-- `---@operator add(number): number` is a callable of the class, written as a
			-- signature without the `fun` a type needs; the resolver adds that word back.
			if current then
				local heldCurrent = current
				local name, signature = (annotation.text or ""):match("^([%w_]+)%s*(.*)$")
				if name and signature and signature ~= "" then
					---@type table<string, string>
					local operators = heldCurrent.operators or {}
					operators[name] = signature
					heldCurrent.operators = operators
				end
			end
		elseif annotation.tag == "field" then
			if current then
				-- `---@field [integer] T` is an index signature rather than a field: what a value
				-- indexed with that kind of key gives. The name slot holds a bracket, which the
				-- field reader has no name for, so it is read from the body and kept under the
				-- bracketed name for the resolver to recognise. A bracket around one quoted string
				-- is a field whose name cannot be written plainly — `---@field ["end"] T` names
				-- `end`, and reading `v["end"]` has to find it as that field — so the quotes are
				-- the name, not a key type.
				local key, bang, held = (annotation.text or ""):match("^%s*%[([^%]]+)%]%s*(!?)%s*(.+)$")
				local total = (bang == "!" or annotation.total == true) or nil
				if key then
					local quoted = key:match('^%s*"(.*)"%s*$') or key:match("^%s*'(.*)'%s*$")
					if quoted then
						current.fields[#current.fields + 1] = {
							name = quoted, type = held, visibility = visibility,
							const = annotation.const or nil,
							deprecated = pendingDeprecated or nil,
						}
					else
						current.fields[#current.fields + 1] = {
							name = "[" .. (key:gsub("%s+$", "")) .. "]", type = held, visibility = visibility,
							const = annotation.const or nil, total = total,
						}
					end
				else
					local field = readField(annotation, visibility)
					if field then
						if pendingDeprecated then field.deprecated = true end
						current.fields[#current.fields + 1] = field
					end
				end
				pendingDeprecated = false
			end
		elseif annotation.tag == "private" or annotation.tag == "protected" or annotation.tag == "public" then
			visibility = VISIBILITIES[annotation.tag] or visibility
		elseif annotation.tag == "enum" then
			-- `---@enum vk.Format` names the table a class holds under its last part: `vk.RawEnums`
			-- has a `Format` table, and the enum itself is a number for annotations. The concrete
			-- members are read from the table at runtime, so a string index signature is the honest
			-- shape for `Format.R8G8...` rather than an invented list of names.
			local written = annotation.name or (annotation.text or ""):match("^%s*([%w_%.%-]+)")
			if written then
				local name = bareName(written)
				local field = name:match("([^%.]+)$")
				local owner = current or enumOwner
				if owner and field then
					owner.fields[#owner.fields + 1] = {
						name = field, type = "table<string, number>", visibility = visibility,
					}
				end
				namespace.aliases[name] = { params = {}, body = "number", consts = {}, constraints = {}, defaults = {} }
			end
		elseif annotation.tag == "alias" or annotation.tag == "opaque" then
			-- `---@alias ArrayOfNumberLike<T: number> T[]`: the doc reader hands the parameters over
			-- in the type text, ahead of the body, and both are kept as written. The body is not
			-- resolved here: it may name a class the file declares further down, and a parameter
			-- only means something once an argument is given.
			if annotation.name then
				-- The marker after a name is not part of the body: `---@alias ffi.ct* ffi.ctype*|...`
				-- splits the name off at the star and leaves the star in front of the text that
				-- follows, which read as a first member of `*`.
				local written = (annotation.type or "any"):gsub("^%s*%*%s*", "")
				local params, body, consts, constraints, defaults = readAlias(written)
				namespace.aliases[bareName(annotation.name)] = {
					params = params, body = body, consts = consts, constraints = constraints,
					defaults = defaults, opaque = annotation.tag == "opaque" or nil,
				}
			end
			current = nil
		elseif annotation.tag ~= "meta" and annotation.tag ~= "version" and annotation.tag ~= "see" then
			-- A class owns the fields written under it, and nothing past the next declaration.
			if annotation.tag == "param" or annotation.tag == "return" or annotation.tag == "type" then
				current = nil
				-- A declaration ends the class block the enums above it belonged to. The last
				-- class is only the owner while its block is still open, or an enum later in the
				-- file adds its table as a field of a class that never had one.
				enumOwner = nil
			end
			visibility = "public"
		end
	end
	return namespace
end

return classes
