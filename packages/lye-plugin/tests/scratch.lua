--[[
	Where a test writes what it makes. The implementation is lye-lexer's testing support: one
	unique directory per test process and package checkout, removed after the file's tests finish,
	so every package shares a single spelling and no two runs can read each other's files.
]]

return require("lye-lexer.testing.scratch")
