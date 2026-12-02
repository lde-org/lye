--[[
Classes and aliases, as their annotations declare them.

A field keeps the text it was written as; nothing here resolves a type.
]]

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

---@class lye.doc.Field
---@field name string
---@field type string the declared type, as written, with the class's parameters substituted
---@field optional boolean? the field is one a value may leave out, written `name?`
---@field visibility lye.doc.Visibility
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

---@class lye.doc.Namespace
---@field classes table<string, lye.doc.Class>
---@field aliases table<string, lye.doc.Alias>
---@field built table<string, lye.Type>? each spelling built once, so a class is one table
---@field builtByBare table<string, lye.Type[]>? the class types built for each bare name
---@field builtVersion integer? how many types have been put in `built`
---@field canonical table<string, lye.Type>? the first class built for each name and arguments
---@field canonicalVersion integer? the `builtVersion` that map was made from
---@field canonicalizedVersion integer? the `builtVersion` the built types were last canonicalized at
---@field evolved table<string, table<string, lye.Type>>? fields a method added, by class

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
	local types = require("lye-doc.type")
	local parts = {}
	for _, part in ipairs(types.splitAt(text, 44)) do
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
	-- marker, not part of the literal. Keeping it made `openmode` start with a member named
	-- `>"r"`, so `io.open(path, "r")` was rejected while every later mode worked. The comments
	-- after members are prose, not part of the values.
	body = body:gsub("%s*#[^|]*", ""):gsub("|>%s*", "|"):gsub("^>%s*", "")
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
		---@cast name string
		---@cast typeText string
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
		comment = annotation.comment }
end

--- Replace each parameter name in a type's text with the argument written for it, so a field read
--- through `Foo<number>` says number where `Foo<T>` said T. An argument that is an expression of
--- literals is folded first, so substituting it keeps the value it stands for.
---@param text string
---@param params string[]
---@param args string[]
local function substitute(text, params, args)
	if #params == 0 then return text end
	local out = text
	local docTypes = require("lye-doc.type")
	for index, param in ipairs(params) do
		-- An argument written as arithmetic or as concatenation is folded before it goes in, so
		-- the value it stands for survives the substitution rather than its precedence.
		local replacement = args[index] and (docTypes.foldToText(args[index]) or args[index]) or "unknown"
		-- A frontier on either side, so `T` does not rewrite the T inside `Table`.
		out = out:gsub("%f[%w_](" .. param .. ")%f[^%w_]", replacement)
	end
	return out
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

