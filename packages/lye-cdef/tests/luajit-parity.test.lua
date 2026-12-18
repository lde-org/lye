require("lye-lexer.testing.setup")
local test = require("lde-test")
local cdef = require("lye-cdef")
local LUAJIT = os.getenv("LUAJIT") or "luajit"
local function luajitAvailable()
	if os.getenv("LYE_NO_LUAJIT") == "1" then return false end
	local handle = io.popen("command -v " .. LUAJIT .. " 2>/dev/null")
	if handle == nil then return false end
	local path = handle:read("*l")
	handle:close()
	return path ~= nil and path ~= ""
end
local available = luajitAvailable()
local it = available and test.it or test.skipIf(true)
---@param text string
---@return string
local function luajitError(text)
	local input = os.tmpname()
	local file = assert(io.open(input, "wb"))
	file:write(text)
	file:close()
	local command = string.format(
		"%s -e 'local ok,e=pcall(require(\"ffi\").cdef, io.read(\"a\")); " .. "io.write(ok and \"\" or e)' < %s 2>&1",
		LUAJIT,
		input
	)
	local handle = assert(io.popen(command))
	local output = handle:read("*a")
	handle:close()
	os.remove(input)
	return (output:gsub(" at line %d+$", ""):gsub(" near '([^']*)'", ", near `%1`"))
end
---@param text string
---@return string
local function strictError(text)
	local namespace = cdef.parse(text, nil, { strict = true })
	return namespace.error and namespace.error.message or ""
