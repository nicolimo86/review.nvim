local new_set = MiniTest.new_set
local expect = MiniTest.expect

local tmux_picker = require("review.ui.tmux_picker")

local T = new_set()

local function line(id, location, window_name, command)
    return table.concat({ id, location, window_name, command }, "\t")
end

local OUTPUT = table.concat({
    line("%1", "claude:1.0", "agent", "claude"),
    line("%2", "work:2.0", "edit", "nvim"),
    line("%3", "work:2.1", "edit", "zsh"),
}, "\n") .. "\n"

T["build_items"] = new_set()

T["build_items"]["starts with the configured default, then one entry per pane"] = function()
    local items = tmux_picker.build_items(OUTPUT, nil, nil, ":!")
    expect.equality(#items, 4)
    expect.equality(items[1].target, nil)
    expect.equality(items[1].label, "* :!  (default)")
    expect.equality(items[2].target, "%1")
    expect.equality(items[3].target, "%2")
    expect.equality(items[4].target, "%3")
end

T["build_items"]["labels panes with location, window name and command"] = function()
    local items = tmux_picker.build_items(OUTPUT, nil, nil, ":!")
    expect.equality(items[2].label, "  claude:1.0       [agent]          claude")
end

T["build_items"]["leaves out the pane running Neovim"] = function()
    local items = tmux_picker.build_items(OUTPUT, "%2", nil, ":!")
    expect.equality(#items, 3)
    expect.equality(items[2].target, "%1")
    expect.equality(items[3].target, "%3")
end

T["build_items"]["marks the picked target instead of the default"] = function()
    local items = tmux_picker.build_items(OUTPUT, nil, "%3", ":!")
    expect.equality(items[1].label:sub(1, 1), " ")
    expect.equality(items[4].label:sub(1, 1), "*")
end

T["build_items"]["handles empty output"] = function()
    local items = tmux_picker.build_items("", nil, nil, "CLAUDE")
    expect.equality(#items, 1)
    expect.equality(items[1].label, "* CLAUDE  (default)")
end

return T
