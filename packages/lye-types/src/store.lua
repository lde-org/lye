--[[
	Storage and interning.

	A store keeps one row per type in FFI columns: `kinds`, `flags`, `hashes`, `nexts` (the bucket
	chain) and `offsets`, the start of the row's payload in the shared `words` column. Every kind
	lays its payload out as the words `lye-types.layout` describes, so there are no per-kind
	columns. The columns are opaque to the garbage collector and grow by doubling; a column pointer
	is read from the store at each use and never held across a call that can intern.

	A row hash is structural: it mixes the kind, the flags, the hashes of the child rows and the
	rapidhash of each name, never an id. Equal structures hash equally in every store and every
	process, and renumbering rows (compaction) leaves every hash as it was. A candidate is accepted
	only when its kind, flags and words all match.

	A local store's ids start at LOCAL_BASE and its columns are indexed by `id - LOCAL_BASE`. A row
	lives in the global store unless one of its children is local, so a local store only holds what
	cannot be shared, and dies as a whole.

	Declarations (`---@class`, `---@alias`) are identified by (file, name). Their binding (a body,
	parents, fields, generic parameter names) is a replaceable link held by the declaration; interned
	rows are never mutated. A class row holds its declaration id and positional arguments; the
	binding is read through the declaration.

	A local store is owned by its caller, normally the per-file signature layer. The caller calls
	`drop(st)` at the end of every request; compaction refuses to run while any local store is live.
]]

local bit = require("bit")
local ffi = require("ffi")
local kind = require("lye-types.kind")
local layout = require("lye-types.layout")
local names = require("lye-types.names")
local buffer = require("string.buffer")
local rapidhash = require("rapidhash")
local alloc = require("lye-lexer.alloc")

local TEST_SETUP = package.loaded["lye-lexer.testing.setup"] --[[@as { checkIds: boolean? }?]]
local CHECK_IDS = TEST_SETUP ~= nil and TEST_SETUP.checkIds == true

local textOf

local KIND = kind.KIND
local FLAG = kind.FLAG
local LOCAL_BASE = kind.LOCAL_BASE
local LOCAL_LIMIT = kind.LOCAL_LIMIT
local CODE = layout.CODE
local TEXT_BIT = layout.TEXT_BIT
local codesOf = layout.codesOf
local nameHash = names.nameHash
local nameText = names.nameText


local band, bxor, rshift, rol, tobit = bit.band, bit.bxor, bit.rshift, bit.rol, bit.tobit

-- Word positions of the shared payload layouts. Every kind's prefix starts at the row's offset.
local OBJECT_COUNT, OBJECT_KEY, OBJECT_KEY_TYPE, OBJECT_VALUE, OBJECT_FIRST = 0, 1, 2, 3, 4
local CLASS_DECL, CLASS_ARG_COUNT, CLASS_FIRST_ARG = 0, 1, 2
local FN_PARAM_COUNT, FN_VALUE_COUNT, FN_OVERLOAD_COUNT, FN_GENERIC_COUNT, FN_PREDICATE_COUNT = 0, 1, 2, 4, 5
local FN_FIRST_PARAM = 6

---@class lye.types.ffi.doubleBits
---@field d number
---@field u ffi.array<ffi.uint32_t>

--- The builtin row of each payload-free primitive kind, allocated first so its id never moves.
---@type table<integer, integer>
local BUILTIN = {}

--- The one global store, with the hot columns mirrored in locals and refreshed whenever those
--- columns grow or compact. Type ids are read on nearly every check step and a table field
--- lookup per kind/word read cost a measurable slice of the body profile.
---@type lye.types.Store
local global
---@type ffi.array<ffi.uint8_t>
local globalKinds
---@type ffi.array<ffi.uint32_t>
local globalOffsets
---@type ffi.array<ffi.uint32_t>
local globalWords
local globalCount = 0

---@class lye.types.Holder
---@field ids integer[]|ffi.array<ffi.uint32_t>
-- explicit length for an FFI column
---@field count integer?
-- row in the store's holder list, for O(1) removal
---@field index integer?

---@class lye.types.FieldMeta
---@field visibility string?
---@field ["const"] boolean?
---@field deprecated boolean?
---@field optional boolean?

---@class lye.types.DeclDef
---@field names string[]
---@field nameIds integer[]
---@field types integer[]
---@field parentIds integer[]
---@field index lye.types.IndexSignature?
---@field meta table<string, lye.types.FieldMeta>?
-- the workspace answering unresolved (0) field slots; nil for a bound row
---@field lazy table<unknown, unknown>?
---@field lazyFile integer?
---@field lazyClass integer?

---@class lye.types.IndexSignature
---@field key string
---@field keyType integer?
---@field type integer
---@field total boolean? every key of an opaque key type is present

---@class lye.types.InstEntry
---@field args integer[]
---@field id integer
---@field next lye.types.InstEntry?

---@class lye.types.FnGenerics
---@field names table<string, boolean>
---@field nameIds integer[]
---@field constraints table<string, integer>
---@field consts table<string, boolean>?

---@class lye.types.Store
---@field isLocal boolean
---@field box table<string, any>
---@field sentinel ffi.array<ffi.uint8_t>?
---@field released boolean?
---@field epoch integer
---@field global lye.types.Store
---@field base integer
---@field count integer
---@field capacity integer
---@field kinds ffi.array<ffi.uint8_t>
---@field flags ffi.array<ffi.uint32_t>
---@field hashes ffi.array<ffi.int32_t>
---@field nexts ffi.array<ffi.uint32_t>
---@field offsets ffi.array<ffi.uint32_t>
---@field words ffi.array<ffi.uint32_t>
---@field wordCapacity integer
---@field buckets ffi.array<ffi.uint32_t>
---@field mask integer
---@field declCount integer
---@field declKinds integer[]
---@field declNames integer[]
---@field declFiles integer[]
---@field declKeys integer[]
---@field declHashes integer[]
---@field declBodies integer[]
---@field declParents (integer[]|false)[]
---@field declParams (integer[]|false)[]
---@field declByFile table<integer, table<integer, integer>>
---@field declDefs (lye.types.DeclDef|false)[]
---@field relationCache table<number, boolean>
---@field bodyCache table<integer, integer>
---@field aliasCache table<integer, integer>
---@field aliasActive table<integer, boolean>
---@field parentCache table<integer, integer[]>
---@field genericCache table<integer, table<integer, lye.types.InstEntry>>
---@field genericTables table<integer, lye.types.FnGenerics|false>
---@field indexCache table<integer, lye.types.IndexSignature|false>
---@field callCache table<integer, integer|false>?
---@field templateCache table<integer, (string|integer)[]>
---@field defCache table<integer, lye.types.DeclDef>
---@field holders lye.types.Holder[]
---@field nameIds table<string, lye.NameId>
---@field nameTexts string[]
---@field nameHashes integer[]
---@field localNameCount integer
---@field localStores table<lye.types.Store, boolean>
---@field leakTrace string?
---@field looseTableId integer?
---@field tableId integer?
---@field nilId integer?
---@field voidId integer?
---@field anyId integer?
---@field unknownId integer?
---@field numberId integer?
---@field stringId integer?
---@field booleanId integer?
---@field functionId integer?
---@field mutableUnknownId integer?
---@field declInstances table<integer, integer>
---@field canonicalKeys table<integer, number>
---@field canonicalStrings table<integer, string>
---@field aOf fun(self: lye.types.Store, id: integer): integer
---@field alias fun(self: lye.types.Store, name: string, file: string?, opaque: boolean?): integer
---@field aliasApply fun(self: lye.types.Store, base: integer, names: string[], args: integer[]): integer
---@field aliasArgAt fun(self: lye.types.Store, id: integer, index: integer): integer
---@field aliasArgCount fun(self: lye.types.Store, id: integer): integer
---@field aliasBody fun(self: lye.types.Store, id: integer): integer?
---@field aliasNameAt fun(self: lye.types.Store, id: integer, index: integer): integer
---@field aliasReapply fun(self: lye.types.Store, id: integer, args: integer[]): integer
---@field aliasResolve fun(self: lye.types.Store, id: integer): integer
---@field anyType fun(self: lye.types.Store): lye.TypeId
---@field array fun(self: lye.types.Store, inner: integer): integer
---@field bOf fun(self: lye.types.Store, id: integer): integer
---@field baseOfLiteral fun(self: lye.types.Store, id: integer): integer?
---@field binaryResult fun(self: lye.types.Store, op: string, left: integer, right: integer): integer
---@field bind fun(self: lye.types.Store, fnId: integer, args: integer[], argCount: integer): table<string, integer>, boolean
---@field boolType fun(self: lye.types.Store): lye.TypeId
---@field booleanLiteral fun(self: lye.types.Store, value: boolean): integer
---@field booleanType fun(self: lye.types.Store): lye.TypeId
---@field cOf fun(self: lye.types.Store, id: integer): integer
---@field callSignatureOf fun(self: lye.types.Store, id: integer): integer
---@field canonicalKey fun(self: lye.types.Store, id: integer): string
---@field cappedError fun(self: lye.types.Store): integer
---@field castTo fun(self: lye.types.Store, from: integer, spec: integer|{ op: string?, marker: string?, type: integer }|string, replacement: integer?): integer
---@field cdataType fun(self: lye.types.Store): lye.TypeId
---@field classDef fun(self: lye.types.Store, id: integer): lye.types.DeclDef?
---@field isTableClass fun(self: lye.types.Store, id: integer): boolean
---@field classArrayAncestor fun(self: lye.types.Store, id: integer): integer
---@field classMapElement fun(self: lye.types.Store, id: integer): integer
---@field classType fun(self: lye.types.Store, name: string, args: integer[]?, fields: table<string, integer>?, parents: integer[]?, file: string?, params: string[]?, interface: boolean?): integer
---@field classTypeOf fun(self: lye.types.Store, base: integer, args: integer[]?, fields: table<string, integer>?, parents: integer[]?, params: string[]?, interface: boolean?): integer
---@field clearLazyFields fun(self: lye.types.Store, owner: table<unknown, unknown>): nil
---@field combine fun(self: lye.types.Store, left: integer, right: integer): integer
---@field conditional fun(self: lye.types.Store, check: integer, extends: integer, thenType: integer, elseType: integer): integer
---@field constraintsOf fun(self: lye.types.Store, id: integer): table<string, integer>?
---@field constsOf fun(self: lye.types.Store, id: integer): table<string, boolean>?
---@field containsNil fun(self: lye.types.Store, id: integer, depth: integer?): boolean
---@field dOf fun(self: lye.types.Store, id: integer): integer
---@field decode fun(self: lye.types.Store, bytes: string): integer
---@field decodeRoots fun(self: lye.types.Store, ptr: ffi.ptr<ffi.uint8_t>, len: integer, persisted: string?, suffix: string?): integer[], integer, string[]
---@field encode fun(self: lye.types.Store, id: integer): string
---@field encodeRoots fun(self: lye.types.Store, buf: string.buffer, ids: integer[], count: integer): nil
---@field parse fun(self: lye.types.Store, text: string, resolve: (fun(text: string, argTypes: integer[]?): integer?)?): integer?
---@field declBodyOf fun(self: lye.types.Store, decl: integer): integer
---@field declFileOf fun(self: lye.types.Store, decl: integer): integer
---@field declKindOf fun(self: lye.types.Store, decl: integer): integer
---@field declNameOf fun(self: lye.types.Store, decl: integer): integer
---@field declOf fun(self: lye.types.Store, id: integer): integer
---@field declParamsOf fun(self: lye.types.Store, decl: integer): integer[]|false
---@field defineAlias fun(self: lye.types.Store, id: integer, body: integer, instance: integer?): integer
---@field defineClass fun(self: lye.types.Store, id: integer, fields: table<string, integer>?, parents: integer[]?, index: { key: string, keyType: integer?, type: integer }?, params: string[]?, meta: table<string, lye.types.FieldMeta>?, instance: integer?): integer
---@field describe fun(self: lye.types.Store, id: integer): string
---@field discriminate fun(self: lye.types.Store, id: integer, fieldNameId: integer, literal: integer, keep: boolean): integer?
---@field display fun(self: lye.types.Store, id: integer): string
---@field displayEvaluated fun(self: lye.types.Store, id: integer): string
---@field drop fun(self: lye.types.Store): nil
---@field errorType fun(self: lye.types.Store): lye.TypeId
---@field exclude fun(self: lye.types.Store, id: integer, text: string): integer
---@field excludeType fun(self: lye.types.Store, id: integer, unwanted: integer?): integer?
---@field export fun(self: lye.types.Store, id: integer): integer
---@field exportType fun(self: lye.types.Store, id: integer): integer
---@field extern fun(self: lye.types.Store, name: string): integer
---@field fieldConstOf fun(self: lye.types.Store, id: integer, name: string, depth: integer?): boolean
---@field fieldCount fun(self: lye.types.Store, id: integer): integer
---@field fieldFind fun(self: lye.types.Store, id: integer, name: string): integer?
---@field fieldMetaOf fun(self: lye.types.Store, id: integer, name: string): lye.types.FieldMeta?
---@field fieldNameAt fun(self: lye.types.Store, id: integer, index: integer): string
---@field fieldOf fun(self: lye.types.Store, id: integer, name: string): integer?
---@field fieldTypeAt fun(self: lye.types.Store, id: integer, index: integer): integer
---@field filterByTypeName fun(self: lye.types.Store, id: integer, nameId: integer): integer?
---@field flagsOf fun(self: lye.types.Store, id: integer): integer
---@field fn fun(self: lye.types.Store, params: integer[], values: integer[]|integer|nil, opts: lye.types.FnOptions?, count: integer?): integer
---@field functionType fun(self: lye.types.Store): integer
---@field genericNamesOf fun(self: lye.types.Store, id: integer): integer[]?
---@field genericParam fun(self: lye.types.Store, name: string, constraint: integer?, pack: boolean?): integer
---@field isPackVariable fun(self: lye.types.Store, id: integer): boolean
---@field isPack fun(self: lye.types.Store, id: integer): boolean
---@field pack fun(self: lye.types.Store, members: integer[], count: integer, open: boolean): integer
---@field genericsOf fun(self: lye.types.Store, id: integer): table<string, boolean>?
---@field hasFlag fun(self: lye.types.Store, id: integer, flag: integer): boolean
---@field hasInfer fun(self: lye.types.Store, id: integer): boolean
---@field hashOf fun(self: lye.types.Store, id: integer): integer
---@field implicitAny fun(self: lye.types.Store): integer
---@field indexKeyTypeOf fun(self: lye.types.Store, id: integer, index: lye.types.IndexSignature): integer?
---@field indexOf fun(self: lye.types.Store, id: integer, depth: integer?): lye.types.IndexSignature?
---@field indexResult fun(self: lye.types.Store, target: integer, field: string?): integer
---@field indexedAccess fun(self: lye.types.Store, object: integer, key: integer): integer
---@field infer fun(self: lye.types.Store, name: string): integer
---@field inferBindings fun(self: lye.types.Store, pattern: integer, actual: integer, names: table<string, boolean>): table<string, integer>, table<string, boolean>?, table<string, boolean>?
---@field instantiate fun(self: lye.types.Store, id: integer, args: integer[]|table<string, integer>): integer
---@field integerType fun(self: lye.types.Store): lye.TypeId
---@field intersect fun(self: lye.types.Store, id: integer, other: integer): integer
---@field intersection fun(self: lye.types.Store, members: integer[], count: integer?): integer
---@field isAnyFn fun(self: lye.types.Store, id: integer): boolean
---@field isAssignable fun(self: lye.types.Store, source: integer, target: integer): boolean
---@field hasExcess fun(self: lye.types.Store, source: integer, target: integer): boolean
---@field explainAssignability fun(self: lye.types.Store, source: integer, target: integer, fresh: boolean?): lye.types.Reason?
---@field isExactly fun(self: lye.types.Store, id: integer, value: integer): boolean
---@field equal fun(self: lye.types.Store, left: integer, right: integer): boolean
---@field isInferredShape fun(self: lye.types.Store, id: integer): boolean
---@field isInferredUnion fun(self: lye.types.Store, id: integer): boolean
---@field isOpaque fun(self: lye.types.Store, id: integer): boolean
---@field isSettledUnknown fun(self: lye.types.Store, id: integer): boolean
---@field isSymbolic fun(self: lye.types.Store, id: integer): boolean
---@field isUnknownShape fun(self: lye.types.Store, id: integer): boolean
---@field keyof fun(self: lye.types.Store, id: integer): integer
---@field kindOf fun(self: lye.types.Store, id: integer): integer
---@field length fun(self: lye.types.Store, id: integer): integer
---@field lightuserdataType fun(self: lye.types.Store): lye.TypeId
---@field mapped fun(self: lye.types.Store, key: string, source: integer, value: integer): integer
---@field markLazyFields fun(self: lye.types.Store, id: integer, owner: table<unknown, unknown>, file: integer, class: integer): nil
---@field mayBe fun(self: lye.types.Store, id: integer, wantedKind: integer): boolean
---@field memberAt fun(self: lye.types.Store, id: integer, index: integer): integer
---@field memberCount fun(self: lye.types.Store, id: integer): integer
---@field mentions fun(self: lye.types.Store, id: integer, names: table<string, boolean>?): boolean
---@field mismatch fun(self: lye.types.Store, declared: integer, actual: integer, name: string): string?
---@field mutableUnknown fun(self: lye.types.Store): integer
---@field nameHash fun(self: lye.types.Store, id: integer): integer
---@field nameHashOf fun(self: lye.types.Store, id: integer): integer
---@field nameCount fun(self: lye.types.Store): integer
---@field nameId fun(self: lye.types.Store, text: string): lye.NameId
---@field nameText fun(self: lye.types.Store, id: integer): string
---@field nameTextOf fun(self: lye.types.Store, id: integer): string
---@field narrowAssigned fun(self: lye.types.Store, declared: integer, assigned: integer): integer
---@field narrowFalsy fun(self: lye.types.Store, id: integer): integer?
---@field narrowField fun(self: lye.types.Store, id: integer, name: string, want: boolean): integer?
---@field narrowGuardType fun(self: lye.types.Store, id: integer, wanted: integer?): integer?
---@field narrowNil fun(self: lye.types.Store, id: integer, wantNil: boolean): integer?
---@field narrowTo fun(self: lye.types.Store, id: integer, text: string): integer?
---@field narrowToType fun(self: lye.types.Store, id: integer, wanted: integer?): integer?
---@field narrowTruthiness fun(self: lye.types.Store, id: integer, wantTruthy: boolean): integer?
---@field narrowTruthy fun(self: lye.types.Store, id: integer): integer?
---@field neverType fun(self: lye.types.Store): lye.TypeId
---@field nilType fun(self: lye.types.Store): lye.TypeId
---@field noescape fun(self: lye.types.Store, id: integer): integer
---@field nonNil fun(self: lye.types.Store, id: integer): integer?
---@field numberLiteral fun(self: lye.types.Store, value: number, written: string?): integer
---@field numberType fun(self: lye.types.Store): lye.TypeId
---@field object fun(self: lye.types.Store, fields: table<string, integer>?, index: { key: string, keyType: integer?, type: integer }?, flags: integer?): integer
---@field objectOf fun(self: lye.types.Store, count: integer, nameIds: integer[], typeIds: integer[], index: { key: string, keyType: integer?, type: integer }?, flags: integer?): integer
---@field onlyNil fun(self: lye.types.Store, id: integer): integer?
---@field operation fun(self: lye.types.Store, op: string, left: integer, right: integer): integer
---@field predicatesOf fun(self: lye.types.Store, id: integer): { index: integer, type: integer, negated: boolean, asserts: boolean }[]?
---@field primitive fun(self: lye.types.Store, name: string): integer
---@field releaseDecl fun(self: lye.types.Store, decl: integer): nil
---@field removeByTypeName fun(self: lye.types.Store, id: integer, nameId: integer): integer?
---@field removeSingleton fun(self: lye.types.Store, id: integer, literal: integer): integer?
---@field reserve fun(self: lye.types.Store, rows: integer?, words: integer?): nil
---@field reserveNames fun(self: lye.types.Store, extra: integer): nil
---@field resolveValue fun(self: lye.types.Store, id: integer): integer
---@field returnsOf fun(self: lye.types.Store, id: integer): integer
---@field setIdChecking fun(self: lye.types.Store): nil
---@field settleConditional fun(self: lye.types.Store, id: integer): integer
---@field strictMismatch fun(self: lye.types.Store, declared: integer, actual: integer, name: string): string?
---@field stringLiteral fun(self: lye.types.Store, text: string): integer
---@field stringType fun(self: lye.types.Store): lye.TypeId
---@field stringValue fun(self: lye.types.Store, text: string): integer
---@field stringValueOf fun(self: lye.types.Store, id: integer): string?
---@field stripReceiver fun(self: lye.types.Store, id: integer, owner: integer): integer
---@field overloaded fun(self: lye.types.Store, primary: integer, overloads: integer[]): integer
---@field unalias fun(self: lye.types.Store, id: integer, depth: integer?): integer
---@field structuralKey fun(self: lye.types.Store, id: integer, depth: integer?): number
---@field substitute fun(self: lye.types.Store, id: integer, bindings: table<string, integer>?): integer
---@field tableType fun(self: lye.types.Store): lye.TypeId
---@field template fun(self: lye.types.Store, parts: (string|integer)[]): integer
---@field templatePartsOf fun(self: lye.types.Store, id: integer): (string|integer)[]
---@field textOf fun(self: lye.types.Store, id: integer): string?
---@field threadType fun(self: lye.types.Store): lye.TypeId
---@field truthiness fun(self: lye.types.Store, id: integer): boolean?
---@field unaryResult fun(self: lye.types.Store, op: string, operand: integer): integer
---@field union fun(self: lye.types.Store, members: integer[], count: integer?): integer
---@field union2 fun(self: lye.types.Store, x: integer, y: integer): integer
---@field unknownType fun(self: lye.types.Store): lye.TypeId
---@field userdataType fun(self: lye.types.Store): lye.TypeId
---@field valueAt fun(self: lye.types.Store, id: integer, index: integer): integer
---@field valueCount fun(self: lye.types.Store, id: integer): integer
---@field valueOf fun(self: lye.types.Store, id: integer): number
---@field variadicOf fun(self: lye.types.Store, id: integer): integer
---@field vecAt fun(self: lye.types.Store, vector: integer, id: integer, index: integer): integer
---@field vecCount fun(self: lye.types.Store, vector: integer, id: integer): integer
---@field voidType fun(self: lye.types.Store): lye.TypeId
---@field widenKinds fun(self: lye.types.Store, id: integer): integer
---@field widenLiterals fun(self: lye.types.Store, id: integer): integer
---@field widenObjectFields fun(self: lye.types.Store, id: integer): integer
---@field withField fun(self: lye.types.Store, objectId: integer, nameId: integer, fieldType: integer): integer
---@field withFlag fun(self: lye.types.Store, id: integer, extra: integer): integer
---@field wordAt fun(self: lye.types.Store, id: integer, index: integer): integer
---@field wordCountOf fun(self: lye.types.Store, id: integer): integer

