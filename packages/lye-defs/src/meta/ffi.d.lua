---@meta ffi

---@class ffi.namespace*: table
---@field [string] function

---A C type value, as returned by `ffi.typeof` and `ffi.metatype`: calling it constructs a `T`
---(with the same arguments as `ffi.new(ct, ...)`: a VLA length for `T[?]`, or an initializer).
---@class ffi.ctype<T: ffi.cdata*>: userdata
---@field __call fun(self: ffi.ctype<T>, ...: unknown): T

---@class ffi.cdecl*: string

---The top of the FFI hierarchy: every C data value is one of these. A cdef struct or union, a
---boxed scalar, a pointer, an array and a function pointer all derive from it, and it is the
---constraint every FFI generic states. It is not a pointer: write `ffi.ptr<T>` for one.
---@class ffi.cdata*: userdata
---@alias ffi.ct*     ffi.ctype*|ffi.cdecl*|ffi.cdata*

---@class ffi.cb*: ffi.cdata*
---@field __call fun(self: ffi.cb*, ...: unknown): unknown
local cb = {}

---A C value whose concrete type was only named at run time: the constructor a computed
---`ffi.typeof` builds or a dynamic `ffi.cast` result. Its C fields and indices are only known
---when the program runs, and a function pointer value is callable.
---@class ffi.dynamic*: ffi.cdata*
---@field [string|number] ffi.dynamic*
---@field __call fun(self: ffi.dynamic*, ...: unknown): ffi.dynamic*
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

---The byte-sized scalars, as one brand: what the engine converts to and from `char *`. The three
---byte types derive this as well as `ffi.cnum*`, so a signature can say "a byte" without
---accepting an `int` or a `double` through the C-number family's conversion.
---@class ffi.byte: ffi.cdata*

---The C scalars by name, so a header's types can be written down. A 64-bit one is handed over as a
---cdata and a narrower one as a Lua number — that is what the engine does, and it is why a `size_t`
---is an `ffi.size_t` while an `int` is a `number`.
---@class ffi.char: ffi.byte, ffi.cnum*
---@class ffi.short: ffi.cnum*
---@class ffi.int: ffi.cnum*
---@class ffi.long: ffi.cnum*
---@class ffi.longlong: ffi.cnum*
---@class ffi.unsigned: ffi.cnum*
---@class ffi.ulong: ffi.cnum*
---@class ffi.ulonglong: ffi.cnum*
---@class ffi.int8_t: ffi.byte, ffi.cnum*
---@class ffi.int16_t: ffi.cnum*
---@class ffi.int32_t: ffi.cnum*
---@class ffi.int64_t: ffi.cnum*
---@class ffi.uint8_t: ffi.byte, ffi.cnum*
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

---A primitive C pointer: the address of a T, with no length and no bounds. It is indexed with an
---integer without a check, which is LuaJIT's rule; `ffi.ptr<unknown>` is `void *`, whose pointee
---is not a value and which may not be indexed. A pointer to an array or a struct is the same
---primitive pointer; `ffi.array` is a pointer that also knows its length.
---@class ffi.ptr<T: ffi.cdata*|number>: ffi.cdata*
---@field [integer] T

---An array of C values: a pointer whose length the header wrote (or a VLA when N is omitted).
---It decays to `ffi.ptr<T>`, so it is accepted wherever a pointer to its element is, and it is
---indexed with an integer without a bounds check. A constant index outside `0..N-1` is reported.
---@class ffi.array<T: ffi.cdata*|number, const N: integer>: ffi.ptr<T>

---@class ffilib
---@field C    ffi.namespace* the C namespace: what a `cdef` declared, reached by name
---@field arch 'x86'|'x64'|'arm'|'arm64'|'arm64be'|'ppc'|'ppc64'|'ppc64le'|'mips'|'mipsel'|'mips64'|'mips64el'|string
---@field os   'Windows'|'Linux'|'OSX'|'BSD'|'POSIX'|'Other'|string
local ffi = {}

function ffi.cdef(def: string): void end

---@nodiscard
function ffi.load(name: string, global?: boolean): ffi.namespace* end

---`ffi.new` parses the type string on every call. A constructor cached from `ffi.typeof` has
---already done that, so repeating construction should call the constructor instead.
---@overload fun<T: ffi.cdata*>(ct: ffi.ctype<T>, ...: unknown): T
---@overload fun(ct: ffi.ct*, init: unknown, ...: unknown): ffi.cdata*
---@nodiscard
function ffi.new(ct: ffi.ct*, nelem?: integer, init?: unknown, ...: unknown): ffi.cdata* end

---The engine's constructor for the type named: a callable ctype that makes that type. Cache it
---and call it; the plugin types its `__call`, so no `---@type fun(...)` is needed.
---@overload fun<T: ffi.cdata*>(ct: ffi.ctype<T>, params?: ffi.ct*|integer, ...: ffi.ct*|integer): ffi.ctype<T>
---@nodiscard
function ffi.typeof(ct: ffi.ct*, params?: ffi.ct*|integer, ...: ffi.ct*|integer): ffi.ctype<ffi.dynamic*> end

---A cast takes a ctype, so a repeated cast can cache the ctype from `ffi.typeof` as well.
---@overload fun<T: ffi.cdata*>(ct: ffi.ctype<T>, init: unknown): T
---@nodiscard
function ffi.cast(ct: ffi.ct*, init: unknown): ffi.dynamic* end

---The type has to be one this engine already knows, but it may be named as a string,
---`"struct lye_type_ref"`, or handed over as the ctype `ffi.typeof` builds. Every later
---instance of the C type carries the metatable, including the ones `ffi.new(Ref, ...)` makes
---through the returned constructor.
---@overload fun<T: ffi.cdata*>(ct: ffi.ctype<T>, metatable: table<string, unknown>): ffi.ctype<T>
function ffi.metatype(ct: ffi.ct*, metatable: table<string, unknown>): ffi.ctype<ffi.dynamic*> end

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

---@generic T: ffi.cdata*
---@param ct ffi.ctype<T>|ffi.cdecl*|ffi.cdata*
---@param obj unknown
---@return obj is T
---@nodiscard
function ffi.istype(ct, obj) end

---@nodiscard
function ffi.errno(newerr?: integer): integer end

---The bytes a pointer points at. Without `len` the engine converts the pointer to `char *` and
---reads to the first zero byte, so the pointee must be `ffi.byte` or `void *`; with `len` it
---converts to `void *`, and any pointer is read. A Lua string is already bytes.
---@overload fun(ptr: ffi.ptr<unknown>, len: integer): string
---@param ptr ffi.ptr<T>|string
---@param len integer?
function ffi.string<T: ffi.byte>(ptr, len?): string end

---Copies bytes from a pointer/array of the same element type, or from a Lua string. `ffi.copy`
---converts both ends to `void *`, but a copy between different element types is a size or layout
---mistake the annotations can catch, so the generic states the element once. A byte or void
---pointer is raw storage and takes the other side as it is; a string source without `len`
---copies every byte plus the zero terminator.
---@overload fun(dst: ffi.ptr<ffi.byte>, src: ffi.cdata*, len: integer): void
---@overload fun(dst: ffi.cdata*, src: ffi.ptr<ffi.byte>, len: integer): void
---@overload fun(dst: ffi.ptr<unknown>, str: string, len?: integer): void
---@generic T: ffi.cdata*
---@param dst ffi.ptr<T>
---@param src ffi.ptr<T>
---@param len integer?
function ffi.copy(dst, src, len): void end

---@param dst ffi.ptr<unknown>
---@param len integer
---@param c integer?
function ffi.fill(dst, len, c?): void end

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
