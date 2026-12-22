local new_set = MiniTest.new_set
local expect = MiniTest.expect

local file_picker = require("review.ui.file_picker")

local T = new_set()

T["build_items"] = new_set()

T["build_items"]["labels each file with its status letter, in file order"] = function()
    local items = file_picker.build_items(
        { "b.lua", "a.lua", "gone.lua" },
        { ["b.lua"] = "added", ["gone.lua"] = "deleted" },
        {}
    )
    expect.equality(items, {
        { path = "b.lua", label = "A  b.lua" },
        { path = "a.lua", label = "M  a.lua" },
        { path = "gone.lua", label = "D  gone.lua" },
    })
end

T["build_items"]["appends the comment count when there are comments"] = function()
    local counts = { ["a.lua"] = 1, ["b.lua"] = 3, ["c.lua"] = 0 }
    local items = file_picker.build_items({ "a.lua", "b.lua", "c.lua" }, {}, counts)
    expect.equality(items[1].label, "M  a.lua  [1 comment]")
    expect.equality(items[2].label, "M  b.lua  [3 comments]")
    expect.equality(items[3].label, "M  c.lua")
end

T["build_items"]["falls back to M for an unknown status"] = function()
    local items = file_picker.build_items({ "x" }, { x = "typechange" }, {})
    expect.equality(items[1].label, "M  x")
end

T["build_items"]["returns an empty list for no files"] = function()
    expect.equality(file_picker.build_items({}, {}, {}), {})
end

return T
