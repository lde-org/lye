---@meta web

---The host of a web app, for programs built with `lde compile --target web`. There is no such module on
---other platforms.
---@class web.lib*
---Everything the page has: `document`, `navigator`, `fetch`, and every class and function of the
---browser. In a worker it is what that has, so without a `document`.
---@field window web.Window
local web = {}

---A value of JavaScript that has no equivalent in Lua: an object, a class or a function of the page. It
---is used like in Lua, and its names are looked up when the program runs. The first element of a list
---is 0, and `#` is its `length`.
---
---Numbers, strings, booleans and `nil` are converted. A Lua function or table becomes one of JavaScript.
---@class web.Object: ffi.cdata*
---@field [string|number] any
---@field __call fun(self: web.Object, ...: unknown): any
---@field __len fun(self: web.Object): integer
---@field __tostring fun(self: web.Object): string
---@field __eq fun(self: web.Object, other: unknown): boolean
local object = {}

---Waits for a promise and returns what it comes to. If it is rejected, that is an error. The page goes on
---meanwhile, as with `web.poll()`.
---```lua
---local response = web.window.fetch("data.json"):await()
---```
function object:await(): any end

---@class web.Window: web.Object
---@field document web.Object
---@field navigator web.Object
---@field fetch fun(url: string|web.Object, options?: table): web.Object

---Makes an object of a class, like `new` in JavaScript.
---```lua
---local audio = web.new(web.window.AudioContext, { sampleRate = 48000 })
---```
function web.new(class: web.Object, ...: unknown): web.Object end

---What a function declared with `web.define` takes and returns.
---@alias web.Kind "bool"|"int"|"uint"|"int64"|"float"|"double"|"string"|"object"|"function"|"pointer"

---What it accepts for each kind.
---@class web.Takes
---@field bool boolean
---@field int number
---@field uint number
---@field int64 number|ffi.int64_t|ffi.uint64_t # A `BigInt`
---@field float number
---@field double number
---@field string string? # `nil` is an empty one
---@field object (web.Object|table|function)? # `nil` is `undefined`
---@field function (web.Object|function)?
---@field pointer (ffi.ptr<unknown>|ffi.cdata*|string)? # JavaScript has its address

---And what comes back for each kind it returns.
---@class web.Gives
---@field void nil
---@field bool boolean
---@field int number
---@field uint number
---@field int64 ffi.int64_t # A `BigInt`
---@field float number
---@field double number
---@field string string? # `nil` if it was `null` or `undefined`
---@field object web.Object?
---@field function web.Object?
---@field pointer ffi.ptr<unknown>?

---A declared function: it takes what each kind of `P` stands for.
---@alias web.Function<P, R> #P extends 0 ? (fun(): web.Gives[R]) : #P extends 1 ? (fun(a1: web.Takes[P[1]]): web.Gives[R]) : #P extends 2 ? (fun(a1: web.Takes[P[1]], a2: web.Takes[P[2]]): web.Gives[R]) : #P extends 3 ? (fun(a1: web.Takes[P[1]], a2: web.Takes[P[2]], a3: web.Takes[P[3]]): web.Gives[R]) : #P extends 4 ? (fun(a1: web.Takes[P[1]], a2: web.Takes[P[2]], a3: web.Takes[P[3]], a4: web.Takes[P[4]]): web.Gives[R]) : #P extends 5 ? (fun(a1: web.Takes[P[1]], a2: web.Takes[P[2]], a3: web.Takes[P[3]], a4: web.Takes[P[4]], a5: web.Takes[P[5]]): web.Gives[R]) : #P extends 6 ? (fun(a1: web.Takes[P[1]], a2: web.Takes[P[2]], a3: web.Takes[P[3]], a4: web.Takes[P[4]], a5: web.Takes[P[5]], a6: web.Takes[P[6]]): web.Gives[R]) : #P extends 7 ? (fun(a1: web.Takes[P[1]], a2: web.Takes[P[2]], a3: web.Takes[P[3]], a4: web.Takes[P[4]], a5: web.Takes[P[5]], a6: web.Takes[P[6]], a7: web.Takes[P[7]]): web.Gives[R]) : #P extends 8 ? (fun(a1: web.Takes[P[1]], a2: web.Takes[P[2]], a3: web.Takes[P[3]], a4: web.Takes[P[4]], a5: web.Takes[P[5]], a6: web.Takes[P[6]], a7: web.Takes[P[7]], a8: web.Takes[P[8]]): web.Gives[R]) : (fun(...: unknown): web.Gives[R])

