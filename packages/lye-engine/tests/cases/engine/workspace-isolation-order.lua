--- workspace: alone root=alone
--- file: main.lua
local a, b, c = "s", {}, function() end --? a@39: "s" --? b@39: table --? c@39: fn()
--- workspace: after root=after
--- file: main.lua
local a, b, c = "s", {}, function() end --? a@39: "s" --? b@39: table --? c@39: fn()
