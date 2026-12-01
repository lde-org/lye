---@meta ffi

---@class ffi.namespace*: table
---@field [string] function

---@class ffi.ctype*: userdata
---@overload fun(init?: unknown, ...: unknown): ffi.cdata*
---@overload fun(nelem?: integer, init?: unknown, ...: unknown): ffi.cdata*

---@class ffi.cdecl*: string
---@class ffi.cdata*: userdata
---@alias ffi.ct*     ffi.ctype*|ffi.cdecl*|ffi.cdata*

---@class ffi.cb*: ffi.cdata*
local cb = {}
---@class ffi.VLA*:   userdata
---@class ffi.VLS*:   userdata

---A C number: cdata the engine gives arithmetic and the comparisons to. A value of one of the
---scalar types below is one of these, and a reader of `size * nmemb` is owed the metamethods that
---make that arithmetic legal rather than being told the operands are not numbers.
---@class ffi.cnum*: ffi.cdata*
---@field __add fun(self: ffi.cnum*, other: unknown): ffi.cnum*
---@field __sub fun(self: ffi.cnum*, other: unknown): ffi.cnum*
---@field __mul fun(self: ffi.cnum*, other: unknown): ffi.cnum*
---@field __div fun(self: ffi.cnum*, other: unknown): ffi.cnum*
---@field __mod fun(self: ffi.cnum*, other: unknown): ffi.cnum*
---@field __pow fun(self: ffi.cnum*, other: unknown): ffi.cnum*
---@field __unm fun(self: ffi.cnum*): ffi.cnum*
---@field __eq fun(self: ffi.cnum*, other: unknown): boolean
---@field __lt fun(self: ffi.cnum*, other: unknown): boolean
---@field __le fun(self: ffi.cnum*, other: unknown): boolean
---@field __concat fun(self: ffi.cnum*, other: unknown): string
---@field __tostring fun(self: ffi.cnum*): string

---The C scalars by name, so a header's types can be written down. A 64-bit one is handed over as a
---cdata and a narrower one as a Lua number — that is what the engine does, and it is why a `size_t`
---is an `ffi.size_t` while an `int` is a `number`.
---@class ffi.char: ffi.cnum*
---@class ffi.short: ffi.cnum*
---@class ffi.int: ffi.cnum*
---@class ffi.long: ffi.cnum*
---@class ffi.longlong: ffi.cnum*
---@class ffi.unsigned: ffi.cnum*
---@class ffi.ulong: ffi.cnum*
---@class ffi.ulonglong: ffi.cnum*
---@class ffi.int8_t: ffi.cnum*
---@class ffi.int16_t: ffi.cnum*
---@class ffi.int32_t: ffi.cnum*
---@class ffi.int64_t: ffi.cnum*
---@class ffi.uint8_t: ffi.cnum*
---@class ffi.uint16_t: ffi.cnum*
---@class ffi.uint32_t: ffi.cnum*
---@class ffi.uint64_t: ffi.cnum*
---@class ffi.size_t: ffi.cnum*
---@class ffi.ssize_t: ffi.cnum*
---@class ffi.ptrdiff_t: ffi.cnum*
---@class ffi.intptr_t: ffi.cnum*
---@class ffi.uintptr_t: ffi.cnum*
---@class ffi.float: ffi.cnum*
---@class ffi.double: ffi.cnum*
---@class ffi.wchar_t: ffi.cnum*
---@class ffi.bool: ffi.cdata*

---An array of C values: what a cached `ffi.typeof("int[4]")` constructor makes and what a
---`T name[N]` member is. It is indexed with a number, which is the one thing an array does that no
---other cdata does, and the length the header wrote is carried as the second argument.
---@class ffi.array<T, const N: integer>: ffi.cdata*
---@field [integer] T

---A pointer to a C value: what a cached `ffi.typeof("int *")` constructor makes, what a callback
---receives where the header wrote a pointer, and what going through a pointer reads. Like an array
---it is indexed with a number, and it is not the value it points at.
---@class ffi.ptr<T: ffi.cdata*>: ffi.cdata*
---@field [integer] T

---@class ffilib
---@field C    ffi.namespace* the C namespace: what a `cdef` declared, reached by name
---@field arch 'x86'|'x64'|'arm'|'arm64'|'arm64be'|'ppc'|'ppc64'|'ppc64le'|'mips'|'mipsel'|'mips64'|'mips64el'|string
---@field os   'Windows'|'Linux'|'OSX'|'BSD'|'POSIX'|'Other'|string
local ffi = {}

function ffi.cdef(def: string, params?: ffi.ct*|integer, ...: ffi.ct*|integer): void end

---@nodiscard
function ffi.load(name: string, global?: boolean): ffi.namespace* end

---`ffi.new` parses the type string on every call. A constructor cached from `ffi.typeof` has
---already done that, so repeating construction should call the constructor instead.
---@overload fun(ct: ffi.ct*, init: unknown, ...: unknown): ffi.cdata*
---@nodiscard
function ffi.new(ct: ffi.ct*, nelem?: integer, init?: unknown, ...: unknown): ffi.cdata* end

---The engine's constructor for the type named: a callable ctype that makes that type. Cache it
---and call it; the plugin types its `__call`, so no `---@type fun(...)` is needed.
---@nodiscard
function ffi.typeof(ct: ffi.ct*, params?: ffi.ct*|integer, ...: ffi.ct*|integer): ffi.ctype* end

---A cast takes a ctype, so a repeated cast can cache the ctype from `ffi.typeof` as well.
---@nodiscard
function ffi.cast(ct: ffi.ct*, init: unknown): ffi.cdata* end

---The type has to be one this engine already knows, but it may be named as a string,
---`"struct lye_type_ref"`, or handed over as the ctype `ffi.typeof` builds. Every later
---instance of the C type carries the metatable, including the ones `ffi.new(Ref, ...)` makes
---through the returned constructor.
function ffi.metatype(ct: ffi.ct*, metatable: table<string, unknown>): ffi.ctype* end

function ffi.gc<T: ffi.cdata*>(cdata: T, finalizer?: fun(obj: T): void): T end

---@nodiscard
function ffi.sizeof(ct: ffi.ct*, nelem?: integer): integer end

---@nodiscard
function ffi.alignof(ct: ffi.ct*): integer end

---@return integer  ofs
---@return integer? bpos
---@return integer? bsize
---@nodiscard
function ffi.offsetof(ct: ffi.ct*, field: string) end

---@nodiscard
function ffi.istype(ct: ffi.ct*, obj: unknown): boolean end

---@nodiscard
function ffi.errno(newerr?: integer): integer end

function ffi.string(ptr: ffi.cdata*|string, len?: integer): string end

---@overload fun(dst: ffi.cdata*, str: string): void
function ffi.copy(dst: ffi.cdata*, src: ffi.cdata*|string, len: integer): void end

function ffi.fill(dst: ffi.cdata*, len: integer, c?: integer): void end

function ffi.abi(param: string): boolean end

---A table describing a C type: how large it is, how it is aligned, what it is an array or a
---pointer of, and the names and offsets of its fields.
---@nodiscard
function ffi.typeinfo(ct: ffi.ctype*, ...: ffi.ct*|integer): table end

---@param self ffi.cb*
function cb:free(): void end

---@param self ffi.cb*
---@param func function
function cb:set(func: function): void end

return ffi