---@class lye.types.StoreMethods
---@field substitute fun(st: lye.types.Store, id: integer, bindings: table<string, integer>?): integer
---@field aliasArgCount fun(st: lye.types.Store, id: integer): integer
---@field aliasArgAt fun(st: lye.types.Store, id: integer, index: integer): integer
---@field aliasNameAt fun(st: lye.types.Store, id: integer, index: integer): integer
---@field aliasReapply fun(st: lye.types.Store, id: integer, args: integer[]): integer
---@field isSymbolic fun(st: lye.types.Store, id: integer): boolean
---@field mentions fun(st: lye.types.Store, id: integer, names: table<string, boolean>?): boolean
---@field resolveValue fun(st: lye.types.Store, id: integer): integer
---@field isAnyFn fun(st: lye.types.Store, id: integer): boolean
---@field [string] function

--- Methods every store answers through its metatable. The modules that define them fill this table
--- as they load, so a store created before a module loads still answers the method.
---@type lye.types.StoreMethods
local Methods = {}
local STORE_META = { __index = Methods }

local LOCAL_ROWS = 64
local GLOBAL_ROWS = 4096
local EMPTY_DEF_ARRAY = {}
local LOCAL_NAME_BASE = 2 ^ 30
local HASH_SEED = 0x2545F491
local HASH_SEED2 = 0x9E3779B1
local MIX_CONSTANT = 0x9E3779B9

ffi.cdef[[
	union lye_types_double { double d; uint32_t u[2]; };
]]
---@type lye.types.ffi.doubleBits
local DOUBLE = ffi.new("union lye_types_double")

---@param hash integer
---@param value integer
---@return integer
local function mix(hash, value)
	return tobit(bxor(rol(hash, 7), value) + MIX_CONSTANT)
end

--- Spread a hash before it is summed into an unordered set: a sum of raw hashes would let two
--- small members cancel out. The multiplier keeps every product below 2^53.
---@param hash integer
---@return integer
local function spread(hash)
	local value = tobit(bxor(hash, rshift(hash, 16)) * 0x45D9)
	return tobit(bxor(value, rshift(value, 13)))
end

---@param typeKind integer
---@param flags integer
---@return integer
local function hashStart(typeKind, flags)
	return mix(mix(HASH_SEED, typeKind), flags)
end

---@param hash integer
---@param mask integer
---@return integer
local function bucketSlot(hash, mask)
	return band(bxor(hash, rshift(hash, 15)), mask)
end

local column = {
	STORE = { "kinds", "flags", "hashes", "nexts", "offsets", "words", "buckets" },
}

---@param ctype string
---@param count integer
---@param width integer
---@return ffi.array<unknown> typed
---@return ffi.ptr<unknown> raw
---@return integer bytes
function column.malloc(ctype, count, width)
	if count < 1 then count = 1 end
	local bytes = count * width
	local raw = alloc.malloc(bytes)
	alloc.zero(raw, 0, bytes)
	return ffi.cast(ctype, raw) --[[@as ffi.array<unknown>]], raw, bytes
end

---@param st lye.types.Store
---@param name string
---@param raw ffi.ptr<unknown>
---@param typed ffi.array<unknown>
---@param bytes integer
---@return nil
function column.install(st, name, raw, typed, bytes)
	st.box[name] = raw
	st.box[name .. "Bytes"] = bytes
	st[name] = typed
	st.epoch = st.epoch + 1
end

---@param st lye.types.Store
---@param name string
---@return nil
function column.free(st, name)
	local raw = st.box[name] --[[@as ffi.ptr<unknown>?]]
	if raw == nil then return end
	local bytes = st.box[name .. "Bytes"] --[[@as integer?]] or 0
	alloc.free(raw, bytes)
	st.box[name] = nil
	st.box[name .. "Bytes"] = nil
	rawset(st, name, nil)
	st.epoch = st.epoch + 1
end

---@param st lye.types.Store
---@param name string
---@param ctype string
---@param newCount integer
---@param width integer
---@param copyCount integer
---@return ffi.array<unknown>
function column.resize(st, name, ctype, newCount, width, copyCount)
	if newCount < 1 then newCount = 1 end
	local oldRaw = st.box[name] --[[@as ffi.ptr<unknown>]]
	local oldBytes = st.box[name .. "Bytes"] --[[@as integer]]
	local bytes = newCount * width
	local raw = alloc.realloc(oldRaw, oldBytes, bytes)
	local copyBytes = copyCount * width
	if copyBytes < 0 then copyBytes = 0 end
	if copyBytes > bytes then copyBytes = bytes end
	alloc.zero(raw, copyBytes, bytes - copyBytes)
	local typed = ffi.cast(ctype, raw) --[[@as ffi.array<unknown>]]
	st.box[name] = raw
	st.box[name .. "Bytes"] = bytes
	st[name] = typed
	st.epoch = st.epoch + 1
	return typed
end

---@param st lye.types.Store
---@return nil
function column.freeAll(st)
	for index = 1, #column.STORE do column.free(st, column.STORE[index]) end
end

---@param capacity integer
---@return integer
local function bucketCountFor(capacity)
	return capacity * 4
end

---@param value integer
---@return integer
local function pow2(value)
	local power = 1
	while power < value do power = power * 2 end
	return power
end

---@param isLocal boolean
---@param global lye.types.Store?
---@param sizeHint integer?
---@return lye.types.Store
local function create(isLocal, global, sizeHint)
	local wanted = isLocal and (sizeHint and sizeHint > LOCAL_ROWS and sizeHint or LOCAL_ROWS) or GLOBAL_ROWS
	local capacity = pow2(wanted)
	local bucketCount = bucketCountFor(capacity)
	local box = {}
	local kinds, kindsRaw, kindsBytes = column.malloc("uint8_t*", capacity + 2, 1)
	local flags, flagsRaw, flagsBytes = column.malloc("uint32_t*", capacity + 2, 4)
	local hashes, hashesRaw, hashesBytes = column.malloc("int32_t*", capacity + 2, 4)
	local nexts, nextsRaw, nextsBytes = column.malloc("uint32_t*", capacity + 2, 4)
	local offsets, offsetsRaw, offsetsBytes = column.malloc("uint32_t*", capacity + 2, 4)
	local words, wordsRaw, wordsBytes = column.malloc("uint32_t*", capacity * 4, 4)
	local buckets, bucketsRaw, bucketsBytes = column.malloc("uint32_t*", bucketCount, 4)
	box.kinds, box.kindsBytes = kindsRaw, kindsBytes
	box.flags, box.flagsBytes = flagsRaw, flagsBytes
	box.hashes, box.hashesBytes = hashesRaw, hashesBytes
	box.nexts, box.nextsBytes = nextsRaw, nextsBytes
	box.offsets, box.offsetsBytes = offsetsRaw, offsetsBytes
	box.words, box.wordsBytes = wordsRaw, wordsBytes
	box.buckets, box.bucketsBytes = bucketsRaw, bucketsBytes
	local st = {
		box = box,
		sentinel = alloc.owner(box, column.STORE),
		released = false,
		epoch = 0,
		isLocal = isLocal,
		base = isLocal and LOCAL_BASE or 0,
		count = 0,
		capacity = capacity,
		kinds = kinds,
		flags = flags,
		hashes = hashes,
		nexts = nexts,
		offsets = offsets,
		words = words,
		wordCapacity = capacity * 4,
		buckets = buckets,
		mask = bucketCount - 1,
		declCount = 0,
		declKinds = {},
		declNames = {},
		declFiles = {},
		declKeys = {},
		declHashes = {},
		declBodies = {},
		declParents = {},
		declParams = {},
		declInstances = {},
		declByFile = {},
		declDefs = {},
		relationCache = {},
		bodyCache = {},
		aliasCache = {},
		aliasActive = {},
		parentCache = {},
		genericCache = {},
		genericTables = {},
		indexCache = {},
		templateCache = {},
		defCache = {},
		holders = {},
		canonicalKeys = {},
		canonicalStrings = {},
		nameIds = {},
		nameTexts = {},
		nameHashes = {},
		localNameCount = 0,
		localStores = {},
	}
	st.global = global or st
	---@cast st lye.types.Store
	return setmetatable(st, STORE_META)
end

--- Rebuild the bucket array from the stored hashes, at four buckets per row of capacity.
---@param owner lye.types.Store
local function rehash(owner)
	local bucketCount = bucketCountFor(owner.capacity)
	local buckets, raw, bytes = column.malloc("uint32_t*", bucketCount, 4)
	local mask = bucketCount - 1
	local hashes, nexts, base = owner.hashes, owner.nexts, owner.base
	for row = 1, owner.count do
		local slot = bucketSlot(hashes[row] --[[@as integer]], mask)
		nexts[row] = buckets[slot]
		buckets[slot] = row + base
	end
	column.free(owner, "buckets")
	column.install(owner, "buckets", raw, buckets, bytes)
	owner.mask = mask
end

---@param owner lye.types.Store
---@param needed integer
local function growWords(owner, needed)
	needed = pow2(needed)
	local capacity = owner.wordCapacity * 2
	while capacity < needed do capacity = capacity * 2 end
	local used = owner.offsets[owner.count + 1] --[[@as integer]]
	owner.words = column.resize(owner, "words", "uint32_t*", capacity, 4, used)
	if owner == global then globalWords = owner.words end
	owner.wordCapacity = capacity
end

