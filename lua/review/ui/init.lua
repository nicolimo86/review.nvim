local branch_list = require("review.ui.branch_list")
local comment_list = require("review.ui.comment_list")
local commit_list = require("review.ui.commit_list")
local config = require("review.config")
local diff_view = require("review.ui.diff_view")
local file_comments = require("review.ui.file_comments")
local file_tree = require("review.ui.file_tree")
local git = require("review.core.git")
local highlights = require("review.ui.highlights")
local layout = require("review.ui.layout")
local log = require("review.core.log")
local persistence = require("review.core.persistence")
local state = require("review.state")
local ui_util = require("review.ui.util")
local watcher = require("review.core.watcher")

local M = {}

-- Store original tabline setting
local saved_showtabline = nil

---Update the branch info display in the top-left panel
---@param branch_name string
local function update_branch_info(branch_name)
    if not layout.is_mounted() then
        return
    end
    local branch_info = layout.get_branch_info()
    if branch_info and vim.api.nvim_buf_is_valid(branch_info.bufnr) then
        local display = " " .. (branch_name or "unknown")
        if state.state.gitlab_mode then
            display = display .. " [MR]"
        end
        vim.api.nvim_set_option_value("modifiable", true, { buf = branch_info.bufnr })
        vim.api.nvim_buf_set_lines(branch_info.bufnr, 0, -1, false, { display })
        vim.api.nvim_set_option_value("modifiable", false, { buf = branch_info.bufnr })

        if state.state.gitlab_mode then
            local ns = vim.api.nvim_create_namespace("review_branch_info")
            vim.api.nvim_buf_clear_namespace(branch_info.bufnr, ns, 0, -1)
            local line_text = vim.api.nvim_buf_get_lines(branch_info.bufnr, 0, 1, false)[1] or ""
            local mr_start = line_text:find("%[MR%]")
            if mr_start then
                vim.api.nvim_buf_add_highlight(branch_info.bufnr, ns, "ReviewGitlabMode", 0, mr_start - 1, #line_text)
            end
        else
            local ns = vim.api.nvim_create_namespace("review_branch_info")
            vim.api.nvim_buf_clear_namespace(branch_info.bufnr, ns, 0, -1)
        end
    end
end

---Focus the first file in the file tree and show its diff, or show welcome
---@param set_cursor? boolean Whether to set cursor on the file tree (default false)
local function focus_first_file(set_cursor)
    local file_tree_component = file_tree.get()
    if file_tree_component and file_tree_component.nodes then
        for index, node in ipairs(file_tree_component.nodes) do
            if node.is_file then
                if set_cursor and vim.api.nvim_win_is_valid(file_tree_component.winid) then
                    vim.api.nvim_win_set_cursor(file_tree_component.winid, { index, 0 })
                end
                M.show_diff(node.path)
                return
            end
        end
    end
    M.show_welcome()
end

---Initialize the UI
function M.setup()
    highlights.setup()
end

---Open the review UI
---@param opts? { diff_mode: "unified"|"split"|"inline"|nil } diff_mode overrides ui.diff_view_mode for this open
function M.open(opts)
    if state.state.is_open then
        log.debug("ui: open ignored, already open")
        return
    end

    if not git.get_root() then
        vim.notify("review.nvim: not inside a git repository", vim.log.levels.WARN)
        log.warn("ui: open aborted, not a git repository")
        return
    end

    log.info("ui: opening review")

    -- Hide tabline
    saved_showtabline = vim.o.showtabline
    vim.api.nvim_set_option_value("showtabline", 0, {})

    -- Create and mount layout
    local l = layout.create()
    layout.mount()

    -- The diff buffer stays empty until a file is selected, so give it a way back to the sidebar now
    if l.diff_view and l.diff_view.bufnr then
        diff_view.setup_nav_keymaps(l.diff_view.bufnr)
    end

    state.state.is_open = true
    state.state.diff_mode = opts and opts.diff_mode or config.get().ui.diff_view_mode
    file_comments.start()
    log.info(
        "ui: layout mounted base_win=",
        layout.base_winid,
        "diff_win=",
        l.diff_view and l.diff_view.winid,
        "mode=",
        state.state.diff_mode
    )

    -- Check for saved session
    if config.get().persistence.enabled then
        persistence.load()
    end

    -- Consume any remembered jump-to-file position so this open restores it.
    -- In-memory only; cleared here so it applies to exactly one open.
    local reopen = diff_view.pending_reopen
    diff_view.pending_reopen = nil

    -- Whether this open is restoring a remembered jump position. Captured here
    -- because the `reopen` local is cleared inside on_file_select (which runs
    -- asynchronously), so it cannot be relied on for the end-of-open focus.
    local restoring = reopen ~= nil and reopen.focus_diff ~= false

    -- Initialize file tree
    file_tree.create(l.file_tree, {
        initial_file = reopen and reopen.file or nil,
        on_file_select = function(path)
            -- When restoring a remembered position, set the source line so the
            -- diff render lands the cursor on the same line the user jumped from.
            if reopen and path == reopen.file then
                diff_view.pending_restore_source_line = reopen.source_line
                reopen = nil
            end
            M.show_diff(path)
        end,
        on_close = function()
            M.close()
        end,
        on_escape = function()
            M.reset_to_head()
        end,
        on_refresh = function()
            -- Refresh diff view if a file is selected
            if state.state.current_file then
                M.show_diff(state.state.current_file)
            end
            commit_list.refresh()
            branch_list.refresh()
        end,
    })

    -- Initialize branch list
    branch_list.create(l.branch_list, {
        on_branch_select = function(entry)
            M.select_branch(entry)
        end,
        on_checkout = function(entry)
            update_branch_info(entry.name)
        end,
        on_close = function()
            M.close()
        end,
        on_escape = function()
            M.reset_to_head()
        end,
    })

    -- Initialize commit list
    commit_list.create(l.commit_list, {
        on_commit_select = function(entry)
            M.select_commit(entry)
        end,
        on_commit_preview = function(entry)
            M.preview_commit(entry)
        end,
        on_escape = function()
            M.reset_to_head()
        end,
        on_uncommit = function(entry)
            git.soft_reset_head(function(success, err)
                if not success then
                    vim.notify("Uncommit failed: " .. (err or "unknown error"), vim.log.levels.ERROR)
                    return
                end

                vim.notify("Uncommitted: " .. entry.subject, vim.log.levels.INFO)

                state.state.base = "HEAD"
                state.state.base_end = nil

                commit_list.refresh()
                commit_list.set_selected({ is_head = true })
                branch_list.refresh()

                file_tree.refresh(function()
                    focus_first_file(true)
                end)
            end)
        end,
        on_close = function()
            M.close()
        end,
    })

    -- Initialize comment list
    comment_list.create(l.comment_list, {
        on_comment_select = function(comment)
            if comment.origin == "file" then
                local diff_split = layout.get_diff_view()
                local root = git.get_root()
                if diff_split and root and vim.api.nvim_win_is_valid(diff_split.winid) then
                    vim.api.nvim_win_call(diff_split.winid, function()
                        vim.cmd.edit(vim.fn.fnameescape(root .. "/" .. comment.file))
                    end)
                    local max_row = vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(diff_split.winid))
                    pcall(
                        vim.api.nvim_win_set_cursor,
                        diff_split.winid,
                        { math.min(comment.original_line, max_row), 0 }
                    )
                end
                return
            end
            M.show_diff(comment.file)
            vim.schedule(function()
                local diff_split = layout.get_diff_view()
                if diff_split and vim.api.nvim_win_is_valid(diff_split.winid) then
                    pcall(vim.api.nvim_win_set_cursor, diff_split.winid, { comment.line, 0 })
                end
            end)
        end,
        on_comment_delete = function(comment)
            state.remove_comment(comment.file, comment.id)
            diff_view.render()
        end,
        on_comment_edit = function(comment)
            diff_view.edit_comment_at(comment)
        end,
        on_close = function()
            M.close()
        end,
        on_escape = function()
            M.reset_to_head()
        end,
    })

    -- Populate branch info
    if l.branch_info then
        git.get_current_branch(function(branch_name)
            vim.schedule(function()
                update_branch_info(branch_name)
            end)
        end)
    end

    -- Focus the diff pane when restoring a remembered jump position so the user
    -- lands on the restored hunk (the async diff render places the cursor via
    -- pending_restore_source_line). Otherwise focus the file tree as usual.
    local focused_diff = false
    if restoring then
        local diff_component = state.state.diff_mode == "split" and layout.get_diff_view_new() or layout.get_diff_view()
        if diff_component and vim.api.nvim_win_is_valid(diff_component.winid) then
            vim.api.nvim_set_current_win(diff_component.winid)
            focused_diff = true
        end
    end
    if not focused_diff and l.file_tree and l.file_tree.winid then
        vim.api.nvim_set_current_win(l.file_tree.winid)
    end

    -- Start file watcher for auto-refresh
    local git_root = git.get_root()
    if git_root then
        watcher.start(git_root, function()
            if not state.state.is_open then
                return
            end
            file_tree.refresh()
            if state.state.current_file then
                -- Refresh even while the diff pane is focused: the render is skipped when
                -- the diff is unchanged, and keeps the cursor on the same source line.
                diff_view.render({ refresh = true })
            end
        end, function()
            -- Git metadata changed (new commit, branch, checkout): refresh the
            -- history panels and the file tree, since the diff range may have moved.
            if not state.state.is_open then
                return
            end
            commit_list.refresh()
            branch_list.refresh()
            file_tree.refresh()
            if state.state.current_file then
                diff_view.render({ refresh = true })
            end
        end)
    end
