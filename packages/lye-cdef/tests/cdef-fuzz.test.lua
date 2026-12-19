require("lye-lexer.testing.setup")
local test = require("lde-test")
local cdef = require("lye-cdef")
local luajitError = require("tests.luajit")
local BLOCKS = {
	[[
	typedef void*    HANDLE;
	typedef uint32_t DWORD;
	typedef int      BOOL;
	typedef uint16_t WORD;
	typedef int16_t  SHORT;
	typedef wchar_t  WCHAR;
	struct COORD { WORD X; WORD Y; };
	struct SMALL_RECT { SHORT Left, Top, Right, Bottom; };
	typedef struct { DWORD dwSize; HANDLE hStdInput; } STARTUPINFO;
	int GetConsoleMode(HANDLE hConsoleHandle, LPDWORD lpMode);
	]],
	[[
	struct termios {
		unsigned long c_iflag;
		unsigned long c_oflag;
		unsigned long c_cflag;
		uint8_t c_cc[20];
	};
	int tcgetattr(int fd, struct termios *t);
	struct winsize { uint16_t ws_row, ws_col, ws_xpixel, ws_ypixel; };
	]],
	[[
	typedef int (*write_cb)(char *ptr, size_t size, size_t nmemb, void *userdata);
	typedef struct { const char *name; write_cb call; } callbacks;
	static const int chunk = 1 << 4;
	enum { ONE = 1, TWO, THREE = ONE + 2 };
	int write_all(callbacks *all, const char *data, ...);
	]]
}
---@param text string
---@return string
local function strictError(text)
	local namespace = cdef.parse(text, nil, { strict = true })
	return namespace.error and namespace.error.message or ""
end
test.it("answers mutated headers like the real LuaJIT parser", function()
	local state = 2463534242
	---@param limit integer
	---@return integer
	local function random(limit)
		state = (state * 1664525 + 1013904223) % 0x100000000
		return state % limit + 1
	end
	local alphabet = ";,(){}[]*abcdefgh0123456789 \t\n:&|<>=-+~!?/$#%^."
	for _, base in ipairs(BLOCKS) do
		local n = #base
		local variants = {}
		for step = 1, 10 do
			variants[#variants + 1] = base:sub(1, math.floor(n * step / 10))
		end
		for _ = 1, 10 do
			local at = random(n)
			variants[#variants + 1] = base:sub(1, at - 1) .. base:sub(at + 1)
		end
		for _ = 1, 10 do
			local at = random(n + 1)
			local char = alphabet:sub(random(#alphabet), random(#alphabet))
			variants[#variants + 1] = base:sub(1, at - 1) .. char .. base:sub(at)
		end
		for _, variant in ipairs(variants) do
			local expected = luajitError(variant)
			local actual = strictError(variant)
			if actual ~= expected then
				test.equal(actual, expected, string.format("variant %q", variant))
			end
		end
	end
end)
