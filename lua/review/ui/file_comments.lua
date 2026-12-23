local comment_types = require("review.comment_types").TYPES
local git = require("review.core.git")
local layout = require("review.ui.layout")
local paths = require("review.core.paths")
local state = require("review.state")

local M = {}

local ns = vim.api.nvim_create_namespace("review_file_comments")
local augroup = vim.api.nvim_create_augroup("review_file_comments", { clear = true })

-- ? stays unmapped: in a real file it is backward search
local KEYMAPS = {
    {
        mode = "n",
        lhs = "c",
        desc = "Add comment",
        group = "Comments",
        rhs = function()
            M.add()
        end,
    },
    {
        mode = "x",
        lhs = "c",
        help_lhs = "{Visual}c",
        desc = "Add range comment",
        group = "Comments",
        rhs = function()
            M.add_range()
        end,
    },
    {
        mode = "n",
        lhs = "<leader>s",
        desc = "Copy & send to tmux",
        group = "General",
        rhs = function()
            require("review.ui.diff_view").send_comments()
        end,
    },
    {
        mode = "n",
        lhs = "<leader>rt",
        desc = "Pick tmux target pane",
        group = "General",
        rhs = function()
            require("review.ui.tmux_picker").open()
        end,
    },
    {
        mode = "n",
        lhs = "<leader>y",
        desc = "Export comments to clipboard",
        group = "General",
        rhs = function()
            require("review").export()
        end,
    },
    {
        mode = "n",
        lhs = "<C-b>",
        desc = "Toggle file tree",
        group = "View",
        rhs = function()
            require("review.ui").toggle_file_tree()
        end,
    },
    {
        mode = "n",
        lhs = "<leader>rf",
        desc = "Pick a changed file",
        group = "Navigation",
        rhs = function()
            require("review.ui.file_picker").open()
        end,
    },
    {
        mode = "n",
        lhs = "g?",
        desc = "Show help",
        group = "General",
        rhs = function()
            M.show_help()
        end,
    },
}

function M.show_help()
    local entries = {}
    for _, keymap in ipairs(KEYMAPS) do
        table.insert(entries, { lhs = keymap.help_lhs or keymap.lhs, desc = keymap.desc, group = keymap.group })
    end
    require("review.ui.help").show("Review: file comments", entries)
end

---Buffers whose keymaps are currently set (only while focused in the diff window)
---@type table<number, boolean>
local mapped = {}

---Buffers shown in the diff window during this review, for drawing comment boxes
---@type table<number, string> bufnr -> repo-relative path
local decorated = {}

local function diff_winid()
    local component = layout.get_diff_view()
    return component and component.winid
end

---Repo-relative path of a regular file buffer inside the repository
---@param bufnr number
---@return string|nil
function M.file_for_buf(bufnr)
    if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].buftype ~= "" then
        return nil
    end
    local name = vim.api.nvim_buf_get_name(bufnr)
    local root = git.get_root()
    if name == "" or not root then
        return nil
    end
    return paths.relative_to_root(vim.uv.fs_realpath(root) or root, vim.uv.fs_realpath(name) or name)
end

---Draw the comment boxes for a decorated buffer at their working-tree lines
---@param bufnr number
function M.render(bufnr)
    local file = decorated[bufnr]
    if not file or not vim.api.nvim_buf_is_valid(bufnr) then
        return
    end
    vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)

    -- Outside working-tree mode a diff comment's new-side line refers to another revision
    local working_tree = state.state.base_end == nil
    local line_count = vim.api.nvim_buf_line_count(bufnr)
    local diff_view = require("review.ui.diff_view")

    for _, comment in ipairs(state.get_comments_for_file(file)) do
        local type_info = comment_types[comment.type]
        local row = comment.original_line
        local applies = comment.origin == "file" or (working_tree and comment.side == "new")
        if type_info and row and applies and row <= line_count then
            vim.api.nvim_buf_set_extmark(bufnr, ns, row - 1, 0, {
                virt_lines = diff_view.comment_box_lines(comment, diff_winid()),
                -- Virtual lines above the first buffer line are hidden unless the window is scrolled into topfill
                virt_lines_above = row > 1,
                sign_text = type_info.icon,
                sign_hl_group = type_info.highlight,
            })
            local last = math.min(comment.original_line_end or row, line_count)
            for range_row = row + 1, last do
                vim.api.nvim_buf_set_extmark(bufnr, ns, range_row - 1, 0, {
                    sign_text = "▎",
                    sign_hl_group = type_info.range_hl,
                })
            end
        end
    end
end

function M.render_all()
    for bufnr in pairs(decorated) do
        M.render(bufnr)
    end
end

---@param file string
---@param start_line number
---@param end_line number|nil
local function open_input(file, start_line, end_line)
    local bufnr = vim.api.nvim_get_current_buf()
    require("review.ui.diff_view").open_comment_input({
        on_submit = function(comment_type, text)
            local comment =
                state.add_comment(file, start_line, comment_type, text, start_line, "new", end_line, end_line and "new")
            comment.origin = "file"
            M.render(bufnr)
            require("review.ui.diff_view").refresh_comments()
            require("review.ui.comment_list").refresh()
        end,
    })
end

function M.add()
    local file = decorated[vim.api.nvim_get_current_buf()]
    if file then
        open_input(file, vim.api.nvim_win_get_cursor(0)[1], nil)
    end
end

function M.add_range()
    local file = decorated[vim.api.nvim_get_current_buf()]
    local start_line, end_line = vim.fn.line("v"), vim.fn.line(".")
    if start_line > end_line then
        start_line, end_line = end_line, start_line
    end
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
    if file then
        open_input(file, start_line, end_line > start_line and end_line or nil)
    end
end

local function unmap(bufnr)
    mapped[bufnr] = nil
    if not vim.api.nvim_buf_is_valid(bufnr) then
        return
    end
    for _, keymap in ipairs(KEYMAPS) do
        pcall(vim.keymap.del, keymap.mode, keymap.lhs, { buffer = bufnr })
    end
end

local function map(bufnr)
    if mapped[bufnr] then
        return
    end
    mapped[bufnr] = true
    for _, keymap in ipairs(KEYMAPS) do
        vim.keymap.set(keymap.mode, keymap.lhs, keymap.rhs, {
            buffer = bufnr,
            nowait = true,
            desc = "Review: " .. keymap.desc,
        })
    end
end

---Keep the keymaps on the focused buffer only while it is shown in the diff window
local function sync()
    local bufnr = vim.api.nvim_get_current_buf()
    local in_diff_window = vim.api.nvim_get_current_win() == diff_winid()
    for mapped_bufnr in pairs(mapped) do
        if mapped_bufnr ~= bufnr or not in_diff_window then
            unmap(mapped_bufnr)
        end
    end
    if not in_diff_window then
        return
    end
    local file = M.file_for_buf(bufnr)
    if not file then
        return
    end
    if decorated[bufnr] ~= file then
        decorated[bufnr] = file
        M.render(bufnr)
    end
    map(bufnr)
end

---Let files opened into the diff window (e.g. from a picker) receive review comments
function M.start()
    vim.api.nvim_clear_autocmds({ group = augroup })
    vim.api.nvim_create_autocmd({ "BufEnter", "WinEnter" }, { group = augroup, callback = sync })
end

function M.stop()
    vim.api.nvim_clear_autocmds({ group = augroup })
    for bufnr in pairs(mapped) do
        unmap(bufnr)
    end
    for bufnr in pairs(decorated) do
        if vim.api.nvim_buf_is_valid(bufnr) then
            vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
        end
    end
    decorated = {}
end

return M
