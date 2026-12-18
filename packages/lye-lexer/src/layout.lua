--[[
	Schema-declared struct-of-arrays layouts.

	One declaration names a layout's columns and their scalar types. From it this module generates
	the column allocation and growth code with straight-line, plain array indexing: no metatables,
	no closure per access, and the same `ffi.array` fields the hand-written layouts exposed. The
	generated source is compiled once when the layout is declared; callers bind the returned array
	fields as locals in hot loops exactly as before.

	Columns are parallel arrays indexed by row/slot number. `allocate` fills a table with new
	arrays, and `reserve` grows every column while copying the rows already in use (`target.capacity`
	rows). Both take `options.pad` extra elements, matching the original guard pages the tests use.
]]

local ffi = require("ffi")

local layout = {}

---@class lye.layout.Scalar
---@field c string
---@field size integer

---@type table<string, lye.layout.Scalar>
local TYPE = {
	uint8 = { c = "uint8_t", size = 1 },
	int8 = { c = "int8_t", size = 1 },
	uint16 = { c = "uint16_t", size = 2 },
	int16 = { c = "int16_t", size = 2 },
	uint32 = { c = "uint32_t", size = 4 },
	int32 = { c = "int32_t", size = 4 },
	float = { c = "float", size = 4 },
	double = { c = "double", size = 8 },
}

---@alias lye.layout.Columns table<string, unknown>
---@alias lye.layout.Raw fun(ffi: unknown, target: lye.layout.Columns, capacity: integer): lye.layout.Columns

---@class lye.layout.Layout
---@field name string
---@field order string[]
---@field types table<string, string>
---@field sizes table<string, integer>
---@field pad integer
---@field initial integer
---@field allocate fun(target: lye.layout.Columns, capacity: integer): nil
---@field reserve fun(target: lye.layout.Columns, capacity: integer): nil

--- Declare a column layout and compile its allocation/growth routines.
---@param name string
---@param fields table<string, string> map column name -> scalar type
---@param options { pad?: integer, initial?: integer }?
---@return lye.layout.Layout
function layout.declare(name, fields, options)
	---@type string[]
	local order = {}
	---@type table<string, string>
	local types = {}
	---@type table<string, integer>
	local sizes = {}
	---@param column string
	---@param scalar string
	local function add(column, scalar)
		local meta = TYPE[scalar]
		if meta == nil then error("layout " .. name .. ": unknown scalar type " .. tostring(scalar)) end
		order[#order + 1] = column
		types[column] = meta.c
		sizes[column] = meta.size
	end
	---@type string[]
	local names = {}
	for column in pairs(fields) do names[#names + 1] = column end
	table.sort(names)
	for index = 1, #names do
		local scalar = fields[names[index]]
		if scalar ~= nil then add(names[index], scalar) end
	end
	local pad = options and options.pad or 64
	local initial = options and options.initial or 256
	---@type string[]
	local allocateBody = {}
	---@type string[]
	local reserveBody = {}
	for index = 1, #order do
		local column = order[index]
		local c = types[column]
		allocateBody[#allocateBody + 1] = string.format('\ttarget[%q] = ffi.new("%s[?]", capacity + %d)', column, c, pad)
		reserveBody[#reserveBody + 1] = string.format(
			'\tdo local grown = ffi.new("%s[?]", capacity + %d); local old = target[%q]; if old ~= nil then ffi.copy(grown, old, target.capacity * %d) end; target[%q] = grown end',
			c, pad, column, sizes[column], column)
	end
	---@param body string
	---@param phase string
	---@return fun(target: lye.layout.Columns, capacity: integer): nil
	local function compile(body, phase)
		local chunk, compileErr = load("return function(ffi, target, capacity)\n" .. body .. "\nreturn target\nend",
			"=layout:" .. name .. ":" .. phase)
		if chunk == nil then error(compileErr) end
		local raw = chunk() --[[@as lye.layout.Raw ]]
		---@param target lye.layout.Columns
		---@param capacity integer
		return function(target, capacity)
			raw(ffi, target, capacity)
		end
	end
	local allocate = compile(table.concat(allocateBody, "\n"), "allocate")
	local reserve = compile(table.concat(reserveBody, "\n"), "reserve")
	return {
		name = name,
		order = order,
		types = types,
		sizes = sizes,
		pad = pad,
		initial = initial,
		allocate = allocate,
		reserve = reserve,
	}
end

return layout
