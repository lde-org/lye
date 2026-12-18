require("lye-lexer.testing.setup")
local guardMode = os.getenv("LYE_GUARD")
if guardMode and guardMode ~= "" and guardMode ~= "0" then
	require("lye-lexer.testing.guard").install()
end
local test = require("lde-test")
require("tests.cases.runner").register(test)
return true