---The same for a method, which takes its object first.
---@alias web.Method<P, R> #P extends 0 ? (fun(object: (web.Object|table|function)?): web.Gives[R]) : #P extends 1 ? (fun(object: (web.Object|table|function)?, a1: web.Takes[P[1]]): web.Gives[R]) : #P extends 2 ? (fun(object: (web.Object|table|function)?, a1: web.Takes[P[1]], a2: web.Takes[P[2]]): web.Gives[R]) : #P extends 3 ? (fun(object: (web.Object|table|function)?, a1: web.Takes[P[1]], a2: web.Takes[P[2]], a3: web.Takes[P[3]]): web.Gives[R]) : #P extends 4 ? (fun(object: (web.Object|table|function)?, a1: web.Takes[P[1]], a2: web.Takes[P[2]], a3: web.Takes[P[3]], a4: web.Takes[P[4]]): web.Gives[R]) : #P extends 5 ? (fun(object: (web.Object|table|function)?, a1: web.Takes[P[1]], a2: web.Takes[P[2]], a3: web.Takes[P[3]], a4: web.Takes[P[4]], a5: web.Takes[P[5]]): web.Gives[R]) : #P extends 6 ? (fun(object: (web.Object|table|function)?, a1: web.Takes[P[1]], a2: web.Takes[P[2]], a3: web.Takes[P[3]], a4: web.Takes[P[4]], a5: web.Takes[P[5]], a6: web.Takes[P[6]]): web.Gives[R]) : #P extends 7 ? (fun(object: (web.Object|table|function)?, a1: web.Takes[P[1]], a2: web.Takes[P[2]], a3: web.Takes[P[3]], a4: web.Takes[P[4]], a5: web.Takes[P[5]], a6: web.Takes[P[6]], a7: web.Takes[P[7]]): web.Gives[R]) : #P extends 8 ? (fun(object: (web.Object|table|function)?, a1: web.Takes[P[1]], a2: web.Takes[P[2]], a3: web.Takes[P[3]], a4: web.Takes[P[4]], a5: web.Takes[P[5]], a6: web.Takes[P[6]], a7: web.Takes[P[7]], a8: web.Takes[P[8]]): web.Gives[R]) : (fun(object: (web.Object|table|function)?, ...: unknown): web.Gives[R])

---Declares a function of the page, for one that is called often. It is as fast as one of C.
---
---The source says what to call: a name, a method (which takes its object first), or JavaScript.
---```lua
---local now = web.define("performance.now", {}, "double")
---local getContext = web.define(".getContext", { "string" }, "object")
---local add = web.define("(a, b) => a + b", { "int", "int" }, "int")
---```
---JavaScript also finds `memory` there. `memory.u8`, `i16`, `i32`, `f32` and `f64` are arrays of all
---memory of the app, `memory.string(pointer, size)` reads a string and `memory.alloc(size)` is new memory,
---freed with `ffi.C.free`. For libraries there is also `host`: `host.isWorker`, `host.page(source, args,
---transfer)` runs a function on the page, also from a worker, `host.awake(f)` keeps frames coming in a hidden
---tab while `f` returns true, and `host.mount(path, files)` lets Lua read `File` objects.
---@generic const S: string, const P: web.Kind[], const R: web.Kind|"void"
---@param source S
---@param params P # What it takes
---@param returns R
---@return S extends `.${infer Name}` ? web.Method<P, R> : web.Function<P, R>
function web.define(source, params, returns) end

---Waits for the next frame. The browser only draws and reacts to input in between.
function web.poll() end

---@alias web.EventName "resize"|"pointerdown"|"pointermove"|"pointerup"|"pointercancel"|"wheel"|"keydown"|"keyup"|"focus"|"blur"|"show"|"hide"|"pointerleave"|"pointermotion"

---@class web.Event: ffi.cdata*
---@field type integer
---@field device integer # Pointer: 0 is a mouse, 1 a finger, 2 a pen.
---@field id integer # Pointer: differs for every finger.
---@field button integer # Pointer: 0 is left, 1 middle, 2 right, and -1 none.
---@field buttons integer # Pointer: a bit for every pressed button.
---@field mods integer # Bits: 1 is Shift, 2 Ctrl, 4 Alt, 8 Meta, 16 Caps Lock.
---@field repeated integer # Key: 1 if it repeats while it is held.
---@field x number # The position, or the new size of the canvas, in pixels.
---@field y number
---@field dx number # Wheel: the distance in pixels. Pointer: the movement.
---@field dy number
---@field key ffi.cdata* # Key: the physical one, like "KeyA". Read it with `ffi.string`.
---@field text ffi.cdata* # Key: its text or name in the layout, like "a" or "Enter".

---Iterates over the events since the last call. The event is reused by the next iteration.
---```lua
---for name, event in web.events() do
---  if name == "pointerdown" then print(event.x, event.y) end
---end
---```
---@return fun(event: web.Event): web.EventName?, web.Event iterator
---@return web.Event event
function web.events() end

---The width and height of the canvas in pixels, and how many of them are one of CSS.
---@return integer width
---@return integer height
---@return number scale
function web.size() end

---The time in milliseconds.
function web.now(): number end

return web
