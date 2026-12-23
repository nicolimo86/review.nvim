-- tmux target picker: choose the pane comments are sent to, across every session on the tmux
-- server. Uses vim.ui.select, so a registered picker (fzf-lua, telescope, snacks) applies.
-- Picking only sets the target (state.set_tmux_target, kept until Neovim exits); <leader>s sends.
-- The first entry goes back to the configured `tmux.target` (":!" by default).
local M = {}

local SEP = "\t"

---Format passed to `tmux list-panes -a -F`, parsed by build_items
M.LIST_FORMAT = table.concat({
    "#{pane_id}",
    "#{session_name}:#{window_index}.#{pane_index}",
    "#{window_name}",
    "#{pane_current_command}",
}, SEP)

---Build the picker entries from `tmux list-panes -a -F LIST_FORMAT` output
---@param output string
---@param self_pane? string Pane id running Neovim ($TMUX_PANE), left out of the list
---@param current? string Target currently in use (picked one), marked with "*"
---@param default_target string Configured `tmux.target`
---@return {target: string|nil, location: string, label: string}[] target nil means "use the configured target"
function M.build_items(output, self_pane, current, default_target)
    local items = {
        {
            target = nil,
            location = default_target,
            label = string.format("%s %s  (default)", current == nil and "*" or " ", default_target),
        },
    }
    for line in vim.gsplit(output or "", "\n", { plain = true, trimempty = true }) do
        local id, location, window_name, command = unpack(vim.split(line, SEP, { plain = true }))
        if id and id ~= "" and location and id ~= self_pane then
            table.insert(items, {
                target = id,
                location = location,
                label = string.format(
                    "%s %-16s %-16s %s",
                    current == id and "*" or " ",
                    location,
                    "[" .. (window_name or "") .. "]",
                    command or ""
                ),
            })
        end
    end
    return items
end

---Open the picker. Choosing an entry makes it the target of later sends; it sends nothing itself
function M.open()
    if not vim.env.TMUX then
        vim.notify("Not running inside tmux", vim.log.levels.ERROR)
        return
    end
    local result = vim.system({ "tmux", "list-panes", "-a", "-F", M.LIST_FORMAT }, { text = true }):wait()
    if result.code ~= 0 then
        vim.notify("Failed to list tmux panes: " .. (result.stderr or ""), vim.log.levels.ERROR)
        return
    end

    local state = require("review.state")
    local default_target = require("review.config").get().tmux.target
    local items = M.build_items(result.stdout, vim.env.TMUX_PANE, state.get_tmux_target(), default_target)

    vim.ui.select(items, {
        prompt = "Send comments to tmux pane",
        format_item = function(item)
            return item.label
        end,
    }, function(choice)
        if not choice then
            return
        end
        state.set_tmux_target(choice.target)
        local message = string.format("tmux target: %s (<leader>s sends there)", choice.location)
        require("review.core.log").info(message)
        vim.notify(message, vim.log.levels.INFO)
    end)
end

return M
