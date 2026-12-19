--[[
	The strict C declaration parser: the grammar and the messages of LuaJIT's own parser
	(`lj_cparse.c`), for reporting one finding per `ffi.cdef` literal.

	LuaJIT's parser is deliberately not a validating C parser; this one mirrors its control flow,
	not the C standard. An error is the text `cp_errmsg` builds:
	`<message>[ near '<token>'][ at line N]`, and parsing stops at the first one, as
	`pcall(ffi.cdef, text)` does. LuaJIT restores the whole C namespace on an error
	(`LJ_CTYPE_SAVE`/`LJ_CTYPE_RESTORE`), so a failed block declares nothing; the caller keeps the
	declarations the tolerant parser read from the blocks that did parse.

	Names the process already holds (typedefs, tags, enum constants, externs) come from the
	caller. The caller gathers them from every block in the workspace, so a reference to a name
	another file declares is not a false positive here.
]]

local strict = {}

---@class lye.cdef.strict.Field
---@field name string?
---@field type lye.cdef.strict.CType?
---@field bits integer?
---@field constant integer?
---@field size integer?
---@field align integer?
---@field subtype boolean?
---@field offset integer?
---@field attr lye.cdef.strict.Attr?

---@class lye.cdef.strict.CType
---@field kind string
---@field size integer?
---@field align integer?
---@field unsigned boolean?
---@field fp boolean?
---@field bool boolean?
---@field ["const"] boolean?
---@field target lye.cdef.strict.CType?
---@field ref boolean?
---@field elem lye.cdef.strict.CType?
---@field length integer?
---@field vla boolean?
---@field vector boolean?
---@field returns lye.cdef.strict.CType?
---@field params lye.cdef.strict.CType[]?
---@field variadic boolean?
---@field name string?
---@field union boolean?
---@field fields lye.cdef.strict.Field[]?
---@field child lye.cdef.strict.CType?
---@field value integer?
---@field external boolean?
---@field copied boolean?
---@field tag string?
---@field beingDefined boolean?
---@field packed boolean?
---@field subtype boolean?
---@field offset integer?
---@field constant integer?
---@field attr lye.cdef.strict.Attr?

---@class lye.cdef.strict.Expr
---@field value integer
---@field id string
---@field type lye.cdef.strict.CType

---@class lye.cdef.strict.Token
---@field kind string
---@field text string?
---@field spell string?
---@field kw string?
---@field size integer?
---@field id string?
---@field value integer?
---@field start integer
---@field stop integer
---@field line integer?

---@class lye.cdef.strict.Symbol
---@field kind string
---@field type lye.cdef.strict.CType?
---@field value integer?
---@field id string?
---@field name string?
---@field external boolean?

---@class lye.cdef.strict.Attr
---@field ["const"] boolean?
---@field volatile boolean?
---@field msize integer?
---@field vsize integer?
---@field align integer?
---@field aligned boolean?
---@field packed boolean?
---@field mode string?
---@field [string] integer|boolean|nil

---@class lye.cdef.strict.Decl
---@field name string?
---@field nameid integer|boolean?
---@field attr lye.cdef.strict.Attr
---@field specAttr lye.cdef.strict.Attr
---@field chain lye.cdef.strict.CType[]
---@field pos integer
---@field specPos integer
---@field specTop integer
---@field mode string?
---@field bits integer?
---@field redir string?
---@field colonToken lye.cdef.strict.Token?

---@class lye.cdef.strict.Parser
---@field text string
---@field i integer
---@field c integer
---@field line integer
---@field tok lye.cdef.strict.Token
---@field names table<string, lye.cdef.strict.Symbol>
---@field externalNames table<string, lye.cdef.strict.Symbol>
---@field externalConstants table<string, { value: integer, unsigned: boolean? }>
---@field externalTags table<string, lye.cdef.strict.CType>
---@field unsignedChar boolean whether a plain `char` is unsigned on the target
---@field externalLookup (fun(name: string): table<string, unknown>?)?
---@field externalTagLookup (fun(name: string): table<string, unknown>?)|nil
---@field tags table<string, lye.cdef.strict.CType>
---@field tmask string?
---@field tokenList lye.cdef.strict.Token[]
---@field packstack table<integer, integer>
---@field curpack integer
---@field depth integer
---@field sb string[]

-- The keyword spellings, the token each becomes and the `ct->size` it carries. The sizes decide
-- where the declaration-specifier loop ends (`void`'s is CTSIZE_INVALID stored as 63, `long`'s is
-- 0), so they are copied from `lj_ctype.c`'s `CTKWDEF`.
---@type table<string, { token: string, size: integer }>
local KEYWORD = {}
---@type table<string, integer>
local KEYWORD_SIZE = {}
---@param name string
---@param token string
---@param size integer
local function kw(name, token, size)
	KEYWORD[name] = { token = token, size = size }
	KEYWORD_SIZE[name] = size
end
kw("void", "VOID", 63)
kw("_Bool", "BOOL", 0)
kw("bool", "BOOL", 1)
kw("char", "CHAR", 1)
kw("int", "INT", 4)
kw("__int8", "INT", 1)
kw("__int16", "INT", 2)
kw("__int32", "INT", 4)
kw("__int64", "INT", 8)
kw("__int128", "INT", 16)
kw("float", "FP", 4)
kw("double", "FP", 8)
kw("long", "LONG", 0)
kw("short", "SHORT", 0)
kw("_Complex", "COMPLEX", 0)
kw("complex", "COMPLEX", 0)
kw("__complex", "COMPLEX", 0)
kw("__complex__", "COMPLEX", 0)
kw("signed", "SIGNED", 0)
kw("__signed", "SIGNED", 0)
kw("__signed__", "SIGNED", 0)
kw("unsigned", "UNSIGNED", 0)
kw("const", "CONST", 0)
kw("__const", "CONST", 0)
kw("__const__", "CONST", 0)
kw("volatile", "VOLATILE", 0)
kw("__volatile", "VOLATILE", 0)
kw("__volatile__", "VOLATILE", 0)
kw("restrict", "RESTRICT", 0)
kw("__restrict", "RESTRICT", 0)
kw("__restrict__", "RESTRICT", 0)
kw("inline", "INLINE", 0)
kw("__inline", "INLINE", 0)
kw("__inline__", "INLINE", 0)
kw("typedef", "TYPEDEF", 0)
kw("extern", "EXTERN", 0)
kw("static", "STATIC", 0)
kw("auto", "AUTO", 0)
kw("register", "REGISTER", 0)
kw("__extension__", "EXTENSION", 0)
kw("__attribute", "ATTRIBUTE", 0)
kw("__attribute__", "ATTRIBUTE", 0)
kw("asm", "ASM", 0)
kw("__asm", "ASM", 0)
kw("__asm__", "ASM", 0)
kw("__declspec", "DECLSPEC", 0)
kw("__cdecl", "CCDECL", 0)
kw("__thiscall", "CCDECL", 1)
kw("__fastcall", "CCDECL", 2)
kw("__stdcall", "CCDECL", 3)
kw("__ptr32", "PTRSZ", 4)
kw("__ptr64", "PTRSZ", 8)
kw("struct", "STRUCT", 0)
kw("union", "UNION", 0)
kw("enum", "ENUM", 0)
kw("sizeof", "SIZEOF", 0)
kw("__alignof", "ALIGNOF", 0)
kw("__alignof__", "ALIGNOF", 0)

-- Tokens from VOID to ENUM may begin a type declaration; TYPEDEF..REGISTER are the storage
-- classes, and the first branch of the specifier loop handles every token up to REGISTER.
local DECL_ORDER = {
	"VOID", "BOOL", "CHAR", "INT", "FP", "LONG", "LONGLONG", "SHORT", "COMPLEX", "SIGNED",
	"UNSIGNED", "CONST", "VOLATILE", "RESTRICT", "INLINE", "TYPEDEF", "EXTERN", "STATIC", "AUTO",
	"REGISTER", "EXTENSION", "ASM", "ATTRIBUTE", "DECLSPEC", "CCDECL", "PTRSZ", "STRUCT",
	"UNION", "ENUM",
}
---@type table<string, integer>
local DECL_INDEX = {}
for index, name in ipairs(DECL_ORDER) do
	DECL_INDEX[name] = index
end
local DECL_FIRST, DECL_LAST, DECL_LAST_FLAG = DECL_INDEX.VOID, DECL_INDEX.ENUM, DECL_INDEX.REGISTER
local SCL_NAMES = { TYPEDEF = true, EXTERN = true, STATIC = true, AUTO = true, REGISTER = true }

-- Builtin typedefs, verbatim from `CTTDDEF` in lj_ctype.c. `size` is the type behind each for
-- array sizes and layout; the parser never needs more of a builtin.
local BUILTIN_TYPEDEF = {
	va_list = true, __builtin_va_list = true, __gnuc_va_list = true,
	ptrdiff_t = true, size_t = true, wchar_t = true,
	int8_t = true, int16_t = true, int32_t = true, int64_t = true, int128_t = true,
	uint8_t = true, uint16_t = true, uint32_t = true, uint64_t = true, uint128_t = true,
	intptr_t = true, uintptr_t = true, ssize_t = true,
}
local BUILTIN_SIZE = {
	va_list = 8, __builtin_va_list = 8, __gnuc_va_list = 8,
	ptrdiff_t = 8, size_t = 8, wchar_t = 4,
	int8_t = 1, int16_t = 2, int32_t = 4, int64_t = 8, int128_t = 16,
	uint8_t = 1, uint16_t = 2, uint32_t = 4, uint64_t = 8, uint128_t = 16,
	intptr_t = 8, uintptr_t = 8, ssize_t = 8,
}
local BUILTIN_UNSIGNED = {
	size_t = true, wchar_t = true, uint8_t = true, uint16_t = true, uint32_t = true,
	uint64_t = true, uint128_t = true, uintptr_t = true,
}

