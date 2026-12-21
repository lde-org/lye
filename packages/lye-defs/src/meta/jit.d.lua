---@meta jit

---@class jit.optlib
---@field start fun(...: string|integer)

---@class jitlib
---@field version     string
---@field version_num number
---@field os          'Windows'|'Linux'|'OSX'|'BSD'|'POSIX'|'Other'
---@field arch        'x86'|'x64'|'arm'|'arm64'|'arm64be'|'ppc'|'ppc64'|'ppc64le'|'mips'|'mipsel'|'mips64'|'mips64el'|string
---@field android     boolean? # Set on LuaJIT Android builds; absent on other targets
---@field ios         boolean? # Set on LuaJIT iOS builds (device and simulator); absent on other targets
---@field opt         jit.optlib JIT compiler options
---@type jitlib
jit = {}

function jit.on(func?: function, recursive?: boolean) end
function jit.off(func?: function, recursive?: boolean) end

---@overload fun(tr: number)
function jit.flush(func?: function|number, recursive?: boolean) end

---@return boolean status
---@return string ...
---@nodiscard
function jit.status() end

---Attaches a callback to a JIT event — `jit.attach(fn, "trace")` calls `fn` for every trace the
---engine records — and detaches the one a name was attached under when no event is given.
function jit.attach(callback: function, event?: 'trace'|'record'|'texit'|'function'|'flush', ...: any) end

---Whether a security option is on, as the number the engine answers with: `jit.security("prng")`,
---`"strhash"`, `"strid"` or `"mcode"`. The second argument is accepted and ignored — this engine
---reads the option rather than setting it — and any other name is refused.
---@nodiscard
function jit.security(option: "prng"|"strhash"|"strid"|"mcode", value?: boolean): integer end

---The eight 32-bit words of the JIT compiler's PRNG state. With an integer seed or an array of
---up to eight words, replaces the state before returning the previous one.
---@param state integer|integer[]?
---@return integer[] state
function jit.prngstate(state?: integer|integer[]): integer[] end

jit.opt = {}

function jit.opt.start(...: string|integer) end

return jit
