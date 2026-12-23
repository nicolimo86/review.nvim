local M = {}

---Deduplicate keymaps by combining lhs values that share the same group+desc
---@param keymaps {lhs: string, desc: string, group: string}[]
---@return {lhs: string, desc: string, group: string}[]
local function deduplicate(keymaps)
    local result = {}
    local last = nil

    for _, entry in ipairs(keymaps) do
        if last and last.group == entry.group and last.desc == entry.desc then
            last.lhs = last.lhs .. "/" .. entry.lhs
        else
            last = { lhs = entry.lhs, desc = entry.desc, group = entry.group }
            table.insert(result, last)
        end
    end

    return result
end

---Show a help popup with grouped keymaps
---@param title string
---@param keymaps {lhs: string, desc: string, group: string}[]
function M.show(title, keymaps)
    local lines, group_line_indices = M.format_lines(keymaps, "  ")

    local floating_bufnr = vim.lsp.util.open_floating_preview(lines, "", {
        border = "rounded",
        title = " " .. title .. " ",
        title_pos = "center",
    })

    local group_line_set = {}
    for _, line_index in ipairs(group_line_indices) do
        group_line_set[line_index] = true
        vim.api.nvim_buf_add_highlight(floating_bufnr, -1, "ReviewHelpGroup", line_index - 1, 0, -1)
    end

    for line_index, line in ipairs(lines) do
        if not group_line_set[line_index] and line:match("^    %S") then
            local key_end = line:find("  ", 5)
            if key_end then
                vim.api.nvim_buf_add_highlight(floating_bufnr, -1, "ReviewHelpKey", line_index - 1, 4, key_end - 1)
            end
        end
    end
end

---Format grouped keymaps as lines
---@param keymaps {lhs: string, desc: string, group: string}[]
---@param indent string
---@return string[] lines
---@return number[] group_line_indices (1-indexed into returned lines)
function M.format_lines(keymaps, indent)
    local entries = deduplicate(keymaps)

    local max_lhs_width = 0
    for _, entry in ipairs(entries) do
        max_lhs_width = math.max(max_lhs_width, #entry.lhs)
    end

    local groups_seen = {}
    local groups_order = {}
    local groups_map = {}

    for _, entry in ipairs(entries) do
        if not groups_seen[entry.group] then
            groups_seen[entry.group] = true
            table.insert(groups_order, entry.group)
            groups_map[entry.group] = {}
        end
        table.insert(groups_map[entry.group], entry)
    end

    local lines = {}
    local group_line_indices = {}

    for _, group_name in ipairs(groups_order) do
        table.insert(lines, indent .. group_name)
        table.insert(group_line_indices, #lines)

        for _, entry in ipairs(groups_map[group_name]) do
            local padding = string.rep(" ", max_lhs_width - #entry.lhs + 1)
            table.insert(lines, indent .. "  " .. entry.lhs .. padding .. entry.desc)
        end

        table.insert(lines, "")
    end

    return lines, group_line_indices
end

---Hints shown on the welcome screen, grouped by where the keys work. Curated rather than read
---from the registered keymaps: the diff pane's keys are only bound once a diff has rendered.
M.welcome_sections = {
    {
        title = "In this pane",
        entries = {
            { lhs = "<C-j>", desc = "Focus the panels" },
            { lhs = "<C-b>", desc = "Toggle file tree" },
            { lhs = "]f/[f", desc = "Open the first/last file" },
        },
    },
    {
        title = "Everywhere in the review",
        entries = {
            { lhs = "<leader>rf", desc = "Pick a changed file" },
        },
    },
    {
        title = "Files panel",
        entries = {
            { lhs = "j/k", desc = "Next/previous file" },
            { lhs = "<CR>", desc = "Open the diff" },
            { lhs = "<Space>", desc = "Toggle stage" },
            { lhs = "c", desc = "Commit staged changes" },
            { lhs = "h/l", desc = "Previous/next panel" },
            { lhs = "gh", desc = "Toggle branches & commits" },
        },
    },
    {
        title = "Diff pane",
        entries = {
            { lhs = "c", desc = "Add comment" },
            { lhs = "]c/[c", desc = "Next/previous hunk" },
            { lhs = "]f/[f", desc = "Next/previous file" },
            { lhs = "v", desc = "Toggle hunks only / whole file" },
            { lhs = "s", desc = "Toggle side-by-side" },
            { lhs = "<leader>y", desc = "Export comments to clipboard" },
            { lhs = "<leader>s", desc = "Copy & send to tmux" },
            { lhs = "<leader>rt", desc = "Pick tmux target pane" },
        },
    },
    {
        title = "Panels and diff pane",
        entries = {
            { lhs = "?/g?", desc = "Show all keymaps for that panel" },
            { lhs = "q", desc = "Close review" },
        },
    },
    {
        title = "GitLab MR mode",
        entries = {},
        notes = {
            ":Review gitlab toggles it; the Files title shows [MR] while it is on.",
            "Select the MR branch in Branches, then <leader>s asks the agent to post",
            "each comment as a discussion on that branch's MR. A send turns it off.",
        },
    },
}

---Build the welcome screen shown in the diff pane while no diff is displayed
---@param message string Situation line (e.g. "Select a file ..." or "No changes ...")
---@param sections? {title: string, entries: {lhs: string, desc: string}[], notes?: string[]}[] Default welcome_sections
---@return string[] lines
---@return {row: number, col_start: number, col_end: number, group: string}[] highlights 0-indexed, col_end -1 = EOL
function M.welcome_lines(message, sections)
    sections = sections or M.welcome_sections

    local key_width = 0
    for _, section in ipairs(sections) do
        for _, entry in ipairs(section.entries) do
            key_width = math.max(key_width, #entry.lhs)
        end
    end

    local lines = { "", "  Review Mode", "", "  " .. message, "" }
    local highlights = { { row = 1, col_start = 0, col_end = -1, group = "ReviewTitle" } }

    for _, section in ipairs(sections) do
        table.insert(lines, "  " .. section.title)
        table.insert(highlights, { row = #lines - 1, col_start = 0, col_end = -1, group = "ReviewHelpGroup" })
        for _, entry in ipairs(section.entries) do
            local padding = string.rep(" ", key_width - #entry.lhs + 2)
            table.insert(lines, "    " .. entry.lhs .. padding .. entry.desc)
            table.insert(
                highlights,
                { row = #lines - 1, col_start = 4, col_end = 4 + #entry.lhs, group = "ReviewHelpKey" }
            )
        end
        for _, note in ipairs(section.notes or {}) do
            table.insert(lines, "    " .. note)
        end
        table.insert(lines, "")
    end

    return lines, highlights
end

return M
