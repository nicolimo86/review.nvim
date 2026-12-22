-- Changed-file picker: jump to any file in the current comparison without going through the
-- Files panel. Uses vim.ui.select, so a registered picker (fzf-lua, telescope, snacks) applies.
local M = {}

local STATUS_LETTERS = {
    modified = "M",
    added = "A",
    deleted = "D",
    renamed = "R",
    copied = "C",
    conflicted = "U",
    untracked = "?",
}

---Build the picker entries, in the order of `files`
---@param files string[]
---@param status_map table<string, string> path -> git status name (missing means modified)
---@param comment_counts table<string, number> path -> number of review comments
---@return {path: string, label: string}[]
function M.build_items(files, status_map, comment_counts)
    local items = {}
    for _, path in ipairs(files) do
        local letter = STATUS_LETTERS[status_map[path] or "modified"] or "M"
        local label = letter .. "  " .. path
        local count = comment_counts[path] or 0
        if count > 0 then
            label = label .. string.format("  [%d comment%s]", count, count == 1 and "" or "s")
        end
        table.insert(items, { path = path, label = label })
    end
    return items
end

---Open the picker; choosing a file shows its diff, moves the Files cursor onto it and focuses the diff
function M.open()
    local state = require("review.state")
    local git = require("review.core.git")
    local file_tree = require("review.ui.file_tree")
    local layout = require("review.ui.layout")

    local tree = file_tree.get()
    local files = tree and tree.files or {}
    if #files == 0 then
        vim.notify("No changed files", vim.log.levels.INFO)
        return
    end

    local status_map = git.get_all_file_statuses(files, state.state.base, state.state.base_end) or {}
    local comment_counts = {}
    for _, path in ipairs(files) do
        comment_counts[path] = #state.get_comments_for_file(path)
    end
    local items = M.build_items(files, status_map, comment_counts)

    vim.ui.select(items, {
        prompt = "Changed files",
        format_item = function(item)
            return item.label
        end,
    }, function(choice)
        if not choice or not state.state.is_open then
            return
        end
        require("review.ui").show_diff(choice.path)

        -- Keep the Files panel in step (not found when the file sits in a collapsed directory)
        local current_tree = file_tree.get()
        local paths = require("review.core.paths")
        local index = current_tree and paths.find_file_node_index(current_tree.nodes, choice.path)
        if index and current_tree.winid and vim.api.nvim_win_is_valid(current_tree.winid) then
            pcall(vim.api.nvim_win_set_cursor, current_tree.winid, { index, 0 })
        end

        local diff_component = layout.get_diff_view()
        if diff_component and diff_component.winid and vim.api.nvim_win_is_valid(diff_component.winid) then
            vim.api.nvim_set_current_win(diff_component.winid)
        end
    end)
end

return M