end

---Show welcome message in diff view
function M.show_welcome()
    local diff_split = layout.get_diff_view()
    if not diff_split then
        return
    end

    local bufnr = diff_split.bufnr
    diff_view.reclaim_window(diff_split)
    vim.api.nvim_set_option_value("readonly", false, { buf = bufnr })
    vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })

    local welcome = {
        "",
        "  Review Mode",
        "",
        "  Select a file from the left panel to view changes.",
        "",
        "  Keybindings:",
    }

    local group_highlight_lines = {}
    local keymaps = file_tree.get_registered_keymaps()
    if keymaps and #keymaps > 0 then
        local help = require("review.ui.help")
        local keymap_lines, group_line_indices = help.format_lines(keymaps, "    ")
        local welcome_offset = #welcome

        for _, line in ipairs(keymap_lines) do
            table.insert(welcome, line)
        end

        for _, index in ipairs(group_line_indices) do
            table.insert(group_highlight_lines, welcome_offset + index)
        end
    end

    table.insert(welcome, "")

    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, welcome)
    diff_view.setup_nav_keymaps(bufnr)
    vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
    vim.api.nvim_set_option_value("readonly", true, { buf = bufnr })

    -- Apply title highlight
    vim.api.nvim_buf_add_highlight(bufnr, -1, "ReviewTitle", 1, 0, -1)

    -- Apply group header highlights
    for _, line_index in ipairs(group_highlight_lines) do
        vim.api.nvim_buf_add_highlight(bufnr, -1, "ReviewHelpGroup", line_index - 1, 0, -1)
    end
