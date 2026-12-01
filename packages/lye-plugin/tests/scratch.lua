--[[
	Where a test writes what it makes: a directory under the system temp dir, one per package
	checkout. Never under `target/`: lde links and compiles that directory, and a fixture there is
	compiled as part of the package.
]]

local fs = require("fs")

---@param packageDir string the package whose tests write here, so two checkouts never share files
---@return string
return function(packageDir)
	local base = (os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "")
	local dir = base .. "/lye-tests/" .. (packageDir:gsub("[^%w]+", "-"):gsub("^%-", ""))
	fs.mkdirAll(dir)
	return dir
end