--- Record a class type in the namespace. `builtVersion` tells a reader of `built` when the table
--- has changed, so the canonical map and the field pass are not rebuilt for every method of a
--- document that has not built anything since. The bare name indexes the instances of one class:
--- a method is put on each of them, and walking every type the document built for each method was
--- the cost that grew with the square of the document.
---@param namespace lye.doc.Namespace
---@param classType lye.Type
local function noteBuiltType(namespace, classType)
	namespace.builtVersion = (namespace.builtVersion or 0) + 1
	local name = classType:name()
	if not name then return end
	local byBare = namespace.builtByBare
	if not byBare then
		byBare = {}
		namespace.builtByBare = byBare
	end
	local bare = bareName(name)
	local list = byBare[bare]
	if not list then
		list = {}
		byBare[bare] = list
	end
	list[#list + 1] = classType
end

--- The class a name refers to, with whatever arguments were written.
---@param namespace lye.doc.Namespace
---@param text string
---@return lye.doc.Class? found
---@return string[] args
function classes.resolve(namespace, text)
	local name, argsText = splitGeneric(text)

	local found = namespace.classes[bareName(name)]
	if not found then
		-- The annotation promises the arguments too, and a caller reads them only past the
		-- check above: nothing was written to split, so there are none.
		return nil, {}
	end

	-- A name written without arguments — `Vec` rather than `Vec<number>` — has none to split:
	-- `splitGeneric` gives nil, and splitting that raised on every class read without parameters.
	return found, argsText and classes.splitList(argsText) or {}
end

--- Fill `fields` with a class's own fields and, first, its parents': a child's field written
--- later replaces the parent's. Module level rather than a closure of `fieldsOf`: one made per
--- read was a trace abort every time a class was looked up.
---@param namespace lye.doc.Namespace
---@param fields table<string, lye.doc.Field>
---@param class lye.doc.Class
---@param args string[]
local function collectFields(namespace, fields, class, args)
	for _, written in ipairs(class.parents or (class.parent and { class.parent }) or {}) do
		local parentClass, parentArgs = classes.resolve(namespace, substitute(written, class.params, args))
		if parentClass then collectFields(namespace, fields, parentClass, parentArgs) end
	end
	for _, field in ipairs(class.fields) do
		fields[field.name] = {
			name = field.name,
			type = substitute(field.type, class.params, args),
			optional = field.optional,
			visibility = field.visibility,
			deprecated = field.deprecated,
		}
	end
end

--- The fields a class has, its parents' included. A parameter is substituted with the argument
--- its reader supplied, or with `unknown` when the reader supplied none: `Foo` means
--- `Foo<unknown>`, so a generic class is usable before anyone says what it holds.
---@param namespace lye.doc.Namespace
---@param text string the class as written, `Foo<number>` included
---@return table<string, lye.doc.Field> fields
function classes.fieldsOf(namespace, text)
	local found, args = classes.resolve(namespace, text)
	if not found then return {} end
	-- A name written without arguments takes the parameters' defaults: `Box` is `Box<T = string>`
	-- when the class says so, and the fields hold the default rather than an unknown.
	if found.defaults then
		for index, param in ipairs(found.params) do
			if args[index] == nil and found.defaults[param] then args[index] = found.defaults[param] end
		end
	end

	local fields = {}
	collectFields(namespace, fields, found, args)
	return fields
end

--- A function that turns written type text into a type, resolving class names and aliases.
--- Class fields are resolved once, here, so the type system never has to know about annotations.
---@param namespace lye.doc.Namespace
---@param elsewhere table<string, lye.Type|boolean>? what another file's names stand for, which the caller is the one that can say
---@return fun(text: string): lye.Type?
function classes.resolver(namespace, elsewhere)
	local types = require("lye-doc.type")
	local active = {}
	local aliasDepth = 0
	-- A class grows as its methods are declared, so what a method adds is remembered on the
	-- namespace and merged into every variant of that class, including the ones already built.
	namespace.evolved = namespace.evolved or {}
	namespace.built = namespace.built or {}
	local evolved, built = namespace.evolved, namespace.built

	-- A class another file declares is held as the type it was built as, with the declaration it
	-- came from kept beside it: a generic parent written in one file — `---@class Page: Base<S>`
	-- — has to be read again with this file's arguments, and the type alone has no parameters
	-- left to substitute. The namespace answers a foreign name with that declaration, so a
	-- parent's fields are read here exactly as they would be in the file that declares them.
	local foreignNamespace
	local function foreignClasses(name)
		if not elsewhere then return nil end
		local held = elsewhere[name]
		if types.isType(held) and held:kind() == types.KIND.class then return held:raw() end
	end
	local function classesOfElsewhere()
		if foreignNamespace then return foreignNamespace end
		foreignNamespace = {
			classes = setmetatable({}, { __index = function(_, name) return foreignClasses(name) end }),
			aliases = {},
		}
		return foreignNamespace
	end

	---@param text string
	---@return lye.Type?
	local function resolve(text)
		local found, args = classes.resolve(namespace, text)
		-- A field's type is text until here too, so a name this file does not declare has to be
		-- answered the same way one written in the file would be: `---@field value lye.Type`
		-- in a file that never declares it reads as that type rather than as a bare name, which
		-- is what lets the two compare equal.
		if not found then
			-- A generic name written with arguments — `beat.Page<State>` — is not the bare name
			-- the other file declared, so the declaration is read again with these arguments.
			local base, argsText = splitGeneric(text)
			local foreignBase = elsewhere and elsewhere[base]
			if argsText and types.isType(foreignBase) and foreignBase:kind() == types.KIND.class
			and foreignBase:raw() ~= nil then
				if built[text] then return built[text] end
				local argTypes = {}
				for index, arg in ipairs(classes.splitList(argsText)) do
					argTypes[index] = types.parse(arg, resolve) or types.UNKNOWN_TYPE
				end
				local classType = types.classType(foreignBase:name(), argTypes)
				classType:setRaw(foreignBase:raw())
				classType:setFlag(types.FLAG.FROM_DOCUMENT, false)
				built[text] = classType
				noteBuiltType(namespace, classType)
				for name, field in pairs(classes.fieldsOf(classesOfElsewhere(), text)) do
					---@cast name string
					---@cast field lye.doc.Field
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
			-- `elsewhere` also carries flags for the same names, so the value is read as a type
			-- here rather than narrowed by a predicate: a flag is not a type this can answer.
			local foreign = types.asType(elsewhere and elsewhere[text])
			if foreign then return foreign end
		end
		if found then
			if built[text] then return built[text] end

			local argTypes = {}
			for index, param in ipairs(found.params or {}) do
				local argText = args[index] or (found.defaults and found.defaults[param])
				argTypes[index] = argText and (types.parse(argText, resolve) or types.UNKNOWN_TYPE)
				or types.UNKNOWN_TYPE
			end
			-- Built once per spelling, so a class type is the same table every time it is read
			-- and a method declared later can reach it. It goes into `built` before its fields
			-- are read: a class that reaches itself — a tree holding its children, a class
			-- extending itself through a parent — finds the type being built rather than an
			-- unresolved name, and the cycle ends because there is nothing left to build.
			local classType = types.classType(found.name, argTypes)
			classType:setRaw(found)
			-- A class declared by this document's own annotations is checked for a missing method;
			-- one that comes from a package or a definition may have methods the index never saw.
			local isOwn = rawget(namespace.classes, found.name) ~= nil
				or rawget(namespace.classes, bareName(found.name)) ~= nil
			classType:setFlag(types.FLAG.FROM_DOCUMENT, isOwn)
			built[text] = classType
			noteBuiltType(namespace, classType)
			for name, field in pairs(classes.fieldsOf(namespace, text)) do
				---@cast name string
				---@cast field lye.doc.Field
				local held = types.parse(field.type, resolve) or types.UNKNOWN_TYPE
				-- A field a value may leave out is nil as well as what it says, which is what the
				-- `?` means: reading it gives the type or nil.
				if field.optional then held = types.union({ held, types.NIL_TYPE }) end
				-- A deprecated field has to be recognisable from the class it belongs to: its type
				-- is shared — `number` is one type — so the marker cannot live on the type itself.
				if field.deprecated then
					local marked = classType:deprecatedFields() or {}
					marked[name] = true
					classType:setDeprecatedFields(marked)
				end
				local key = name:match("^%[([^%]]+)%]$")
				if key then
					-- An index signature, kept where a read with a computed key can find it.
					classType:setIndexed(key, nil, held)
				else
					classType:setField(name, held)
					local visibility = classType:visibility() or {}
					visibility[name] = field.visibility
					classType:setVisibility(visibility)
				end
			end
			-- The operators the class writes are callables of their own, keyed by the LuaLS name:
			-- `add(number): number` is what `a + 1` runs, and reading `+` asks for `add`.
			local written = found.operators
			if written then
				for operator, signature in pairs(written) do
					local shape = types.parse("fun" .. signature, resolve)
					if shape and shape:kind() == types.KIND.fn then
						local operators = classType:operators() or {}
						operators[operator] = shape
						classType:setOperators(operators)
					end
				end
			end
			---@type table<string, lye.Type>?
			local methods = found.name
				and (evolved[found.name] or evolved[bareName(found.name)]) or nil
			-- A method declared on a generic class is written in the class's own parameters:
			-- `function Box:get() return self.value end` hands back `T`, and which `T` is what the
			-- arguments of the class say. Each method is one type shared by every instance, so the
			-- substitution makes a fresh callable rather than rewriting it.
			---@type table<string, lye.Type>?
			local methodBindings
			if #found.params > 0 then
				methodBindings = {}
				for index, param in ipairs(found.params) do
					methodBindings[param] = argTypes[index] or types.UNKNOWN_TYPE
				end
			end
			for name, field in pairs(methods or {}) do
				local bindings = methodBindings
				-- A method that declares its own variables shadows the class's: `Box<T>` with
				-- `---@generic T` on `Box.new` has a constructor variable of its own, and binding
				-- it to the class's argument would make every call return the box the class table
				-- happens to be written under rather than the one the caller is building.
				if bindings and field:kind() == types.KIND.fn then
					local generics = field:generics()
					if type(generics) == "table" then
						---@type table<string, boolean>?
						local shadowed
						for param in pairs(generics) do
							if type(param) == "string" and bindings[param] then
								shadowed = shadowed or {}
								shadowed[param] = true
							end
						end
						if shadowed then
							---@type table<string, lye.Type>
							local kept = {}
							for param, held in pairs(bindings) do
								if not shadowed[param] then kept[param] = held end
							end
							bindings = kept
						end
					end
				end
				classType:setField(name, bindings
					and types.substitute(field, bindings) or field)
			end
			for _, written in ipairs(found.parents or (found.parent and { found.parent }) or {}) do
				local parentText = substitute(written, found.params, args)
				-- A parent may be a class name or a shape written where the class is: the
				-- generic `App<Extra>: Extra` has an object literal for a parent, which the class
				-- resolver has no name to find. Read it as a type where the name fails.
				local parentType = resolve(parentText) or types.parse(parentText, resolve)
				if parentType then
					classType:setParentAt(classType:parentCount() + 1, parentType)
					-- A parent's fields are this class's too. A parent declared in another module may
					-- not be in the reader's own scope when a field is read, so the inherited shape
					-- is part of what this class says by itself.
					-- A generic parent is often a shape rather than a named class: `App<Extra>: Extra`
					-- says the instance is also whatever the caller passed, and that may be an
					-- object literal holding the app's own state.
					local parentKind = parentType:kind()
					if parentKind == types.KIND.class or parentKind == types.KIND.object then
						for index = 1, parentType:fieldCount() do
							local field, held = parentType:fieldAt(index)
							if classType:field(field) == nil then classType:setField(field, held) end
						end
						local indexed = parentType:indexed()
						if indexed and not classType:indexed() then
							classType:setIndexed(indexed.key, indexed.keyType, indexed.type)
						end
					end
				end
			end
			return classType
		end

		-- An alias is read where it is used, not where it is written: `ArrayOfNumberLike<Point>`
		-- substitutes its argument into the body, and the body may name anything the file
		-- declares, however far below the alias.
		local aliasName, argsText = splitGeneric(text)
		aliasName = (aliasName:gsub("%s+$", ""))
		local alias = namespace.aliases[bareName(aliasName)]
		local recursive = alias and alias.recursive
		if alias and recursive == nil then
			recursive = alias.body:find("%f[%w_]" .. aliasName .. "%f[^%w_]") ~= nil
			alias.recursive = recursive
		end
		-- Recursion is keyed by the spelling, not the alias name: `Length<Cons<...>>` and the
		-- `Length<tail>` its body reads are different applications, and stopping at the name made
		-- every recursive computation an unknown. The exact spelling still sees its placeholder.
		if alias and aliasDepth < 512 and not active[text] then
			if built[text] then return built[text] end
			-- A body may name the alias being read: `---@alias Tree { children: Tree[] }` is how a
			-- recursive shape is written. A placeholder is what the body sees while it is being
			-- read; once the body has settled, the placeholder is promoted in place, so every
			-- reference the body made to the alias is the alias itself rather than `any`.
			local placeholder = types.mutable()
			built[text] = placeholder
			namespace.builtVersion = (namespace.builtVersion or 0) + 1
			active[text] = placeholder
			aliasDepth += 1
			local body = alias.body
			if #alias.params > 0 then
				local written = argsText and classes.splitList(argsText) or {}
				local effective = {}
				for index, param in ipairs(alias.params) do
					local argText = written[index] or (alias.defaults and alias.defaults[param]) or "unknown"
					-- An argument read as a type is one table, not the spelling that made it:
					-- `SetTable<..., 1>` passed through a recursive alias as text grew on every
					-- step, while its value is a small table. Substituting the rendering keeps a
					-- recursive computation from carrying its whole history in its text.
					if recursive then
						local evaluated = types.parse(argText, resolve)
						argText = evaluated and types.display(evaluated) or argText
					end
					effective[index] = argText
				end
				body = substitute(body, alias.params, effective)
			end
			local resolved = types.parse(body, resolve)
			aliasDepth -= 1
			active[text] = nil
			-- The body is built once per spelling, the way a class is: an alias named by a hundred
			-- signatures is one type, and reading it again is a tree per read. `Foo<number>` and
			-- `Foo<string>` are two spellings and two types, which is what the arguments say.
			if resolved and placeholder:kind() == types.KIND.unknown and not types.isMutable(resolved) then
				types.promote(placeholder, resolved)
			end
			-- A name is what a reader of a type error should see. The body of `lye.Type`
			-- is a union of a dozen object shapes; printing that union verbatim turned one
			-- parameter into a screenful of structure. The alias keeps its name and the display
			-- uses it, while the type system still works with the body.
			local named = built[text]
			-- Only a wide union needs the name in preference to its structure. Small aliases
			-- stay useful as the shape they write, which is what the doc tests and a reader
			-- comparing types expect.
			local wide = types.isType(named) and named:kind() == types.KIND.union and named:memberCount() > 4
			if wide
			and named ~= types.NUMBER and named ~= types.STRING and named ~= types.BOOLEAN
			and named ~= types.NIL_TYPE and named ~= types.TABLE and named ~= types.VOID
			and named ~= types.NEVER and named ~= types.UNKNOWN_TYPE and named ~= types.ANY_TYPE
			and not named:aliasName() then
				named:setAliasName(text)
			end
			return built[text]
		end
		-- Reading the body of an alias that names itself: the placeholder the outer read is
		-- holding, so the alias can contain itself. A class may do the same because it is *named*
		-- — reading a field of it stops at the name — and an alias has no name to stop at.
		if active[aliasName] then return active[aliasName] end
	end
	return resolve
end

--- Declare a method on a class, as `function Foo:bar()` does. Every variant of that class picks
--- it up, including the ones already built, so a `Foo` read before the method still has it. The
--- state lives on the namespace because a resolver is a function, and a function cannot be given
--- fields.
---@param namespace lye.doc.Namespace
---@param className string
---@param field string
---@param method lye.Type
function classes.evolve(namespace, className, field, method)
	namespace.evolved = namespace.evolved or {}
	namespace.built = namespace.built or {}
	-- A class may be written with the marker that says how a name is used (`file*`) while the
	-- method is declared against the name without it (`function file:read`), or the other way
	-- round. The resolver builds the class type under the written name, so both spellings have to
	-- reach the same method table; storing only one left every `file:read` invisible.
	local bare = bareName(className)
	local fields = namespace.evolved[bare]
	if not fields then
		fields = {}
		namespace.evolved[bare] = fields
	end
	if className ~= bare then namespace.evolved[className] = fields end
	fields[field] = method
	-- A method written on a generic class is written in that class's parameters. A class type
	-- built before the method was declared already had its fields built, so the method added now
	-- has to be substituted with that instance's arguments rather than stored as the raw `T`.
	local types = require("lye-doc.type")
	local declared = namespace.classes[bare] or namespace.classes[className]
	local params = declared and declared.params or {}

	-- Substitution builds fresh class types, and a method's result must be the class type the
	-- document already has: the fresh copy does not receive the methods declared after it, which
	-- left `option():short():number()` with an option whose `number` was declared later. A class
	-- type is keyed by its name and arguments, and the first built one is the canonical table.
	---@param classType lye.Type
	local function classKey(classType)
		if classType:kind() ~= types.KIND.class then return nil end
		local name = classType:name()
		if not name then return nil end
		local argCount = classType:argCount()
		if argCount == 0 then return name .. "<>" end
		local args = {}
		for index = 1, argCount do args[index] = types.display(classType:argAt(index)) end
		return name .. "<" .. table.concat(args, ",") .. ">"
	end
	---@type table<string, lye.Type>
	local builtTypes = namespace.built or {}
	-- The map is a function of what has been built; methods are evolved many times per document,
	-- and rebuilding it for each method walked every built type each time.
	local version = namespace.builtVersion or 0
	---@type table<string, lye.Type>
	local canonical
	local cachedCanonical = namespace.canonical
	if cachedCanonical ~= nil and namespace.canonicalVersion == version then
		canonical = cachedCanonical
	else
		canonical = {}
		for _, classType in pairs(builtTypes) do
			if classType:kind() == types.KIND.class and classType:name() then
				local key = classKey(classType)
				if key and not canonical[key] then canonical[key] = classType end
			end
		end
		namespace.canonical, namespace.canonicalVersion = canonical, version
	end
	---@param held lye.Type?
	---@param seen table<lye.Type, boolean>
	local function canonicalize(held, seen)
		if not held then return held end
		if held:kind() == types.KIND.class then
			local key = classKey(held)
			return key and canonical[key] or held
		end
		if seen[held] then return held end
		seen[held] = true
		if held:kind() == types.KIND.fn then
			for index = 1, held:paramCount() do
				local param = canonicalize(held:paramAt(index), seen)
				if param then held:setParam(index, param) end
			end
			held:setReturns(canonicalize(held:returns(), seen))
			held:setVariadic(canonicalize(held:variadic(), seen))
			for index = 1, held:valueCount() do
				local value = canonicalize(held:valueAt(index), seen)
				if value then held:setValueAt(index, value) end
			end
		elseif held:kind() == types.KIND.union or held:kind() == types.KIND.intersection then
			for index = 1, held:memberCount() do
				local member = canonicalize(held:memberAt(index), seen)
				if member then held:setMember(index, member) end
			end
		elseif held:kind() == types.KIND.array then
			held:setElement(canonicalize(held:element(), seen))
		end
		return held
	end

	-- Every instance of this class takes the method; the bare name lists them, so a method of one
	-- class does not walk the types every other class built.
	local sameBare = namespace.builtByBare and namespace.builtByBare[bare]
	if not sameBare then return end
	for _, classType in ipairs(sameBare) do
		if classType:name() then
			---@type table<string, lye.Type>?
			local bindings
			if #params > 0 then
				bindings = {}
				for index, param in ipairs(params) do
					bindings[param] = classType:argAt(index) or types.UNKNOWN_TYPE
				end
				-- A method may declare a variable with the class's name; that one is the method's,
				-- not the instance's.
				local methodGenerics = method:kind() == types.KIND.fn and method:generics() or nil
				if methodGenerics then
					for param in pairs(methodGenerics) do bindings[param] = nil end
				end
			end
			classType:setField(field, bindings
				and canonicalize(types.substitute(method, bindings), {}) or method)
		end
	end
end

--- Read the classes and aliases a file declares.
---@param file lye.doc.File
---@return lye.doc.Namespace
function classes.read(file)
	local namespace = { classes = {}, aliases = {} }
	local current
	---@type lye.doc.Visibility
	local visibility = "public"
	-- A `---@deprecated` marks the declaration below it rather than naming anything itself, so it
	-- is held here until that declaration is read.
	local pendingDeprecated = false
	-- An enum block may have aliases between its declarations, and those end `current`. The class
	-- that owns the enums is still the last class declared in the file.
	local enumOwner

	for _, annotation in ipairs(file.annotations) do
		if annotation.tag == "class" then
			-- The annotation reader already split the name from its parameters and parent, and
			-- dropped the prose that follows a class header. Reading `annotation.text` again put
			-- that prose in the name: `---@class C a description` declared a class called
			-- "C a description", so `C` was never a class and its fields did not exist. The
			-- marker after a name — `file*` — is part of the spelling and the reader leaves it
			-- out of `name`, so it is read back from the text beside the parsed parameters.
			local header
			if annotation.name then
				local text = annotation.text or ""
				local marker = text:sub(#annotation.name + 1):match("^(%*+)") or ""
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
				for name_, value in pairs(consts) do
					if previous.consts[name_] == nil then previous.consts[name_] = value end
				end
				for name_, value in pairs(constraints) do
					if previous.constraints[name_] == nil then previous.constraints[name_] = value end
				end
				for name_, value in pairs(defaults) do
					if previous.defaults[name_] == nil then previous.defaults[name_] = value end
				end
				current = previous
			else
				current = {
					name = name, params = params, parents = parents,
					parent = parents and parents[1] or nil,
					fields = {}, consts = consts, constraints = constraints, defaults = defaults,
				}
				namespace.classes[key] = current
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
				local name, signature = (annotation.text or ""):match("^([%w_]+)%s*(.*)$")
				if name and signature and signature ~= "" then
					current.operators = current.operators or {}
					current.operators[name] = signature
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
				local key, held = (annotation.text or ""):match("^%s*%[([^%]]+)%]%s*(.+)$")
				if key then
					local quoted = key:match('^%s*"(.*)"%s*$') or key:match("^%s*'(.*)'%s*$")
					if quoted then
						current.fields[#current.fields + 1] = {
							name = quoted, type = held, visibility = visibility,
							deprecated = pendingDeprecated or nil,
						}
					else
						current.fields[#current.fields + 1] = {
							name = "[" .. (key:gsub("%s+$", "")) .. "]", type = held, visibility = visibility,
						}
					end
				else
					local field = readField(annotation, visibility)
					if field then
						field.deprecated = pendingDeprecated or nil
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
		elseif annotation.tag == "alias" then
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
					defaults = defaults,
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

--- The part of a definition namespace `classes.declare` merges: the classes and aliases a
--- definition file declared. `lye-doc` is the lower package and cannot name the analyzer's
--- prelude, so this is the shape the merge reads rather than the type that owns it.
---@class lye.doc.NamespaceBase
---@field classes table<string, lye.doc.Class>?
---@field aliases table<string, lye.doc.Alias>?

--- The fields and parents one class declaration adds to another that shares its name. A build
--- declares the part of a class it uses and the library it links declares the rest, so both are
--- the class: the later declaration adds what the first does not name, and a field both write
--- keeps the first declaration. The record is copied, since a namespace keeps what it read.
---@param first lye.doc.Class
---@param second lye.doc.Class
---@return lye.doc.Class
local function mergeClass(first, second)
	local fields = {}
	local named = {}
	for _, field in ipairs(first.fields) do
		fields[#fields + 1] = field
		named[field.name] = true
	end
	for _, field in ipairs(second.fields) do
		if not named[field.name] then
			fields[#fields + 1] = field
			named[field.name] = true
		end
	end
	local parents = {}
	for _, written in ipairs(first.parents or (first.parent and { first.parent }) or {}) do
		parents[#parents + 1] = written
	end
	for _, written in ipairs(second.parents or (second.parent and { second.parent }) or {}) do
		local held = false
		for _, one in ipairs(parents) do if one == written then held = true end end
		if not held then parents[#parents + 1] = written end
	end
	---@param left table<string, string>?
	---@param right table<string, string>?
	local function strings(left, right)
		if not left then return right end
		if not right then return left end
		local out = {}
		for key, value in pairs(right) do out[key] = value end
		for key, value in pairs(left) do out[key] = value end
		return out
	end
	---@param left table<string, boolean>?
	---@param right table<string, boolean>?
	local function flags(left, right)
		if not left then return right end
		if not right then return left end
		local out = {}
		for key, value in pairs(right) do out[key] = value end
		for key, value in pairs(left) do out[key] = value end
		return out
	end
	return {
		name = first.name,
		params = #first.params > 0 and first.params or second.params,
		parent = first.parent or second.parent,
		parents = #parents > 0 and parents or nil,
		fields = fields,
		operators = strings(first.operators, second.operators),
		consts = flags(first.consts, second.consts),
		constraints = strings(first.constraints, second.constraints),
		defaults = strings(first.defaults, second.defaults),
		sealed = first.sealed == true or second.sealed == true or nil,
	}
end

--- The class a name stands for, merging the declarations a run makes for it.
---@param held lye.doc.Class?
---@param class lye.doc.Class
---@return lye.doc.Class
local function declareClass(held, class)
	if not held then return class end
	return mergeClass(held, class)
end

--- The names a run of files declares, each resolved to the type it stands for: a class with its
--- fields, an alias as the body it writes. Every file's classes and aliases go into one namespace
--- before any name is resolved, because a field of one file's class may name an alias another
--- file writes — reading it against the file it was written in alone leaves that field a name
--- nothing stands for. `lye check` reads a batch of files this way and the LSP reads the whole
--- workspace this way, so both hand an analysis the same types.
---@param files lye.doc.File[]
---@param base lye.doc.Namespace|lye.doc.NamespaceBase? the definitions the file is read through, so a class whose
--- parent is `ffi.cdata*` or a field naming `ffi.size_t` resolves against the same prelude the
--- analysis uses
---@param elsewhere table<string, boolean|lye.Type>? names another package links, so a field
--- naming one of their aliases means what it means there
---@return table<string, lye.Type|boolean> the type where one can be built, `true` where not
function classes.declare(files, base, elsewhere)
	local merged = { classes = {}, aliases = {} }
	if base then
		for name, class in pairs(base.classes or {}) do merged.classes[name] = class end
		for name, alias in pairs(base.aliases or {}) do merged.aliases[name] = alias end
	end
	for _, file in ipairs(files) do
		local namespace = classes.read(file)
		for name, class in pairs(namespace.classes) do
			merged.classes[name] = declareClass(merged.classes[name], class)
		end
		for name, alias in pairs(namespace.aliases) do merged.aliases[name] = merged.aliases[name] or alias end
	end
	local resolve = classes.resolver(merged, elsewhere)
	local found = {}
	for _, file in ipairs(files) do
		for _, annotation in ipairs(file.annotations) do
			local declared = annotation.name
			or (annotation.tag == "enum" and (annotation.text or ""):match("^%s*([%w_%.%-]+)"))
			if (annotation.tag == "class" or annotation.tag == "alias" or annotation.tag == "enum")
			and declared and found[declared] == nil then
				found[declared] = resolve(declared) or true
			end
		end
	end
	return found
end

classes.merged = declareClass

return classes