end

---Toggle the file tree sidebar
function M.toggle_file_tree()
    layout.toggle_file_tree()
end

---Show diff for a file
---@param path string
function M.show_diff(path)
    state.state.current_file = path

    local diff_split = layout.get_diff_view()
    if not diff_split then
        return
    end

    -- Create or update diff view
    diff_view.create(diff_split, path, {
        on_close = function()
            M.close()
        end,
        on_escape = function()
            M.reset_to_head()
        end,
    })
end

---Perform the actual close operation
---@param action? string "exit" | "copy" | "copy_and_send"
local function do_close(action)
    if not state.state.is_open then
        return
    end

    log.info("ui: closing review action=", action)

    -- Handle export based on action
    local export_landed = true
    if action == "copy" or action == "copy_and_send" then
        local all_comments = state.get_all_comments()
        if #all_comments > 0 then
            local export = require("review.export.markdown")
            -- Copy to clipboard
            local content = export.generate()
            vim.fn.setreg("+", content)
            vim.fn.setreg("*", content)

            export_landed = vim.fn.getreg("+") == content
            if not export_landed then
                vim.notify("Could not copy comments to the clipboard, keeping the saved session", vim.log.levels.ERROR)
                log.error("ui: clipboard write did not land, preserving session file")
            end

            if action == "copy_and_send" then
                -- Try to send to tmux
                export.to_tmux(nil, false)
            end
        end
    end

    -- Handle persistence
    if config.get().persistence.enabled then
        if action == "exit" or not export_landed then
            persistence.save()
        else
            persistence.delete()
        end
    end

    -- Stop file watcher
    watcher.stop()

    -- A plain exit (toggle/q) returns to the same file and line on the next open
    if action == "exit" then
        diff_view.remember_position()
    end

    -- Destroy components
    file_tree.destroy()
    commit_list.destroy()
    branch_list.destroy()
    comment_list.destroy()
    file_comments.stop()
    diff_view.destroy()

    -- Unmount layout
    layout.unmount()

    -- Restore tabline
    if saved_showtabline ~= nil then
        vim.api.nvim_set_option_value("showtabline", saved_showtabline, {})
        saved_showtabline = nil
    end

    -- Preserve comparison state on plain exit (toggle/q), reset on send/copy
    local saved_base = state.state.base
    local saved_base_end = state.state.base_end
    local saved_gitlab_mode = state.state.gitlab_mode
    local saved_current_file = state.state.current_file

    state.reset()

    if action == "exit" then
        state.state.base = saved_base
        state.state.base_end = saved_base_end
        state.state.gitlab_mode = saved_gitlab_mode
        state.state.current_file = saved_current_file
    end
