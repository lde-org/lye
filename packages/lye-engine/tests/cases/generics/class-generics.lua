---@class R.Box<T>
---@field value T
local RBox = {}
---@generic T: string
---@return R.Box<T>
local function makeBoxGeneric() return {} end
local function expectedLocal()
	---@type R.Box<number>
	local b = makeBoxGeneric() --! error[type]: expected `string`, found `number`
	return b
end
---@return R.Box<number>
local function expectedReturn()
	return makeBoxGeneric() --! error[type]: expected `string`, found `number`
end
do
	---@class R.Holder
	---@field box R.Box<number>
	local h = {}
	h.box = makeBoxGeneric() --! error[type]: expected `string`, found `number`
end
---@param target R.Box<number>
local function expectedParam(target)
	target = makeBoxGeneric() --! error[type]: expected `string`, found `number`
	return target
end
do
	---@type R.Box<number>
	local b
	b = makeBoxGeneric() --! error[type]: expected `string`, found `number`
	assert(b)
end
---@class Box<T>
---@field value T
---@class Bag<T>
---@field value T
---@generic T
---@param b Box<T>|Bag<T>
---@return T
local function unbox(b) return b.value end
---@type Box<number>
local boxValue = { value = 1 }
local unboxedNumber = unbox(boxValue) --? unboxedNumber: number
---@generic T
---@param a Box<T>
---@param b Box<T>
local function sameBox(a, b) end
do
	---@type Box<number>
	local a = { value = 1 }
	---@type Box<string>
	local b = { value = "s" }
	sameBox(a, b) --! error[type]: argument to `sameBox`: expected `Box<number>`
end
local ffi = require("ffi")
local function ffiCopyAgree()
	local dst = ffi.new("int[4]")
	local src = ffi.new("int[2]")
	local ptr = ffi.cast("int*", src)
	ffi.copy(dst, src, 8)
	ffi.copy(dst, ptr, 8)
	ffi.copy(ptr, dst, 8)
end
local function ffiCopyOpaque()
	local dst = ffi.new("int[4]")
	---@param raw ffi.cdata*
	local function refill(raw)
		ffi.copy(dst, raw, 8)
	end
	local value = ffi.new("struct { int x; }")
	ffi.copy(dst, value, 4)
	return refill
end
local function ffiCopyDisagree()
	local dst = ffi.new("int[4]")
	local src = ffi.new("double[2]")
	ffi.copy(dst, src, 8) --! error[type]: argument to `ffi.copy`: expected
end
local function ffiCopyPointerDisagree()
	local dst = ffi.cast("int*", ffi.new("int[2]"))
	local src = ffi.cast("double*", ffi.new("double[2]"))
	ffi.copy(dst, src, 8) --! error[type]: argument to `ffi.copy`: expected
end
local function ffiStringGood()
	local bytes = ffi.new("char[4]", "abc")
	local s = ffi.string(ffi.cast("char*", bytes))
	return s
end
local function ffiStringBad()
	local ints = ffi.new("int[4]")
	local s = ffi.string(ints) --! error[type]: argument to `ffi.string`: expected `ffi.byte`
	return s
end
---@alias Key3 string|number|boolean
---@class Slot3<R>
---@field [Key3] Slot3<R>?
---@field __record R?
---@generic R
---@param node Slot3<R>
---@param key Key3
---@return Slot3<R>
local function slotChild(node, key)
	local f = node[key]
	if f == nil then f = {}; node[key] = f end
	return f
end
---@param node Slot3<unknown>
---@param build fun(): number
local function useSlot(node, build)
	local found = slotChild(node, "x")
	local record = found.__record
	if record == nil then record = build(); found.__record = record end
	return record
end
---@generic T
---@param e table
---@param f (fun(a: number?, b: number?): T)?
local function onScroll(e, f) end
onScroll({}, function(by, to) return { type = "scroll" } end)
---@class BoxMethod<T>
---@field put fun(self: BoxMethod<T>, value: T): T
---@type BoxMethod<number>
local boxMethod = {}
local putNumber = boxMethod:put(1) --? putNumber: number
boxMethod:put("x") --! error[type]
---@class BoxRead<T>
---@field put fun(value: T): T
---@type BoxRead<string>
local boxRead = {}
local p = boxRead.put
local pResult = p(1) --! error[type]
---@class ScrollMessage
---@field type "scroll"
---@alias ScrollHandler<Message = unknown> fun(by: number?, to: number?): Message?
---@class Element<T = unknown>
---@field style fun(self: Element<T>, value: number): Element<T>
---@field scroll fun(self: Element<T>, value: number): Element<T>
---@field onScroll fun(self: Element<T>, cons: ScrollHandler<T>): Element<T>
---@return Element
local function div() return {} --[[@as Element]] end
---@param onScrollFn fun(by: number?, to: number?): ScrollMessage
local function pane(onScrollFn)
	return div():style(1):scroll(1):onScroll(onScrollFn)
end
---@class PageStateBase
---@field count number
---@class PageState: PageStateBase
---@class PageInstance<S: PageStateBase = PageState>
---@field state S
---@return PageInstance
local function current() return {} --[[@as PageInstance]] end
local page = current()
local pageCount = page.state.count
---@class HolderDefault<T: PageStateBase>
---@field item T
---@return HolderDefault
local function holder() return {} --[[@as HolderDefault]] end
local held = holder()
local heldCount = held.item.count
return { expectedLocal, expectedReturn, expectedParam, unboxedNumber, ffiCopyAgree,
	ffiCopyOpaque, ffiCopyDisagree, ffiCopyPointerDisagree, ffiStringGood, ffiStringBad,
	useSlot, onScroll, putNumber, pResult, pane, pageCount, heldCount }
