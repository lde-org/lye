--- workspace: m1
--- file: main.lua
---@class R.S
---@field phase "idle"|"done"
---@param s R.S
local function bump(s) s.phase = "done" end
---@param s R.S
local function escapedField(s)
	if s.phase == "done" then return end
	while true do
		bump(s)
		if s.phase == "done" then break end
	end
end
---@class R.T
---@field value string?
---@param t R.T
local function pureCallField(t)
	if t.value == nil then return end
	local kind = type(t)
	return t.value:upper() .. kind
end
---@class R.Values
---@field list number[]?
---@param list number[]
local function useList(list) end
---@param values R.Values
local function fieldTypeTest(values)
	if type(values.list) == "table" then
		useList(values.list)
		for _, v in ipairs(values.list) do
			if v < 0 then return end
		end
	end
end
---@class R.U
---@field value number|string
---@param u R.U
local function fieldExclusion(u)
	if type(u.value) == "table" then return end
	return u.value .. "!"
end
---@class R.P
---@field at number?
---@param p R.P
local function pureBuiltinField(p)
	if p.at ~= nil then
		local nextAt = math.min(p.at, 5)
		return p.at + nextAt
	end
end
---@class R.B
---@field at number?
---@param noescape b R.B
local function peek(b) end
---@param b R.B
local function noescapeField(b)
	if b.at ~= nil then
		peek(b)
		return b.at + 1
	end
end
---@class R.C
---@field opt string?
function R.C:set()
	self.opt = "x"
	local y = self.opt
	--? y: "x"
	return y:upper()
end
function R.C:get()
	if self.opt then
		local n = math.abs(1)
		return self.opt:upper()
	end
	return nil
end
---@class R.Holder
---@field value number?
---@param t R.Holder
local function touch(t) end
---@param h R.Holder
local function baseEscapes(h)
	if h.value then
		touch(h)
		return h.value + 1 --! error[nil-read]: is possibly nil
	end
end
---@param t { f: (fun(): number)? }
local function guardedCallee(t)
	if t.f then
		return t.f()
	end
	return 0
end
---@class R.Inner
---@field x number?
---@class R.Outer
---@field w R.Inner?
---@param h R.Outer
---@param other R.Inner
local function aliasWritesPath(h, other)
	if h.w and h.w.x then
		local alias = h
		alias.w = other
		return h.w.x + 1 --! error[nil-read]: h.w` is possibly nil --! error[nil-read]: h.w.x + 1` is possibly nil
	end
end
---@class R.Reporter
---@field onSkip fun(n: string)?
---@field onDone fun(f: string)?
---@param reporter R.Reporter?
local function capturedField(reporter)
	---@param file string
	---@param list { name: string, skipped: boolean? }[]
	local function render(file, list)
		if reporter == nil then return end
		for _, record in ipairs(list) do
			if record.skipped and reporter.onSkip then reporter.onSkip(record.name) end
		end
		if reporter.onDone then reporter.onDone(file) end
	end
	return render
end
---@return fun(): string?
local function iter() return function() return "x" end end
---@param s string
local function takeString(s) end
local function genericForControl()
	for path in iter() do takeString(path) end
end
---@class Cat
---@field meows boolean
---@class Dog
---@field barks boolean
local Cat, Dog = {}, {}
---@param a Cat|Dog
local function truthyClassField(a)
	local cat, dog
	if a.meows then cat = a else dog = a end
	return cat, dog
end
---@param r { name: string, ok: true } | { name: string, ok: false } | { name: string, skipped: true }
local function falsyEdgeInline(r)
	if r.skipped then return nil end --! error[missing-field]
	local rest = r --? rest: { name: string, ok: false }|{ name: string, ok: true }
	return rest
end
---@alias FalsyRec { name: string, ok: true } | { name: string, ok: false } | { name: string, skipped: true }
---@param r FalsyRec
local function falsyEdgeAlias(r)
	if r.skipped then return nil end --! error[missing-field]
	local rest = r --? rest: { name: string, ok: false }|{ name: string, ok: true }
	return rest
end
---@class R.CallableHolder # --! error[type]: method `read` does not match its field type
---@field read fun(self: R.CallableHolder, format: string): { bin: string }
local CallableHolder = {}
---@return { bin: string }
function CallableHolder:read() return { bin = "x" } end
---@param c R.CallableHolder
local function declaredCallable(c)
	return c:read("json").bin
end
return { bump, escapedField, pureCallField, fieldTypeTest, fieldExclusion, pureBuiltinField,
	peek, noescapeField, R, touch, baseEscapes, guardedCallee, aliasWritesPath, capturedField,
	genericForControl, Cat, Dog, truthyClassField, falsyEdgeInline, falsyEdgeAlias,
	CallableHolder, declaredCallable }
