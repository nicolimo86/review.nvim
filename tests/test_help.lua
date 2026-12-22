local new_set = MiniTest.new_set
local expect = MiniTest.expect

local help = require("review.ui.help")

local T = new_set()

T["welcome_lines"] = new_set()

local sections = {
    { title = "First", entries = { { lhs = "a", desc = "Do a" }, { lhs = "<C-j>", desc = "Do j" } } },
    { title = "Second", entries = { { lhs = "?", desc = "Help" } } },
}

T["welcome_lines"]["renders title, message and aligned sections"] = function()
    local lines = help.welcome_lines("Pick a file.", sections)
    expect.equality(lines, {
        "",
        "  Review Mode",
        "",
        "  Pick a file.",
        "",
        "  First",
        "    a      Do a",
        "    <C-j>  Do j",
        "",
        "  Second",
        "    ?      Help",
        "",
    })
end

T["welcome_lines"]["highlights title, section headers and keys"] = function()
    local lines, highlights = help.welcome_lines("Pick a file.", sections)
    expect.equality(highlights[1], { row = 1, col_start = 0, col_end = -1, group = "ReviewTitle" })

    local by_group = {}
    for _, hl in ipairs(highlights) do
        by_group[hl.group] = by_group[hl.group] or {}
        table.insert(by_group[hl.group], hl)
    end
    expect.equality(#by_group.ReviewHelpGroup, 2)
    expect.equality(lines[by_group.ReviewHelpGroup[2].row + 1], "  Second")

    expect.equality(#by_group.ReviewHelpKey, 3)
    for _, hl in ipairs(by_group.ReviewHelpKey) do
        local key = lines[hl.row + 1]:sub(hl.col_start + 1, hl.col_end)
        expect.equality(key:match("^%S+$") ~= nil, true)
    end
    local j_hl = by_group.ReviewHelpKey[2]
    expect.equality(lines[j_hl.row + 1]:sub(j_hl.col_start + 1, j_hl.col_end), "<C-j>")
end

T["welcome_lines"]["renders notes as plain indented lines after the entries"] = function()
    local lines, highlights = help.welcome_lines("msg", {
        { title = "Notes", entries = { { lhs = "x", desc = "Do x" } }, notes = { "First note.", "Second note." } },
    })
    expect.equality(lines, {
        "",
        "  Review Mode",
        "",
        "  msg",
        "",
        "  Notes",
        "    x  Do x",
        "    First note.",
        "    Second note.",
        "",
    })

    local key_rows = 0
    for _, hl in ipairs(highlights) do
        if hl.group == "ReviewHelpKey" then
            key_rows = key_rows + 1
        end
    end
    expect.equality(key_rows, 1)
end

T["welcome_lines"]["uses the default sections"] = function()
    local lines = help.welcome_lines("msg")
    expect.equality(lines[4], "  msg")
    expect.equality(vim.tbl_contains(lines, "  In this pane"), true)
    expect.equality(#lines > #help.welcome_sections * 2, true)
end

return T