-- LuaJIT's character classes.
---@param c integer
---@return boolean
local function isdigit(c) return c >= 48 and c <= 57 end
---@param c integer
---@return boolean
local function isxdigit(c)
	return isdigit(c) or (c >= 65 and c <= 70) or (c >= 97 and c <= 102)
end
---@param c integer
---@return boolean
local function isalpha(c) return (c >= 65 and c <= 90) or (c >= 97 and c <= 122) end
---@param c integer
---@return boolean
local function isident(c) return isalpha(c) or isdigit(c) or c == 95 or c >= 128 end
---@param c integer
---@return boolean
local function iseol(c) return c == 10 or c == 13 end

local MAX_DECL_DEPTH = 20
local MAX_PACKSTACK = 7
local CTSIZE_INVALID = nil

---@param value integer
---@return integer floor(log2(value)) as `lj_fls`
local function fls(value)
	local exponent = 0
	while value > 1 do
		value = math.floor(value / 2)
		exponent = exponent + 1
	end
	return exponent
end

---@param value integer
---@return integer
local function int32(value)
	if value >= 0x80000000 then return value - 0x100000000 end
	return value
end

--- The value of a constant initializer once stored in a `size`-byte integer, as
--- `cp_decl_constinit` narrows and sign-extends it.
---@param value integer
---@param size integer
---@param unsigned boolean
---@return integer
local function narrowConstant(value, size, unsigned)
	local shift = 8 * (4 - size)
	local widened = (value * (2 ^ shift)) % 0x100000000
	if unsigned then return math.floor(widened / (2 ^ shift)) end
	local signed = int32(widened) / (2 ^ shift)
	return (signed >= 0 and math.floor(signed) or math.ceil(signed)) % 0x100000000
end

-- Types. `size` nil is CTSIZE_INVALID; `align` is the exponent `ctype_align` returns.
---@param size integer?
---@param unsigned boolean?
---@param fp boolean?
---@param bool boolean?
---@param const boolean?
---@return lye.cdef.strict.CType
local function numberType(size, unsigned, fp, bool, const)
	return {
		kind = "num", size = size, align = size and fls(size) or 0,
		unsigned = unsigned or false, fp = fp or false, bool = bool or false,
		const = const or false,
	}
end
---@param const boolean?
---@return lye.cdef.strict.CType
local function voidType(const)
	return { kind = "void", size = nil, align = 0, const = const or false }
end
---@param target lye.cdef.strict.CType
---@param ref boolean?
---@param size integer?
---@param align integer?
---@param const boolean?
---@return lye.cdef.strict.CType
local function pointerType(target, ref, size, align, const)
	return {
		kind = "pointer", target = target, ref = ref or false,
		size = size or 8, align = align or 3, const = const or false,
	}
end
---@param returns lye.cdef.strict.CType
---@param params lye.cdef.strict.CType[]
---@param variadic boolean?
---@return lye.cdef.strict.CType
local function functionType(returns, params, variadic)
	return { kind = "function", returns = returns, params = params, variadic = variadic,
		size = nil, align = 0 }
end
---@param name string?
---@param union boolean?
---@return lye.cdef.strict.CType
local function structType(name, union)
	return { kind = "struct", name = name, union = union or false,
		size = nil, align = 0, fields = {}, vla = false }
end
---@param name string?
---@return lye.cdef.strict.CType
local function enumType(name)
	return { kind = "enum", name = name, size = nil, align = 0 }
end
---@param child lye.cdef.strict.CType
---@param align integer?
---@return lye.cdef.strict.CType
local function attribType(child, align)
	return { kind = "attrib", child = child, size = child.size, align = align or child.align }
end
---@param child lye.cdef.strict.CType
---@param value integer?
---@return lye.cdef.strict.CType
local function constvalType(child, value)
	return { kind = "constval", child = child, value = value or 0, size = child.size,
		align = child.align }
end

--- The type behind attributes, as `ctype_raw` unwraps them.
---@param value lye.cdef.strict.CType?
---@return lye.cdef.strict.CType?
local function raw(value)
	local type = value
	while type and type.kind == "attrib" do type = type.child end
	return type
end

---@param type lye.cdef.strict.CType?
---@return boolean
local function isInteger(type)
	type = raw(type)
	return type ~= nil and type.kind == "num" and not type.fp
end

--- The type an arithmetic result has for the integer check: a vector, pointer or struct operand
--- keeps the result non-integer, as its CTypeID would make `cp_expr_kint` reject it.
---@param left { type: lye.cdef.strict.CType }
---@param right { type: lye.cdef.strict.CType }
---@return lye.cdef.strict.CType
local function arithmeticType(left, right)
	if not isInteger(left.type) then return left.type end
	if not isInteger(right.type) then return right.type end
	return numberType(4)
end

---@param type lye.cdef.strict.CType?
---@return boolean
local function isIntegerOrBool(type)
	type = raw(type)
	return type ~= nil and type.kind == "num" and not type.fp
end
---@param type lye.cdef.strict.CType?
---@return boolean
local function isPointerLike(type)
	type = raw(type)
	return type ~= nil and (type.kind == "pointer" or type.kind == "array")
end
---@param type lye.cdef.strict.CType?
---@return boolean
local function isRef(type)
	type = raw(type)
	return type ~= nil and type.kind == "pointer" and type.ref == true
end
---@param type lye.cdef.strict.CType?
---@return boolean
local function isRefArray(type)
	type = raw(type)
	return type ~= nil and type.kind == "array" and not type.vector
end

---@param type lye.cdef.strict.CType?
---@return boolean
local function isVlType(type)
	type = raw(type)
	if type == nil or not type.vla then return false end
	return type.kind == "array" or type.kind == "struct"
end

-- ---------------------------------------------------------------------------
-- Lexer

--- The tokens `cp_tok2str` names, for expected-token and `near` text.
local TOKEN_NAME = {
	IDENT = "<identifier>", STRING = "<string>", INTEGER = "<integer>", EOF = "<eof>",
	OROR = "||", ANDAND = "&&", EQ = "==", NE = "!=", LE = "<=", GE = ">=", SHL = "<<",
	SHR = ">>", DEREF = "->",
}
---@param token string
---@return string
local function tokenName(token)
	if TOKEN_NAME[token] then return TOKEN_NAME[token] end
	-- Punctuation single characters.
	local byte = token:byte(1)
	if byte ~= nil and #token == 1 then
		if byte < 32 or byte == 127 then return "char(" .. byte .. ")" end
		return token
	end
	return token
end

---@class lye.cdef.strict.Parser
local Parser = {}
Parser.__index = Parser

---@return integer
function Parser:peekRaw()
	return self.text:byte(self.i) or 0
end

--- `cp_get`: the next character, with backslash-newline continuations skipped.
---@return integer
function Parser:get()
	local c = self.text:byte(self.i) or 0
	self.i = self.i + 1
	if c ~= 92 then
		self.c = c
		return c
	end
	local c2 = self:peekRaw()
	if not iseol(c2) then
		self.c = c
		return c
	end
	self.i = self.i + 1
	c2 = self:peekRaw()
	if iseol(c2) and c2 ~= self.text:byte(self.i - 1) then self.i = self.i + 1 end
	self.line = self.line + 1
	return self:get()
end

--- `cp_newline`: one line break, "\n", "\r", "\r\n" or "\n\r".
function Parser:newline()
	local c = self:peekRaw()
	if iseol(c) and c ~= self.c then self.i = self.i + 1 end
	self.line = self.line + 1
end