end
---@type string[]
local SAMPLES = {
	"intx",
	"int",
	"int y;",
	"int y; void foo(...);",
	"int y; void baz(",
	"int a\n;int b(",
	"int x[",
	"int x[3",
	"int x[-1];",
	"int x[2][]",
	"int x[1/0];",
	"char s[0x];",
	"char s[1e3];",
	"int x[100000000000];",
	"int 3;",
	"int 'a';",
	"typedef int;",
	"int x = 3;",
	"int x = ",
	"int x ->",
	"int x : 3;",
	"struct { int x : 3 } q;",
	"int f(void, int);",
	"int (*f)(int",
	"enum { A, B,, } e;",
	"enum E { A = 1, B = }",
	"\"abc",
	"int $x;",
	"@",
	"int x; foo y;",
	"struct S {int a;}; struct S {int b;};",
	"struct T; struct U { struct T t; };",
	"int x; // c\nint",
	"int x[sizeof(int)];",
	"int x[1<<2];",
	"int x[0x10];",
	"int x[010];",
	"int x[1e3];",
	"enum { A = -1, B } e; int x[A];",
	"struct { int :0; } x;",
	"struct { int a:0, b:1; } x;",
	"struct { _Bool b:2; } x;",
	"struct { char c:9; } x;",
	"struct { enum E {A} a:3; } x;",
	"typedef int A[2]; A x[2][];",
	"typedef int A[]; struct S { A a; int b; };",
	"typedef int A[?]; struct S { A a; };",
	"int f(void)(int);",
	"void f(int x[2][]);",
	"struct T; struct T {int a;};",
	"struct T {int a;}; union T {int b;};",
	"struct T {int a;}; struct T x;",
	"#define X 1",
	"#line 5\nint x",
	"#pragma pack(push,1)\nstruct S{char a;int b;};",
	"int x[08];",
	"int x['a'];",
	"char c = 'ab';",
	"struct { int a; } __attribute__((packed));",
	"struct S { char a; int b; };",
	"long double x;",
	"int x[2][3];",
	"int (*a[2])(void);",
	"typedef int (*cb)(int); cb f;",
	"int f(const char *, ...);",
	"int x[?];",
	"int x[sizeof(int[3])];",
	"static const int x = 5;",
	"static int x;",
	"static int x = 1;",
	"extern int x;",
	"auto int x;",
	"register int x;",
	"int;",
	"struct S;",
	"enum E;",
	"union {int a;};",
	"void void x;",
	"bool int x;",
	"short float x;",
	"double double x;",
	"unsigned unsigned x;",
	"signed signed x;",
	"complex float x;",
	"typedef unsigned int U; struct { U a:3; } x;",
	"typedef struct T T; struct U { T t; };",
	"void x;",
	"long long long x;",
	"unsigned float x;",
	"short long x;",
	"const const int c;",
	"int x;;",
	"/* unterminated",
	"struct V { int a; int a; };",
	"int f(int a, int a);",
	"typedef int T; typedef long T;",
	"typedef struct Q Q; Q q;",
	"__extension__ int y;",
	"int f() __attribute__((foo));",
	"extern int __declspec(dllimport) z;",
	"union { int a; } u",
	"int x[1<<2];",
	"int x[sizeof(int)];",
	"struct S { char a; int b; } __attribute__((packed));",
	"struct S { char a; int b; } __attribute__((aligned(16)));",
	"typedef int __attribute__((mode(DI))) big;",
	"typedef int v4 __attribute__((vector_size(16)));",
	"int (__attribute__((aligned(8))) *p);",
	"int f(int) __attribute__((stdcall));",
	"extern int __declspec(align(16)) q;",
	"int x asm(\"foo\");",
	"int f(void) { return 1; } int g;",
	"int f(void) { { } }",
	"struct S { int a : 3, b : 4; };",
	"struct S { unsigned a : 31; };",
	"typedef int A[2]; struct S { A a; char b; };",
	"int x[(1,2)];",
	"int x[1 ? 2 : 3];",
	"int x[0 ? 1 : -1];",
	"int x[sizeof(int) * 2];",
	"int x[0xFFFFFFFF];",
	"int x[0x80000000];",
	"typedef enum { A } E;",
	"enum E { A }; enum E e;",
	"struct S { int a; } s; struct S t;",
	"int f(int a[static 3]);",
	"int f(int a[const 3]);",
	"void (*signal(int, void (*)(int)))(int);",
	"typedef void (*func)(void); func table[4];",
	"int x[1 << 31];",
	"int x[1 /* c */ + 2];",
	"int x[1 // c\n + 2];",
	"#pragma once",
	"#pragma pack(1)\nstruct S{char a;int b;};",
	"#line 100\nint",
	"int /* unterminated",
	"''",
	"int x = 'a';",
	"int x['\\0'];",
	"$",
	"sizeof(int)",
	"int x[sizeof(void)];",
	"int x[(int)-1];",
	"int x[0 ? 1 : -1];",
	"typedef int v4 __attribute__((vector_size(16))); int x[sizeof(v4) >= 16 ? 1 : -1];",
	"typedef int m __attribute__((mode(DI))); int x[sizeof(m) >= 8 ? 1 : -1];",
	"int x[(__attribute__((vector_size(16))) int)1 + 0];",
	"static const unsigned char u = 0xFF; int x[u];",
	"static const char c = 0xFF; int x[c];",
	"static const short s = 0x1234; int x[s];",
	"static const unsigned char u = 0x1FF; int x[u];"
}
it("answers every sample like the real LuaJIT parser", function()
	for _, sample in ipairs(SAMPLES) do
		local expected = luajitError(sample)
		local actual = strictError(sample)
		test.equal(actual, expected, string.format("cdef(%q)", sample))
	end
end)
it("points an error at the token its message names", function()
	for _, sample in ipairs(SAMPLES) do
		local namespace = cdef.parse(sample, nil, { strict = true })
		local errorInfo = namespace.error
		if errorInfo ~= nil then
			local near = errorInfo.message:match("near '([^']*)'")
			if near ~= nil and near ~= "<eof>" and near ~= "<identifier>" and near ~= "<integer>" and near ~= "<string>" and near ~= "$" and not errorInfo.message:find(" at line ") then
				local token = sample:sub(errorInfo.start, errorInfo.stop)
				if token:sub(1, 1) ~= "'" and token:sub(1, 1) ~= '"' then
					test.equal(token, near, string.format("offset for %q", sample))
				end
			elseif near == "<eof>" then
				test.equal(errorInfo.start, #sample + 1, string.format("eof offset for %q", sample))
			end
		end
	end
end)