---@param owner lye.types.Store
---@param capacity integer
local function setCapacity(owner, capacity)
	capacity = pow2(capacity)
	local keep, size = owner.count + 2, capacity + 2
	owner.kinds = column.resize(owner, "kinds", "uint8_t*", size, 1, keep) --[[@as ffi.array<ffi.uint8_t>]]
	owner.flags = column.resize(owner, "flags", "uint32_t*", size, 4, keep) --[[@as ffi.array<ffi.uint32_t>]]
	owner.hashes = column.resize(owner, "hashes", "int32_t*", size, 4, keep) --[[@as ffi.array<ffi.int32_t>]]
	owner.nexts = column.resize(owner, "nexts", "uint32_t*", size, 4, keep) --[[@as ffi.array<ffi.uint32_t>]]
	owner.offsets = column.resize(owner, "offsets", "uint32_t*", size, 4, keep) --[[@as ffi.array<ffi.uint32_t>]]
	if owner == global then
		globalKinds = owner.kinds
		globalOffsets = owner.offsets
	end
	owner.capacity = capacity
	rehash(owner)
end

---@param owner lye.types.Store
local function idSpaceExhausted(owner)
	error(owner.isLocal and "lye-types: local type id space exhausted" or "lye-types: global type id space exhausted")
end

--- Allocate a row and link it into its bucket. Returns the id and the offset of its payload.
---@param owner lye.types.Store
---@param typeKind integer
---@param flags integer
---@param hash integer
---@param count integer
---@return integer id
---@return integer offset
local function allocRow(owner, typeKind, flags, hash, count)
	local row = owner.count + 1
	if row > owner.capacity then setCapacity(owner, owner.capacity * 2) end
	local id = row + owner.base
	if id >= (owner.isLocal and LOCAL_LIMIT or LOCAL_BASE) then idSpaceExhausted(owner) end
	local offset = owner.offsets[row] --[[@as integer]]
	if offset + count > owner.wordCapacity then growWords(owner, offset + count) end
	owner.count = row
	if owner == global then globalCount = row end
	owner.kinds[row] = typeKind
	owner.flags[row] = flags
	owner.hashes[row] = hash
	owner.offsets[row + 1] = offset + count
	local slot = bucketSlot(hash, owner.mask)
	owner.nexts[row] = owner.buckets[slot]
	owner.buckets[slot] = id
	return id, offset
end

---@param owner lye.types.Store
---@param id integer
---@param hash integer
---@param typeKind integer
---@param flags integer
---@param count integer
---@param w0 integer
---@param w1 integer
---@param w2 integer
---@return boolean
local function matchSmall(owner, id, hash, typeKind, flags, count, w0, w1, w2)
	local row = id - owner.base
	if owner.hashes[row] ~= hash or owner.kinds[row] ~= typeKind or owner.flags[row] ~= flags then
		return false
	end
	local offsets = owner.offsets
	local offset = offsets[row] --[[@as integer]]
	if offsets[row + 1] --[[@as integer]] - offset ~= count then return false end
	if count == 0 then return true end
	local words = owner.words
	if words[offset] ~= w0 then return false end
	if count == 1 then return true end
	if words[offset + 1] ~= w1 then return false end
	return count == 2 or words[offset + 2] == w2
end

--- The rest of a chain, past the candidates `internSmall` checks inline. Long chains are rare at
--- four buckets per row, so the loop stays off the common path.
---@param owner lye.types.Store
---@param id integer
---@param hash integer
---@param typeKind integer
---@param flags integer
---@param count integer
---@param w0 integer
---@param w1 integer
---@param w2 integer
---@return integer
local function findSmallChain(owner, id, hash, typeKind, flags, count, w0, w1, w2)
	while id ~= 0 do
		if matchSmall(owner, id, hash, typeKind, flags, count, w0, w1, w2) then return id end
		id = owner.nexts[id - owner.base] --[[@as integer]]
	end
	return 0
end

---@param owner lye.types.Store
---@param typeKind integer
---@param flags integer
---@param hash integer
---@param count integer
---@param w0 integer
---@param w1 integer
---@param w2 integer
---@return integer
local function insertSmall(owner, typeKind, flags, hash, count, w0, w1, w2)
	local id, offset = allocRow(owner, typeKind, flags, hash, count)
	local words = owner.words
	if count > 0 then words[offset] = w0 end
	if count > 1 then words[offset + 1] = w1 end
	if count > 2 then words[offset + 2] = w2 end
	return id
end

--- A lookup for a row of at most three payload words, with the first three chain candidates checked
--- without a loop. Returns 0 when no equal row exists.
---@param owner lye.types.Store
---@param typeKind integer
---@param flags integer
---@param hash integer
---@param count integer
---@param w0 integer
---@param w1 integer
---@param w2 integer
---@return integer
local function findSmall(owner, typeKind, flags, hash, count, w0, w1, w2)
	local base = owner.base
	local id = owner.buckets[bucketSlot(hash, owner.mask)] --[[@as integer]]
	if id == 0 then return 0 end
	if matchSmall(owner, id, hash, typeKind, flags, count, w0, w1, w2) then return id end
	id = owner.nexts[id - base] --[[@as integer]]
	if id == 0 then return 0 end
	if matchSmall(owner, id, hash, typeKind, flags, count, w0, w1, w2) then return id end
	id = owner.nexts[id - base] --[[@as integer]]
	if id == 0 then return 0 end
	if matchSmall(owner, id, hash, typeKind, flags, count, w0, w1, w2) then return id end
	return findSmallChain(owner, owner.nexts[id - base] --[[@as integer]], hash, typeKind, flags, count, w0, w1, w2)
end

--- Intern a row of at most three payload words into `owner`. A local owner first asks the global
--- table, so a body type that already exists globally reuses that id; otherwise the row is local.
---@param owner lye.types.Store
---@param typeKind integer
---@param flags integer
---@param hash integer
---@param count integer
---@param w0 integer
---@param w1 integer
---@param w2 integer
---@return integer
local function internSmall(owner, typeKind, flags, hash, count, w0, w1, w2)
	local id = findSmall(owner, typeKind, flags, hash, count, w0, w1, w2)
	if id ~= 0 then return id end
	if owner.isLocal then
		id = findSmall(global, typeKind, flags, hash, count, w0, w1, w2)
		if id ~= 0 then return id end
	end
	return insertSmall(owner, typeKind, flags, hash, count, w0, w1, w2)
end

---@param owner lye.types.Store
---@param id integer
---@param hash integer
---@param typeKind integer
---@param flags integer
---@param count integer
---@param w0 integer
---@param w1 integer
---@param w2 integer
---@param w3 integer
---@param w4 integer
---@return boolean
local function matchSmall5(owner, id, hash, typeKind, flags, count, w0, w1, w2, w3, w4)
	local row = id - owner.base
	if owner.hashes[row] ~= hash or owner.kinds[row] ~= typeKind or owner.flags[row] ~= flags then
		return false
	end
	local offsets = owner.offsets
	local offset = offsets[row] --[[@as integer]]
	if offsets[row + 1] --[[@as integer]] - offset ~= count then return false end
	if count == 0 then return true end
	local words = owner.words
	if words[offset] ~= w0 then return false end
	if count == 1 then return true end
	if words[offset + 1] ~= w1 then return false end
	if count == 2 then return true end
	if words[offset + 2] ~= w2 then return false end
	if count == 3 then return true end
	if words[offset + 3] ~= w3 then return false end
	return count == 4 or words[offset + 4] == w4
end

---@param owner lye.types.Store
---@param id integer
---@param hash integer
---@param typeKind integer
---@param flags integer
---@param count integer
---@param w0 integer
---@param w1 integer
---@param w2 integer
---@param w3 integer
---@param w4 integer
---@return integer
local function findSmall5Chain(owner, id, hash, typeKind, flags, count, w0, w1, w2, w3, w4)
	while id ~= 0 do
		if matchSmall5(owner, id, hash, typeKind, flags, count, w0, w1, w2, w3, w4) then return id end
		id = owner.nexts[id - owner.base] --[[@as integer]]
	end
	return 0
end

---@param owner lye.types.Store
---@param typeKind integer
---@param flags integer
---@param hash integer
---@param count integer
---@param w0 integer
---@param w1 integer
---@param w2 integer
---@param w3 integer
---@param w4 integer
---@return integer
local function insertSmall5(owner, typeKind, flags, hash, count, w0, w1, w2, w3, w4)
	local id, offset = allocRow(owner, typeKind, flags, hash, count)
	local words = owner.words
	if count > 0 then words[offset] = w0 end
	if count > 1 then words[offset + 1] = w1 end
	if count > 2 then words[offset + 2] = w2 end
	if count > 3 then words[offset + 3] = w3 end
	if count > 4 then words[offset + 4] = w4 end
	return id
end

--- Intern a row of at most five payload words with straight-line match and insert. A local owner
--- asks the global table first, then its own.
---@param owner lye.types.Store
---@param typeKind integer
---@param flags integer
---@param hash integer
---@param count integer
---@param w0 integer
---@param w1 integer
---@param w2 integer
---@param w3 integer
---@param w4 integer
---@return integer
local function internSmall5(owner, typeKind, flags, hash, count, w0, w1, w2, w3, w4)
	local base = owner.base
	local id = owner.buckets[bucketSlot(hash, owner.mask)] --[[@as integer]]
	if id == 0 then return insertSmall5(owner, typeKind, flags, hash, count, w0, w1, w2, w3, w4) end
	if matchSmall5(owner, id, hash, typeKind, flags, count, w0, w1, w2, w3, w4) then return id end
	id = owner.nexts[id - base] --[[@as integer]]
	if id == 0 then return insertSmall5(owner, typeKind, flags, hash, count, w0, w1, w2, w3, w4) end
	if matchSmall5(owner, id, hash, typeKind, flags, count, w0, w1, w2, w3, w4) then return id end
	id = owner.nexts[id - base] --[[@as integer]]
	if id == 0 then return insertSmall5(owner, typeKind, flags, hash, count, w0, w1, w2, w3, w4) end
	if matchSmall5(owner, id, hash, typeKind, flags, count, w0, w1, w2, w3, w4) then return id end
	id = findSmall5Chain(owner, owner.nexts[id - base] --[[@as integer]], hash, typeKind, flags, count, w0, w1, w2, w3, w4)
	if id ~= 0 then return id end
	return insertSmall5(owner, typeKind, flags, hash, count, w0, w1, w2, w3, w4)
end

---@param owner lye.types.Store
---@param id integer
---@param hash integer
---@param typeKind integer
---@param flags integer
---@param words integer[]
---@param count integer
---@return boolean
local function matchWords(owner, id, hash, typeKind, flags, words, count)
	local row = id - owner.base
	if owner.hashes[row] ~= hash or owner.kinds[row] ~= typeKind or owner.flags[row] ~= flags then
		return false
	end
	local offset = owner.offsets[row] --[[@as integer]]
	if owner.offsets[row + 1] --[[@as integer]] - offset ~= count then return false end
	local held = owner.words
	for index = 1, count do
		if held[offset + index - 1] ~= words[index] then return false end
	end
	return true
end

--- Intern a row whose payload is `words[1 .. count]` into `owner`, with a precomputed hash.
---@param owner lye.types.Store
---@param typeKind integer
---@param flags integer
---@param hash integer
---@param words integer[]
---@param count integer
---@return integer
local function findWords(owner, typeKind, flags, hash, words, count)
	local id = owner.buckets[bucketSlot(hash, owner.mask)] --[[@as integer]]
	while id ~= 0 do
		if matchWords(owner, id, hash, typeKind, flags, words, count) then return id end
		id = owner.nexts[id - owner.base] --[[@as integer]]
	end
	return 0
end

---@param owner lye.types.Store
---@param typeKind integer
---@param flags integer
---@param hash integer
---@param words integer[]
---@param count integer
---@return integer
local function insertWords(owner, typeKind, flags, hash, words, count)
	local fresh, offset = allocRow(owner, typeKind, flags, hash, count)
	local held = owner.words
	for index = 1, count do held[offset + index - 1] = words[index] end
	return fresh
end

global = create(false, nil)
globalKinds, globalOffsets, globalWords, globalCount =
	global.kinds, global.offsets, global.words, global.count

---@param st lye.types.Store
---@param id integer
---@return lye.types.Store
local function ownerOf(st, id)
	if id >= LOCAL_BASE then return st end
	return global
end

--- The store a new row goes to: the global one unless a child is local.
---@param st lye.types.Store
---@param isGlobal boolean
---@return lye.types.Store
local function targetOf(st, isGlobal)
	if isGlobal then return global end
	return st
end

---@param enabled boolean
local function setIdChecking(enabled)
	CHECK_IDS = enabled == true
end

--- The owner and row of an id, with a bounds check in a debug run. The branch is a module
--- constant, so the check disappears from a production trace.
---@param st lye.types.Store
---@param id integer
---@return lye.types.Store
---@return integer
local function rowOf(st, id)
	if CHECK_IDS and id == nil then
		error("lye-types: nil type id (expected an interned integer id)", 2)
	end
	if id >= LOCAL_BASE then
		-- A local id names a row of the store that created it. Reading it through another store
		-- would index that store's columns past the end, so the mismatch is fatal everywhere: two
		-- integer compares are cheaper than the heap corruption an unchecked index allows.
		if not st.isLocal then error("lye-types: global store read a local id", 2) end
		local row = id - LOCAL_BASE
		if row < 1 or row > st.count then error("lye-types: type id out of range", 2) end
		return st, row
	end
	if id < 1 or id > globalCount then error("lye-types: type id out of range", 2) end
	if CHECK_IDS then
		assert(type(id) == "number" and id > 0, "lye-types: bad type id")
	end
	return global, id
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function kindOf(st, id)
	if id ~= nil and id >= 1 and id <= globalCount then
		return globalKinds[id] --[[@as integer]]
	end
	if id ~= nil and id >= LOCAL_BASE then
		if not st.isLocal then error("lye-types: global store read a local id", 2) end
		local row = id - LOCAL_BASE
		if row < 1 or row > st.count then error("lye-types: type id out of range", 2) end
		return st.kinds[row] --[[@as integer]]
	end
	local owner, row = rowOf(st, id)
	return owner.kinds[row] --[[@as integer]]
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function flagsOf(st, id)
	if id ~= nil and id >= 1 and id <= global.count then
		return global.flags[id] --[[@as integer]]
	end
	local owner, row = rowOf(st, id)
	return owner.flags[row] --[[@as integer]]
end

---@param st lye.types.Store
---@param id integer
---@param flag integer
---@return boolean
local function hasFlag(st, id, flag)
	return band(flagsOf(st, id), flag) ~= 0
end

--- The constructor options a callable's flag bits carry.
---@param flags integer
---@return lye.types.FnOptions
local function fnFlagOptions(flags)
	return {
		isVariadic = bit.band(flags, FLAG.VARIADIC) ~= 0,
		isSpread = bit.band(flags, FLAG.SPREAD) ~= 0,
		method = bit.band(flags, FLAG.METHOD) ~= 0,
		receiver = bit.band(flags, FLAG.RECEIVER) ~= 0,
		implicitSelf = bit.band(flags, FLAG.IMPLICIT_SELF) ~= 0,
		noescape = bit.band(flags, FLAG.NOESCAPE) ~= 0,
		async = bit.band(flags, FLAG.ASYNC) ~= 0,
		deprecated = bit.band(flags, FLAG.DEPRECATED) ~= 0,
		nodiscard = bit.band(flags, FLAG.NODISCARD) ~= 0,
		extraFlags = bit.band(flags, FLAG.NEVER_CANDIDATE + FLAG.PACK),
	}
end

--- The structural hash of a row; 0 for the empty id.
---@param st lye.types.Store
---@param id integer
---@return integer
local function hashOf(st, id)
	if id == 0 then return 0 end
	if id ~= nil and id >= 1 and id <= global.count then
		return global.hashes[id] --[[@as integer]]
	end
	local owner, row = rowOf(st, id)
	return owner.hashes[row] --[[@as integer]]
end

--- Payload word `index` (from 0) of a row.
---@param st lye.types.Store
---@param id integer
---@param index integer
---@return integer
local function wordAt(st, id, index)
	if id == 0 then return 0 end
	if id ~= nil and id >= 1 and id <= globalCount then
		return globalWords[globalOffsets[id] --[[@as integer]] + index] --[[@as integer]]
	end
	local owner, row = rowOf(st, id)
	return owner.words[owner.offsets[row] --[[@as integer]] + index] --[[@as integer]]
end