end

---Close the review UI (always immediate, preserves session)
function M.close()
    if not state.state.is_open then
        return
    end
    do_close("exit")
end

---Close the review UI and copy comments to clipboard (clears session)
function M.close_and_copy()
    if not state.state.is_open then
        return
    end
    do_close("copy")
end

---Toggle the review UI
function M.toggle()
    if state.state.is_open then
        M.close()
    else
        M.open()
    end
end

---Check if UI is open
---@return boolean
function M.is_open()
    return state.state.is_open
end

---Check if we're in history mode (comparing against a commit other than HEAD)
---@return boolean
function M.is_history_mode()
    return state.is_history_mode()
end

---Select a commit in-place (from commit list panel)
---@param entry CommitEntry
function M.select_commit(entry)
    if entry.is_head then
        state.state.base = "HEAD"
        state.state.base_end = nil
    else
        state.state.base = entry.hash .. "~1"
        state.state.base_end = entry.hash
    end

    file_tree.refresh(function()
        focus_first_file(true)
    end)
    commit_list.set_selected(entry)
end

---Select a branch (from branch list panel)
---@param entry BranchEntry
function M.select_branch(entry)
    if entry.is_main then
        state.state.base = "HEAD"
        state.state.base_end = nil
    else
        local main_branch = git.get_main_branch()
        if not main_branch then
            vim.notify("No main, master or origin/HEAD branch to compare against", vim.log.levels.WARN)
            log.warn("ui: select_branch aborted, no default branch found")
            return
        end
        state.state.base = main_branch
        state.state.base_end = entry.name
    end

    file_tree.refresh(function()
        focus_first_file(true)
    end)
    branch_list.set_selected(entry)
    commit_list.refresh()
end

---Reset comparison back to HEAD (undo branch/commit selection)
function M.reset_to_head()
    if not state.is_history_mode() then
        return
    end

    state.state.base = "HEAD"
    state.state.base_end = nil

    file_tree.refresh(function()
        focus_first_file(true)
    end)
    branch_list.refresh()
    commit_list.refresh()
    commit_list.set_selected({ is_head = true })
end

---Preview a commit's diff without updating state or file tree
---@param entry CommitEntry
function M.preview_commit(entry)
    if entry.is_head then
        local file_tree_component = file_tree.get()
        if file_tree_component and file_tree_component.nodes then
            for _, node in ipairs(file_tree_component.nodes) do
                if node.is_file then
                    M.show_diff(node.path)
                    return
                end
            end
        end
        M.show_welcome()
        return
    end

    local base = entry.hash .. "~1"
    local base_end = entry.hash

    local diff_split = layout.get_diff_view()
    if not diff_split then
        return
    end

    diff_view.create_commit_preview(diff_split, base, base_end, {
        on_close = function()
            M.close()
        end,
    })
end

---Show commit picker and open review with selected base
---@param count? number Number of commits to show (default 20)
function M.pick_commit(count)
    count = count or 20
    local commits = git.get_recent_commits(count)

    if #commits == 0 then
        vim.notify("No commits found", vim.log.levels.WARN)
        return
    end

    -- Add HEAD option at the top
    local hashes = { "HEAD" }
    local labels = { "HEAD (working changes)" }

    for _, commit in ipairs(commits) do
        table.insert(hashes, commit.hash)
        table.insert(labels, string.format("%s %s (%s)", commit.short_hash, commit.subject, commit.date))
    end

    ui_util.select({
        title = "Select base commit",
        prompt = "Diff against:",
        items = labels,
        on_select = function(index)
            local hash = hashes[index]

            if state.state.is_open then
                M.close()
            end

            if hash == "HEAD" then
                state.state.base = "HEAD"
                state.state.base_end = nil
            else
                state.state.base = hash .. "~1"
                state.state.base_end = hash
            end
            M.open()
        end,
    })
end

---Refresh the branch info display (e.g. after toggling gitlab mode)
function M.update_branch_info_display()
    if not layout.is_mounted() then
        return
    end
    git.get_current_branch(function(branch_name)
        vim.schedule(function()
            update_branch_info(branch_name)
        end)
    end)
end

return M
