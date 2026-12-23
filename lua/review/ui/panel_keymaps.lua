local M = {}

---Focus a layout component when its window is open
---@param name string|nil Layout component name (e.g. "file_tree")
local function focus_component(name)
    local component = name and require("review.ui.layout").get_component(name)
    if component and component.winid and vim.api.nvim_win_is_valid(component.winid) then
        vim.api.nvim_set_current_win(component.winid)
    end
end

---Name of the visible panel `offset` steps away from `panel` in the bottom bar
---@param panel string
---@param offset number
---@param wrap boolean
---@return string|nil
local function neighbour(panel, offset, wrap)
    local names = require("review.ui.layout").visible_panels()
    for index, name in ipairs(names) do
        if name == panel then
            local target = index + offset
            if wrap then
                target = ((target - 1) % #names) + 1
            end
            return names[target]
        end
    end
    return nil
end

---@class PanelNavigation
---@field panel string Layout component name of this panel; neighbours follow the bar's visible panels
---@field scroll_keys? {down: string, up: string} Scroll keys (default "<C-d>"/"<C-u>")
---@field keymap_group? string Group name for help overlay tracking

---Setup shared sidebar panel keymaps
---@param bufnr number
---@param navigation PanelNavigation
---@param on_close function
---@param active_timers table
---@param map_function fun(lhs: string, rhs: string|function, opts: table, extra_bufnrs?: number[])
---@param on_escape? function Called when Esc is pressed
function M.setup(bufnr, navigation, on_close, active_timers, map_function, on_escape)
    local scroll_util = require("review.ui.util")

    local scroll_down = navigation.scroll_keys and navigation.scroll_keys.down or "<C-d>"
    local scroll_up = navigation.scroll_keys and navigation.scroll_keys.up or "<C-u>"
    local group = navigation.keymap_group

    map_function(scroll_down, function()
        scroll_util.smooth_scroll(active_timers, "down")
    end, { nowait = true, desc = "Scroll diff down", group = group })

    map_function(scroll_up, function()
        scroll_util.smooth_scroll(active_timers, "up")
    end, { nowait = true, desc = "Scroll diff up", group = group })

    map_function("q", on_close, { nowait = true, desc = "Close review", group = group })

    map_function("<leader>rf", function()
        require("review.ui.file_picker").open()
    end, { desc = "Pick a changed file", group = group })

    map_function("<leader>s", function()
        local export = require("review.export.markdown")
        local review_state = require("review.state")
        if review_state.state.gitlab_mode then
            local cfg = require("review.config").get()
            local branch = review_state.state.base_end or "unknown"
            local preamble = cfg.gitlab.preamble:gsub("{branch}", branch)
            local content = preamble .. export.generate()
            vim.fn.setreg("+", content)
            vim.fn.setreg("*", content)
            local comment_count = #review_state.get_all_comments()
            vim.notify(string.format("Exported %d comment(s) to clipboard [MR]", comment_count), vim.log.levels.INFO)
            export.to_tmux_raw(content)
        else
            export.to_clipboard()
            export.to_tmux(nil, false)
        end
    end, { nowait = true, desc = "Copy & send to tmux", group = group })

    map_function("<leader>rt", function()
        require("review.ui.tmux_picker").open()
    end, { desc = "Pick tmux target pane", group = group })

    map_function("<leader>y", function()
        require("review").export()
    end, { nowait = true, desc = "Export comments to clipboard", group = group })

    if on_escape then
        map_function("<Esc>", on_escape, { nowait = true, desc = "Reset to HEAD", group = group })
    end

    map_function("P", function()
        require("review.ui.push").push()
    end, { nowait = true, desc = "Push to remote", group = group })

    local panel = navigation.panel

    map_function("<Tab>", function()
        focus_component(neighbour(panel, 1, true))
    end, { nowait = true, desc = "Next pane", group = group })

    map_function("h", function()
        focus_component(neighbour(panel, -1, false))
    end, { nowait = true, desc = "Previous panel", group = group })

    map_function("l", function()
        focus_component(neighbour(panel, 1, false))
    end, { nowait = true, desc = "Next panel", group = group })

    map_function("gh", function()
        require("review.ui.layout").toggle_history()
    end, { nowait = true, desc = "Toggle branches & commits", group = group })

    vim.keymap.set("n", "<Left>", "<Nop>", { buffer = bufnr, nowait = true })
    vim.keymap.set("n", "<Right>", "<Nop>", { buffer = bufnr, nowait = true })

    local passthrough = require("review.config").get().navigation.passthrough
    local panel_order = require("review.ui.layout").PANEL_ORDER

    -- Files is always the leftmost panel and Comments the rightmost, so those edges are fixed
    if panel ~= panel_order[1] then
        vim.keymap.set("n", "<C-h>", function()
            focus_component(neighbour(panel, -1, false))
        end, { buffer = bufnr, nowait = true })
    elseif not passthrough then
        vim.keymap.set("n", "<C-h>", "<Nop>", { buffer = bufnr, nowait = true })
    end
    if panel ~= panel_order[#panel_order] then
        vim.keymap.set("n", "<C-l>", function()
            focus_component(neighbour(panel, 1, false))
        end, { buffer = bufnr, nowait = true })
    elseif not passthrough then
        vim.keymap.set("n", "<C-l>", "<Nop>", { buffer = bufnr, nowait = true })
    end
    vim.keymap.set("n", "<C-k>", function()
        focus_component("diff_view")
    end, { buffer = bufnr, nowait = true })
    if not passthrough then
        vim.keymap.set("n", "<C-j>", "<Nop>", { buffer = bufnr, nowait = true })
    end
end

return M