--- The first payload word of a row.
---@param st lye.types.Store
---@param id integer
---@return integer
local function aOf(st, id)
	return wordAt(st, id, 0)
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function bOf(st, id)
	return wordAt(st, id, 1)
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function cOf(st, id)
	return wordAt(st, id, 2)
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function dOf(st, id)
	return wordAt(st, id, 3)
end

--- The vararg type of an fn row. `cOf` is the overload count there; the variadic type is word 3,
--- and it is meaningful only when the VARIADIC flag is set.
---@param st lye.types.Store
---@param id integer
---@return integer
local function variadicOf(st, id)
	if not hasFlag(st, id, FLAG.VARIADIC) then return 0 end
	return wordAt(st, id, 3)
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function wordCountOf(st, id)
	local owner = ownerOf(st, id)
	local row = id - owner.base
	local start = owner.offsets[row]
	local stop = owner.offsets[row + 1]
	return stop - start
end

---@param st lye.types.Store
---@param decl integer
---@return lye.types.Store
local function declOwnerOf(st, decl)
	if decl >= LOCAL_BASE then return st end
	return global
end

---@param st lye.types.Store
---@param decl integer
---@return integer
local function declHashOf(st, decl)
	local owner = declOwnerOf(st, decl)
	return owner.declHashes[decl - owner.base] --[[@as integer]]
end

---@param st lye.types.Store
---@param decl integer
---@return integer
local function declKindOf(st, decl)
	local owner = declOwnerOf(st, decl)
	return owner.declKinds[decl - owner.base] --[[@as integer]]
end

---@param st lye.types.Store
---@param decl integer
---@return integer
local function declNameOf(st, decl)
	local owner = declOwnerOf(st, decl)
	return owner.declNames[decl - owner.base] --[[@as integer]]
end

---@param st lye.types.Store
---@param decl integer
---@return integer
local function declFileOf(st, decl)
	local owner = declOwnerOf(st, decl)
	return owner.declFiles[decl - owner.base] --[[@as integer]]
end

--- The instance-free file name of a declaration, which is what keys and packed caches use.
---@param st lye.types.Store
---@param decl integer
---@return integer
local function declKeyOf(st, decl)
	local owner = declOwnerOf(st, decl)
	return owner.declKeys[decl - owner.base] --[[@as integer]]
end

---@class lye.types.DeclResolver
---@field aliasBody fun(st: lye.types.Store, decl: integer): integer?
---@field classDef fun(st: lye.types.Store, decl: integer): nil
---@field owned fun(st: lye.types.Store, decl: integer): boolean
---@field classCall? fun(st: lye.types.Store, id: integer): integer?

--- Answers an owned declaration's binding through its workspace's query: an alias's body and a
--- class's definition. Nil for a declaration no workspace owns, whose binding is the store's own
--- (a prelude snapshot, a test store). Installed once by the signature layer.
---@type lye.types.DeclResolver?
local declResolver = nil

--- Install the resolver owned declarations answer their bindings through.
---@param resolver lye.types.DeclResolver?
local function setDeclResolver(resolver)
	declResolver = resolver
end

--- The signature a class's `---@operator call` declares, answered through the workspace that
--- owns the declaration. No annotation means 0; no resolver (a bare store) also answers 0.
---@param st lye.types.Store
---@param id integer
---@return integer
local function declClassCall(st, id)
	if declResolver == nil or declResolver.classCall == nil then return 0 end
	return declResolver.classCall(st, id) or 0
end

--- Whether a workspace answers this declaration's binding.
---@param st lye.types.Store
---@param decl integer
---@return boolean
local function declIsOwned(st, decl)
	return declResolver ~= nil and declResolver.owned(st, decl)
end

--- The body of an alias declaration. An owned alias is answered by its workspace's query on
--- every read, so the reader depends on it and the answer never depends on which query happened
--- to run first; any other alias reads the body the store was given.
---@param st lye.types.Store
---@param decl integer
---@return integer
local function declBodyOf(st, decl)
	if declResolver ~= nil then
		local body = declResolver.aliasBody(st, decl)
		if body ~= nil then return body end
	end
	local owner = declOwnerOf(st, decl)
	return owner.declBodies[decl - owner.base] --[[@as integer]]
end

---@param st lye.types.Store
---@param decl integer
---@return integer[]|false
local function declParentsOf(st, decl)
	local owner = declOwnerOf(st, decl)
	return owner.declParents[decl - owner.base] --[[@as integer[]|false]]
end

---@param st lye.types.Store
---@param decl integer
---@return integer[]|false
local function declParamsOf(st, decl)
	local owner = declOwnerOf(st, decl)
	return owner.declParams[decl - owner.base] --[[@as integer[]|false]]
end

---@param st lye.types.Store
---@param decl integer
---@return lye.types.DeclDef|false
local function declDefOf(st, decl)
	local owner = declOwnerOf(st, decl)
	return owner.declDefs[decl - owner.base] or false
end

--- The name id for a text, in the store that owns the row. A local store checks the global
--- name table first and otherwise adds the name to its own table, which is dropped with the store.
---@param st lye.types.Store
---@param text string
---@return lye.NameId
local function nameId(st, text)
	if not st.isLocal then return names.nameId(text) end
	-- One spelling has exactly one id in this store. The first interning decides it: the store's
	-- own id when the global table does not know the spelling yet, the global id when it does. A
	-- later global interning of the same spelling does not move rows that already named the local
	-- id, so ids stay stable for the file's lifetime (compaction understands both).
	local found = st.nameIds[text]
	if found ~= nil then return found end
	local globalId = names.findNameId(text)
	if globalId ~= nil then return globalId end
	local index = st.localNameCount + 1
	st.localNameCount = index
	local id = (LOCAL_NAME_BASE + index) --[[@as lye.NameId]]
	st.nameIds[text] = id
	st.nameTexts[index] = text
	st.nameHashes[index] = names.hash(text)
	return id
end

---@param st lye.types.Store
---@param id integer
---@return string
local function nameTextOf(st, id)
	if id >= LOCAL_NAME_BASE then
		local index = id - LOCAL_NAME_BASE
		return st.nameTexts[index] --[[@as string]]
	end
	return nameText(id)
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function nameHashOf(st, id)
	if id >= LOCAL_NAME_BASE then
		local index = id - LOCAL_NAME_BASE
		return st.nameHashes[index] --[[@as integer]]
	end
	return nameHash(id)
end

--- The one name id a row owned by `owner` uses for `text`: the store's own id when the store
--- interned the spelling first, otherwise the global id. This mirrors `nameId`'s first-intern
--- decision, so a row built before the global table knew the spelling still answers it.
---@param owner lye.types.Store
---@param text string
---@return integer
local function ownerNameId(owner, text)
	if owner.isLocal then
		local localId = owner.nameIds[text]
		if localId then return localId end
	end
	return names.findName(text)
end

---@param st lye.types.Store
---@param text string
---@return integer
local function findNameId(st, text)
	return ownerNameId(st, text)
end

---@param code integer
---@param word integer
---@param st lye.types.Store
---@return integer
local function wordHash(st, code, word)
	if code == CODE.ID then return hashOf(st, word) end
	if code == CODE.NAME then return nameHashOf(st, word) end
	if code == CODE.DECL then return declHashOf(st, word) end
	if code == CODE.PART then
		if word >= TEXT_BIT then return nameHashOf(st, word - TEXT_BIT) end
		return hashOf(st, word)
	end
	return word
end

---@param code integer
---@param word integer
---@return boolean
local function isLocalWord(code, word)
	if code == CODE.ID or code == CODE.DECL then return word >= LOCAL_BASE end
	if code == CODE.NAME then return word >= LOCAL_NAME_BASE end
	if code == CODE.PART then
		if word >= TEXT_BIT then return word - TEXT_BIT >= LOCAL_NAME_BASE end
		return word >= LOCAL_BASE
	end
	return false
end

local codeScratch, setScratch = {}, {}

--- Intern a row of any kind from its payload words, `words[1 .. count]`. Set groups (union and
--- intersection members) must already be sorted. The hash and the target store both follow from
--- the layout, which is how the constructors hash the same rows.
---@param st lye.types.Store
---@param typeKind integer
---@param flags integer
---@param words integer[]
---@param count integer
---@param forceLocal boolean?
---@return integer
local function intern(st, typeKind, flags, words, count, forceLocal)
	codesOf(typeKind, words, 1, codeScratch, setScratch)
	local hash = hashStart(typeKind, flags)
	local setSum, hasSet, isGlobal = 0, false, not forceLocal
	for index = 0, count - 1 do
		local code, word = codeScratch[index], words[index + 1]
		---@cast code integer
		---@cast word integer
		if isLocalWord(code, word) then isGlobal = false end
		local value = wordHash(st, code, word)
		if setScratch[index] then
			setSum = tobit(setSum + spread(value))
			hasSet = true
		else
			hash = mix(hash, value)
		end
	end
	if hasSet then hash = mix(hash, setSum) end
	local found = findWords(st, typeKind, flags, hash, words, count)
	if found ~= 0 then return found end
	if st.isLocal then
		found = findWords(global, typeKind, flags, hash, words, count)
		if found ~= 0 then return found end
		return insertWords(st, typeKind, flags, hash, words, count)
	end
	return insertWords(global, typeKind, flags, hash, words, count)
end

--- Intern a row with a hash the caller already computed from the layout. A local owner asks the
--- global table first.
---@param st lye.types.Store
---@param typeKind integer
---@param flags integer
---@param hash integer
---@param words integer[]
---@param count integer
---@return integer
local function internWordsShared(st, typeKind, flags, hash, words, count)
	local found = findWords(st, typeKind, flags, hash, words, count)
	if found ~= 0 then return found end
	if st.isLocal then
		found = findWords(global, typeKind, flags, hash, words, count)
		if found ~= 0 then return found end
		return insertWords(st, typeKind, flags, hash, words, count)
	end
	return insertWords(global, typeKind, flags, hash, words, count)
end

---@param st lye.types.Store
---@param declKind integer
---@param file integer
---@param name integer
---@return integer
local INSTANCE_PREFIX = "@lye-sig-workspace:"

