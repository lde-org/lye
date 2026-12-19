--- workspace: m1
--- file: main.lua
-- A literal format's numeric conversions take numbers or strings Lua converts to one.
print(string.format("%5.2f %s %d%%", "abc", {}, 1)) --! error[type]@38: argument to `string.format`: expected `number`, found `"abc"`
print(string.format("%d", "12"))
print(("%x"):format(true)) --! error[type]: argument to `string.format`: expected `number`, found `true`
