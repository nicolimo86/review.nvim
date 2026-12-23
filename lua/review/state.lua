---@class ReviewComment
---@field id string Unique identifier
---@field file string File path
---@field line number Display row in the current rendering, re-anchored on render
---@field original_line number|nil Original line in source file
---@field original_line_end number|nil End of range (source line), nil for single-line comments
---@field side "old"|"new"|nil Which side of the diff original_line refers to
---@field side_end "old"|"new"|nil Which side of the diff original_line_end refers to
---@field type "note"|"fix"|"question"
---@field text string Comment text
---@field created_at number Timestamp

---@class ReviewFileState
---@field path string File path
---@field reviewed boolean Whether file has been reviewed (staged)
---@field comments ReviewComment[]
---@field render_lines table[]|nil Cached parsed diff lines for export context

---@class ReviewState
---@field is_open boolean Whether UI is currently open
---@field files table<string, ReviewFileState>
---@field current_file string|nil Currently selected file
---@field diff_mode "unified"|"split"|"inline"
---@field split_whole_file boolean In split: show the whole file (true) or only the hunks (false)
---@field base string Git base for comparison
---@field base_end string|nil End of commit range (for history mode: base..base_end)
---@field comment_id_counter number
---@field diff_context number

local M = {}

local DEFAULT_STATE = {
    is_open = false,
    files = {},
    current_file = nil,
    diff_mode = "unified",
    split_whole_file = false,
    base = "HEAD",
    base_end = nil,
    comment_id_counter = 0,
    is_pushing = false,
    diff_context = 3,
    gitlab_mode = false,
}

---@type ReviewState
M.state = vim.deepcopy(DEFAULT_STATE)

function M.reset()
    M.state = vim.deepcopy(DEFAULT_STATE)
end

-- tmux pane picked with <leader>rt. Kept outside M.state so it survives closing the UI (reset)
-- and lasts until Neovim exits; nil means use `tmux.target` from the config.
local tmux_target = nil

---@param target string|nil Pane target, or nil to go back to the configured `tmux.target`
function M.set_tmux_target(target)
    tmux_target = target
end

---@return string|nil
function M.get_tmux_target()
    return tmux_target
end

function M.clear_comments()
    for _, file_state in pairs(M.state.files) do
        file_state.comments = {}
    end
end

-- The diff view has two independent switches: `v` picks hunks only or the whole file, `s` picks one
-- pane or two. One pane: unified (hunks) / inline (whole file). Two panes: split, with
-- `split_whole_file` choosing hunks or the whole file. Where inline cannot apply (a commit or branch
-- range), the diff view renders `diff_mode = "inline"` as a whole-file unified diff instead.

---`v`: switch between showing only the hunks and the whole file, keeping the number of panes
function M.toggle_whole_file()
    if M.state.diff_mode == "split" then
        M.state.split_whole_file = not M.state.split_whole_file
    elseif M.state.diff_mode == "inline" then
        M.state.diff_mode = "unified"
    else
        M.state.diff_mode = "inline"
    end
end

---`s`: switch between one pane and two, keeping the hunks/whole-file choice
function M.toggle_split()
    if M.state.diff_mode == "split" then
        M.state.diff_mode = M.state.split_whole_file and "inline" or "unified"
    else
        M.state.split_whole_file = M.state.diff_mode == "inline"
        M.state.diff_mode = "split"
    end
end

---Name of the current view, for the diff pane's statusline
---@param inline_rendered boolean Whether inline actually rendered (it falls back to unified when it cannot apply)
---@return string
function M.view_name(inline_rendered)
    if M.state.diff_mode == "split" then
        return M.state.split_whole_file and "side-by-side, whole file" or "side-by-side"
    end
    if M.state.diff_mode == "inline" and not inline_rendered then
        return M.whole_file_unified() and "unified, whole file" or "unified"
    end
    return M.state.diff_mode
end