--- A declaration's file name without the workspace instance suffix. The suffix tells two live
--- bindings of one declaration apart; it is not part of the declaration's identity, so keys and
--- packed caches use the instance-free name.
---@param text string
---@return string
local function persistedDeclText(text)
	if text:sub(1, #INSTANCE_PREFIX) ~= INSTANCE_PREFIX then return text end
	local base, rest = text:match("^(.*)#%d+$")
	if not base then base, rest = text:match("^(.*)#%d+(:.*)$") end
	if not base then return text end
	return base .. (rest or "")
end

--- The workspace instance a declaration's file name carries (`<namespace>#<instance>`), or 0 when
--- the declaration is shared between every workspace (the prelude, a plain file name).
---@param st lye.types.Store
---@param file integer
---@return integer
local function declaredInstance(st, file)
	if file == 0 then return 0 end
	local text = nameTextOf(st, file)
	if not text or text:sub(1, #INSTANCE_PREFIX) ~= INSTANCE_PREFIX then return 0 end
	local instance = 0
	for digits, stop in text:gmatch("#(%d+)()") do
		local nextChar = text:sub(stop, stop)
		if nextChar == "" or nextChar == ":" then instance = tonumber(digits) --[[@as integer]] end
	end
	return instance
end

---@param st lye.types.Store
---@param declKind integer
---@param file integer
---@param name integer
---@return integer
local function declare(st, declKind, file, name)
	local byName = st.declByFile[file]
	if not byName then
		byName = {}
		st.declByFile[file] = byName
	end
	local found = byName[name]
	if found then return found end
	local index = st.declCount + 1
	st.declCount = index
	st.declKinds[index] = declKind
	st.declNames[index] = name
	st.declFiles[index] = file
	local fileText = file ~= 0 and nameTextOf(st, file) or nil
	local keyText = fileText and persistedDeclText(fileText)
	if keyText and keyText ~= fileText then st.declKeys[index] = nameId(st, keyText)
	else st.declKeys[index] = file end
	-- The row hash names the declaration by its persisted file, not its workspace instance. The
	-- instance tells two live bindings of one declaration apart; it is not part of the structure,
	-- and mixing it in made a union's member order follow which session interned the rows first.
	st.declHashes[index] = mix(mix(hashStart(declKind, 0), nameHashOf(st, st.declKeys[index])),
		nameHashOf(st, name))
	st.declBodies[index] = 0
	st.declParents[index] = false
	st.declParams[index] = false
	st.declDefs[index] = false
	st.declInstances[index] = declaredInstance(st, file)
	local decl = index + st.base
	byName[name] = decl
	return decl
end

--- Drop every answer that was read through a declaration's binding.
---@param owner lye.types.Store
local function clearBindingCaches(owner)
	owner.relationCache = {}
	owner.bodyCache = {}
	owner.aliasCache = {}
	owner.parentCache = {}
	owner.genericCache = {}
	owner.genericTables = {}
	owner.indexCache = {}
	owner.callCache = {}
	owner.templateCache = {}
	owner.defCache = {}
end

---@param st lye.types.Store
---@param decl integer
local function clearDeclCaches(st, decl)
	local owner = declOwnerOf(st, decl)
	clearBindingCaches(owner)
	-- A local store caches answers for its own rows of a global declaration too.
	if st ~= owner then clearBindingCaches(st) end
end

--- A namespaced declaration belongs to exactly one workspace. Binding it from another one makes
--- two workspaces overwrite each other's class or alias body depending on load order, so a debug
--- run fails loudly instead of answering with the last writer's binding.
---@param st lye.types.Store
---@param decl integer
---@param instance integer?
local function checkDeclOwner(st, decl, instance)
	if not CHECK_IDS or instance == nil then return end
	local owner = declOwnerOf(st, decl)
	local declared = owner.declInstances[decl - owner.base]
	assert(declared == 0 or declared == instance,
		"lye-types: a workspace-namespaced declaration is bound by another workspace")
end

--- Bind an alias declaration to its body. An identical binding changes nothing.
---@param st lye.types.Store
---@param decl integer
---@param body integer
---@param instance integer?
local function bindBody(st, decl, body, instance)
	checkDeclOwner(st, decl, instance)
	local owner = declOwnerOf(st, decl)
	local index = decl - owner.base
	if owner.declBodies[index] == body then return end
	owner.declBodies[index] = body
	clearDeclCaches(st, decl)
end

--- Bind a class declaration to its fields, parents, index signature and generic parameter names.
--- The field list is the canonical sorted one the caller built.
---@param st lye.types.Store
---@param decl integer
---@param names string[]
---@param types integer[]
---@param parentIds integer[]
---@param index lye.types.IndexSignature?
---@param params integer[]?
---@param meta table<string, lye.types.FieldMeta>?
---@param instance integer?
local function bindClass(st, decl, names, types, parentIds, index, params, meta, instance)
	checkDeclOwner(st, decl, instance)
	local owner = declOwnerOf(st, decl)
	local slot = decl - owner.base
	local nameIds = {}
	for position = 1, #names do nameIds[position] = nameId(st, names[position]) end
	-- An unresolved parent is a hole in the declaration; a class never inherits from it. Drop
	-- holes here so no field, index or export walk ever reads type id 0.
	if #names == 0 then names = EMPTY_DEF_ARRAY end
	if #types == 0 then types = EMPTY_DEF_ARRAY end
	if #nameIds == 0 then nameIds = EMPTY_DEF_ARRAY end
	local cleanParents = parentIds
	for position = 1, #parentIds do
		if parentIds[position] == 0 then
			cleanParents = {}
			for copy = 1, #parentIds do
				local parent = parentIds[copy]
				if parent ~= 0 then cleanParents[#cleanParents + 1] = parent end
			end
			break
		end
	end
	if #cleanParents == 0 then cleanParents = EMPTY_DEF_ARRAY end
	if meta ~= nil and next(meta) == nil then meta = nil end
	local def = {
		names = names,
		nameIds = nameIds,
		types = types,
		parentIds = cleanParents,
		index = index,
		meta = meta,
	}
	owner.declDefs[slot] = def
	owner.declParents[slot] = cleanParents
	-- A later binding that does not name the parameters keeps the declaration's generic names;
	-- a class row built from a reference has no parameter text of its own.
	if params ~= nil then owner.declParams[slot] = params end
	clearDeclCaches(st, decl)
end

---@param st lye.types.Store
---@param decl integer
---@param params integer[]?
local function bindParams(st, decl, params)
	local owner = declOwnerOf(st, decl)
	local slot = decl - owner.base
	owner.declParams[slot] = params
end

--- Drop a declaration's binding. A workspace that owns a declaration calls this when it is
--- dropped, so the field, parent and body rows it bound stop being roots and compaction can
--- collect them. The declaration's identity (file and name) stays, as interned rows do.
---@param st lye.types.Store
---@param decl integer
local function releaseDecl(st, decl)
	local owner = declOwnerOf(st, decl)
	local slot = decl - owner.base
	if owner.declDefs[slot] == false and owner.declBodies[slot] == 0
		and owner.declParents[slot] == false and owner.declParams[slot] == false then
		return
	end
	owner.declBodies[slot] = 0
	owner.declParents[slot] = false
	owner.declParams[slot] = false
	owner.declDefs[slot] = false
	clearDeclCaches(st, decl)
end

--- The declaration of a class or alias row.
---@param st lye.types.Store
---@param id integer
---@return integer
local function declOf(st, id)
	return wordAt(st, id, 0)
end

--- Answers a field of a lazily bound class: `(owner, file, class, name) -> type id`. The owning
--- workspace installs it once; a lazy row names its owner and declaration.
---@type (fun(owner: table<unknown, unknown>, file: integer, class: integer, name: string): integer)?
local fieldResolver

--- Install the resolver lazy class rows answer their fields through.
---@param resolver (fun(owner: table<unknown, unknown>, file: integer, class: integer, name: string): integer)?
local function setFieldResolver(resolver)
	fieldResolver = resolver
end

--- Mark a bound class row lazy: its unresolved field slots hold 0 (no type) and are answered by
--- the field resolver on first read, then kept in the row. The marker lives on the row itself,
--- so compaction and rebinding carry or drop it with the row.
---@param st lye.types.Store
---@param id integer
---@param owner table<unknown, unknown>
---@param file integer
---@param class integer
local function markLazyFields(st, id, owner, file, class)
	local def = declDefOf(st, wordAt(st, id, CLASS_DECL))
	if def == false then return end
	def.lazy = owner
	def.lazyFile = file
	def.lazyClass = class
end

--- Drop the lazy field resolver of every class row a workspace owns. A workspace that is going
--- away can no longer answer a field: a row another file still names must not call back into the
--- dropped workspace's store for an id. The slots are answered through the live owner first, so
--- the row keeps every field type the workspace could give it; only unresolved slots stay 0.
---@param st lye.types.Store
---@param owner table<unknown, unknown>
---@return nil
local function clearLazyFields(st, owner)
	local holder = st.isLocal and global or st
	local defs = holder.declDefs
	for slot = 1, holder.declCount do
		local def = defs[slot]
		if def and def.lazy == owner then
			-- Answer every slot the owner still could before it goes away: the ids enter the row
			-- now and the next compaction renumbers them with it; only the resolver identity is
			-- dropped.
			local file, class = def.lazyFile, def.lazyClass
			if fieldResolver ~= nil and file ~= nil and class ~= nil then
				for index = 1, #def.types do
					if def.types[index] == 0 then
						local id = fieldResolver(owner, file, class, def.names[index] --[[@as string]])
						if id ~= 0 then def.types[index] = id end
					end
				end
			end
			def.lazy, def.lazyFile, def.lazyClass = nil, nil, nil
		end
	end
end

--- The type of a definition's field slot. Every reader of a class definition's field types goes
--- through here, so an unresolved lazy slot is never observed.
---@param def lye.types.DeclDef
---@param index integer
---@return integer
local function defTypeAt(def, index)
	local id = def.types[index] --[[@as integer]]
	if id == 0 and def.lazy ~= nil then
		local resolver = fieldResolver
		local file, class = def.lazyFile, def.lazyClass
		if resolver ~= nil and file ~= nil and class ~= nil then
			id = resolver(def.lazy, file, class, def.names[index] --[[@as string]])
			def.types[index] = id
		end
	end
	return id
end

--- Rows whose instance definition is being built, so a field that names its own class does not
--- ask for itself again.
---@type table<integer, boolean>
local definingInstance = {}

--- The canonical definition of a class row. A row with arguments (`Box<number>`) reads its
--- declaration's fields and parents with the declared parameters replaced by those arguments; the
--- declaration itself keeps the generic definition every instance shares. The index signature is
--- left as declared: `indexOf` substitutes it.
---@param st lye.types.Store
---@param id integer
---@return lye.types.DeclDef?
local function classDef(st, id)
	if kindOf(st, id) ~= KIND.class then return nil end
	local decl = wordAt(st, id, CLASS_DECL)
	-- A workspace answers an owned declaration's definition through its query on every read. The
	-- answer binds the row and records the dependency, so no relation observes an unbound owned
	-- class and no two readers can see different shapes.
	if declResolver ~= nil and declResolver.owned(st, decl) then declResolver.classDef(st, decl) end
	local def = declDefOf(st, decl)
	if def == false then return nil end
	local argCount = wordAt(st, id, CLASS_ARG_COUNT)
	if argCount == 0 or not Methods.substitute or definingInstance[id] then return def end
	local params = declParamsOf(st, decl)
	if not params or #params == 0 then return def end
	local owner = ownerOf(st, id)
	-- Substitution runs in `st`: a check of a global class from a file's local store
	-- produces rows local to that store. Cache them in that store so they die with it; the
	-- global owner's cache must never hold a local id, or the next file reads a stale row.
	local cacheOwner = st.isLocal and st or owner
	local cached = cacheOwner.defCache[id]
	if cached ~= nil then return cached end
	local bindings
	for index = 1, #params do
		if index > argCount then break end
		local argument = wordAt(st, id, CLASS_FIRST_ARG + index - 1)
		if argument ~= 0 then
			bindings = bindings or {}
			bindings[nameTextOf(st, params[index])] = argument
		end
	end
	if not bindings then
		cacheOwner.defCache[id] = def
		return def
	end
	definingInstance[id] = true
	local types, parentIds = {}, {}
	for index = 1, #def.types do types[index] = Methods.substitute(st, defTypeAt(def, index), bindings) end
	for index = 1, #def.parentIds do
		local parent = def.parentIds[index]
		if parent ~= 0 then parentIds[#parentIds + 1] = Methods.substitute(st, parent, bindings) end
	end
	definingInstance[id] = nil
	local instance = {
		names = def.names, nameIds = def.nameIds, types = types, parentIds = parentIds,
		index = def.index, meta = def.meta,
	}
	cacheOwner.defCache[id] = instance
	return instance
end

---@param st lye.types.Store
---@param id integer
---@param name string
---@return integer?
local function fieldFind(st, id, name)
	local typeKind = kindOf(st, id)
	local owner = ownerOf(st, id)
	if typeKind == KIND.class then
		local def = classDef(st, id)
		if not def then return nil end
		local nameId = ownerNameId(owner, name)
		if nameId == 0 then return nil end
		local nameIds = def.nameIds
		for index = 1, #nameIds do
			if nameIds[index] == nameId then return defTypeAt(def, index) end
		end
		return nil
	end
	if typeKind ~= KIND.object then return nil end
	local row = id - owner.base
	local offset = owner.offsets[row] --[[@as integer]]
	local words = owner.words
	local count = words[offset + OBJECT_COUNT] --[[@as integer]]
	if count == 0 then return nil end
	local nameId = ownerNameId(owner, name)
	if nameId == 0 then return nil end
	local at = offset + OBJECT_FIRST
	for _ = 1, count do
		if words[at] == nameId then return words[at + 1] end
		at = at + 2
	end
	return nil
end

---@param st lye.types.Store
---@param id integer
---@return integer
local function fieldCount(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.class then
		local def = classDef(st, id)
		return def and #def.types or 0
	end
	if typeKind ~= KIND.object then return 0 end
	return wordAt(st, id, OBJECT_COUNT)
end

---@param st lye.types.Store
---@param id integer
---@param index integer
---@return string
local function fieldNameAt(st, id, index)
	if kindOf(st, id) == KIND.class then
		local def = classDef(st, id)
		return def and def.names[index] or ""
	end
	return nameTextOf(st, wordAt(st, id, OBJECT_FIRST + (index - 1) * 2))
end

---@param st lye.types.Store
---@param id integer
---@param index integer
---@return integer
local function fieldTypeAt(st, id, index)
	if kindOf(st, id) == KIND.class then
		local def = classDef(st, id)
		return def and defTypeAt(def, index) or 0
	end
	return wordAt(st, id, OBJECT_FIRST + (index - 1) * 2 + 1)
end

--- The declared metadata of a class field, or nil.
---@param st lye.types.Store
---@param id integer
---@param name string
---@return lye.types.FieldMeta?
local function fieldMetaOf(st, id, name)
	if kindOf(st, id) ~= KIND.class then return nil end
	local def = classDef(st, id)
	if not def or not def.meta then return nil end
	return def.meta[name]
end

--- Whether a class field is const, including a field inherited from a class or interface parent.
---@param st lye.types.Store
---@param id integer
---@param name string
---@param depth integer?
---@return boolean
local function fieldConstOf(st, id, name, depth)
	local level = depth or 0
	if level > 16 or kindOf(st, id) ~= KIND.class then return false end
	local def = classDef(st, id)
	if not def then return false end
	local meta = def.meta and def.meta[name]
	if meta ~= nil and meta.const == true then return true end
	for index = 1, #def.parentIds do
		if def.parentIds[index] ~= 0 and fieldConstOf(st, def.parentIds[index], name, level + 1) then
			return true
		end
	end
	return false
end

--- Rows whose index signature is being substituted, so a signature that names its own class
--- does not ask for itself again.
---@type table<integer, boolean>
local indexSubstituting = {}
--- How many index signatures are being substituted right now. A class graph may name itself
--- through more than one row (a map of maps), so a depth cap bounds the walk as well.
local indexSubstitutionDepth = 0

--- The index signature of an object or class, cached by row. A class inherits the signature a
--- parent declares: `---@class State: table<string, V>` is a map through the object it extends.
--- A class row's arguments replace its declared parameters in the signature, so
--- `table<string, number>` answers `string`/`number` rather than the written `K`/`V`.
---@param st lye.types.Store
---@param id integer
---@param depth integer?
---@return lye.types.IndexSignature?
local function indexOf(st, id, depth)
	local level = depth or 0
	local owner = ownerOf(st, id)
	-- Substitution below runs in `st`, so a local store's answer may hold rows local to it.
	-- Cache it in that store; the global owner's cache must never hold a local id.
	local cacheOwner = st.isLocal and st or owner
	local cached = cacheOwner.indexCache[id]
	if cached ~= nil then
		if cached == false then return nil end
		return cached
	end
	local typeKind = kindOf(st, id)
	---@type lye.types.IndexSignature|false
	local signature
	if typeKind == KIND.class then
		-- `void *` has no element type, so it has no numeric index either (LuaJIT errors on
		-- indexing one). The emptiness is a property of the application, not of `ffi.ptr`.
		if textOf(st, id) == "ffi.ptr" then
			local argument = wordAt(st, id, CLASS_FIRST_ARG)
			local argumentKind = argument ~= 0 and kindOf(st, argument) or 0
			if argumentKind == KIND.unknown or argumentKind == KIND.void then
				cacheOwner.indexCache[id] = false
				return nil
			end
		end
		-- The declaration's own definition: its index and parents are written in the declared
		-- parameters, which the substitution below replaces once. Reading the class first runs
		-- the owned declaration's resolver, so an index read never sees an unbound row.
		classDef(st, id)
		local def = declDefOf(st, wordAt(st, id, CLASS_DECL)) or nil
		signature = def and def.index or false
		if signature == false and def and level < 16 then
			for index = 1, #def.parentIds do
				local parent = def.parentIds[index]
				if parent ~= 0 then
					local inherited = indexOf(st, parent, level + 1)
					if inherited then
						signature = inherited
						break
					end
				end
			end
		end
		if signature ~= false and not indexSubstituting[id] and indexSubstitutionDepth < 8
			and Methods.substitute then
			local params = declParamsOf(st, declOf(st, id))
			local argCount = wordAt(st, id, CLASS_ARG_COUNT)
			if params and #params > 0 and argCount > 0 then
				local bindings
				for index = 1, #params do
					if index > argCount then break end
					local argument = wordAt(st, id, CLASS_FIRST_ARG + index - 1)
					if argument ~= 0 then
						bindings = bindings or {}
						bindings[nameTextOf(st, params[index])] = argument
					end
				end
				if bindings then
					indexSubstituting[id] = true
					indexSubstitutionDepth = indexSubstitutionDepth + 1
					signature = {
						key = signature.key,
						keyType = signature.keyType and Methods.substitute(st, signature.keyType, bindings) or nil,
						type = Methods.substitute(st, signature.type, bindings),
						total = signature.total or nil,
					}
					indexSubstitutionDepth = indexSubstitutionDepth - 1
					indexSubstituting[id] = nil
				end
			end
		end
	elseif typeKind == KIND.object then
		local key = wordAt(st, id, OBJECT_KEY)
		if key ~= 0 then
			local keyType = wordAt(st, id, OBJECT_KEY_TYPE)
			signature = {
				key = nameText(key),
				keyType = keyType ~= 0 and keyType or nil,
				type = wordAt(st, id, OBJECT_VALUE),
				total = hasFlag(st, id, FLAG.TOTAL) or nil,
			}
		else
			signature = false
		end
	elseif typeKind == KIND.alias then
		-- An application answers with the signature its substituted body has, not the one the
		-- declaration wrote for the generic parameters.
		local body = st:aliasBody(id)
		if body ~= nil and body ~= 0 and level < 16 then
			signature = indexOf(st, body, level + 1) or false
		else
			signature = false
		end
	else
		signature = false
	end
	cacheOwner.indexCache[id] = signature
	if signature == false then return nil end
	return signature
end

--- The number of entries in one of a row's vectors. A class has arguments at 1; a function has
--- parameters at 1, values at 2, overloads at 3 and generic parameters at 4.
---@param st lye.types.Store
---@param vector integer
---@param id integer
---@return integer
local function vecCount(st, vector, id)
	local owner, row
	if id ~= nil and id >= 1 and id <= global.count then
		owner, row = global, id
	else
		owner, row = rowOf(st, id)
	end
	local typeKind = owner.kinds[row] --[[@as integer]]
	if typeKind == KIND.class then
		if vector ~= 1 then return 0 end
		return owner.words[(owner.offsets[row] --[[@as integer]]) + CLASS_ARG_COUNT] --[[@as integer]]
	end
	if typeKind == KIND.fn then
		local base = owner.offsets[row] --[[@as integer]]
		local words = owner.words
		if vector == 1 then
			return words[base + FN_PARAM_COUNT] --[[@as integer]]
		end
		if vector == 2 then
			return words[base + FN_VALUE_COUNT] --[[@as integer]]
		end
		if vector == 3 then
			return words[base + FN_OVERLOAD_COUNT] --[[@as integer]]
		end
		if vector == 4 then
			return words[base + FN_GENERIC_COUNT] --[[@as integer]]
		end
		return 0
	end
	if vector ~= 1 then return 0 end
	if typeKind == KIND.union or typeKind == KIND.intersection or typeKind == KIND.template
		or typeKind == KIND.object then
		return owner.words[owner.offsets[row] --[[@as integer]]] --[[@as integer]]
	end
	return 0
end

---@param st lye.types.Store
---@param vector integer
---@param id integer
---@param index integer
---@return integer
local function vecAt(st, vector, id, index)
	local owner, row
	if id ~= nil and id >= 1 and id <= global.count then
		owner, row = global, id
	else
		owner, row = rowOf(st, id)
	end
	local base, words = owner.offsets[row] --[[@as integer]], owner.words
	local typeKind = owner.kinds[row] --[[@as integer]]
	if typeKind == KIND.class then
		local offset = CLASS_FIRST_ARG + index - 1
		return words[base + offset] --[[@as integer]]
	end
	if typeKind == KIND.fn then
		local at = FN_FIRST_PARAM
		if vector == 1 then
			return words[base + at + index - 1] --[[@as integer]]
		end
		at = at + (words[base + FN_PARAM_COUNT] --[[@as integer]])
		if vector == 2 then
			return words[base + at + index - 1] --[[@as integer]]
		end
		at = at + (words[base + FN_VALUE_COUNT] --[[@as integer]])
		if vector == 3 then
			return words[base + at + index - 1] --[[@as integer]]
		end
		at = at + (words[base + FN_OVERLOAD_COUNT] --[[@as integer]])
		if vector == 4 then
			local offset = at + (index - 1) * 3 + 1
			return words[base + offset] --[[@as integer]]
		end
		return 0
	end
	if typeKind == KIND.union or typeKind == KIND.intersection then
		return words[base + index] --[[@as integer]]
	end
	if typeKind == KIND.object then
		local offset = OBJECT_FIRST + (index - 1) * 2 + 1
		return words[base + offset] --[[@as integer]]
	end
	if typeKind == KIND.template then
		return words[base + index] --[[@as integer]]
	end
	return 0
end

--- The generic names of a function row, or nil when it declares none.
---@param st lye.types.Store
---@param id integer
---@return table<string, boolean>?
local function genericsOf(st, id)
	if kindOf(st, id) ~= KIND.fn then return nil end
	local count = wordAt(st, id, FN_GENERIC_COUNT)
	if count == 0 then return nil end
	local owner = ownerOf(st, id)
	local cached = owner.genericTables[id]
	if cached then return cached.names end
	local at = FN_FIRST_PARAM + wordAt(st, id, FN_PARAM_COUNT) + wordAt(st, id, FN_VALUE_COUNT)
		+ wordAt(st, id, FN_OVERLOAD_COUNT)
	local names, nameIds, constraints, consts = {}, {}, {}, nil
	for index = 1, count do
		local nameIndex = wordAt(st, id, at + (index - 1) * 3)
		local name = nameTextOf(st, nameIndex)
		names[name] = true
		nameIds[index] = nameIndex
		local constraint = wordAt(st, id, at + (index - 1) * 3 + 1)
		if constraint ~= 0 then constraints[name] = constraint end
		if wordAt(st, id, at + (index - 1) * 3 + 2) ~= 0 then
			consts = consts or {}
			consts[name] = true
		end
	end
	owner.genericTables[id] = { names = names, nameIds = nameIds, constraints = constraints, consts = consts }
	return names
end

---@param st lye.types.Store
---@param id integer
---@return table<string, integer>?
local function constraintsOf(st, id)
	genericsOf(st, id)
	local entry = ownerOf(st, id).genericTables[id]
	return entry and entry.constraints or nil
end

---@param st lye.types.Store
---@param id integer
---@return table<string, boolean>?
local function constsOf(st, id)
	genericsOf(st, id)
	local entry = ownerOf(st, id).genericTables[id]
	return entry and entry.consts or nil
end

--- The predicates a function row declares: `{ index, type, negated, asserts }` in written order.
---@param st lye.types.Store
---@param id integer
---@return { index: integer, type: integer, negated: boolean, asserts: boolean }[]?
local function predicatesOf(st, id)
	if kindOf(st, id) ~= KIND.fn then return nil end
	local count = wordAt(st, id, FN_PREDICATE_COUNT)
	if count == 0 then return nil end
	local at = FN_FIRST_PARAM + wordAt(st, id, FN_PARAM_COUNT) + wordAt(st, id, FN_VALUE_COUNT)
		+ wordAt(st, id, FN_OVERLOAD_COUNT)
		+ wordAt(st, id, FN_GENERIC_COUNT) * 3
	local list = {}
	for index = 1, count do
		list[index] = {
			index = wordAt(st, id, at + (index - 1) * 4),
			type = wordAt(st, id, at + (index - 1) * 4 + 1),
			negated = wordAt(st, id, at + (index - 1) * 4 + 2) ~= 0,
			asserts = wordAt(st, id, at + (index - 1) * 4 + 3) ~= 0,
		}
	end
	return list
end

--- The declared generic names of a function row, in declaration order.
---@param st lye.types.Store
---@param id integer
---@return integer[]?
local function genericNamesOf(st, id)
	genericsOf(st, id)
	local entry = ownerOf(st, id).genericTables[id]
	return entry and entry.nameIds or nil
end

--- The parts of a template row, as ids or literal strings, in written order.
---@param st lye.types.Store
---@param id integer
---@return (string|integer)[]
local function templatePartsOf(st, id)
	local owner = ownerOf(st, id)
	local cached = owner.templateCache[id]
	if cached then return cached end
	local count = wordAt(st, id, 0)
	local parts = {}
	for index = 1, count do
		local word = wordAt(st, id, index)
		if word >= TEXT_BIT then
			parts[index] = nameTextOf(st, word - TEXT_BIT)
		else
			parts[index] = word
		end
	end
	owner.templateCache[id] = parts
	return parts
end

--- A primitive row with the given flags: the one interned row for that kind and flag set.
---@param st lye.types.Store
---@param typeKind integer
---@param flags integer
---@return integer
local function scalarFlags(st, typeKind, flags)
	if flags == 0 then return BUILTIN[typeKind] --[[@as integer]] end
	return internSmall(st, typeKind, flags, hashStart(typeKind, flags), 0, 0, 0, 0)
end

---@type table<integer, integer[]>
local keyCodes = {}
---@type table<integer, boolean[]>
local keySet = {}
---@type table<lye.types.Store, table<integer, boolean>>
local keyActive = {}

--- A 52-bit structural key that does not depend on row-id allocation order. Child rows
--- contribute their own canonical keys; union/intersection-like sets contribute an order-free
--- sum. Declarations are named by their root namespace and name, never by a row id.
---@param st lye.types.Store
---@param id integer
---@param depth integer?
---@return number
local function structuralKey(st, id, depth)
	if id == 0 then return 0 end
	depth = depth or 0
	if depth > 64 then return 0 end
	local owner, row = rowOf(st, id)
	-- A key computed while a cycle is open mixes in a back-reference to the path that reached
	-- it, so it is only valid for that traversal. Caching it made union member order depend on
	-- which store had already hashed which rows.
	local active = keyActive[owner]
	if active == nil then active = {}; keyActive[owner] = active end
	if active[id] then
		return mix(mix(HASH_SEED, owner.kinds[row] --[[@as integer]]), owner.flags[row] --[[@as integer]])
	end
	active[id] = true
	local codes = keyCodes[depth]
	if codes == nil then codes = {}; keyCodes[depth] = codes end
	local set = keySet[depth]
	if set == nil then set = {}; keySet[depth] = set end
	local offset = owner.offsets[row] --[[@as integer]]
	local wordCount = owner.offsets[row + 1] --[[@as integer]] - offset
	codesOf(owner.kinds[row] --[[@as integer]], owner.words, offset, codes, set)
	local hash = mix(mix(HASH_SEED2, owner.kinds[row] --[[@as integer]]), owner.flags[row] --[[@as integer]])
	local sum, hasSet = 0, false
	for wordIndex = 0, wordCount - 1 do
		local code, word = codes[wordIndex], owner.words[offset + wordIndex]
		---@cast code integer
		---@cast word integer
		local value
		if code == CODE.ID then value = structuralKey(st, word, depth + 1)
		elseif code == CODE.NAME then value = mix(nameHashOf(st, word), HASH_SEED2)
		elseif code == CODE.DECL then
			local kind = declKindOf(st, word)
			local name = nameHashOf(st, declNameOf(st, word))
			local root = nameHashOf(st, declKeyOf(st, word))
			value = mix(mix(HASH_SEED2, kind), mix(name, root))
		elseif code == CODE.PART then
			if word >= TEXT_BIT then value = mix(nameHashOf(st, word - TEXT_BIT), HASH_SEED2)
			else value = structuralKey(st, word, depth + 1) end
		else value = word end
		if set[wordIndex] then
			sum = tobit(sum + spread(value))
			hasSet = true
		else
			hash = mix(hash, value)
		end
	end
	if hasSet then hash = mix(hash, sum) end
	local low = band(hash, 0xFFFFFFFF)
	local high = band(mix(hash, HASH_SEED), 0xFFFFF)
	local key = high * 2 ^ 32 + low
	active[id] = nil
	return key
end

--- The canonical byte string of a type: no row ids, declaration names written out, and set
--- members sorted, so two stores with the same structure answer the same bytes. A cycle is a
--- back-reference to the position of the row already on the current path.
local canonActive, canonSerial = {}, 0
local canonCodes, canonSets = {}, {}

---@param buf string.buffer
---@param value integer
local function putU32(buf, value)
	buf:put(string.char(band(value, 0xFF), band(rshift(value, 8), 0xFF),
		band(rshift(value, 16), 0xFF), band(rshift(value, 24), 0xFF)))
end

---@param buf string.buffer
---@param text string
local function putText(buf, text)
	text = text or ""
	putU32(buf, #text)
	buf:put(text)
end

-- A shape that holds one type twice spells it twice, so nesting doubles the bytes at each level.
-- A longer spelling is held as its digest, and the key of a type stays as short as its own row.
local CANON_INLINE = 128

---@param bytes string
---@return string
local function canonicalDigest(bytes)
	return "\255" .. rapidhash.hex(bytes) .. rapidhash.hex(bytes, 1)
end

---@param st lye.types.Store
---@param id integer
---@param buf string.buffer
---@param depth integer
---@return boolean whether a back-reference appears in this subtree
local function canonicalInto(st, id, buf, depth)
	if id == 0 then
		buf:put("\0")
		return false
	end
	local owner, row = rowOf(st, id)
	local cached = owner.canonicalStrings[id]
	if cached then
		buf:put(cached)
		return false
	end
	local active = canonActive[id]
	if active then
		buf:put("\1")
		putU32(buf, active)
		return true
	end
	canonSerial = canonSerial + 1
	canonActive[id] = canonSerial
	local codes = canonCodes[depth]
	if codes == nil then codes = {}; canonCodes[depth] = codes end
	local sets = canonSets[depth]
	if sets == nil then sets = {}; canonSets[depth] = sets end
	local offset = owner.offsets[row] --[[@as integer]]
	local wordCount = owner.offsets[row + 1] --[[@as integer]] - offset
	codesOf(owner.kinds[row] --[[@as integer]], owner.words, offset, codes, sets)
	local out = buffer.new()
	putU32(out, owner.kinds[row] --[[@as integer]])
	putU32(out, owner.flags[row] --[[@as integer]])
	local setParts, setCount, hasCycle = {}, 0, false
	for wordIndex = 0, wordCount - 1 do
		local code, word = codes[wordIndex], owner.words[offset + wordIndex]
		---@cast code integer
		---@cast word integer
		if sets[wordIndex] then
			local part = buffer.new()
			if canonicalInto(st, word, part, depth + 1) then hasCycle = true end
			setCount = setCount + 1
			setParts[setCount] = part:tostring()
			putU32(out, code)
		else
			putU32(out, code)
			if code == CODE.ID then
				if canonicalInto(st, word, out, depth + 1) then hasCycle = true end
			elseif code == CODE.NAME then
				putText(out, nameTextOf(st, word))
			elseif code == CODE.DECL then
				putU32(out, declKindOf(st, word))
				local key = declKeyOf(st, word)
				putText(out, key ~= 0 and nameTextOf(st, key) or "")
				putText(out, nameTextOf(st, declNameOf(st, word)))
			elseif code == CODE.PART then
				if word >= TEXT_BIT then
					out:put("\2")
					putText(out, nameTextOf(st, word - TEXT_BIT))
				else
					out:put("\3")
					if canonicalInto(st, word, out, depth + 1) then hasCycle = true end
				end
			else
				putU32(out, word)
			end
		end
	end
	if setCount > 0 then
		for index = 2, setCount do
			local value = setParts[index]
			local at = index - 1
			while at >= 1 and setParts[at] > value do
				setParts[at + 1] = setParts[at]
				at = at - 1
			end
			setParts[at + 1] = value
		end
		putU32(out, setCount)
		for index = 1, setCount do putText(out, setParts[index] --[[@as string]]) end
	end
	canonActive[id] = nil
	local bytes = out:tostring()
	if not hasCycle then
		if #bytes > CANON_INLINE then bytes = canonicalDigest(bytes) end
		owner.canonicalStrings[id] = bytes
	end
	buf:put(bytes)
	return hasCycle
end

---@param st lye.types.Store
---@param id integer
---@return string
local function canonicalKey(st, id)
	canonSerial = 0
	for key in pairs(canonActive) do canonActive[key] = nil end
	local buf = buffer.new()
	canonicalInto(st, id, buf, 0)
	return buf:tostring()
end

--- The text a row carries, or nil when it carries none.
---@param st lye.types.Store
---@param id integer
---@return string?
textOf = function(st, id)
	local typeKind = kindOf(st, id)
	if typeKind == KIND.class or typeKind == KIND.alias then
		return nameTextOf(st, declNameOf(st, wordAt(st, id, 0)))
	end
	if typeKind == KIND.numberLiteral or typeKind == KIND.stringLiteral or typeKind == KIND.extern
		or typeKind == KIND.infer then
		return nameTextOf(st, wordAt(st, id, 0))
	end
	if typeKind == KIND.generic then return nameTextOf(st, wordAt(st, id, 1)) end
	if typeKind == KIND.operation or typeKind == KIND.mapped then
		return nameTextOf(st, wordAt(st, id, 2))
	end
	return nil
end

--- The value of a number literal row.
---@param st lye.types.Store
---@param id integer
---@return number
local function valueOf(st, id)
	DOUBLE.u[0] = wordAt(st, id, 1)
	DOUBLE.u[1] = wordAt(st, id, 2)
	return DOUBLE.d
end

--- Whether two ids name the same type across the local checking store and the workspace store.
---@param st lye.types.Store
---@param left integer
---@param right integer
---@return boolean
local function equal(st, left, right)
	if left == right then return true end
	if left == 0 or right == 0 then return false end
	local leftKind, rightKind = kindOf(st, left), kindOf(st, right)
	if leftKind ~= rightKind then return false end
	if leftKind == KIND.stringLiteral then return textOf(st, left) == textOf(st, right) end
	if leftKind == KIND.numberLiteral then return valueOf(st, left) == valueOf(st, right) end
	if left < LOCAL_BASE and right < LOCAL_BASE then return false end
	return canonicalKey(st, left) == canonicalKey(st, right)
end

for typeKind = 1, #kind.NAME do
	if kind.SIMPLE[kind.NAME[typeKind]] then
		BUILTIN[typeKind] = internSmall(global, typeKind, 0, hashStart(typeKind, 0), 0, 0, 0, 0)
	end
end

--- The ids every local store shares with the global one.
---@type table<string, integer>
local SINGLETON = {}

-- The first rows are builtins and singletons. They are pinned: compaction keeps them at their
-- ids, so the constants copied into `SINGLETON`, every local store and the `types.*` table can
-- never point at another row after a renumber.
local PINNED = 0

--- Fill the singleton id fields of the global store and of every later local store.
---@param st lye.types.Store
---@param ids table<string, integer>
local function setSingletons(st, ids)
	for name, id in pairs(ids) do
		SINGLETON[name] = id
		st[name] = id
	end
end

---@return table<string, integer>
local function singletonIds()
	return SINGLETON
end

--- Pin every row built so far: builtins and the singleton shapes. Compaction maps these ids to
--- themselves and renumbers only the rows above them.
---@return nil
local function pinSingletons()
	PINNED = global.count
end

---@class lye.types.LocalPoolTools
---@field pool lye.types.Store[]
---@field reset fun(st: lye.types.Store): nil
---@field release fun(st: lye.types.Store): nil
local localPoolTools = { pool = {} } --[[@as lye.types.LocalPoolTools]]

---@param st lye.types.Store
---@return nil
function localPoolTools.reset(st)
	st.count = 0
	st.base = LOCAL_BASE
	st.declCount = 0
	st.declKinds = {}
	st.declNames = {}
	st.declFiles = {}
	st.declKeys = {}
	st.declHashes = {}
	st.declBodies = {}
	st.declParents = {}
	st.declParams = {}
	st.declInstances = {}
	st.declByFile = {}
	st.declDefs = {}
	st.relationCache = {}
	st.bodyCache = {}
	st.aliasCache = {}
	st.aliasActive = {}
	st.parentCache = {}
	st.genericCache = {}
	st.genericTables = {}
	st.indexCache = {}
	st.callCache = {}
	st.templateCache = {}
	st.defCache = {}
	st.holders = {}
	st.canonicalKeys = {}
	st.canonicalStrings = {}
	st.nameIds = {}
	st.nameTexts = {}
	st.nameHashes = {}
	st.localNameCount = 0
	st.localStores = {}
	if CHECK_IDS then
		st.leakTrace = debug.traceback("local store")
	else
		st.leakTrace = nil
	end
	st.offsets[1] = 0
	ffi.fill(st.buckets, bucketCountFor(st.capacity) * 4)
	st.mask = bucketCountFor(st.capacity) - 1
	for name, id in pairs(SINGLETON) do st[name] = id end
	st.epoch = st.epoch + 1
end

--- Release a local store's binding and columns. Up to eight reusable stores keep their
--- C-heap columns in the pool; the rest are freed eagerly.
---@param st lye.types.Store
---@return nil
function localPoolTools.release(st)
	if not st.isLocal then return end
	if global.localStores[st] ~= nil then global.localStores[st] = nil end
	if st.released then return end
	localPoolTools.reset(st)
	st.released = true
	if #localPoolTools.pool < 8 then
		localPoolTools.pool[#localPoolTools.pool + 1] = st
	else
		column.freeAll(st)
		st.sentinel = nil
		st.box = {} --[[@as table<string, any>]]
	end
end

---@param sizeHint integer?
---@return lye.types.Store
local function createLocal(sizeHint)
	if #localPoolTools.pool > 0 then
		local st = table.remove(localPoolTools.pool) --[[@as lye.types.Store]]
		assert(st ~= nil)
		if sizeHint ~= nil and sizeHint > st.capacity then setCapacity(st, sizeHint) end
		for name, id in pairs(SINGLETON) do st[name] = id end
		st.released = false
		if CHECK_IDS then
			---@type string?
			st.leakTrace = debug.traceback("local store")
		end
		global.localStores[st] = true
		return st
	end
	local st = create(true, global, sizeHint)
	for name, id in pairs(SINGLETON) do st[name] = id end
	if CHECK_IDS then
		---@type string?
		st.leakTrace = debug.traceback("local store")
	end
	global.localStores[st] = true
	return st
end

--- Drop a local store. Its ids and names die with it, and compaction may run again.
---@param st lye.types.Store
local function dropLocal(st)
	if st.isLocal then localPoolTools.release(st) end
end

--- Grow the columns up front so a recording never runs a doubling loop.
---@param st lye.types.Store
---@param rows integer
---@param words integer
local function reserve(st, rows, words)
	if rows > st.capacity then setCapacity(st, rows) end
	if words > st.wordCapacity then growWords(st, words) end
end

--- Register an array of global ids that compaction must rewrite in place.
---@param st lye.types.Store
---@param ids integer[]|ffi.array<ffi.uint32_t>
---@param count integer?
---@return lye.types.Holder
local function registerHolder(st, ids, count)
	local owner = st.isLocal and global or st
	---@type lye.types.Holder
	local holders = owner.holders
	local holder = { ids = ids, count = count, index = #holders + 1 }
	holders[holder.index] = holder
	return holder
end

--- Stop rewriting a holder after the rows it guards are replaced or dropped.
---@param st lye.types.Store
---@param holder lye.types.Holder
---@return nil
local function unregisterHolder(st, holder)
	local owner = st.isLocal and global or st
	local holders = owner.holders
	-- The holder remembers its row, so dropping one is a swap, not a scan of every live holder
	-- in the workspace (a re-checked body drops several while hundreds stay registered).
	local index = holder.index
	if index == nil or holders[index] ~= holder then return end
	local last = #holders
	holders[index] = holders[last]
	if holders[index] ~= nil then holders[index].index = index end
	holders[last] = nil
	holder.index = nil
end

local compactNameMap, compactNameCount = {}, 0

---@param id integer
local function markName(id)
	if id == 0 or id >= LOCAL_NAME_BASE then return end
	if compactNameMap[id] then return end
	compactNameCount = compactNameCount + 1
	compactNameMap[id] = compactNameCount
end

--- Rewrite one payload word from the old id space into the new one.
---@param code integer
---@param word integer
---@param rowMap table<integer, integer>
---@param declMap table<integer, integer>
---@param nameMap table<integer, integer>
---@return integer
local function remapWord(code, word, rowMap, declMap, nameMap)
	if code == CODE.ID then return rowMap[word] or 0 end
	if code == CODE.DECL then return declMap[word] or 0 end
	if code == CODE.NAME then return nameMap[word] or word end
	if code == CODE.PART then
		if word >= TEXT_BIT then return TEXT_BIT + (nameMap[word - TEXT_BIT] or (word - TEXT_BIT)) end
		return rowMap[word] or 0
	end
	return word
end

--- Collect the global rows and declarations a live local store reaches. Local rows are not
--- renumbered, but the global rows they name must stay alive and be rewritten in place.
---@param localStores table<lye.types.Store, boolean>
---@param roots integer[]
---@param declRoots integer[]
local function collectLocalRoots(localStores, roots, declRoots)
	local seen, stack, top = {}, {}, 0
	---@param st lye.types.Store
	---@param id integer
	local function pushLocal(st, id)
		local row = id - LOCAL_BASE
		if row < 1 or row > st.count or seen[id] then return end
		seen[id] = true
		top = top + 1
		stack[top] = id
	end
	---@param st lye.types.Store
	---@param id integer
	local function addRow(st, id)
		if id == nil or id == 0 then return end
		if id >= LOCAL_BASE then pushLocal(st, id)
		elseif id >= 1 and id <= global.count then
			local kind = global.kinds[id]
			if kind >= 1 and kind <= 36 then roots[#roots + 1] = id end
		end
	end
	---@param id integer
	local function addDecl(id)
		if id == nil or id == 0 then return end
		if id < LOCAL_BASE then declRoots[#declRoots + 1] = id end
	end
	for st in pairs(localStores) do
		for row = 1, st.count do pushLocal(st, row + LOCAL_BASE) end
		while top > 0 do
			local id = stack[top] --[[@as integer]]
			top = top - 1
			local row = id - LOCAL_BASE
			local kind = st.kinds[row] --[[@as integer]]
			if kind >= 1 and kind <= 36 then
				codesOf(kind, st.words, st.offsets[row] --[[@as integer]], codeScratch, setScratch)
			else
				local clear = st.offsets[row + 1] --[[@as integer]] - st.offsets[row] --[[@as integer]]
				for wordIndex = 0, clear - 1 do codeScratch[wordIndex] = 0 end
			end
			local offset = st.offsets[row] --[[@as integer]]
			local count = st.offsets[row + 1] --[[@as integer]] - offset
			for wordIndex = 0, count - 1 do
				local code, word = codeScratch[wordIndex], st.words[offset + wordIndex]
				---@cast code integer
				---@cast word integer
				if code == CODE.DECL then addDecl(word)
				elseif code == CODE.ID then addRow(st, word)
				elseif code == CODE.PART and word < TEXT_BIT then addRow(st, word) end
			end
		end
		for slot = 1, st.declCount do
			addRow(st, st.declBodies[slot] --[[@as integer]])
			local parents = st.declParents[slot]
			if parents then for index = 1, #parents do addRow(st, parents[index]) end end
			local def = st.declDefs[slot]
			if def then
				for index = 1, #def.types do addRow(st, def.types[index]) end
				for index = 1, #def.parentIds do addRow(st, def.parentIds[index]) end
				if def.index then
					local keyType = def.index.keyType
					if keyType ~= nil then addRow(st, keyType) end
					addRow(st, def.index.type)
				end
			end
		end
	end
end

--- Mark the global names named by live local-store rows and declarations.
---@param localStores table<lye.types.Store, boolean>
local function markLocalNames(localStores)
	for st in pairs(localStores) do
		for row = 1, st.count do
			local kind = st.kinds[row] --[[@as integer]]
			if kind >= 1 and kind <= 36 then
				codesOf(kind, st.words, st.offsets[row] --[[@as integer]], codeScratch, setScratch)
			else
				local clear = st.offsets[row + 1] --[[@as integer]] - st.offsets[row] --[[@as integer]]
				for wordIndex = 0, clear - 1 do codeScratch[wordIndex] = 0 end
			end
			local offset = st.offsets[row] --[[@as integer]]
			local count = st.offsets[row + 1] --[[@as integer]] - offset
			for wordIndex = 0, count - 1 do
				local code, word = codeScratch[wordIndex], st.words[offset + wordIndex]
				---@cast code integer
				---@cast word integer
				if code == CODE.NAME then markName(word)
				elseif code == CODE.PART and word >= TEXT_BIT then markName(word - TEXT_BIT) end
			end
		end
		for slot = 1, st.declCount do
			markName(st.declNames[slot] --[[@as integer]])
			markName(st.declFiles[slot] --[[@as integer]])
			markName(st.declKeys[slot] --[[@as integer]])
			local params = st.declParams[slot]
			if params then for index = 1, #params do markName(params[index]) end end
			local def = st.declDefs[slot]
			if def then for index = 1, #def.nameIds do markName(def.nameIds[index]) end end
		end
	end
end

--- Rewrite a live local store's references to renumbered global ids. The local ids themselves
--- are stable for the file's lifetime and are left alone.
---@param localStores table<lye.types.Store, boolean>
---@param rowMap table<integer, integer>
---@param declMap table<integer, integer>
---@param nameMap table<integer, integer>
local function remapLocalStores(localStores, rowMap, declMap, nameMap)
	---@param id integer
	---@return integer
	local function rowRef(id)
		if id == nil or id == 0 or id >= LOCAL_BASE then return id or 0 end
		return rowMap[id] or 0
	end
	---@param id integer
	---@return integer
	local function declRef(id)
		if id == nil or id == 0 or id >= LOCAL_BASE then return id or 0 end
		return declMap[id] or 0
	end
	---@param id integer
	---@return integer
	local function nameRef(id)
		if id == nil or id == 0 or id >= LOCAL_NAME_BASE then return id or 0 end
		return nameMap[id] or id
	end
	for st in pairs(localStores) do
		for row = 1, st.count do
			local kind = st.kinds[row] --[[@as integer]]
			if kind >= 1 and kind <= 36 then
				codesOf(kind, st.words, st.offsets[row] --[[@as integer]], codeScratch, setScratch)
			else
				local clear = st.offsets[row + 1] --[[@as integer]] - st.offsets[row] --[[@as integer]]
				for wordIndex = 0, clear - 1 do codeScratch[wordIndex] = 0 end
			end
			local offset = st.offsets[row] --[[@as integer]]
			local count = st.offsets[row + 1] --[[@as integer]] - offset
			for wordIndex = 0, count - 1 do
				local code, word = codeScratch[wordIndex], st.words[offset + wordIndex]
				---@cast code integer
				---@cast word integer
				if code == CODE.ID then word = rowRef(word)
				elseif code == CODE.DECL then word = declRef(word)
				elseif code == CODE.NAME then word = nameRef(word)
				elseif code == CODE.PART then
					if word >= TEXT_BIT then
						local name = word - TEXT_BIT
						word = TEXT_BIT + nameRef(name)
					else word = rowRef(word) end
				end
				st.words[offset + wordIndex] = word
			end
		end
		for slot = 1, st.declCount do
			st.declBodies[slot] = rowRef(st.declBodies[slot])
			st.declNames[slot] = nameRef(st.declNames[slot])
			st.declFiles[slot] = nameRef(st.declFiles[slot])
			st.declKeys[slot] = nameRef(st.declKeys[slot])
			local parents = st.declParents[slot]
			if parents then for index = 1, #parents do parents[index] = rowRef(parents[index]) end end
			local params = st.declParams[slot]
			if params then for index = 1, #params do params[index] = nameRef(params[index]) end end
			local def = st.declDefs[slot]
			if def then
				for index = 1, #def.nameIds do def.nameIds[index] = nameRef(def.nameIds[index]) end
				for index = 1, #def.types do def.types[index] = rowRef(def.types[index]) end
				for index = 1, #def.parentIds do def.parentIds[index] = rowRef(def.parentIds[index]) end
				if def.index then
					if def.index.keyType then def.index.keyType = rowRef(def.index.keyType) end
					def.index.type = rowRef(def.index.type)
				end
			end
		end
		-- Local declaration names move with the global name table; rebuild the by-file index.
		st.declByFile = {}
		for slot = 1, st.declCount do
			local file = st.declFiles[slot] --[[@as integer]]
			local byName = st.declByFile[file]
			if not byName then byName = {}; st.declByFile[file] = byName end
			byName[st.declNames[slot] --[[@as integer]]] = slot + LOCAL_BASE
		end
		-- The binding caches answer from global row ids, which this pass just renumbered. A live
		-- local store keeps its own rows and ids, but its answers about global classes were keyed
		-- by the old numbers and would resolve to whatever row now has them.
		clearBindingCaches(st)
		st.canonicalKeys = {}
		st.canonicalStrings = {}
	end
end

local markRowStack, markRowCount = {}, 0
local markDeclStack, markDeclCount = {}, 0

---@param id integer
---@param rowSeen table<integer, boolean>
local function pushMarkRow(id, rowSeen)
	if not id or id == 0 or id >= LOCAL_BASE then return end
	if rowSeen[id] then return end
	rowSeen[id] = true
	markRowCount = markRowCount + 1
	markRowStack[markRowCount] = id
end

--- Mark every row and declaration reachable from the roots. Reads the old columns directly.
---@param roots integer[]
---@param oldKinds ffi.array<ffi.uint8_t>
---@param oldOffsets ffi.array<ffi.uint32_t>
---@param oldWords ffi.array<ffi.uint32_t>
---@param rowSeen table<integer, boolean>
---@param declSeen table<integer, boolean>
---@param declRoots integer[]?
local function markReachable(roots, oldKinds, oldOffsets, oldWords, rowSeen, declSeen, declRoots)
	local rowStack = markRowStack
	local declStack = markDeclStack
	markRowCount, markDeclCount = 0, 0
	for index = 1, #roots do pushMarkRow(roots[index], rowSeen) end
	if declRoots ~= nil then
		for index = 1, #declRoots do
			local decl = declRoots[index]
			if decl ~= 0 and not declSeen[decl] then
				declSeen[decl] = true
				markDeclCount = markDeclCount + 1
				declStack[markDeclCount] = decl
			end
		end
	end
	local declDefs = global.declDefs
	local declBodies = global.declBodies
	local declParents = global.declParents
	local base = global.base
	while true do
		while markRowCount > 0 do
			local id = rowStack[markRowCount] --[[@as integer]]
			rowStack[markRowCount] = nil
			markRowCount = markRowCount - 1
			local row = id - base
			local kind = row >= 1 and row <= global.count and oldKinds[row] --[[@as integer]] or 0
			if kind < 1 or kind > 36 then
				-- A stale id recorded before a crash or a dropped local row: it cannot name a
				-- global row, so it contributes no children.
			else
			codesOf(kind, oldWords, oldOffsets[row] --[[@as integer]], codeScratch, setScratch)
			local offset = oldOffsets[row] --[[@as integer]]
			local count = oldOffsets[row + 1] --[[@as integer]] - offset
			for wordIndex = 0, count - 1 do
				local code, word = codeScratch[wordIndex], oldWords[offset + wordIndex]
				---@cast code integer
				---@cast word integer
				if code == CODE.DECL then
					if word ~= 0 and not declSeen[word] then
						declSeen[word] = true
						markDeclCount = markDeclCount + 1
						declStack[markDeclCount] = word
					end
				elseif code == CODE.ID or (code == CODE.PART and word < TEXT_BIT) then
					pushMarkRow(word, rowSeen)
				end
			end
			end
		end
		if markDeclCount == 0 then break end
			local decl = declStack[markDeclCount] --[[@as integer]]
			declStack[markDeclCount] = nil
			markDeclCount = markDeclCount - 1
			local slot = decl - base
			local body = declBodies[slot] --[[@as integer]]
			if body ~= 0 then pushMarkRow(body, rowSeen) end
			local parents = declParents[slot]
			if parents then
				---@cast parents integer[]
				for index = 1, #parents do pushMarkRow(parents[index], rowSeen) end
			end
		local def = declDefs[slot]
		if def then
			for index = 1, #def.types do pushMarkRow(def.types[index], rowSeen) end
			for index = 1, #def.parentIds do pushMarkRow(def.parentIds[index], rowSeen) end
			if def.index then
				if def.index.keyType then pushMarkRow(def.index.keyType, rowSeen) end
				pushMarkRow(def.index.type, rowSeen)
			end
		end
	end
end

--- Renumber the global store through an old to new map. The roots are every registered holder's
--- current ids, plus the builtins and singleton rows. Compaction runs between requests and requires
--- every local store to have been dropped first.
---@return table<integer, integer> rowMap
---@return table<integer, integer> declMap
local function compact()
	local oldKinds, oldFlags, oldHashes, oldOffsets, oldWords = global.kinds, global.flags, global.hashes, global.offsets, global.words
	local oldCount, oldCapacity = global.count, global.capacity
	local allRoots = {}
	for _, holder in ipairs(global.holders) do
		local ids = holder.ids
		local count = holder.count or #ids
		for index = 1, count do allRoots[#allRoots + 1] = ids[index] end
	end
	for _, id in pairs(BUILTIN) do allRoots[#allRoots + 1] = id end
	for _, id in pairs(SINGLETON) do allRoots[#allRoots + 1] = id end
	local declRoots = {}
	collectLocalRoots(global.localStores, allRoots, declRoots)
	local rowSeen, declSeen = {}, {}
	markReachable(allRoots, oldKinds, oldOffsets, oldWords, rowSeen, declSeen, declRoots)
	-- The pinned rows are roots by construction; mark them even if a payload walk missed one, or
	-- the dense copy would leave a hole where their fixed id must be.
	for row = 1, PINNED do rowSeen[row + global.base] = true end

	-- Renumber the reachable names first: rows and declarations both hold name ids.
	compactNameMap, compactNameCount = {}, 0
		for row = 1, oldCount do
			local id = row + global.base
			if rowSeen[id] then
				codesOf(oldKinds[row] --[[@as integer]], oldWords, oldOffsets[row] --[[@as integer]], codeScratch, setScratch)
				local offset = oldOffsets[row] --[[@as integer]]
				local count = oldOffsets[row + 1] --[[@as integer]] - offset
				for wordIndex = 0, count - 1 do
					local code, word = codeScratch[wordIndex], oldWords[offset + wordIndex]
					if code == CODE.NAME then markName(word --[[@as integer]])
					elseif code == CODE.PART and word >= TEXT_BIT then
						markName((word --[[@as integer]]) - TEXT_BIT)
					end
				end
		end
	end
	markLocalNames(global.localStores)
		for slot = 1, global.declCount do
			local decl = slot + global.base
			if declSeen[decl] then
				markName(global.declNames[slot] --[[@as integer]])
				markName(global.declFiles[slot] --[[@as integer]])
				markName(global.declKeys[slot] --[[@as integer]])
			local params = global.declParams[slot]
			if params then
				for index = 1, #params do markName(params[index]) end
			end
			local def = global.declDefs[slot]
			if def then
				for index = 1, #def.nameIds do markName(def.nameIds[index]) end
			end
		end
	end
	local nameMap = compactNameMap

	-- Renumber declarations first: a class row names its declaration.
	---@type table<integer, integer>
	local declMap = {}
	local newDeclCount = 0
	local oldDeclCount = global.declCount
	for slot = 1, oldDeclCount do
		local decl = slot + global.base
		if declSeen[decl] then
			newDeclCount = newDeclCount + 1
			declMap[decl] = newDeclCount + global.base
		end
	end
	local newDeclKinds, newDeclNames, newDeclFiles, newDeclHashes = {}, {}, {}, {}
	---@type integer[]
	local newDeclKeys = {}
	---@type integer[]
	local newDeclBodies = {}
	---@type (integer[]|false)[]
	local newDeclParents = {}
	---@type (integer[]|false)[]
	local newDeclParams = {}
	---@type (lye.types.DeclDef|false)[]
	local newDeclDefs = {}
	---@type integer[]
	local newDeclInstances = {}
	---@type table<integer, table<integer, integer>>
	local newDeclByFile = {}
	for slot = 1, oldDeclCount do
		local decl = slot + global.base
		local target = declMap[decl]
		if target then
			local newSlot = target - global.base
			newDeclKinds[newSlot] = global.declKinds[slot] --[[@as integer]]
			newDeclNames[newSlot] = (nameMap[global.declNames[slot] --[[@as integer]]] or global.declNames[slot] --[[@as integer]])
			local file = nameMap[global.declFiles[slot] --[[@as integer]]] or global.declFiles[slot] --[[@as integer]]
			newDeclFiles[newSlot] = file
			newDeclKeys[newSlot] = (nameMap[global.declKeys[slot] --[[@as integer]]] or global.declKeys[slot] --[[@as integer]])
			newDeclHashes[newSlot] = global.declHashes[slot] --[[@as integer]]
			newDeclInstances[newSlot] = global.declInstances[slot] or 0
			local byName = newDeclByFile[file]
			if not byName then
				byName = {}
				newDeclByFile[file] = byName
			end
			byName[newDeclNames[newSlot]] = target
		end
	end

	-- Copy the reachable rows in old row order. A row's id words always name an earlier row, so
	-- this order maps every child before its parent.
	---@type table<integer, integer>
	local rowMap = {}
	local totalWords = 0
	for row = 1, oldCount do
		local id = row + global.base
		if rowSeen[id] then totalWords = totalWords + (oldOffsets[row + 1] --[[@as integer]] - oldOffsets[row] --[[@as integer]]) end
	end
	local newKinds, newKindsRaw, newKindsBytes = column.malloc("uint8_t*", oldCapacity + 2, 1)
	local newFlags, newFlagsRaw, newFlagsBytes = column.malloc("uint32_t*", oldCapacity + 2, 4)
	local newHashes, newHashesRaw, newHashesBytes = column.malloc("int32_t*", oldCapacity + 2, 4)
	local newNexts, newNextsRaw, newNextsBytes = column.malloc("uint32_t*", oldCapacity + 2, 4)
	local newOffsets, newOffsetsRaw, newOffsetsBytes = column.malloc("uint32_t*", oldCapacity + 2, 4)
	local newWords, newWordsRaw, newWordsBytes = column.malloc("uint32_t*", totalWords + oldCapacity, 4)
	local newCount, newWordCount = 0, 0
	for row = 1, oldCount do
		local id = row + global.base
		if rowSeen[id] then
			local newId
			if id <= PINNED then
				newId = id
				local target = newId - global.base
				if target > newCount then newCount = target end
			else
				newCount = newCount + 1
				newId = newCount + global.base
			end
			rowMap[id] = newId
			local target = newId - global.base
			newKinds[target] = oldKinds[row] --[[@as integer]]
			newFlags[target] = oldFlags[row] --[[@as integer]]
			newHashes[target] = oldHashes[row] --[[@as integer]]
			local offset = oldOffsets[row] --[[@as integer]]
			local count = oldOffsets[row + 1] --[[@as integer]] - offset
			codesOf(oldKinds[row] --[[@as integer]], oldWords, offset, codeScratch, setScratch)
			for wordIndex = 0, count - 1 do
				local code = codeScratch[wordIndex] --[[@as integer]]
				newWords[newWordCount + wordIndex] = remapWord(code,
					oldWords[offset + wordIndex] --[[@as integer]], rowMap, declMap, nameMap)
			end
			newOffsets[target] = newWordCount
			newWordCount = newWordCount + count
		end
	end
	newOffsets[newCount + 1] = newWordCount
	remapLocalStores(global.localStores, rowMap, declMap, nameMap)

	-- Copy each kept declaration's binding through the row map.
	for decl, target in pairs(declMap) do
		local slot = decl - global.base
		local newSlot = target - global.base
		local body = global.declBodies[slot]
		newDeclBodies[newSlot] = body ~= 0 and (rowMap[body] or 0) or 0
			local parents = global.declParents[slot]
			if parents then
				---@cast parents integer[]
				local copied = {}
				for index = 1, #parents do copied[index] = rowMap[parents[index]] or 0 end
			newDeclParents[newSlot] = copied
		else
			newDeclParents[newSlot] = false
		end
			local oldParams = global.declParams[slot]
			if oldParams then
				---@cast oldParams integer[]
				local newParams = {}
				for index = 1, #oldParams do newParams[index] = nameMap[oldParams[index]] or oldParams[index] end
			newDeclParams[newSlot] = newParams
		else
			newDeclParams[newSlot] = false
		end
		local def = global.declDefs[slot]
		if def then
			local types = {}
			for index = 1, #def.types do types[index] = rowMap[def.types[index]] or 0 end
			local parentIds = {}
			for index = 1, #def.parentIds do parentIds[index] = rowMap[def.parentIds[index]] or 0 end
			local signature
				if def.index then
					signature = {
						key = def.index.key,
						keyType = def.index.keyType and (rowMap[def.index.keyType] or 0) or nil,
						type = rowMap[def.index.type] or 0,
						total = def.index.total or nil,
					}
				end
			local newNameIds = EMPTY_DEF_ARRAY
			if #def.nameIds > 0 then
				newNameIds = {}
				for index = 1, #def.nameIds do newNameIds[index] = nameMap[def.nameIds[index]] or def.nameIds[index] end
			end
			if #types == 0 then types = EMPTY_DEF_ARRAY end
			if #parentIds == 0 then parentIds = EMPTY_DEF_ARRAY end
			newDeclDefs[newSlot] = {
				names = def.names,
				nameIds = newNameIds,
				types = types,
				parentIds = parentIds,
				index = signature,
				meta = def.meta,
				-- An unresolved lazy slot stays 0 across the renumber; the row must keep its
				-- resolver or a later read observes the empty slot as a type id.
				lazy = def.lazy, lazyFile = def.lazyFile, lazyClass = def.lazyClass,
			}
		else
			newDeclDefs[newSlot] = false
		end
	end

	-- Rewrite the ids each registered holder holds.
	for _, holder in ipairs(global.holders) do
		local ids = holder.ids
		local count = holder.count or #ids
		for index = 1, count do
			local id = ids[index]
			if id and id ~= 0 and id < LOCAL_BASE then ids[index] = rowMap[id] or 0 end
		end
	end

	column.freeAll(global)
	column.install(global, "kinds", newKindsRaw, newKinds, newKindsBytes)
	column.install(global, "flags", newFlagsRaw, newFlags, newFlagsBytes)
	column.install(global, "hashes", newHashesRaw, newHashes, newHashesBytes)
	column.install(global, "nexts", newNextsRaw, newNexts, newNextsBytes)
	column.install(global, "offsets", newOffsetsRaw, newOffsets, newOffsetsBytes)
	column.install(global, "words", newWordsRaw, newWords, newWordsBytes)
	global.count, global.wordCapacity = newCount, totalWords + oldCapacity
	globalKinds, globalOffsets, globalWords, globalCount =
		global.kinds, global.offsets, global.words, global.count
	global.declCount = newDeclCount
	global.declKinds, global.declNames, global.declFiles, global.declHashes = newDeclKinds, newDeclNames, newDeclFiles, newDeclHashes
	global.declKeys = newDeclKeys
	global.declBodies, global.declParents, global.declParams = newDeclBodies, newDeclParents, newDeclParams
	global.declDefs, global.declByFile = newDeclDefs, newDeclByFile
	global.declInstances = newDeclInstances
	global.canonicalKeys = {}
	global.canonicalStrings = {}
	clearBindingCaches(global)
	names.compact(nameMap, compactNameCount)
	rehash(global)
	return rowMap, declMap
end

-- Read accessors are methods too, so the generated facades expose them and a caller may go
-- through either the module table or the store.
Methods.kindOf = kindOf
Methods.flagsOf = flagsOf
Methods.hasFlag = hasFlag
Methods.hashOf = hashOf
Methods.wordAt = wordAt
Methods.wordCountOf = wordCountOf
Methods.aOf = aOf
Methods.bOf = bOf
Methods.cOf = cOf
Methods.dOf = dOf
Methods.variadicOf = variadicOf
Methods.declOf = declOf
Methods.releaseDecl = releaseDecl
Methods.declNameOf = declNameOf
Methods.declFileOf = declFileOf
Methods.declKindOf = declKindOf
Methods.declBodyOf = declBodyOf
Methods.declParamsOf = declParamsOf
Methods.classDef = classDef
Methods.fieldFind = fieldFind
Methods.fieldCount = fieldCount
Methods.fieldNameAt = fieldNameAt
Methods.fieldTypeAt = fieldTypeAt
Methods.markLazyFields = markLazyFields
Methods.clearLazyFields = clearLazyFields
Methods.fieldMetaOf = fieldMetaOf
Methods.fieldConstOf = fieldConstOf
Methods.predicatesOf = predicatesOf
Methods.indexOf = indexOf
Methods.vecCount = vecCount
Methods.vecAt = vecAt
Methods.genericsOf = genericsOf
Methods.constraintsOf = constraintsOf
Methods.constsOf = constsOf
Methods.templatePartsOf = templatePartsOf
Methods.textOf = textOf
Methods.valueOf = valueOf
Methods.nameId = nameId
Methods.nameTextOf = nameTextOf
Methods.nameText = nameTextOf
Methods.nameCount = names.nameCount
---@param st lye.types.Store
---@param extra integer
local function reserveNames(st, extra)
	names.reserve(extra)
end
Methods.reserveNames = reserveNames
Methods.nameHash = nameHashOf
Methods.structuralKey = structuralKey
Methods.canonicalKey = canonicalKey
Methods.equal = equal
Methods.nameHashOf = nameHashOf
Methods.genericNamesOf = genericNamesOf
Methods.reserve = reserve
Methods.drop = dropLocal
Methods.releaseLocal = localPoolTools.release
Methods.setIdChecking = setIdChecking



return {
	global = global,
	DOUBLE = DOUBLE,
	BUILTIN = BUILTIN,
	HASH_SEED = HASH_SEED,
	MIX_CONSTANT = MIX_CONSTANT,
	createLocal = createLocal,
	setSingletons = setSingletons,
	singletonIds = singletonIds,
	pinSingletons = pinSingletons,
	compact = compact,
	registerHolder = registerHolder,
	unregisterHolder = unregisterHolder,
	reserve = reserve,
	dropLocal = dropLocal,
	releaseLocal = localPoolTools.release,
	setIdChecking = setIdChecking,
	nameId = nameId,
	nameTextOf = nameTextOf,
	nameHashOf = nameHashOf,
	structuralKey = structuralKey,
	canonicalKey = canonicalKey,
	findNameId = findNameId,
	genericNamesOf = genericNamesOf,
	mix = mix,
	spread = spread,
	hashStart = hashStart,
	rehash = rehash,
	setCapacity = setCapacity,
	internSmall = internSmall,
	internSmall5 = internSmall5,
	internWordsShared = internWordsShared,
	findSmall = findSmall,
	intern = intern,
	ownerOf = ownerOf,
	targetOf = targetOf,
	kindOf = kindOf,
	flagsOf = flagsOf,
	hasFlag = hasFlag,
	fnFlagOptions = fnFlagOptions,
	hashOf = hashOf,
	wordAt = wordAt,
	wordCountOf = wordCountOf,
	aOf = aOf,
	bOf = bOf,
	cOf = cOf,
	dOf = dOf,
	variadicOf = variadicOf,
	declare = declare,
	bindBody = bindBody,
	bindClass = bindClass,
	bindParams = bindParams,
	releaseDecl = releaseDecl,
	clearDeclCaches = clearDeclCaches,
	declOwnerOf = declOwnerOf,
	declKindOf = declKindOf,
	declNameOf = declNameOf,
	declFileOf = declFileOf,
	declBodyOf = declBodyOf,
	declParentsOf = declParentsOf,
	declParamsOf = declParamsOf,
	declDefOf = declDefOf,
	declHashOf = declHashOf,
	declOf = declOf,
	classDef = classDef,
	fieldFind = fieldFind,
	fieldCount = fieldCount,
	fieldNameAt = fieldNameAt,
	fieldTypeAt = fieldTypeAt,
	defTypeAt = defTypeAt,
	setFieldResolver = setFieldResolver,
	setDeclResolver = setDeclResolver,
	declIsOwned = declIsOwned,
	declClassCall = declClassCall,
	markLazyFields = markLazyFields,
	clearLazyFields = clearLazyFields,
	fieldMetaOf = fieldMetaOf,
	fieldConstOf = fieldConstOf,
	predicatesOf = predicatesOf,
	indexOf = indexOf,
	vecCount = vecCount,
	vecAt = vecAt,
	genericsOf = genericsOf,
	constraintsOf = constraintsOf,
	constsOf = constsOf,
	templatePartsOf = templatePartsOf,
	scalarFlags = scalarFlags,
	textOf = textOf,
	valueOf = valueOf,
	equal = equal,
	Methods = Methods,
}