---@param c integer
function Parser:save(c)
	self.sb[#self.sb + 1] = string.char(c & 0xff)
end

--- The current token's spelling for `cp_errmsg`; an empty buffer prints `$`.
---@param token lye.cdef.strict.Token
---@return string
local function spelling(token)
	if token.kind == "punct" then return tokenName(assert(token.text)) end
	if token.kind == "eof" then return "<eof>" end
	local text = token.spell or ""
	local nul = text:find("\0", 1, true)
	if nul then text = text:sub(1, nul - 1) end
	if text == "" then return "$" end
	return text
end

--- The error `cp_errmsg` builds. `near` is the token whose spelling is printed, or nil when the
--- C call passes token 0.
---@param msg string
---@param near lye.cdef.strict.Token|string?
---@param at lye.cdef.strict.Token?
function Parser:raise(msg, near, at)
	local message = msg
	if near ~= nil then
		local text
		if type(near) == "string" then
			text = tokenName(near)
		else
			text = spelling(near)
		end
		message = message .. ", near `" .. text .. "`"
	end
	local position = at or self.tok
	local start, stop
	if type(near) == "table" and at == nil then
		start, stop = near.start, near.stop
	elseif position ~= nil then
		start, stop = position.start, position.stop
	end
	error({ message = message, start = start or 1, stop = stop or start or 1 }, 0)
end

--- `cp_err_token`: `'<expected>' expected` near the current token.
---@param expected string
---@param expected string
function Parser:errToken(expected)
	self:raise("'" .. tokenName(expected) .. "' expected", self.tok)
end

---@param expected string
---@param expected string
function Parser:check(expected)
	if expected == "IDENT" then
		if self.tok.kind ~= "ident" then self:errToken("IDENT") end
	elseif expected == "INTEGER" then
		if self.tok.kind ~= "int" then self:errToken("INTEGER") end
	elseif expected == "EOF" then
		if self.tok.kind ~= "eof" then self:errToken("EOF") end
	else
		if not (self.tok.kind == "punct" and self.tok.text == expected) then
			self:errToken(expected)
		end
	end
	self:next()
end

---@param expected string
---@return boolean
function Parser:opt(expected)
	if expected == "IDENT" then
		if self.tok.kind ~= "ident" then return false end
	elseif expected == "INTEGER" then
		if self.tok.kind ~= "int" then return false end
	elseif expected == "EOF" then
		if self.tok.kind ~= "eof" then return false end
	else
		if not (self.tok.kind == "punct" and self.tok.text == expected) then return false end
	end
	self:next()
	return true
end

--- The number formats `lj_strscan_scan` with `STRSCAN_OPT_C` accepts here: STRSCAN_INT and
--- STRSCAN_U32. Floats, 64-bit integers and malformed spellings are XNUMBER.
---@param text string
---@return integer? value
---@return boolean? unsigned
function strict.numberOf(text)
	if text == "" then return nil end
	local value
	local unsigned
	if text:match("^0[xX]") then
		local suffix = text:match("([uUlL]*)$") or ""
		local body = text:sub(3, #text - #suffix)
		if body == "" or not body:match("^%x+$") then return nil end
		if #body > 8 then return nil end
		if suffix ~= "" and suffix ~= "u" and suffix ~= "U" then return nil end
		value = tonumber(body, 16)
		unsigned = suffix ~= "" or value >= 0x80000000
		if value >= 0x100000000 then return nil end
	elseif text:match("^%d") then
		local suffix = text:match("([uUlLfF]*)$") or ""
		local body = text:sub(1, #text - #suffix)
		if body == "" or not body:match("^%d+$") then
			-- A decimal float or an exponent is not an integer.
			return nil
		end
		if suffix ~= "" and suffix ~= "u" and suffix ~= "U" then return nil end
		if #body > 1 and body:sub(1, 1) == "0" then
			if not body:match("^[0-7]+$") then return nil end
			value = tonumber(body, 8)
		else
			value = tonumber(body)
		end
		if value == nil or value >= 0x100000000 then return nil end
		unsigned = suffix ~= "" or value >= 0x80000000
	else
		return nil
	end
	return value, unsigned
end

---@return lye.cdef.strict.Token
function Parser:scanIdent()
	local start = self.i - 1
	self.sb = {}
	local last = start
	repeat
		self:save(self.c)
		last = self.i - 1
		self:get()
	until not isident(self.c)
	local text = table.concat(self.sb)
	local keyword = KEYWORD[text]
	local token = { start = start, stop = last, line = self.line, text = text, spell = text }
	if keyword ~= nil then
		token.kind = "kw"
		token.kw = keyword.token
		token.size = keyword.size
	else
		token.kind = "ident"
	end
	return token
end

---@return lye.cdef.strict.Token
function Parser:scanNumber()
	local start = self.i - 1
	self.sb = {}
	local last = start
	repeat
		self:save(self.c)
		last = self.i - 1
		self:get()
	until not isident(self.c)
	local text = table.concat(self.sb)
	local token = { kind = "int", start = start, stop = last, line = self.line, text = text,
		spell = text }
	local value, unsigned = strict.numberOf(text)
	if value == nil then
		self.tok = token
		self:raise("malformed number", token)
	end
	token.value = value
	token.id = unsigned and "uint" or "int"
	return token
end

---@param delim integer
---@return lye.cdef.strict.Token
function Parser:scanString(delim)
	local start = self.i - 1
	self.sb = {}
	local last = start
	self:get()
	while self.c ~= delim do
		local c = self.c
		if c == 0 then
			self.tok = { kind = "eof", start = self.i - 1, stop = self.i - 2, spell = "" }
			self:raise("unfinished string", self.tok)
		end
		if c == 92 then
			c = self:get()
			if c == 0 then
				self.tok = { kind = "eof", start = self.i - 1, stop = self.i - 2, spell = "" }
				self:raise("unfinished string", self.tok)
			end
			local simple = {
				[97] = 7, [98] = 8, [102] = 12, [110] = 10, [114] = 13, [116] = 9, [118] = 11,
				[101] = 27,
			}
			if simple[c] then
				c = simple[c]
			elseif c == 120 then -- `\x`: hex escape
				c = 0
				while isxdigit(self:get()) do
					local d = self.c
					c = (c << 4) + (isdigit(d) and d - 48 or (d & 15) + 9)
				end
				self:save(c)
				goto continue
			elseif isdigit(c) then
				c = c - 48
				if isdigit(self:get()) then
					c = c * 8 + (self.c - 48)
					if isdigit(self:get()) then
						c = c * 8 + (self.c - 48)
						self:get()
					end
				end
				self:save(c)
				goto continue
			end
		end
		self:save(c)
		last = self.i - 1
		self:get()
		::continue::
	end
	local close = self.i - 1
	self:get()
	local token = { start = start, stop = close, line = self.line,
		spell = table.concat(self.sb) }
	if delim == 34 then
		token.kind = "str"
		token.text = token.spell
		return token
	end
	if #self.sb ~= 1 then
		token.kind = "int"
		token.text = token.spell
		-- `cp_string` raises while `cp->tok` is still the *previous* token (the lexer has not
		-- assigned the literal yet); at the start of input there is no previous token, so the
		-- message carries no `near` at all.
		local previous = self.tok
		if previous ~= nil and previous.kind == "eof" and previous.start == 1
			and previous.stop == 0 then
			previous = nil
		end
		self:raise("''' expected", previous, token)
	end
	local byte = self.sb[1]:byte(1)
	if byte >= 128 then byte = byte - 256 end
	token.kind = "int"
	token.text = token.spell
	token.value = byte & 0xffffffff
	token.id = "int"
	token.char = true
	return token
end

function Parser:scanCommentC()
	while true do
		if self:get() == 42 then
			while true do
				if self:get() == 47 then
					self:get()
					return
				end
				if self.c ~= 42 then break end
			end
		end
		if iseol(self.c) then self:newline() end
		if self.c == 0 then return end
	end
end

function Parser:scanCommentCpp()
	while true do
		local c = self:get()
		if iseol(c) or c == 0 then return end
	end
end

---@return lye.cdef.strict.Token
function Parser:lex()
	self.sb = {}
	while true do
		local c = self.c
		if isident(c) then
			if isdigit(c) then return self:scanNumber() end
			return self:scanIdent()
		end
		if c == 10 or c == 13 then
			self:newline()
			self:get()
		elseif c == 32 or c == 9 or c == 11 or c == 12 then
			self:get()
		elseif c == 34 or c == 39 then
			return self:scanString(c)
		elseif c == 47 then -- '/'
			local start = self.i - 1
			self:get()
			if self.c == 42 then
				self:get()
				self:scanCommentC()
				self.sb = {}
			elseif self.c == 47 then
				self:get()
				self:scanCommentCpp()
				self.sb = {}
			else
				return { kind = "punct", text = "/", start = start, stop = start, line = self.line }
			end
		elseif c == 124 then -- '|'
			local start = self.i - 1
			self:get()
			if self.c ~= 124 then
				return { kind = "punct", text = "|", start = start, stop = start, line = self.line }
			end
			self:get()
			return { kind = "punct", text = "||", start = start, stop = start + 1, line = self.line }
		elseif c == 38 then -- '&'
			local start = self.i - 1
			self:get()
			if self.c ~= 38 then
				return { kind = "punct", text = "&", start = start, stop = start, line = self.line }
			end
			self:get()
			return { kind = "punct", text = "&&", start = start, stop = start + 1, line = self.line }
		elseif c == 61 then -- '='
			local start = self.i - 1
			self:get()
			if self.c ~= 61 then
				return { kind = "punct", text = "=", start = start, stop = start, line = self.line }
			end
			self:get()
			return { kind = "punct", text = "==", start = start, stop = start + 1, line = self.line }
		elseif c == 33 then -- '!'
			local start = self.i - 1
			self:get()
			if self.c ~= 61 then
				return { kind = "punct", text = "!", start = start, stop = start, line = self.line }
			end
			self:get()
			return { kind = "punct", text = "!=", start = start, stop = start + 1, line = self.line }
		elseif c == 60 then -- '<'
			local start = self.i - 1
			self:get()
			if self.c == 61 then
				self:get()
				return { kind = "punct", text = "<=", start = start, stop = start + 1, line = self.line }
			elseif self.c == 60 then
				self:get()
				return { kind = "punct", text = "<<", start = start, stop = start + 1, line = self.line }
			end
			return { kind = "punct", text = "<", start = start, stop = start, line = self.line }
		elseif c == 62 then -- '>'
			local start = self.i - 1
			self:get()
			if self.c == 61 then
				self:get()
				return { kind = "punct", text = ">=", start = start, stop = start + 1, line = self.line }
			elseif self.c == 62 then
				self:get()
				return { kind = "punct", text = ">>", start = start, stop = start + 1, line = self.line }
			end
			return { kind = "punct", text = ">", start = start, stop = start, line = self.line }
		elseif c == 45 then -- '-'
			local start = self.i - 1
			self:get()
			if self.c ~= 62 then
				return { kind = "punct", text = "-", start = start, stop = start, line = self.line }
			end
			self:get()
			return { kind = "punct", text = "->", start = start, stop = start + 1, line = self.line }
		elseif c == 36 then -- '$'
			self:get()
			if isident(self.c) or self.c == 36 then
				self:raise("syntax error", {
					kind = "punct", text = string.char(self.c), start = self.i - 1,
					stop = self.i - 1, line = self.line,
				})
			end
			self:raise("wrong number of type parameters", nil)
		elseif c == 0 then
			local at = self.i - 1
			if at > #self.text + 1 then at = #self.text + 1 end
			return { kind = "eof", text = "", start = at, stop = at - 1, line = self.line, spell = "" }
		else
			local start = self.i - 1
			self:get()
			return { kind = "punct", text = string.char(c), start = start, stop = start,
				line = self.line }
		end
	end
end

---@return lye.cdef.strict.Token
function Parser:next()
	self.tok = self:lex()
	if self.tok.start == nil then self.tok.start = 1 end
	if self.tok.stop == nil then self.tok.stop = self.tok.start end
	if self.tokenList ~= nil then self.tokenList[#self.tokenList + 1] = self.tok end
	return self.tok
end

-- ---------------------------------------------------------------------------
-- Names and declaration state

--- A name as `cp_ident` sees it: a declaration of this parse, or one another block holds. The
--- caller supplies the other blocks lazily so excluding this block's own names costs one lookup,
--- not a copy of the workspace namespace.
---@param name string
---@return lye.cdef.strict.Symbol?
function Parser:lookup(name)
	local localEntry = self.names[name]
	if localEntry ~= nil then return localEntry end
	if self.externalLookup ~= nil then
		local entry = self.externalLookup(name) --[[@as lye.cdef.strict.Symbol?]]
		if entry ~= nil then
			entry.external = true
			return entry
		end
	end
	local entry = self.externalNames[name]
	if entry ~= nil then
		entry.external = true
		return entry
	end
	local constant = self.externalConstants[name]
	if constant ~= nil then
		return {
			kind = "constval", value = constant.value,
			id = constant.unsigned and "uint" or "int",
			type = numberType(4, constant.unsigned), external = true,
		}
	end
	return nil
end

--- A tag another block declares, or nil.
---@param name string
---@return lye.cdef.strict.CType?
function Parser:externalTag(name)
	if self.externalTagLookup ~= nil then
		local tag = self.externalTagLookup(name) --[[@as lye.cdef.strict.CType?]]
		if tag ~= nil then return tag end
	end
	return self.externalTags[name]
end

---@return boolean
function Parser:isTypeDecl()
	if self.tok.kind == "kw" then
		local index = DECL_INDEX[assert(self.tok.kw)]
		return index ~= nil and index >= DECL_FIRST and index <= DECL_LAST
	end
	if self.tok.kind == "ident" then
		local entry = self:lookup(assert(self.tok.text))
		return entry ~= nil and entry.kind == "typedef"
	end
	return false
end

--- `cp_decl_attributes`.
---@param decl lye.cdef.strict.Decl
function Parser:declAttributes(decl)
	while true do
		local token = self.tok
		if token.kind == "kw" then
			local keyword = token.kw
			if keyword == "CONST" then
				decl.attr.const = true
			elseif keyword == "VOLATILE" then
				decl.attr.volatile = true
			elseif keyword == "RESTRICT" or keyword == "EXTENSION" then
				-- ignored
			elseif keyword == "ATTRIBUTE" then
				self:gccAttribute(decl)
				goto continue
			elseif keyword == "ASM" then
				self:asmName(decl)
				goto continue
			elseif keyword == "DECLSPEC" then
				self:msvcAttribute(decl)
				goto continue
			elseif keyword == "CCDECL" then
				-- Calling conventions do not change what the value is.
			elseif keyword == "PTRSZ" then
				decl.attr.msize = token.size
			else
				return
			end
		else
			return
		end
		self:next()
		::continue::
	end
end

---@return integer
function Parser:sizeAttribute()
	local old = self.tmask
	self.tmask = "default"
	self:check("(")
	local size = self:exprKsize()
	self.tmask = old
	self:check(")")
	return size
end

---@param decl lye.cdef.strict.Decl
function Parser:alignAttribute(decl)
	local align = 4
	if self.tok.kind == "punct" and self.tok.text == "(" then
		align = self:sizeAttribute()
		align = align ~= 0 and fls(align) or 0
	end
	decl.attr.align = align
	decl.attr.aligned = true
end

---@param decl lye.cdef.strict.Decl
function Parser:modeAttribute(decl)
	self:check("(")
	if self.tok.kind == "ident" then
		local name = assert(self.tok.text)
		if name:sub(1, 2) == "__" then name = name:sub(3) end
		local vlen, rest
		if name:sub(1, 1) == "V" then
			vlen, rest = name:sub(2):match("^(%d+)(.*)$")
			vlen = vlen and tonumber(vlen)
			name = rest or ""
		end
		local sizes = { Q = 1, H = 2, S = 4, D = 8, T = 16, O = 32 }
		local size = sizes[name:sub(1, 1)]
		if size ~= nil and (name:sub(2, 2) == "I" or name:sub(2, 2) == "F") then
			decl.attr.msize = size
			if vlen and vlen > 0 then decl.attr.vsize = fls(vlen * size) end
		end
		self:next()
	end
	self:check(")")
end

---@param decl lye.cdef.strict.Decl
function Parser:gccAttribute(decl)
	self:next()
	self:check("(")
	self:check("(")
	while not (self.tok.kind == "punct" and self.tok.text == ")") do
		if self.tok.kind == "ident" then
			local name = assert(self.tok.text)
			self:next()
			if name:sub(1, 2) == "__" then name = name:sub(3) end
			if name:sub(-2) == "__" then name = name:sub(1, -3) end
			if name == "aligned" then
				self:alignAttribute(decl)
			elseif name == "packed" then
				decl.attr.packed = true
			elseif name == "mode" then
				self:modeAttribute(decl)
			elseif name == "vector_size" then
				local size = self:sizeAttribute()
				if size ~= 0 then decl.attr.vsize = fls(size) end
			elseif name == "regparm" then
				self:sizeAttribute()
			elseif name == "cdecl" or name == "thiscall" or name == "fastcall"
				or name == "stdcall" or name == "sseregparm" then
				-- Calling convention: no type effect here.
			else
				if self:opt("(") then
					while not (self.tok.kind == "punct" and self.tok.text == ")")
						and self.tok.kind ~= "eof" do self:next() end
					self:check(")")
				end
			end
		elseif self.tok.kind == "kw" and DECL_INDEX[self.tok.kw] ~= nil then
			self:next()
			if self:opt("(") then
				while not (self.tok.kind == "punct" and self.tok.text == ")")
					and self.tok.kind ~= "eof" do self:next() end
				self:check(")")
			end
		else
			break
		end
		if not self:opt(",") then break end
	end
	self:check(")")
	self:check(")")
end

---@param decl lye.cdef.strict.Decl
function Parser:asmName(decl)
	self:next()
	self:check("(")
	if self.tok.kind == "str" then
		local name = assert(self.tok.text)
		self:next()
		while self.tok.kind == "str" do name = name .. assert(self.tok.text); self:next() end
		decl.redir = name
	end
	self:check(")")
end

---@param decl lye.cdef.strict.Decl
function Parser:msvcAttribute(decl)
	self:next()
	self:check("(")
	while self.tok.kind == "ident" do
		local name = assert(self.tok.text)
		self:next()
		if name == "align" then
			self:alignAttribute(decl)
		else
			if self:opt("(") then
				while not (self.tok.kind == "punct" and self.tok.text == ")")
					and self.tok.kind ~= "eof" do self:next() end
				self:check(")")
			end
		end
	end
	self:check(")")
end

---@return lye.cdef.strict.Decl a fresh declaration
function Parser:newDecl()
	return { chain = {}, pos = 1, specPos = 1, specTop = 1, attr = {}, specAttr = {},
		name = nil, nameid = nil, bits = nil, mode = "direct" }
end

---@param decl lye.cdef.strict.Decl
function Parser:resetDecl(decl)
	-- `cp_decl_reset` drops everything the declarator added and restores the specifier state.
	while #decl.chain > decl.specTop do table.remove(decl.chain) end
	decl.pos = decl.specPos
	decl.attr = {}
	for key, value in pairs(decl.specAttr) do decl.attr[key] = value end
	decl.name = nil
	decl.nameid = nil
	decl.bits = nil
end

--- `cp_add` refuses a declaration stack over `CPARSE_MAX_DECLSTACK` elements.
---@param decl lye.cdef.strict.Decl
---@param wrapper lye.cdef.strict.CType
---@param at integer
function Parser:add(decl, wrapper, at)
	if #decl.chain >= 100 then self:raise("chunk has too many syntax levels", nil) end
	table.insert(decl.chain, at, wrapper)
end

---@param decl lye.cdef.strict.Decl
---@param ref boolean
---@param attrs lye.cdef.strict.Attr?
---@return lye.cdef.strict.CType
function Parser:pushPointer(decl, ref, attrs)
	local size = 8
	local align = 3
	-- A `__ptr32`/`__ptr64` attribute narrows the pointer to 4 bytes on this build.
	local msize = attrs and attrs.msize or decl.attr.msize
	if msize == 4 then size = 4; align = 2 end
	local pointer = pointerType(assert(decl.chain[decl.pos]), ref, size, align)
	self:add(decl, pointer, decl.pos + 1)
	decl.pos = decl.pos + 1
	-- Qualifiers and the pointer-size attribute are consumed by the pointer.
	decl.attr.const = nil
	decl.attr.volatile = nil
	decl.attr.msize = nil
	return pointer
end

---@param decl lye.cdef.strict.Decl
---@param wrapper lye.cdef.strict.CType
function Parser:addWrapper(decl, wrapper)
	self:add(decl, wrapper, decl.pos + 1)
end

-- ---------------------------------------------------------------------------
-- Constant expressions

---@param value integer
---@param id string?
---@param type lye.cdef.strict.CType?
---@return lye.cdef.strict.Expr
local function valueInt(value, id, type)
	-- LuaJIT's bitwise operators return signed 32-bit integers; the C parser carries unsigned
	-- 32-bit values, and `>= 0x80000000` is how an array size is rejected.
	value = value % 0x100000000
	id = id or "int"
	return { value = value, id = id, type = type or numberType(4, id == "uint") }
end

---@return lye.cdef.strict.Expr
function Parser:exprUnary()
	self.depth = self.depth + 1
	if self.depth > MAX_DECL_DEPTH then self:raise("chunk has too many syntax levels", nil) end
	local value = self:exprPrefix()
	value = self:exprPostfix(value)
	self.depth = self.depth - 1
	return value
end

---@return lye.cdef.strict.Expr
function Parser:exprPrefix()
	local token = self.tok
	if token.kind == "int" then
		self:next()
		return valueInt(assert(token.value), token.id, numberType(4, token.id == "uint"))
	elseif self:opt("+") then
		return self:exprUnary()
	elseif self:opt("-") then
		local value = self:exprUnary()
		return valueInt(-value.value, value.id, value.type)
	elseif self:opt("~") then
		local value = self:exprUnary()
		return valueInt(~value.value, value.id, value.type)
	elseif self:opt("!") then
		local value = self:exprUnary()
		return valueInt(value.value == 0 and 1 or 0, "int", numberType(4))
	elseif self:opt("(") then
		if self:isTypeDecl() then
			local cast = self:declAbstract()
			self:check(")")
			local value = self:exprUnary()
			return valueInt(value.value, value.id, cast)
		end
		local value = self:exprComma()
		self:check(")")
		return value
	elseif self:opt("*") then
		local value = self:exprUnary()
		local target = assert(raw(value.type))
		if not isPointerLike(target) then
			self:raise("invalid C type", nil)
		end
		local elem = target.kind == "array" and target.elem or target.target
		return valueInt(0, "int", elem)
	elseif self:opt("&") then
		local value = self:exprUnary()
		return valueInt(0, "int", pointerType(value.type))
	elseif token.kind == "kw" and token.kw == "SIZEOF" then
		self:next()
		return self:exprSizeof(true)
	elseif token.kind == "kw" and token.kw == "ALIGNOF" then
		self:next()
		return self:exprSizeof(false)
	elseif token.kind == "ident" then
		local entry = self:lookup(assert(token.text))
		if entry ~= nil and entry.kind == "constval" then
			self:next()
			return valueInt(assert(entry.value), assert(entry.id),
				numberType(4, entry.id == "uint"))
		elseif entry ~= nil and (entry.kind == "extern" or entry.kind == "function") then
			self:next()
			return valueInt(0, "int", entry.type)
		end
		self:raise("unexpected symbol", token)
	elseif token.kind == "str" then
		local size = #assert(token.text)
		self:next()
		while self.tok.kind == "str" do size = size + #assert(self.tok.text); self:next() end
		return valueInt(size + 1, "uint", { kind = "chararray", size = size + 1, align = 0 })
	end
	self:raise("unexpected symbol", token)
end

---@param value lye.cdef.strict.Expr
---@return lye.cdef.strict.Expr
function Parser:exprPostfix(value)
	while true do
		local token = self.tok
		if self:opt("[") then
			local index = self:exprComma()
			local target = assert(raw(value.type))
			if not isPointerLike(target) then
				target = assert(raw(index.type))
				if not isPointerLike(target) then self:raise("invalid C type", nil) end
			end
			self:check("]")
			local elem = target.kind == "array" and target.elem or target.target
			value = valueInt(0, "int", elem)
		elseif token.kind == "punct" and (token.text == "." or token.text == "->") then
			local deref = token.text == "->"
			local target = raw(value.type)
			if deref then
				if not (target and target.kind == "pointer") then self:raise("invalid C type", nil) end
				target = raw(target.target)
			end
			self:next()
			if self.tok.kind ~= "ident" then self:errToken("IDENT") end
			local name = self.tok.text
			if not (target and target.kind == "struct" and target.size ~= nil) then
				self:raise("invalid C type", nil)
			end
			local field
			for _, candidate in ipairs(assert(target.fields)) do
				if candidate.name == name and candidate.bits == nil then field = candidate break end
			end
			if field == nil then
				local repr = target.name and ("struct " .. target.name) or "struct <anonymous>"
				self:raise(string.format("'%s' has no member named '%s'", repr, name), nil)
			end
			local foundField = assert(field)
			value = valueInt(foundField.constant or 0, "int", raw(foundField.type))
			self:next()
		else
			return value
		end
	end
end

local INFIX = {
	[1] = { "||" }, [2] = { "&&" }, [3] = { "|" }, [4] = { "^" }, [5] = { "&" },
	[6] = { "==", "!=" }, [7] = { "<", ">", "<=", ">=" }, [8] = { "<<", ">>" },
	[9] = { "+", "-" }, [10] = { "*", "/", "%" },
}
---@type table<string, integer>
local PRECEDENCE = {}
for level = 1, #INFIX do
	for _, symbol in ipairs(INFIX[level]) do PRECEDENCE[symbol] = level end
end

---@param value lye.cdef.strict.Expr
---@param priority integer
---@return lye.cdef.strict.Expr
function Parser:exprInfix(value, priority)
	while true do
		local token = self.tok
		if priority == 0 and token.kind == "punct" and token.text == "?" then
			self:next()
			local right = self:exprComma()
			self:check(":")
			local third = self:exprSub(0)
			local chosen = value.value ~= 0 and right or third
			value = valueInt(chosen.value, chosen.id, chosen.type)
			goto continue
		end
		if token.kind ~= "punct" then return value end
		local symbol = token.text
		local level = PRECEDENCE[symbol]
		if level == nil or level < priority then
			-- `?` has its own level above `||`.
			return value
		end
		self:next()
		local right
		if symbol == "*" then
			right = self:exprUnary()
		elseif symbol == "/" or symbol == "%" then
			right = self:exprUnary()
		else
			right = self:exprSub(level + 1)
		end
		if symbol == "||" then
			value = valueInt((value.value ~= 0 or right.value ~= 0) and 1 or 0)
		elseif symbol == "&&" then
			value = valueInt((value.value ~= 0 and right.value ~= 0) and 1 or 0)
		elseif symbol == "|" then
			value = valueInt(value.value | right.value, value.id > right.id and value.id or right.id,
				arithmeticType(value, right))
		elseif symbol == "^" then
			value = valueInt(value.value ~ right.value, value.id > right.id and value.id or right.id,
				arithmeticType(value, right))
		elseif symbol == "&" then
			value = valueInt(value.value & right.value, value.id > right.id and value.id or right.id,
				arithmeticType(value, right))
		elseif symbol == "==" or symbol == "!=" or symbol == "<" or symbol == ">" or symbol == "<="
			or symbol == ">=" then
			local leftSigned = value.id == "int" and right.id == "int"
			local a, b = value.value, right.value
			if leftSigned then a, b = int32(a), int32(b) end
			local result
			if symbol == "==" then result = a == b
			elseif symbol == "!=" then result = a ~= b
			elseif symbol == "<" then result = a < b
			elseif symbol == ">" then result = a > b
			elseif symbol == "<=" then result = a <= b
			else result = a >= b end
			value = valueInt(result and 1 or 0)
		elseif symbol == "<<" then
			value = valueInt(value.value << (right.value & 31), value.id, value.type)
		elseif symbol == ">>" then
			local shift = right.value & 31
			if value.id == "int" then
				-- C's right shift of a negative signed value is arithmetic; LuaJIT's bitwise
				-- shift on a Lua number is not.
				value = valueInt(math.floor(int32(value.value) / (2 ^ shift)), value.id,
					value.type)
			else
				value = valueInt(math.floor(value.value / (2 ^ shift)), value.id, value.type)
			end
		elseif symbol == "+" then
			value = valueInt(value.value + right.value,
				value.id > right.id and value.id or right.id, arithmeticType(value, right))
		elseif symbol == "-" then
			value = valueInt(value.value - right.value,
				value.id > right.id and value.id or right.id, arithmeticType(value, right))
		elseif symbol == "*" then
			value = valueInt(value.value * right.value,
				value.id > right.id and value.id or right.id, arithmeticType(value, right))
		elseif symbol == "/" or symbol == "%" then
			local id = value.id > right.id and value.id or right.id
			if right.value == 0
				or (id == "int" and value.value == 0x80000000 and int32(right.value) == -1) then
				self:raise("invalid value", nil)
			end
			if id == "int" then
				-- C truncates signed division and modulo toward zero; `math.floor` does not.
				local a, b = int32(value.value), int32(right.value)
				local quotient = a / b
				quotient = quotient >= 0 and math.floor(quotient) or math.ceil(quotient)
				if symbol == "/" then
					value = valueInt(quotient, id, arithmeticType(value, right))
				else
					value = valueInt(a - quotient * b, id, arithmeticType(value, right))
				end
			else
				if symbol == "/" then
					value = valueInt(math.floor(value.value / right.value), id,
						arithmeticType(value, right))
				else
					value = valueInt(value.value % right.value, id, arithmeticType(value, right))
				end
			end
		end
		::continue::
	end
end

---@param priority integer
---@return lye.cdef.strict.Expr
function Parser:exprSub(priority)
	local value = self:exprUnary()
	return self:exprInfix(value, priority)
end

---@return lye.cdef.strict.Expr
function Parser:exprComma()
	local value
	repeat
		value = self:exprSub(0)
	until not self:opt(",")
	return value
end

---@return lye.cdef.strict.Expr
function Parser:exprKint()
	local value = self:exprSub(0)
	if not isInteger(value.type) then self:raise("invalid value", nil) end
	return value
end

---@return integer
function Parser:exprKsize()
	local value = self:exprKint()
	if value.value >= 0x80000000 then
		self:raise("size of C type is unknown or too large", nil)
	end
	return value.value
end

--- `lj_ctype_info_raw` for our types: size and alignment of the value.
---@param value lye.cdef.strict.CType?
---@return integer? size
---@return integer align
local function typeInfo(value)
	local type = raw(value)
	if type == nil then return nil, 0 end
	if type.kind == "enum" then
		return type.size, type.align or 0
	end
	return type.size, type.align or 0
end

---@param wantsSize boolean
---@return lye.cdef.strict.Expr
function Parser:exprSizeof(wantsSize)
	local type
	if self:opt("(") then
		if self:isTypeDecl() then
			type = self:declAbstract()
		else
			type = self:exprComma().type
		end
		self:check(")")
	else
		type = self:exprUnary().type
	end
	local size, align = typeInfo(type)
	if wantsSize then
		if size ~= nil then
			return valueInt(size, "uint", numberType(4, true))
		elseif not (type and type.kind == "chararray") then
			self:raise("size of C type is unknown or too large", nil)
		end
	end
	return valueInt(1 << align, "uint", numberType(4, true))
end

-- ---------------------------------------------------------------------------
-- Interning

--- `cp_decl_intern`: fold the declaration chain, with its size and type checks.
---@param decl lye.cdef.strict.Decl
---@return lye.cdef.strict.CType the interned type
function Parser:intern(decl)
	local chain = decl.chain
	---@type lye.cdef.strict.CType
	local current = assert(chain[1])
	-- The mode and vector-size attributes change a scalar before any declarator wraps it.
	if current.kind == "num" and not current.bool then
		local msize = decl.attr.msize
		if msize ~= nil and (not current.fp or msize == 4 or msize == 8) then
			local copy = numberType(msize, current.unsigned, current.fp, false, current.const)
			copy.align = math.min(fls(msize), 4)
			current = copy
		end
		local vsize = decl.attr.vsize
		if vsize ~= nil and current.size ~= nil and vsize >= fls(current.size) then
			local elem = current
			local total = 2 ^ vsize
			local align = math.min(vsize, 4)
			if (elem.align or 0) > align then align = elem.align end
			current = { kind = "array", elem = elem, length = total / assert(elem.size), vla = false,
				vector = true, size = total, align = align }
		end
	end
	local csize = current.size
	local cinfo = current
	for index = 2, #chain do
		local wrapper = chain[index]
		local kind = wrapper.kind
		if kind == "function" then
			if cinfo ~= nil and (assert(raw(cinfo)).kind == "function" or isRefArray(cinfo)) then
				self:raise("invalid C type", nil)
			end
			current = functionType(current, assert(wrapper.params), wrapper.variadic)
			csize = nil
			cinfo = current
		elseif kind == "attrib" then
			-- Already folded into the type by the caller.
			current = attribType(current, wrapper.align)
			csize = current.size
			cinfo = current
		elseif kind == "pointer" then
			if cinfo ~= nil and isRef(cinfo) then
				self:raise("invalid C type", nil)
			end
			current = pointerType(current, wrapper.ref, wrapper.size, wrapper.align)
			csize = current.size
			cinfo = current
		elseif kind == "array" then
			if not wrapper.copied then
				if cinfo ~= nil and isRef(cinfo) then self:raise("invalid C type", nil) end
				if isVlType(cinfo) or csize == nil then
					self:raise("size of C type is unknown or too large", nil)
				end
				if wrapper.length ~= nil then
					local total = wrapper.length * csize
					if total >= 0x80000000 then
						self:raise("size of C type is unknown or too large", nil)
					end
				end
			end
			local length = wrapper.length
			local size = length ~= nil and length * assert(csize) or nil
			if wrapper.copied and wrapper.size ~= nil then size = wrapper.size end
			local align = wrapper.align or 0
			if cinfo ~= nil and (cinfo.align or 0) > align then align = cinfo.align end
			current = { kind = "array", elem = current, length = wrapper.length,
				vla = wrapper.vla or false, vector = wrapper.vector or false, size = size,
				align = align }
			csize = size
			cinfo = current
		else
			self:raise("invalid C type", nil)
		end
	end
	return current
end

-- ---------------------------------------------------------------------------
-- Declarators

--- `cp_declarator`.
---@param decl lye.cdef.strict.Decl
function Parser:declarator(decl)
	self.depth = self.depth + 1
	if self.depth > MAX_DECL_DEPTH then self:raise("chunk has too many syntax levels", nil) end

	while true do
		if self:opt("*") then
			self:declAttributes(decl)
			self:pushPointer(decl, false)
		elseif self:opt("&") or self:opt("&&") then
			decl.attr.const = nil
			decl.attr.msize = nil
			self:pushPointer(decl, true)
		else
			break
		end
	end

	local inner = false
	if self:opt("(") then
		self:declAttributes(decl)
		if (decl.mode == "abstract" or decl.mode == "both" or decl.mode == "field") and
			((self.tok.kind == "punct" and self.tok.text == ")") or self:isTypeDecl()) then
			inner = "function"
		else
			local saved = decl.pos
			self:declarator(decl)
			self:check(")")
			decl.pos = saved
			inner = "declarator"
		end
	elseif self.tok.kind == "ident" then
		if decl.mode ~= "direct" and decl.mode ~= "field" and decl.mode ~= "both" then
			self:errToken("EOF")
		end
		decl.name = assert(self.tok.text)
		decl.nameid = self:lookup(assert(decl.name)) ~= nil and true or nil
		self:next()
	else
		if decl.mode ~= "abstract" and decl.mode ~= "field" and decl.mode ~= "both" then
			self:errToken("IDENT")
		end
	end

	if inner == "function" then
		-- The `(` opened the parameter list of a function declarator.
		self:declFunc(decl)
	end

	while true do
		if self:opt("[") then
			self:declArray(decl)
		elseif self:opt("(") then
			self:declFunc(decl)
		else
			break
		end
	end

	if decl.mode == "field" and self.tok.kind == "punct" and self.tok.text == ":" then
		decl.colonToken = self.tok
	end
	if decl.mode == "field" and self:opt(":") then
		decl.bits = self:exprKsize()
	end

	self:declAttributes(decl)
	-- `cp_push_attributes`: an alignment attribute on a non-field wraps the type.
	if decl.attr.aligned and decl.mode ~= "field" then
		local top = decl.chain[decl.pos]
		if not (top and top.kind == "function") then
			self:addWrapper(decl, { kind = "attrib", align = decl.attr.align })
		end
	end

	self.depth = self.depth - 1
end

---@param decl lye.cdef.strict.Decl
function Parser:declArray(decl)
	local length
	local vla = false
	local attrs = {}
	local savedAttr = decl.attr
	decl.attr = attrs
	self:declAttributes(decl)
	decl.attr = savedAttr
	if self:opt("?") then
		vla = true
	elseif not (self.tok.kind == "punct" and self.tok.text == "]") then
		length = self:exprKsize()
	end
	self:check("]")
	local wrapper = { kind = "array", length = length, vla = vla }
	if attrs.align then wrapper.align = attrs.align end
	self:addWrapper(decl, wrapper)
end

---@param decl lye.cdef.strict.Decl
function Parser:declFunc(decl)
	local params, variadic = {}, false
	if not (self.tok.kind == "punct" and self.tok.text == ")") then
		repeat
			if self:opt(".") then
				self:check(".")
				self:check(".")
				variadic = true
				break
			end
			local param = self:newDecl()
			self:declSpec(param, { REGISTER = true })
			param.mode = "both"
			self:declarator(param)
			local type = assert(raw(self:intern(param)))
			if type.kind == "void" then break end
			if type.kind == "array" then
				type = pointerType(assert(type.elem), false)
			elseif type.kind == "function" then
				type = pointerType(type, false)
			end
			params[#params + 1] = type
		until not self:opt(",")
	end
	self:check(")")
	if self:opt("{") then
		local level = 1
		while true do
			if self.tok.kind == "punct" and self.tok.text == "{" then
				level = level + 1
			elseif self.tok.kind == "punct" and self.tok.text == "}" then
				level = level - 1
				if level == 0 then break end
			elseif self.tok.kind == "eof" then
				self:errToken("}")
			end
			self:next()
		end
		-- `cp->tok = ';'`: the `}` was lexed (the input is positioned after it), but its token is
		-- replaced, not consumed again.
		self.tok = { kind = "punct", text = ";", start = self.tok.start, stop = self.tok.stop,
			line = self.line }
	end
	self:addWrapper(decl, { kind = "function", params = params, variadic = variadic })
end

--- `cp_decl_abstract`.
---@return lye.cdef.strict.CType
function Parser:declAbstract()
	local decl = self:newDecl()
	self:declSpec(decl, {})
	decl.mode = "abstract"
	self:declarator(decl)
	return self:intern(decl)
end

-- ---------------------------------------------------------------------------
-- Specifiers

--- The type a typedef name stands for; builtins first, then the workspace's names.
---@param name string
---@return lye.cdef.strict.CType
function Parser:typedefType(name)
	local size = BUILTIN_SIZE[name]
	if size ~= nil then
		return numberType(size, BUILTIN_UNSIGNED[name] or false)
	end
	local entry = self:lookup(name)
	return entry and entry.type or numberType(4)
end

--- `cp_decl_spec`.
---@param decl lye.cdef.strict.Decl
---@param allowed table<string, boolean>
---@return table<string, boolean> storage class flags
function Parser:declSpec(decl, allowed)
	decl.attr = {}
	decl.chain = {}
	decl.pos = 1
	decl.name = nil
	decl.nameid = nil
	decl.bits = nil
	decl.mode = "direct"

	---@type table<string, boolean>
	local cds = {}
	local sz = 0
	---@type lye.cdef.strict.CType?
	local tdef = nil

	while true do
		self:declAttributes(decl)
		local token = self.tok
		local keyword = token.kind == "kw" and token.kw or nil
		local index = keyword ~= nil and DECL_INDEX[keyword] or nil
		if index ~= nil and index <= DECL_LAST_FLAG then
			local bit = assert(keyword)
			if token.size and token.size ~= 0 then
				if sz ~= 0 then break end
				sz = token.size
			end
			cds[bit] = true
			if bit == "LONG" and cds.LONG then cds.LONGLONG = true end
			if SCL_NAMES[bit] then
				if not allowed[bit] then self:raise("bad storage class", token) end
			elseif tdef ~= nil then
				break
			end
			self:next()
		elseif sz ~= 0 or tdef ~= nil or cds.SHORT or cds.LONG or cds.SIGNED or cds.UNSIGNED
			or cds.COMPLEX then
			break
		elseif token.kind == "kw" and token.kw == "STRUCT" then
			tdef = self:declStruct(decl, false)
		elseif token.kind == "kw" and token.kw == "UNION" then
			tdef = self:declStruct(decl, true)
		elseif token.kind == "kw" and token.kw == "ENUM" then
			tdef = self:declEnum(decl)
		elseif token.kind == "ident" and (function()
			local entry = self:lookup(assert(token.text))
			return entry ~= nil and entry.kind == "typedef"
		end)() then
			tdef = self:typedefType(assert(token.text))
			self:next()
		else
			break
		end
	end

	-- Complex types use the predefined complex scalar; that is what `sz` selected.
	if cds.COMPLEX then
		local size = sz == 4 and 8 or 16
		tdef = { kind = "num", size = size, align = fls(size), fp = true, complex = true }
	end

	---@type lye.cdef.strict.CType
	local base
	if tdef ~= nil then
		base = tdef
		if decl.attr.const and base.kind == "num" and not base.const then
			local held = base --[[@as lye.cdef.strict.CType]]
			base = numberType(held.size, held.unsigned, held.fp, held.bool, true)
		end
	elseif cds.VOID then
		base = voidType(decl.attr.const)
		decl.attr.const = nil
	else
		local unsigned = cds.UNSIGNED and true or false
		local size, fp, bool = sz, false, false
		if cds.BOOL then
			for bit in pairs(cds) do
				if bit ~= "BOOL" and bit ~= "INT" and bit ~= "SIGNED" and bit ~= "UNSIGNED"
					and not SCL_NAMES[bit] then
					self:raise("invalid C type", nil)
				end
			end
			bool = true
			if not cds.SIGNED then unsigned = true end
			if size == 0 then size = 1 end
		elseif cds.FP then
			fp = true
			if cds.LONG then size = 16 end
		elseif cds.CHAR then
			-- A plain `char` takes the ABI's signedness, as LuaJIT's `CTF_UCHAR` does: unsigned on
			-- ARM and PowerPC Linux, signed on x86 and Apple. `signed`/`unsigned char` say theirs.
			if not cds.SIGNED and not cds.UNSIGNED then unsigned = self.unsignedChar end
		elseif cds.SHORT then
			size = 2
		elseif cds.LONGLONG then
			size = 8
		elseif cds.LONG then
			size = 8
		elseif size == 0 then
			if not (cds.SIGNED or cds.UNSIGNED) then
				self:raise("declaration specifier expected", self.tok)
			end
			size = 4
		end
		base = numberType(size, unsigned, fp, bool, decl.attr.const)
		decl.attr.const = nil
	end

	decl.chain[1] = assert(base)
	decl.pos = 1
	decl.specTop = 1
	decl.specPos = 1
	decl.specAttr = {}
	for key, value in pairs(decl.attr) do decl.specAttr[key] = value end
	local storage = {}
	for _, name in ipairs({ "TYPEDEF", "EXTERN", "STATIC", "AUTO", "REGISTER" }) do
		if cds[name] then storage[name] = true end
	end
	return storage
end

--- `cp_struct_name`: the tag lookup, the implicit declaration and the redefinition checks.
---@param kind string "struct", "union" or "enum"
---@param decl lye.cdef.strict.Decl
---@return lye.cdef.strict.CType tag
---@return string?
function Parser:structName(kind, decl)
	-- `cp_next` consumes the struct/union/enum keyword.
	self:next()
	local saved = self.tmask
	self.tmask = "struct"
	self:declAttributes(decl)
	self.tmask = saved

	local name
	local tag
	if not (self.tok.kind == "punct" and self.tok.text == "{") then
		if self.tok.kind ~= "ident" then self:errToken("IDENT") end
		name = assert(self.tok.text)
		local found = self.tags[name] or self:externalTag(name)
		if found ~= nil and not found.external
			and (found.kind ~= kind
				or (kind == "struct" and (found.union and true or false) ~= (kind == "union"))) then
			self:raise("attempt to redefine '" .. name .. "'", nil)
		end
		if found ~= nil and (found.external or
			(found.kind == kind
				and (kind ~= "struct" or (found.union and true or false) == (kind == "union")))) then
			tag = found
		else
			-- Another block's tag of a different kind is a runtime redefinition whose order is
			-- unknown: read this block as declaring its own tag and stay silent, as the plan asks.
			tag = kind == "enum" and enumType(name) or structType(name, kind == "union")
			tag.external = false
			if name then self.tags[name] = tag end
		end
		self:next()
	else
		tag = kind == "enum" and enumType(nil) or structType(nil, kind == "union")
		name = nil
	end
	if self.tok.kind == "punct" and self.tok.text == "{" then
		-- A tag another block completed may be defined again here: the runtime order is unknown,
		-- and the caller replaces this block's answer for it.
		if (tag.size ~= nil and not tag.external) or tag.beingDefined then
			self:raise("attempt to redefine '" .. (name or "") .. "'", nil)
		end
		tag.beingDefined = true
	end
	return tag, name
end

---@param decl lye.cdef.strict.Decl
---@param union boolean
---@return lye.cdef.strict.CType
function Parser:declStruct(decl, union)
	local tag, name = self:structName(union and "union" or "struct", decl)
	-- A tag from another block may already be complete; a definition in this block replaces it
	-- rather than failing, because the runtime order is unknown.
	if tag.external and tag.size ~= nil and self.tok.kind == "punct" and self.tok.text == "{" then
		tag = structType(name, union)
		if name then self.tags[name] = tag end
	end
	if self:opt("{") then
		local fields = {}
		local lastdecl = false
		while not (self.tok.kind == "punct" and self.tok.text == "}") do
			local field = self:newDecl()
			local storage = self:declSpec(field, { STATIC = true })
			field.mode = storage.STATIC and "direct" or "field"
			while true do
				if lastdecl then self:errToken("}") end
				field.bits = nil
				self:declarator(field)
				local type = self:intern(field)
				if storage.STATIC then
					-- A static constant defined in the struct namespace.
					local plain = assert(raw(type))
					if not isInteger(type) or not plain.const or plain.size == nil or plain.size > 4 then
						self:raise("invalid C type", nil)
					end
					self:check("=")
					local value = self:exprSub(0)
					local constant = narrowConstant(value.value, assert(plain.size), plain.unsigned == true)
					fields[#fields + 1] = { name = field.name, type = constvalType(plain, constant),
						constant = constant }
					if field.name then
						self.names[field.name] = { kind = "constval", value = constant,
							id = plain.unsigned and "uint" or "int", type = plain }
					end
				else
					local bits = field.bits
					local plain = assert(raw(type))
					if bits == nil then
						if plain.kind == "array" and plain.size == nil then lastdecl = true end
						if not field.name then
							if not ((plain.kind == "struct" and not plain.vla) or plain.kind == "enum") then
								self:errToken("IDENT")
							end
							fields[#fields + 1] = { type = type, subtype = true }
						else
							fields[#fields + 1] = { name = field.name, type = type }
						end
					else
						if not isIntegerOrBool(type) or (bits == 0 and field.name)
							or plain.size == nil or 8 * plain.size > 32
							or bits > ((plain.bool) and 1 or 8 * plain.size) then
							-- The `:` token is what the C parser names.
							local colon = field.colonToken or self.tok
							self:raise("invalid value", colon)
						end
						fields[#fields + 1] = { name = field.name, type = type, bits = bits }
					end
				end
				if not self:opt(",") then break end
				self:resetDecl(field)
			end
			self:check(";")
		end
		self:check("}")
		self:declAttributes(decl)
		tag.fields = fields
		tag.beingDefined = nil
		self:layoutStruct(tag, decl.attr)
		tag.external = false
	elseif name ~= nil and tag.external == nil then
		tag.external = false
	end
	return tag
end

--- `cp_struct_layout`: the field offsets, the struct size and alignment, and the size errors.
---@param tag lye.cdef.strict.CType
---@param attrs lye.cdef.strict.Attr
function Parser:layoutStruct(tag, attrs)
	local bofs, bmaxofs = 0, 0
	local maxalign = 0
	if attrs.aligned then maxalign = attrs.align or maxalign end
	local sinfoUnion = tag.union
	local pack = assert(self.packstack[self.curpack])
	local vla = false
	local fields = assert(tag.fields)
	for _, field in ipairs(fields) do
		if field.subtype or field.bits ~= nil or (field.name ~= nil and field.constant == nil) then
			local type = assert(raw(field.type))
			local size = type.size
			local align = type.align or 0
			local fieldAttr = field.attr
			local bsz = field.bits
			if size == nil then
				if not (type.kind == "array" and not sinfoUnion) then
					self:raise("size of C type is unknown or too large", nil)
				end
				bsz = 0
				size = 0
			end
			if size >= 0x20000000 then
				self:raise("size of C type is unknown or too large", nil)
			end
			if type.kind == "array" and type.vla then vla = true end
			if type.kind == "struct" and type.vla then vla = true end
			local csz = 8 * size
			if fieldAttr and fieldAttr.aligned and fieldAttr.align and fieldAttr.align > align then
				align = fieldAttr.align or align
			end
			if (fieldAttr and fieldAttr.packed) or attrs.packed then
				if fieldAttr and fieldAttr.align then align = fieldAttr.align or align
				elseif not (attrs.aligned and align == attrs.align) then
					-- packed packs to byte alignment unless an explicit alignment is written
					align = 0
				end
			end
			if pack < align then align = pack end
			if align > maxalign and (bsz or 0) ~= 0 then maxalign = align or maxalign end
			local amask = (8 << align) - 1
			if bsz == nil or field.subtype then
				bsz = csz
				bofs = math.floor((bofs + amask) / (amask + 1)) * (amask + 1)
				field.offset = math.floor(bofs / 8)
			else
				if bsz == 0 or (fieldAttr and fieldAttr.aligned)
					or (not (tag.packed or attrs.packed)
						and ((bofs & amask) + bsz > csz)) then
					bofs = math.floor((bofs + amask) / (amask + 1)) * (amask + 1)
				end
				if bsz == csz and (bofs & amask) == 0 then
					field.offset = math.floor(bofs / 8)
				else
					if csz > amask + 1 and bsz <= amask + 1 then csz = amask + 1 end
					field.offset = math.floor((bofs - (bofs % csz)) / 8)
				end
			end
			if sinfoUnion then
				if bsz > bmaxofs then bmaxofs = bsz end
			else
				bofs = bofs + bsz
			end
		end
	end
	tag.align = maxalign
	bofs = sinfoUnion and bmaxofs or bofs
	local finalMask = (8 << maxalign) - 1
	tag.size = math.floor((bofs + finalMask) / (finalMask + 1))
	tag.vla = vla
end

--- `cp_decl_enum`.
---@param decl lye.cdef.strict.Decl
---@return lye.cdef.strict.CType
function Parser:declEnum(decl)
	local tag, name = self:structName("enum", decl)
	if tag.external and tag.size ~= nil and self.tok.kind == "punct" and self.tok.text == "{" then
		tag = enumType(name)
		if name then self.tags[name] = tag end
	end
	if self:opt("{") then
		local value = 0
		local id = "int"
		repeat
			if self.tok.kind ~= "ident" then self:errToken("IDENT") end
			local existing = self:lookup(assert(self.tok.text))
			if existing ~= nil and not existing.external then
				self:raise("attempt to redefine '" .. assert(self.tok.text) .. "'", nil)
			end
			local constantName = assert(self.tok.text)
			self:next()
			if self:opt("=") then
				local parsed = self:exprKint()
				value = parsed.value
				id = parsed.id
				if id == "uint" then
					if int32(value) >= 0 then id = "int" end
				else
					id = "int"
				end
			end
			self.names[constantName] = { kind = "constval", value = value, id = id,
				type = numberType(4, id == "uint") }
			-- The name is declared here now: a second declaration in this same string is a
			-- redefinition, not another block's declaration.
			self.externalNames[constantName] = nil
			value = (value + 1) & 0xffffffff
			if value == 0x80000000 then id = "uint" end
			if not self:opt(",") then break end
		until self.tok.kind == "punct" and self.tok.text == "}"
		self:check("}")
		tag.size = 4
		tag.align = 2
		tag.external = false
	end
	return tag
end

-- ---------------------------------------------------------------------------
-- Top level

function Parser:pragma()
	local pragmaLine = self.line
	self:next()
	if self.tok.kind == "ident" and self.tok.text == "pack" then
		self:next()
		self:check("(")
		if self.tok.kind == "ident" then
			if self.tok.text == "push" then
				if self.curpack < MAX_PACKSTACK - 1 then
					self.packstack[self.curpack + 1] = self.packstack[self.curpack]
					self.curpack = self.curpack + 1
				else
					self:raise("chunk has too many syntax levels", self.tok)
				end
			elseif self.tok.text == "pop" then
				if self.curpack > 0 then self.curpack = self.curpack - 1 end
			else
				self:raise("unexpected symbol", self.tok)
			end
			self:next()
			if not self:opt(",") then
				self:check(")")
				return
			end
		end
		if self.tok.kind == "int" then
			local value = self.tok.value
			self.packstack[self.curpack] = value ~= 0 and fls(assert(value)) or 0
			self:next()
		else
			self.packstack[self.curpack] = 255
		end
		self:check(")")
	else
		while self.tok.kind ~= "eof" and self.line == pragmaLine do self:next() end
	end
end

---@param hashLine integer
function Parser:lineDirective(hashLine)
	local newline = assert(self.tok.value)
	self:next()
	while self.tok.kind ~= "eof" and self.line == hashLine do self:next() end
	self.line = newline
end

function Parser:declMulti()
	local first = true
	while self.tok.kind ~= "eof" do
		if self:opt(";") then
			first = false
			goto continue
		end
		if self.tok.kind == "punct" and self.tok.text == "#" then
			local hashLine = self.line
			local hash = self.tok
			self:next()
			if self.tok.kind == "int" then
				self:lineDirective(hashLine)
				goto continue
			elseif self.tok.kind == "ident" and self.tok.text == "line" then
				self:next()
				if self.tok.kind ~= "int" then self:errToken("IDENT") end
				self:lineDirective(hashLine)
				goto continue
			elseif self.tok.kind == "ident" and self.tok.text == "pragma" then
				self:pragma()
				goto continue
			else
				self:raise("unexpected symbol", self.tok)
			end
		end

		local decl = self:newDecl()
		local storage = self:declSpec(decl, { TYPEDEF = true, EXTERN = true, STATIC = true })
		local base = raw(decl.chain[1])
		if (self.tok.kind == "eof" or (self.tok.kind == "punct" and self.tok.text == ";"))
			and base and (base.kind == "struct" or base.kind == "enum") then
			goto declEnd
		end
		while true do
			self:declarator(decl)
			local type = self:intern(decl)
			if decl.name and not decl.nameid then
				if storage.TYPEDEF then
					self.names[decl.name] = { kind = "typedef", type = type }
				elseif assert(raw(type)).kind == "function" then
					self.names[decl.name] = { kind = "function", type = type }
				elseif storage.STATIC then
					local plain = assert(raw(type))
					if not isInteger(type) or not plain.const or plain.size == nil or plain.size > 4 then
						self:raise("invalid C type", nil)
					end
					self:check("=")
					local value = self:exprSub(0)
					local constant = narrowConstant(value.value, assert(plain.size), plain.unsigned == true)
					self.names[decl.name] = { kind = "constval", value = constant,
						id = plain.unsigned and "uint" or "int", type = plain }
				else
					self.names[decl.name] = { kind = "extern", type = type }
				end
			end
			if not self:opt(",") then break end
			self:resetDecl(decl)
		end
		::declEnd::
		if self.tok.kind == "eof" and first then break end
		first = false
		self:check(";")
		::continue::
	end
end

-- ---------------------------------------------------------------------------

--- Whether a plain `char` is unsigned for the LuaJIT running this: the same `(char)-1 > 0` test
--- LuaJIT's own `CTF_UCHAR` makes when it is compiled.
local HOST_UNSIGNED_CHAR = tonumber(require("ffi").new("char", -1)) > 0

--- Parse a cdef text strictly.
---
---@class lye.cdef.strict.Options
---@field strict boolean?
---@field names table<string, lye.cdef.strict.CType>?
---@field constants table<string, { value: integer, unsigned: boolean? }>?
---@field tags table<string, { kind: string?, union: boolean?, size: integer?, align: integer?, fields: lye.cdef.strict.Field[]?, vla: boolean? }>?
---@field external { name: fun(name: string): table<string, unknown>?, tag: fun(name: string): table<string, unknown>? }?
---@field unsignedChar boolean? whether a plain `char` is unsigned; the running LuaJIT's ABI when absent

---@param text string
---@param options lye.cdef.strict.Options?
---@return { message: string, start: integer, stop: integer }? error the offending `start`/`stop` are offsets into `text`
---@return unknown[]? tokens the same stream in the tolerant parser's token shape, when it can be reused (no `#` line, string or character literal)
function strict.parse(text, options)
	options = options or {}
	local unsignedChar = options.unsignedChar
	if unsignedChar == nil then unsignedChar = HOST_UNSIGNED_CHAR end
	local external = options.external
	local parser = setmetatable({
		text = text, i = 1, line = 1, c = 1, tok = { kind = "eof", start = 1, stop = 0, spell = "" },
		names = {}, externalNames = {}, externalConstants = {}, externalTags = {},
		externalLookup = external and external.name or nil,
		externalTagLookup = external and external.tag or nil,
		tags = {}, tmask = "default", tokenList = {},
		packstack = { [0] = 255 }, curpack = 0, depth = 0, sb = {},
		unsignedChar = unsignedChar,
	}, Parser)
	for name in pairs(BUILTIN_TYPEDEF) do
		parser.names[name] = { kind = "typedef", type = parser:typedefType(name) }
	end
	if options.names then
		for name, type in pairs(options.names) do
			parser.externalNames[name] = { kind = "typedef", type = type or numberType(4) }
		end
	end
	if options.constants then
		for name, constant in pairs(options.constants) do
			parser.externalConstants[name] = constant
		end
	end
	if options.tags then
		for name, tag in pairs(options.tags) do
			parser.externalTags[name] = {
				kind = tag.kind or "struct", name = name, union = tag.union or false,
				size = tag.size, align = tag.align or 0, fields = tag.fields or {}, external = true,
				vla = tag.vla or false,
			}
		end
	end
	local ok, raised = pcall(function()
		parser.c = parser:get()
		parser:next()
		parser:declMulti()
	end)
	if not ok then
		local failed = raised --[[@as { message?: string, start?: integer, stop?: integer }|unknown]]
		if type(failed) == "table" and failed.message then
			local at = parser.tok or { start = 1, stop = 1 }
			return { message = failed.message, start = failed.start or at.start,
				stop = failed.stop or failed.start or at.stop }
		end
		error(failed, 0)
	end
	return nil
end

return strict