---Whether the one-pane whole-file view is drawn as a whole-file unified diff, because inline needs a
---working-tree comparison and a commit or branch range is selected
---@return boolean
function M.whole_file_unified()
    return M.state.diff_mode == "inline" and M.state.base_end ~= nil
end

---@return boolean
function M.is_history_mode()
    return M.state.base ~= nil and M.state.base ~= "HEAD"
end

---@param file string
---@return ReviewFileState
function M.get_file_state(file)
    if not M.state.files[file] then
        M.state.files[file] = {
            path = file,
            reviewed = false,
            comments = {},
        }
    end
    return M.state.files[file]
end

---@param file string
---@param reviewed boolean
function M.set_reviewed(file, reviewed)
    local file_state = M.get_file_state(file)
    file_state.reviewed = reviewed
end

---@param file string
---@return boolean
function M.is_reviewed(file)
    local file_state = M.state.files[file]
    return file_state and file_state.reviewed or false
end

---@return string
function M.generate_comment_id()
    M.state.comment_id_counter = M.state.comment_id_counter + 1
    return string.format("comment_%d_%d", M.state.comment_id_counter, vim.uv.os_getpid())
end

---@param file string
---@param line number
---@param type "note"|"fix"|"question"
---@param text string
---@param original_line number|nil
---@param side "old"|"new"|nil
---@param original_line_end number|nil
---@param side_end "old"|"new"|nil
---@return ReviewComment
function M.add_comment(file, line, type, text, original_line, side, original_line_end, side_end)
    local file_state = M.get_file_state(file)
    local comment = {
        id = M.generate_comment_id(),
        file = file,
        line = line,
        original_line = original_line,
        original_line_end = original_line_end,
        side = side,
        side_end = side_end,
        type = type,
        text = text,
        created_at = os.time(),
    }
    table.insert(file_state.comments, comment)
    return comment
end

---@param file string
---@param comment_id string
---@return boolean
function M.remove_comment(file, comment_id)
    local file_state = M.state.files[file]
    if not file_state then
        return false
    end

    for i, comment in ipairs(file_state.comments) do
        if comment.id == comment_id then
            table.remove(file_state.comments, i)
            return true
        end
    end
    return false
end

---@param file string
---@param comment_id string
---@param new_type "note"|"fix"|"question"
---@param new_text string
---@return boolean
function M.update_comment(file, comment_id, new_type, new_text)
    local file_state = M.state.files[file]
    if not file_state then
        return false
    end

    for _, comment in ipairs(file_state.comments) do
        if comment.id == comment_id then
            comment.type = new_type
            comment.text = new_text
            return true
        end
    end
    return false
end

---@param file string
---@param line number
---@return ReviewComment|nil
function M.get_comment_at_line(file, line)
    local file_state = M.state.files[file]
    if not file_state then
        return nil
    end

    for _, comment in ipairs(file_state.comments) do
        if comment.line == line then
            return comment
        end
    end
    return nil
end

---@param file string
---@return ReviewComment[]
function M.get_comments_for_file(file)
    local file_state = M.state.files[file]
    if not file_state then
        return {}
    end
    return file_state.comments
end

---@return ReviewComment[]
function M.get_all_comments()
    local all_comments = {}
    for _, file_state in pairs(M.state.files) do
        for _, comment in ipairs(file_state.comments) do
            table.insert(all_comments, comment)
        end
    end
    -- Sort by file, then by line
    table.sort(all_comments, function(a, b)
        if a.file ~= b.file then
            return a.file < b.file
        end
        return a.line < b.line
    end)
    return all_comments
end

---@return table<string, ReviewComment[]>
function M.get_comments_grouped_by_file()
    local grouped = {}
    for file, file_state in pairs(M.state.files) do
        if #file_state.comments > 0 then
            -- Sort comments by line number
            local sorted_comments = vim.deepcopy(file_state.comments)
            table.sort(sorted_comments, function(a, b)
                return a.line < b.line
            end)
            grouped[file] = sorted_comments
        end
    end
    return grouped
end

return M
