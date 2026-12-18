local new_set = MiniTest.new_set
local expect = MiniTest.expect

local ui_util = require("review.ui.util")

local T = new_set({
    hooks = {
        pre_case = function()
            vim.cmd("silent! %bwipeout!")
        end,
    },
})

local function scratch(name)
    local bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(bufnr, name)
    return bufnr
end

local function buffers_named(name)
    local found = {}
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
        if vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":t") == name then
            table.insert(found, bufnr)
        end
    end
    return found
end

T["rename_buffer"] = new_set()

T["rename_buffer"]["renames the buffer"] = function()
    local bufnr = scratch("Review: a")
    expect.equality(ui_util.rename_buffer(bufnr, "Review: b"), true)
    expect.equality(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":t"), "Review: b")
end

T["rename_buffer"]["leaves no buffer behind under the old name"] = function()
    local bufnr = scratch("Review: a")
    ui_util.rename_buffer(bufnr, "Review: b")
    expect.equality(buffers_named("Review: a"), {})
end

T["rename_buffer"]["keeps the alternate file"] = function()
    vim.cmd.edit(vim.fn.tempname())
    local file_bufnr = vim.api.nvim_get_current_buf()
    local bufnr = scratch("Review: a")
    vim.api.nvim_win_set_buf(0, bufnr)
    expect.equality(vim.fn.bufnr("#"), file_bufnr)

    ui_util.rename_buffer(bufnr, "Review: b")
    expect.equality(vim.fn.bufnr("#"), file_bufnr)
end

T["rename_buffer"]["keeps the alternate file of a window that is not current"] = function()
    vim.cmd.edit(vim.fn.tempname())
    local file_bufnr = vim.api.nvim_get_current_buf()
    local bufnr = scratch("Review: a")
    local diff_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(diff_win, bufnr)
    -- Split before editing: `:split {file}` would change the original window's alternate too
    vim.cmd("split")
    vim.cmd.edit(vim.fn.tempname())
    local function diff_win_alt()
        return vim.api.nvim_win_call(diff_win, function()
            return vim.fn.bufnr("#")
        end)
    end
    expect.equality(diff_win_alt(), file_bufnr)

    ui_util.rename_buffer(bufnr, "Review: b")
    expect.equality(diff_win_alt(), file_bufnr)
end

T["rename_buffer"]["names an unnamed buffer"] = function()
    local bufnr = vim.api.nvim_create_buf(false, true)
    expect.equality(ui_util.rename_buffer(bufnr, "Review: a"), true)
    expect.equality(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":t"), "Review: a")
end

T["rename_buffer"]["returns false for an invalid buffer"] = function()
    expect.equality(ui_util.rename_buffer(99999, "Review: a"), false)
end

return T
