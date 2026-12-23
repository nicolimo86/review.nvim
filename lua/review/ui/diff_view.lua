local async = require("review.core.async")
local comment_types_module = require("review.comment_types")
local diff_parser = require("review.core.diff")
local git = require("review.core.git")
local inline = require("review.core.inline")
local inline_view = require("review.ui.inline_view")
local layout = require("review.ui.layout")
local log = require("review.core.log")
local state = require("review.state")
local ui_util = require("review.ui.util")
local word_diff = require("review.core.word_diff")

local comment_types = comment_types_module.TYPES
local comment_type_order = comment_types_module.ORDER

local M = {}

-- Generation counter for discarding stale async diff results
local diff_generation = 0

---@class DiffViewComponent
---@field bufnr number
---@field winid number
---@field file string
---@field render_lines table[]
---@field ns_id number
---@field inline InlineLayout|nil Set while the pane shows the working-tree file (inline mode)

---@class SplitDiffState
---@field old_bufnr number
---@field new_bufnr number
---@field old_lines table[]
---@field new_lines table[]

---@type DiffViewComponent|nil
M.current = nil

---@type SplitDiffState|nil
M.split_state = nil

M.transitioning = false

---@type number|nil
M.pending_restore_source_line = nil

---Remembered jump-to-file position, so reopening the review returns to the
---file and source line the user jumped from. In-memory only (lost on restart).
---Set by jump_to_file() before closing; consumed by ui.open().
---@type { file: string, source_line: number|nil, focus_diff: boolean|nil }|nil
M.pending_reopen = nil

---Namespace for diff highlights
local ns_diff = vim.api.nvim_create_namespace("review_diff")

---Namespace for comment markers
local ns_comments = vim.api.nvim_create_namespace("review_comments")

---Tracks which 0-indexed line currently has focus for comment border highlighting
---@type number|nil
local focused_comment_line = nil

---Cached set of commented display lines (0-indexed line → true).
---Rebuilt by render_comments; avoids allocating a new table on every CursorMoved.
---@type table<number, boolean>
local commented_lines_cache = {}

---Ids of file-buffer comments that render_comments placed on a diff row
---@type table<string, boolean>
local drawn_file_comment_ids = {}

---Debounce timer for CursorMoved focus highlight updates
---@type uv.uv_timer_t|nil
local focus_debounce_timer = nil

---Debounce interval in milliseconds for CursorMoved
local FOCUS_DEBOUNCE_MS = 16

---Last CursorMoved timestamp for frame-time measurement
---@type number|nil
local last_cursor_moved_time = nil

---Augroup for comment focus CursorMoved autocmds (cleared on each file switch)
local comment_focus_augroup = vim.api.nvim_create_augroup("review_comment_focus", { clear = false })
local focus_return_augroup = vim.api.nvim_create_augroup("review_diff_focus_return", { clear = false })

---Namespace for treesitter syntax highlights
local ns_syntax = vim.api.nvim_create_namespace("review_syntax")

-- Namespace for the "hunk N/M" label rows above each change block
local ns_hunks = vim.api.nvim_create_namespace("review_hunks")

-- Change-block start rows of the diff each buffer shows, for the statusline count and the
-- first-change landing; nil while the buffer shows no diff
local hunk_rows = {}

-- Context lines that make `git diff` cover the whole file
local WHOLE_FILE_CONTEXT = 1000000

---Remove the hunk labels, before the buffer is reused for something other than a diff
---@param bufnr number
function M.clear_hunk_labels(bufnr)
    hunk_rows[bufnr] = nil
    if vim.api.nvim_buf_is_valid(bufnr) then
        vim.api.nvim_buf_clear_namespace(bufnr, ns_hunks, 0, -1)
    end
end

-- Neovim's default statusline layout, used for windows not showing a review diff
local DEFAULT_STATUSLINE = "%<%f %h%m%r%=%-14.(%l,%c%V%) %P"

---Statusline of the diff windows, set as a `%!` expression by the layout:
---"Review: a.txt · 5 hunks · inline" on review diffs, the default layout on anything else
---@return string
function M.statusline()
    local winid = vim.g.statusline_winid
    local ok, bufnr = pcall(vim.api.nvim_win_get_buf, winid)
    local rows = ok and hunk_rows[bufnr]
    if not rows then
        return DEFAULT_STATUSLINE
    end
    local count = #rows == 1 and "1 hunk" or (#rows .. " hunks")
    local view = state.view_name(M.current ~= nil and M.current.inline ~= nil)
    return "%<%f · " .. count .. " · " .. view .. " %h%m%r%=%-14.(%l,%c%V%) %P"
end

---Align the split panes on `row`. Their rows correspond one for one, but `scrollbind` keeps the scroll
---offset the panes had when it was switched on (the old pane opens at the top, the new pane wherever
---the single-pane view was), so the offset is reset with `:syncbind` from the new pane.
---@param row number 1-based row the new pane's cursor is on
local function sync_split_panes(row)
    local old_win = layout.get_diff_view_old()
    local new_win = layout.get_diff_view_new()
    if not (old_win and new_win and vim.api.nvim_win_is_valid(old_win.winid)) then
        return
    end
    if not vim.api.nvim_win_is_valid(new_win.winid) then
        return
    end
    pcall(vim.api.nvim_win_set_cursor, old_win.winid, { row, 0 })
    vim.api.nvim_win_call(new_win.winid, function()
        vim.cmd("syncbind")
    end)
end

---Put the cursor on the first change of a freshly opened diff, centring it when it is off the first screen
---@param winid number
---@param bufnr number Buffer whose change rows to use
local function land_on_first_change(winid, bufnr)
    local rows = hunk_rows[bufnr]
    local row = rows and rows[1] or 1
    if not pcall(vim.api.nvim_win_set_cursor, winid, { row, 0 }) then
        return
    end
    if row > vim.api.nvim_win_get_height(winid) - 5 then
        vim.api.nvim_win_call(winid, function()
            vim.cmd("normal! zz")
        end)
    end
end

---The virtual line labelling a change block, e.g. "── hunk 2/5"
---@param index number
---@param total number
---@return table virt_line
local function hunk_label_line(index, total)
    return { { string.format("── hunk %d/%d ", index, total), "ReviewDiffHunkHeader" } }
end

---Put a "── hunk 2/5" row above the first row of each change block, flush left in the gutter.
---A virtual line, so it never covers or shifts the code, and in unified it separates the hunks.
---@param bufnr number
---@param rows number[] Sorted 1-based block start rows
---@param skip? table<number, boolean> Rows whose label another virtual-line block already carries
local function render_hunk_labels(bufnr, rows, skip)
    M.clear_hunk_labels(bufnr)
    hunk_rows[bufnr] = rows
    local line_count = vim.api.nvim_buf_line_count(bufnr)
    for index, row in ipairs(rows) do
        if row <= line_count and not (skip and skip[row]) then
            vim.api.nvim_buf_set_extmark(bufnr, ns_hunks, row - 1, 0, {
                virt_lines = { hunk_label_line(index, #rows) },
                virt_lines_above = true,
                virt_lines_leftcol = true,
            })
        end
    end
    -- The count changed; async renders finish outside any redraw that would pick it up
    vim.cmd("redrawstatus!")
end

---Detect treesitter language and highlights query for a file
---@param file string
---@return string|nil lang
---@return vim.treesitter.Query|nil query
local function detect_language(file)
    local lang = vim.filetype.match({ filename = file })
    if not lang or lang == "" then
        return nil, nil
    end

    local ok_lang, ts_lang = pcall(vim.treesitter.language.get_lang, lang)
    if ok_lang and ts_lang then
        lang = ts_lang
    end

    local ok_query, query = pcall(vim.treesitter.query.get, lang, "highlights")
    if not ok_query or not query then
        return nil, nil
    end

    return lang, query
end

---Build source-line-to-display-line maps from render_lines
---@param render_lines table[]
---@param side? "old"|"new" Restrict to one pane; omit for a unified rendering
---@return table old_map, table new_map, boolean has_old, boolean has_new
local function build_line_maps(render_lines, side)
    local old_source_line_to_display = {}
    local new_source_line_to_display = {}
    local has_old_lines = false
    local has_new_lines = false

    local want_old = side ~= "new"
    local want_new = side ~= "old"

    for index, line in ipairs(render_lines) do
        if line.source_line then
            if
                want_old
                and (
                    line.type == "delete"
                    or (line.type == "context" and not new_source_line_to_display[line.source_line])
                )
            then
                old_source_line_to_display[line.source_line] = index
                has_old_lines = true
            end
            if want_new and (line.type == "add" or line.type == "context") then
                new_source_line_to_display[line.source_line] = index
                has_new_lines = true
            end
        elseif line.old_line or line.new_line then
            if want_old and line.old_line and (line.type == "delete" or line.type == "context") then
                old_source_line_to_display[line.old_line] = index
                has_old_lines = true
            end
            if want_new and line.new_line and (line.type == "add" or line.type == "context") then
                new_source_line_to_display[line.new_line] = index
                has_new_lines = true
            end
        end
    end

    return old_source_line_to_display, new_source_line_to_display, has_old_lines, has_new_lines
end

---Build contiguous ranges from a set of source line numbers with padding for treesitter context
---@param source_line_to_display table source_line -> display_line mapping
---@param total_lines number total number of lines in source file
---@param padding number lines of context to include around each needed line
---@return table[] ranges list of {start, stop} (1-indexed, inclusive)
local function build_source_ranges(source_line_to_display, total_lines, padding)
    local needed_lines = {}
    for source_line, _ in pairs(source_line_to_display) do
        table.insert(needed_lines, source_line)
    end
    table.sort(needed_lines)

    if #needed_lines == 0 then
        return {}
    end

    local ranges = {}
    local range_start = math.max(1, needed_lines[1] - padding)
    local range_stop = math.min(total_lines, needed_lines[1] + padding)

    for index = 2, #needed_lines do
        local padded_start = math.max(1, needed_lines[index] - padding)
        local padded_stop = math.min(total_lines, needed_lines[index] + padding)

        if padded_start <= range_stop + 1 then
            range_stop = padded_stop
        else
            table.insert(ranges, { start = range_start, stop = range_stop })
            range_start = padded_start
            range_stop = padded_stop
        end
    end

    table.insert(ranges, { start = range_start, stop = range_stop })
    return ranges
end

---Apply treesitter highlights from parsed source content to display buffer.
---Only parses the source lines that appear in the diff (with padding for context),
---avoiding full-file treesitter parsing for large files.
---@param bufnr number
---@param lang string
---@param query vim.treesitter.Query
---@param source_content string
---@param source_line_to_display table
---@param display_lines string[]
---@param line_offset number
local function apply_highlights_from_source(
    bufnr,
    lang,
    query,
    source_content,
    source_line_to_display,
    display_lines,
    line_offset
)
    local source_lines = vim.split(source_content, "\n", { plain = true })
    local treesitter_padding = 20
    local ranges = build_source_ranges(source_line_to_display, #source_lines, treesitter_padding)

    for _, range in ipairs(ranges) do
        local snippet_lines = {}
        for line_number = range.start, range.stop do
            table.insert(snippet_lines, source_lines[line_number] or "")
        end
        local snippet = table.concat(snippet_lines, "\n")

        local php_offset = 0
        if lang == "php" and not snippet:match("<%?php") then
            snippet = "<?php\n" .. snippet
            php_offset = -1
        end

        local ok_parser, parser = pcall(vim.treesitter.get_string_parser, snippet, lang)
        if not ok_parser then
            return
        end

        local ok_parse, trees = pcall(parser.parse, parser)
        if not ok_parse or not trees then
            return
        end

        local range_offset = range.start - 1 + php_offset

        for _, tree in ipairs(trees) do
            for capture_id, node in query:iter_captures(tree:root(), snippet) do
                local start_row, start_col, end_row, end_col = node:range()
                local capture_name = query.captures[capture_id]
                local hl_group = "@" .. capture_name .. "." .. lang

                if start_row == end_row then
                    local source_line = start_row + 1 + range_offset
                    local buf_line = source_line_to_display[source_line]
                    if buf_line then
                        pcall(vim.api.nvim_buf_set_extmark, bufnr, ns_syntax, buf_line - 1 + line_offset, start_col, {
                            end_col = end_col,
                            hl_group = hl_group,
                            priority = 50,
                        })
                    end
                else
                    for row = start_row, end_row do
                        local source_line = row + 1 + range_offset
                        local buf_line = source_line_to_display[source_line]
                        if buf_line then
                            local col_start = row == start_row and start_col or 0
                            local col_end = row == end_row and end_col or #(display_lines[buf_line] or "")
                            local extmark_line = buf_line - 1 + line_offset
                            pcall(vim.api.nvim_buf_set_extmark, bufnr, ns_syntax, extmark_line, col_start, {
                                end_col = col_end,
                                hl_group = hl_group,
                                priority = 50,
                            })
                        end
                    end
                end
            end
        end
    end
end

---Apply treesitter highlights to a diff buffer using full file contents from git
---@param bufnr number
---@param render_lines table[]
---@param display_lines string[]
---@param file string
---@param line_offset? number Buffer line offset for sliced render_lines (0-indexed, default 0)
---@param base_override? string Git base revision override (for commit preview)
---@param base_end_override? string Git base_end revision override (for commit preview)
local function apply_treesitter_highlights(
    bufnr,
    render_lines,
    display_lines,
    file,
    line_offset,
    base_override,
    base_end_override,
    side
)
    line_offset = line_offset or 0

    if line_offset == 0 then
        vim.api.nvim_buf_clear_namespace(bufnr, ns_syntax, 0, -1)
    end

    local lang, query = detect_language(file)
    if not lang or not query then
        return
    end

    local base = base_override or state.state.base
    local base_end = base_end_override or state.state.base_end

    local old_map, new_map, has_old, has_new = build_line_maps(render_lines, side)

    local old_content = nil
    if has_old then
        old_content = git.get_file_at_rev(file, base)
    end

    local new_content = nil
    if has_new then
        if base_end then
            new_content = git.get_file_at_rev(file, base_end)
        else
            new_content = git.get_working_tree_file(file)
        end
    end

    if old_content then
        apply_highlights_from_source(bufnr, lang, query, old_content, old_map, display_lines, line_offset)
    end
    if new_content then
        apply_highlights_from_source(bufnr, lang, query, new_content, new_map, display_lines, line_offset)
    end
end

---Apply treesitter highlights asynchronously (Stage 2 of two-stage rendering)
---Must be called inside async.run(). Fetches file content via async git calls.
---@param bufnr number
---@param render_lines table[]
---@param display_lines string[]
---@param file string
---@param expected_generation number Generation counter to check for staleness
local function apply_treesitter_highlights_async(bufnr, render_lines, display_lines, file, expected_generation)
    vim.api.nvim_buf_clear_namespace(bufnr, ns_syntax, 0, -1)

    local ts_t0 = vim.uv.hrtime()
    local lang, query = detect_language(file)
    if not lang or not query then
        return
    end

    local base = state.state.base
    local base_end = state.state.base_end

    local old_map, new_map, has_old, has_new = build_line_maps(render_lines)

    local old_content = nil
    local new_content = nil

    local fetch_functions = {}
    if has_old then
        table.insert(fetch_functions, function()
            return git.get_file_at_rev_async(file, base)
        end)
    end
    if has_new then
        table.insert(fetch_functions, function()
            if base_end then
                return git.get_file_at_rev_async(file, base_end)
            else
                return git.get_working_tree_file(file)
            end
        end)
    end

    if #fetch_functions > 0 then
        local fetch_results = async.all(fetch_functions)
        local fetch_index = 1
        if has_old then
            old_content = fetch_results[fetch_index]
            fetch_index = fetch_index + 1
        end
        if has_new then
            new_content = fetch_results[fetch_index]
        end
    end

    if expected_generation ~= diff_generation then
        return
    end
    if not vim.api.nvim_buf_is_valid(bufnr) or not state.state.is_open then
        return
    end

    if old_content then
        apply_highlights_from_source(bufnr, lang, query, old_content, old_map, display_lines, 0)
    end
    if new_content then
        apply_highlights_from_source(bufnr, lang, query, new_content, new_map, display_lines, 0)
    end
    local ts_elapsed_ms = (vim.uv.hrtime() - ts_t0) / 1e6
    log.debug("diff_view: treesitter highlights took ", string.format("%.2fms", ts_elapsed_ms), " file=", file)
end

local compute_inline_diff = word_diff.compute

---Find matching delete/add pairs for word-level diff
---@param render_lines table[]
---@return table<number, string> map of add line index to corresponding delete content
local function find_line_pairs(render_lines)
    local pairs = {}
    local i = 1

    while i <= #render_lines do
        local line = render_lines[i]

        -- Look for delete followed by add (modified line)
        if line.type == "delete" then
            -- Collect consecutive deletes
            local deletes = {}
            local j = i
            while j <= #render_lines and render_lines[j].type == "delete" do
                table.insert(deletes, { idx = j, content = render_lines[j].content })
                j = j + 1
            end

            -- Collect consecutive adds
            local adds = {}
            while j <= #render_lines and render_lines[j].type == "add" do
                table.insert(adds, { idx = j, content = render_lines[j].content })
                j = j + 1
            end

            -- Match deletes with adds (simple 1:1 matching)
            local match_count = math.min(#deletes, #adds)
            for k = 1, match_count do
                pairs[adds[k].idx] = deletes[k].content
                pairs[deletes[k].idx] = adds[k].content
            end

            i = j
        else
            i = i + 1
        end
    end

    return pairs
end

---Wrap a single line of text to fit within max_width (by display width)
---@param line string
---@param max_width number
---@return string[]
local function wrap_line(line, max_width)
    if max_width <= 0 or vim.api.nvim_strwidth(line) <= max_width then
        return { line }
    end

    local result = {}
    local current_line = ""

    for word in line:gmatch("%S+") do
        if current_line == "" then
            current_line = word
        elseif vim.api.nvim_strwidth(current_line .. " " .. word) <= max_width then
            current_line = current_line .. " " .. word
        else
            table.insert(result, current_line)
            current_line = word
        end
    end

    if current_line ~= "" then
        table.insert(result, current_line)
    end

    return #result > 0 and result or { line }
end

---Wrap text to fit within max_width (by display width), handling newlines
---@param text string
---@param max_width number
---@return string[]
local function wrap_text(text, max_width)
    local lines = {}

    for segment in vim.gsplit(text, "\n", { plain = true }) do
        local wrapped = wrap_line(segment, max_width)
        for _, wl in ipairs(wrapped) do
            table.insert(lines, wl)
        end
    end

    return #lines > 0 and lines or { text }
end

local LOCK_FILE_NAMES = {
    ["package-lock.json"] = true,
    ["yarn.lock"] = true,
    ["pnpm-lock.yaml"] = true,
    ["bun.lock"] = true,
    ["bun.lockb"] = true,
    ["Gemfile.lock"] = true,
    ["composer.lock"] = true,
    ["Cargo.lock"] = true,
    ["poetry.lock"] = true,
    ["go.sum"] = true,
}

---Check if a file is a lock file that should not render diffs
---@param file string
---@return boolean
local function is_lock_file(file)
    local filename = vim.fn.fnamemodify(file, ":t")
    return LOCK_FILE_NAMES[filename] == true
end

---Async two-stage diff rendering: Stage 1 renders diff + highlights immediately,
---Stage 2 applies treesitter syntax highlights asynchronously after fetching file content.
---Must be called inside async.run().
---@param bufnr number
---@param file string
---@param expected_generation number
---@return table[]|nil render_lines
---Last diff output rendered into the unified buffer, so refreshes can skip
---re-rendering (and the treesitter pass) when nothing changed.
---@type { bufnr: number, file: string, output: string }|nil
local last_rendered = nil

---Capture the window view plus the source line under the cursor, so a refresh
---can keep the cursor on the same code line even when lines shift above it.
---@param winid number
---@param render_lines table[]|nil
---@return table
local function capture_view(winid, render_lines)
    local view = vim.api.nvim_win_call(winid, vim.fn.winsaveview)
    local line = render_lines and render_lines[view.lnum]
    local anchor = nil
    if line and line.new_line then
        anchor = { side = "new", line = line.new_line }
    elseif line and line.old_line then
        anchor = { side = "old", line = line.old_line }
    end
    return { view = view, anchor = anchor }
end

---Restore a view captured by capture_view() against freshly rendered lines
---@param winid number
---@param saved table
---@param render_lines table[]
local function restore_view(winid, saved, render_lines)
    local view = saved.view
    if saved.anchor then
        local key = saved.anchor.side == "new" and "new_line" or "old_line"
        for index, line in ipairs(render_lines) do
            if line[key] == saved.anchor.line then
                view.topline = math.max(1, view.topline + index - view.lnum)
                view.lnum = index
                break
            end
        end
    end
    view.lnum = math.min(view.lnum, #render_lines)
    vim.api.nvim_win_call(winid, function()
        vim.fn.winrestview(view)
    end)
end

---Capture the view right before the buffer is replaced (the user may have moved during the fetch)
---@param refresh boolean|nil
---@param bufnr number
---@return table|nil saved_view, number|nil view_winid
local function snapshot_view(refresh, bufnr)
    local view_winid = refresh and M.current and M.current.winid
    if view_winid and vim.api.nvim_win_is_valid(view_winid) and vim.api.nvim_win_get_buf(view_winid) == bufnr then
        return capture_view(view_winid, M.current.render_lines), view_winid
    end
    return nil, nil
end

---@param bufnr number
---@param file string
---@param expected_generation number
---@param opts? { refresh: boolean } refresh: skip when unchanged and keep the cursor position
---@return table[]|nil render_lines
---@return boolean|nil unchanged true when a refresh found the diff unchanged
local function render_diff_async(bufnr, file, expected_generation, opts)
    local refresh = opts and opts.refresh
    if is_lock_file(file) then
        M.clear_hunk_labels(bufnr)
        vim.api.nvim_set_option_value("readonly", false, { buf = bufnr })
        vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
            "",
            "  Lock file diff not shown.",
        })
        vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
        vim.api.nvim_set_option_value("readonly", true, { buf = bufnr })
        return nil
    end

    -- Stage 1: async git diff fetch. A whole-file view that inline cannot draw gets unlimited context.
    local context = state.whole_file_unified() and WHOLE_FILE_CONTEXT or nil
    local result = git.get_diff_async(file, state.state.base, state.state.base_end, { context = context })

    -- Check staleness after async I/O
    if expected_generation ~= diff_generation then
        return nil
    end
    if not vim.api.nvim_buf_is_valid(bufnr) or not state.state.is_open then
        return nil
    end

    if not result.success then
        M.clear_hunk_labels(bufnr)
        vim.api.nvim_set_option_value("readonly", false, { buf = bufnr })
        vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
            "",
            "  Error getting diff:",
            "  " .. (result.error or "Unknown error"),
        })
        vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
        vim.api.nvim_set_option_value("readonly", true, { buf = bufnr })
        return nil
    end

    local unchanged = last_rendered
        and last_rendered.bufnr == bufnr
        and last_rendered.file == file
        and last_rendered.output == result.output
    if refresh and unchanged and M.current and M.current.bufnr == bufnr then
        return M.current.render_lines, true
    end
    last_rendered = { bufnr = bufnr, file = file, output = result.output }
    M.clear_hunk_labels(bufnr)

    if result.output == "" then
        vim.api.nvim_set_option_value("readonly", false, { buf = bufnr })
        vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
            "",
            "  No changes in this file.",
        })
        vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
        vim.api.nvim_set_option_value("readonly", true, { buf = bufnr })
        return nil
    end

    -- Parse diff (sync — pure CPU)
    local parsed = diff_parser.parse(result.output)

    if parsed.binary and #parsed.hunks == 0 then
        vim.api.nvim_set_option_value("readonly", false, { buf = bufnr })
        vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
            file,
            "",
            "  Binary file — no diff to display.",
        })
        vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
        vim.api.nvim_set_option_value("readonly", true, { buf = bufnr })
        return nil
    end

    if state.state.diff_mode == "inline" and inline.supports(parsed, state.state.base_end) then
        local contents = inline_view.read_file(file)
        if contents then
            local saved_inline_view, saved_inline_win = snapshot_view(refresh, bufnr)
            local winid = M.current and M.current.bufnr == bufnr and M.current.winid or nil
            local render_lines, inline_layout, labelled_rows =
                inline_view.render(bufnr, winid, file, parsed, contents, ns_diff, hunk_label_line)
            render_hunk_labels(bufnr, inline_layout.change_rows, labelled_rows)
            if saved_inline_view then
                restore_view(saved_inline_win, saved_inline_view, render_lines)
            end
            state.get_file_state(file).render_lines = render_lines
            if M.current and M.current.bufnr == bufnr and expected_generation == diff_generation then
                M.current.render_lines = render_lines
                M.current.inline = inline_layout
            end
            return render_lines
        end
    end

    -- Unified rendering (also the fallback when inline is unsupported for this diff)
    inline_view.release(bufnr)
    if M.current and M.current.bufnr == bufnr then
        M.current.inline = nil
    end

    local raw_lines = diff_parser.get_render_lines(parsed)

    local display_lines = { file, "" }
    local render_lines = {
        { type = "filepath", content = file },
        { type = "filepath", content = "" },
    }

    for _, line in ipairs(raw_lines) do
        if line.type ~= "header" then
            local content = line.content or ""
            table.insert(display_lines, content)
            table.insert(render_lines, line)
        end
    end

    local saved_view, view_winid = snapshot_view(refresh, bufnr)

    -- Set buffer content
    vim.api.nvim_set_option_value("readonly", false, { buf = bufnr })
    vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, display_lines)
    vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
    vim.api.nvim_set_option_value("readonly", true, { buf = bufnr })

    if saved_view then
        restore_view(view_winid, saved_view, render_lines)
    end

    -- Stage 1: apply diff highlights immediately (no I/O)
    local line_pairs = find_line_pairs(render_lines)
    local is_new_file = parsed.file_old == "/dev/null"
    local is_deleted_file = parsed.file_new == "/dev/null"

    vim.api.nvim_buf_clear_namespace(bufnr, ns_diff, 0, -1)

    for line_index, line in ipairs(render_lines) do
        local sign_hl = nil
        local sign_text = "▌"
        local inline_hl = nil
        local line_hl = nil

        if line.type == "filepath" then
            local line_text = display_lines[line_index] or ""
            if #line_text > 0 then
                vim.api.nvim_buf_set_extmark(bufnr, ns_diff, line_index - 1, 0, {
                    end_col = #line_text,
                    hl_group = "ReviewDiffFilePath",
                    priority = 10000,
                })
            end
        elseif line.type == "add" then
            line_hl = "ReviewDiffAdd"
            sign_hl = "ReviewDiffSignAdd"
            inline_hl = "ReviewDiffAddInline"
        elseif line.type == "delete" then
            line_hl = "ReviewDiffDelete"
            sign_hl = "ReviewDiffSignDelete"
            inline_hl = "ReviewDiffDeleteInline"
        elseif line.type == "context" then
            sign_hl = "ReviewDiffSignContext"
            sign_text = " "
        end

        if sign_hl then
            local extmark_opts = {
                sign_text = sign_text,
                sign_hl_group = sign_hl,
            }
            if line_hl and not is_new_file and not is_deleted_file then
                extmark_opts.line_hl_group = line_hl
            end
            vim.api.nvim_buf_set_extmark(bufnr, ns_diff, line_index - 1, 0, extmark_opts)
        end

        if inline_hl and line_pairs[line_index] then
            local old_content = line_pairs[line_index]
            local new_content = line.content or ""
            local inline_ranges = compute_inline_diff(old_content, new_content)

            for _, range in ipairs(inline_ranges) do
                if range[1] < range[2] then
                    vim.api.nvim_buf_add_highlight(bufnr, ns_diff, inline_hl, line_index - 1, range[1], range[2])
                end
            end
        end
    end

    render_hunk_labels(bufnr, diff_parser.change_block_starts(render_lines))

    state.get_file_state(file).render_lines = render_lines

    if M.current and M.current.bufnr == bufnr and expected_generation == diff_generation then
        M.current.render_lines = render_lines
    end

    -- Stage 2: async treesitter highlights (fetches file content in background)
    apply_treesitter_highlights_async(bufnr, render_lines, display_lines, file, expected_generation)

    return render_lines
end

---Render split (side-by-side) diff to two buffers
---@param old_bufnr number
---@param new_bufnr number
---@param file string
---@return table[]|nil old_lines, table[]|nil new_lines
local function render_split_diff(old_bufnr, new_bufnr, file)
    if is_lock_file(file) then
        for _, bufnr in ipairs({ old_bufnr, new_bufnr }) do
            vim.api.nvim_set_option_value("readonly", false, { buf = bufnr })
            vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })
            vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
                "",
                "  Lock file diff not shown.",
            })
            vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
            vim.api.nvim_set_option_value("readonly", true, { buf = bufnr })
        end
        return nil, nil
    end

    -- Whole-file split: unlimited context makes git's single hunk span the whole file
    local context = state.state.split_whole_file and WHOLE_FILE_CONTEXT or nil
    local result = git.get_diff(file, state.state.base, state.state.base_end, { context = context })
    if not result.success then
        return nil, nil
    end

    if result.output == "" then
        return nil, nil
    end

    local parsed = diff_parser.parse(result.output)
    local old_lines, new_lines = diff_parser.get_split_render_lines(parsed)

    local old_display = {}
    local new_display = {}
    for _, line in ipairs(old_lines) do
        table.insert(old_display, line.content)
    end
    for _, line in ipairs(new_lines) do
        table.insert(new_display, line.content)
    end

    for _, bufnr in ipairs({ old_bufnr, new_bufnr }) do
        vim.api.nvim_set_option_value("readonly", false, { buf = bufnr })
        vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })
    end

    vim.api.nvim_buf_set_lines(old_bufnr, 0, -1, false, old_display)
    vim.api.nvim_buf_set_lines(new_bufnr, 0, -1, false, new_display)

    for _, bufnr in ipairs({ old_bufnr, new_bufnr }) do
        vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
        vim.api.nvim_set_option_value("readonly", true, { buf = bufnr })
    end

    apply_treesitter_highlights(old_bufnr, old_lines, old_display, file, nil, nil, nil, "old")
    apply_treesitter_highlights(new_bufnr, new_lines, new_display, file, nil, nil, nil, "new")

    local is_new_file = parsed.file_old == "/dev/null"
    local is_deleted_file = parsed.file_new == "/dev/null"

    vim.api.nvim_buf_clear_namespace(old_bufnr, ns_diff, 0, -1)
    vim.api.nvim_buf_clear_namespace(new_bufnr, ns_diff, 0, -1)

    for i, line in ipairs(old_lines) do
        if line.type == "filepath" then
            local text = old_display[i] or ""
            if #text > 0 then
                vim.api.nvim_buf_set_extmark(old_bufnr, ns_diff, i - 1, 0, {
                    end_col = #text,
                    hl_group = "ReviewDiffFilePath",
                    priority = 10000,
                })
            end
        elseif line.type == "delete" then
            local extmark_opts = {
                sign_text = "▌",
                sign_hl_group = "ReviewDiffSignDelete",
            }
            if not is_deleted_file then
                extmark_opts.line_hl_group = "ReviewDiffDelete"
            end
            vim.api.nvim_buf_set_extmark(old_bufnr, ns_diff, i - 1, 0, extmark_opts)

            if line.pair_content then
                local ranges = compute_inline_diff(line.pair_content, line.content)
                for _, range in ipairs(ranges) do
                    if range[1] < range[2] then
                        vim.api.nvim_buf_add_highlight(
                            old_bufnr,
                            ns_diff,
                            "ReviewDiffDeleteInline",
                            i - 1,
                            range[1],
                            range[2]
                        )
                    end
                end
            end
        elseif line.type == "padding" then
            vim.api.nvim_buf_set_extmark(old_bufnr, ns_diff, i - 1, 0, {
                line_hl_group = "ReviewDiffPadding",
                sign_text = " ",
                sign_hl_group = "ReviewDiffSignContext",
            })
        elseif line.type == "context" then
            vim.api.nvim_buf_set_extmark(old_bufnr, ns_diff, i - 1, 0, {
                sign_text = " ",
                sign_hl_group = "ReviewDiffSignContext",
            })
        end
    end

    for i, line in ipairs(new_lines) do
        if line.type == "filepath" then
            local text = new_display[i] or ""
            if #text > 0 then
                vim.api.nvim_buf_set_extmark(new_bufnr, ns_diff, i - 1, 0, {
                    end_col = #text,
                    hl_group = "ReviewDiffFilePath",
                    priority = 10000,
                })
            end
        elseif line.type == "add" then
            local extmark_opts = {
                sign_text = "▌",
                sign_hl_group = "ReviewDiffSignAdd",
            }
            if not is_new_file then
                extmark_opts.line_hl_group = "ReviewDiffAdd"
            end
            vim.api.nvim_buf_set_extmark(new_bufnr, ns_diff, i - 1, 0, extmark_opts)

            if line.pair_content then
                local ranges = compute_inline_diff(line.pair_content, line.content)
                for _, range in ipairs(ranges) do
                    if range[1] < range[2] then
                        vim.api.nvim_buf_add_highlight(
                            new_bufnr,
                            ns_diff,
                            "ReviewDiffAddInline",
                            i - 1,
                            range[1],
                            range[2]
                        )
                    end
                end
            end
        elseif line.type == "padding" then
            vim.api.nvim_buf_set_extmark(new_bufnr, ns_diff, i - 1, 0, {
                line_hl_group = "ReviewDiffPadding",
                sign_text = " ",
                sign_hl_group = "ReviewDiffSignContext",
            })
        elseif line.type == "context" then
            vim.api.nvim_buf_set_extmark(new_bufnr, ns_diff, i - 1, 0, {
                sign_text = " ",
                sign_hl_group = "ReviewDiffSignContext",
            })
        end
    end

    -- One label per block, on the new pane only: rows are aligned, so the old pane needs none
    M.clear_hunk_labels(old_bufnr)
    render_hunk_labels(new_bufnr, diff_parser.change_block_starts(new_lines, old_lines))
    hunk_rows[old_bufnr] = hunk_rows[new_bufnr]

    state.get_file_state(file).render_lines = new_lines

    return old_lines, new_lines
end

---Render comment markers
---@param bufnr number
---@param file string
---Resolve the display row a comment belongs on in the current rendering
---@param comment table
---@param render_lines table[]|nil
---@return number
local function display_row_for(comment, render_lines)
    if not comment.original_line or not render_lines then
        return comment.line
    end
    -- For range comments, anchor at the start of the range (comment renders above)
    return diff_parser.find_display_row(render_lines, comment.original_line, comment.side) or comment.line
end

---Build the virt_lines table for a comment box
---@param comment table
---@param max_box_width number|nil
---@param is_focused boolean
---@return table[] virt_lines
local function build_comment_virt_lines(comment, max_box_width, is_focused)
    local type_info = comment_types[comment.type]
    if not type_info then
        return {}
    end

    local header
    if comment.original_line_end and comment.original_line then
        header = string.format(
            " %s %s L%d-%d ",
            type_info.icon,
            type_info.label,
            comment.original_line,
            comment.original_line_end
        )
    else
        header = string.format(" %s %s ", type_info.icon, type_info.label)
    end
    local header_width = vim.api.nvim_strwidth(header)

    local max_text_width = max_box_width and (max_box_width - 2) or nil
    local text_lines = wrap_text(comment.text, max_text_width or 9999)

    local max_line_width = 0
    for _, line in ipairs(text_lines) do
        max_line_width = math.max(max_line_width, vim.api.nvim_strwidth(line))
    end
    local box_width = math.max(header_width, max_line_width + 2)
    if max_box_width then
        box_width = math.min(box_width, max_box_width)
    end

    local border_hl = is_focused and type_info.border_focus_hl or "ReviewCommentBorder"
    local header_padding = string.rep(" ", math.max(0, box_width - header_width))

    local virt_lines = {
        {
            { "  ╭", border_hl },
            { string.rep("─", box_width), border_hl },
            { "╮", border_hl },
        },
        {
            { "  │", border_hl },
            { header .. header_padding, type_info.highlight },
            { "│", border_hl },
        },
    }

    for _, line in ipairs(text_lines) do
        local text_content = " " .. line .. " "
        local text_width = vim.api.nvim_strwidth(text_content)
        local text_padding = string.rep(" ", math.max(0, box_width - text_width))
        table.insert(virt_lines, {
            { "  │", border_hl },
            { text_content .. text_padding, "ReviewCommentText" },
            { "│", border_hl },
        })
    end

    table.insert(virt_lines, {
        { "  ╰", border_hl },
        { string.rep("─", box_width), border_hl },
        { "╯", border_hl },
    })

    return virt_lines
end

---Get available max box width for comments in the current diff window
---@return number|nil
---@param winid number|nil
---@return number|nil
local function max_box_width_for(winid)
    if winid and vim.api.nvim_win_is_valid(winid) then
        local win_width = vim.api.nvim_win_get_width(winid)
        local win_info = vim.fn.getwininfo(winid)
        local text_off = win_info[1] and win_info[1].textoff or 0
        return win_width - text_off - 4
    end
    return nil
end

local function get_comment_max_box_width()
    return max_box_width_for(M.current and M.current.winid)
end

---Build the virt_lines comment box for a comment shown in the given window
---@param comment table
---@param winid number|nil
---@return table[] virt_lines
function M.comment_box_lines(comment, winid)
    return build_comment_virt_lines(comment, max_box_width_for(winid), false)
end

local function render_comments(bufnr, file)
    local t0 = vim.uv.hrtime()
    vim.api.nvim_buf_clear_namespace(bufnr, ns_comments, 0, -1)

    local cur_render_lines = M.current and M.current.bufnr == bufnr and M.current.render_lines or nil

    -- File-buffer comments outside the diff have no row here; drawing them at comment.line would mislabel a line
    local comments = {}
    drawn_file_comment_ids = {}
    for _, comment in ipairs(state.get_comments_for_file(file)) do
        if comment.origin == "file" then
            local row = cur_render_lines
                and diff_parser.find_display_row(cur_render_lines, comment.original_line, comment.side)
            if row then
                comment.line = row
                drawn_file_comment_ids[comment.id] = true
                table.insert(comments, comment)
            end
        else
            if cur_render_lines then
                comment.line = display_row_for(comment, cur_render_lines)
            end
            table.insert(comments, comment)
        end
    end

    local max_box_width = get_comment_max_box_width()

    -- Rebuild the commented lines cache
    commented_lines_cache = {}
    for _, comment in ipairs(comments) do
        commented_lines_cache[comment.line - 1] = true
    end

    for _, comment in ipairs(comments) do
        local type_info = comment_types[comment.type]
        if type_info then
            local is_focused = comment.line - 1 == focused_comment_line
            local virt_lines = build_comment_virt_lines(comment, max_box_width, is_focused)

            pcall(function()
                vim.api.nvim_buf_set_extmark(bufnr, ns_comments, comment.line - 1, 0, {
                    virt_lines = virt_lines,
                    virt_lines_above = true,
                })

                vim.api.nvim_buf_set_extmark(bufnr, ns_comments, comment.line - 1, 0, {
                    sign_text = type_info.icon,
                    sign_hl_group = type_info.highlight,
                })

                -- Range bar: place ▎ sign on each line in the range
                if comment.original_line_end and cur_render_lines then
                    local end_row = nil
                    local want_old_end = comment.side_end == "old"
                    for index, line in ipairs(cur_render_lines) do
                        local is_old = line.type == "delete"
                        if is_old == want_old_end then
                            local source = line.source_line or (is_old and line.old_line or line.new_line)
                            if source == comment.original_line_end then
                                end_row = index
                                break
                            end
                        end
                    end
                    if end_row then
                        local start_row = comment.line
                        for row = start_row, end_row do
                            vim.api.nvim_buf_set_extmark(bufnr, ns_comments, row - 1, 0, {
                                sign_text = "▎",
                                sign_hl_group = type_info.range_hl,
                            })
                        end
                    end
                end
            end)
        end
    end
    require("review.ui.file_comments").render_all()
    local elapsed_ms = (vim.uv.hrtime() - t0) / 1e6
    log.debug("diff_view: render_comments took ", string.format("%.2fms", elapsed_ms), " comments=", #comments)
end
---Falls back to render_comments if extmarks cannot be patched.
---@param bufnr number
---@param file string
---@param old_focus number|nil previous focused line (0-indexed)
---@param new_focus number|nil new focused line (0-indexed)
local function update_comment_focus(bufnr, file, old_focus, new_focus)
    local comments = state.get_comments_for_file(file)
    if #comments == 0 then
        return
    end

    local max_box_width = get_comment_max_box_width()

    -- Find the comments that need updating
    local lines_to_update = {}
    if old_focus then
        lines_to_update[old_focus] = true
    end
    if new_focus then
        lines_to_update[new_focus] = true
    end

    for _, comment in ipairs(comments) do
        local zero_line = comment.line - 1
        if lines_to_update[zero_line] and (comment.origin ~= "file" or drawn_file_comment_ids[comment.id]) then
            local type_info = comment_types[comment.type]
            if type_info then
                local is_focused = zero_line == new_focus
                local virt_lines = build_comment_virt_lines(comment, max_box_width, is_focused)

                -- Delete existing extmarks on this line and re-set them
                local existing = vim.api.nvim_buf_get_extmarks(
                    bufnr,
                    ns_comments,
                    { zero_line, 0 },
                    { zero_line, 0 },
                    {}
                )
                for _, mark in ipairs(existing) do
                    vim.api.nvim_buf_del_extmark(bufnr, ns_comments, mark[1])
                end

                pcall(function()
                    vim.api.nvim_buf_set_extmark(bufnr, ns_comments, zero_line, 0, {
                        virt_lines = virt_lines,
                        virt_lines_above = true,
                    })

                    vim.api.nvim_buf_set_extmark(bufnr, ns_comments, zero_line, 0, {
                        sign_text = type_info.icon,
                        sign_hl_group = type_info.highlight,
                    })

                    -- Re-add range bar sign on the anchor line if this is a range comment
                    if comment.original_line_end then
                        vim.api.nvim_buf_set_extmark(bufnr, ns_comments, zero_line, 0, {
                            sign_text = "▎",
                            sign_hl_group = type_info.range_hl,
                        })
                    end
                end)
            end
        end
    end
end

---Get the source line for current cursor position
---@return number|nil line, string|nil side
local function get_current_source_line()
    if not M.current or not M.current.render_lines then
        return nil, nil
    end

    local cursor = vim.api.nvim_win_get_cursor(0)
    local line_num = cursor[1]

    return diff_parser.get_source_line(line_num, M.current.render_lines)
end

---Close the review and open the real file at the line under the cursor
local function jump_to_file()
    if not M.current or not M.current.file then
        vim.notify("No file to open", vim.log.levels.WARN)
        return
    end

    local cursor = vim.api.nvim_win_get_cursor(0)
    local cursor_row = cursor[1]
    local source_line, side = get_current_source_line()

    local target
    if side == "new" and source_line then
        target = source_line
    else
        target = diff_parser.resolve_new_side_line(M.current.render_lines, cursor_row)
    end

    local abs = git.get_root() .. "/" .. M.current.file

    -- Remember where we jumped from so reopening the review returns here.
    -- Prefer the cursor's source line; fall back to the computed jump target.
    M.pending_reopen = {
        file = M.current.file,
        source_line = source_line or target,
    }

    require("review.ui").close()

    vim.cmd("edit " .. vim.fn.fnameescape(abs))

    pcall(vim.api.nvim_win_set_cursor, 0, { math.min(target, vim.api.nvim_buf_line_count(0)), 0 })
end

---Jump between change blocks in inline mode, where deleted lines have no rows of their own
---@param direction 1|-1
---@return boolean handled
local function goto_inline_change(direction)
    if not M.current or not M.current.inline then
        return false
    end
    local cursor = vim.api.nvim_win_get_cursor(0)[1]
    local target = inline.next_change(M.current.inline.change_rows, cursor, direction)
    if target then
        vim.api.nvim_win_set_cursor(0, { target, 0 })
    end
    return true
end

---Navigate to next change (add/delete block)
local function goto_next_hunk()
    if goto_inline_change(1) then
        return
    end
    if not M.current or not M.current.render_lines then
        return
    end

    local cursor = vim.api.nvim_win_get_cursor(0)
    local current_line = cursor[1]
    local lines = M.split_state and M.split_state.new_lines or M.current.render_lines

    -- Find next line that starts a change block (after context)
    local in_change = lines[current_line]
        and (lines[current_line].type == "add" or lines[current_line].type == "delete")

    for i = current_line + 1, #lines do
        local line = lines[i]
        local is_change = line.type == "add" or line.type == "delete"

        if is_change and not in_change then
            vim.api.nvim_win_set_cursor(0, { i, 0 })
            return
        end
        in_change = is_change
    end

    -- Wrap to beginning
    in_change = false
    for i, line in ipairs(lines) do
        local is_change = line.type == "add" or line.type == "delete"
        if is_change and not in_change then
            vim.api.nvim_win_set_cursor(0, { i, 0 })
            return
        end
        in_change = is_change
    end
end

---Navigate to previous change (add/delete block)
local function goto_prev_hunk()
    if goto_inline_change(-1) then
        return
    end
    if not M.current or not M.current.render_lines then
        return
    end

    local cursor = vim.api.nvim_win_get_cursor(0)
    local current_line = cursor[1]
    local lines = M.split_state and M.split_state.new_lines or M.current.render_lines

    -- Find the start of previous change block
    local found_start = nil

    -- First, skip back through current change block if we're in one
    local i = current_line - 1
    while i >= 1 and (lines[i].type == "add" or lines[i].type == "delete") do
        i = i - 1
    end

    -- Now find previous change block
    local in_change = false
    for j = i, 1, -1 do
        local line = lines[j]
        local is_change = line.type == "add" or line.type == "delete"

        if is_change then
            found_start = j
            in_change = true
        elseif in_change then
            -- We found start of a change block
            break
        end
    end

    if found_start then
        vim.api.nvim_win_set_cursor(0, { found_start, 0 })
        return
    end

    -- Wrap to end
    in_change = false
    for j = #lines, 1, -1 do
        local line = lines[j]
        local is_change = line.type == "add" or line.type == "delete"

        if is_change then
            found_start = j
            in_change = true
        elseif in_change then
            break
        end
    end

    if found_start then
        vim.api.nvim_win_set_cursor(0, { found_start, 0 })
    end
end

---Get the current file's index in the changed files list
---@return number|nil current_idx, string[] files
local function get_current_file_index()
    local files = git.get_changed_files(state.state.base, state.state.base_end)
    if #files == 0 then
        return nil, files
    end

    for i, f in ipairs(files) do
        if f == state.state.current_file then
            return i, files
        end
    end
    return nil, files
end

---Navigate to next file
---With no file shown yet (welcome screen), the next file is the first one and the previous is the last
---@param step number 1 for next, -1 for previous
local function goto_file(step)
    local current_idx, files = get_current_file_index()
    local target_idx = ui_util.step_file_index(current_idx, #files, step)
    if not target_idx then
        return
    end
    require("review.ui").show_diff(files[target_idx])
end

local function goto_next_file()
    goto_file(1)
end

---Navigate to previous file
local function goto_prev_file()
    goto_file(-1)
end

---Open the floating comment input below the cursor (Tab cycles type, <C-t> picks a template)
---@param opts { on_submit: fun(comment_type: string, text: string), on_close: fun()|nil }
function M.open_comment_input(opts)
    local original_winid = vim.api.nvim_get_current_win()
    local original_cursor = vim.api.nvim_win_get_cursor(original_winid)

    -- Create floating input window
    local type_info = comment_types[comment_type_order[1]]
    local input_buf = ui_util.create_comment_input_buffer()

    local win_width = 60
    local win_opts = {
        relative = "cursor",
        row = 1,
        col = 0,
        width = win_width,
        height = 5,
        style = "minimal",
        border = { "┏", "━", "┓", "┃", "┛", "━", "┗", "┃" },
        title = " " .. type_info.icon .. " " .. type_info.label .. " ",
        title_pos = "left",
    }

    local input_win = vim.api.nvim_open_win(input_buf, true, win_opts)

    ui_util.disable_cmp_for_buffer()

    vim.api.nvim_set_option_value(
        "winhighlight",
        "FloatBorder:" .. type_info.border_hl .. ",FloatTitle:" .. type_info.title_hl,
        { win = input_win }
    )
    vim.api.nvim_set_option_value("wrap", true, { win = input_win })
    vim.api.nvim_set_option_value("linebreak", true, { win = input_win })

    local get_current_type = ui_util.setup_comment_type_cycling(input_buf, input_win, comment_types, comment_type_order)

    local function close_input()
        if vim.api.nvim_win_is_valid(input_win) then
            vim.api.nvim_win_close(input_win, true)
        end
        if vim.api.nvim_buf_is_valid(input_buf) then
            vim.api.nvim_buf_delete(input_buf, { force = true })
        end
        if vim.api.nvim_win_is_valid(original_winid) then
            vim.api.nvim_set_current_win(original_winid)
            local restore_buf = vim.api.nvim_win_get_buf(original_winid)
            local max_row = vim.api.nvim_buf_line_count(restore_buf)
            pcall(vim.api.nvim_win_set_cursor, original_winid, {
                math.min(original_cursor[1], max_row),
                original_cursor[2],
            })
        end
        if opts.on_close then
            opts.on_close()
        end
    end

    local function submit()
        local lines = vim.api.nvim_buf_get_lines(input_buf, 0, -1, false)

        while #lines > 0 and lines[#lines]:match("^%s*$") do
            table.remove(lines)
        end

        vim.cmd("stopinsert")

        local text = table.concat(lines, "\n")
        local comment_type = get_current_type()

        close_input()

        if text ~= "" then
            opts.on_submit(comment_type, text)
        end
    end

    local function cancel()
        vim.cmd("stopinsert")
        close_input()
    end

    vim.keymap.set("i", "<CR>", submit, { buffer = input_buf, nowait = true })
    vim.keymap.set("n", "<CR>", submit, { buffer = input_buf, nowait = true })
    vim.keymap.set("i", "<Esc>", cancel, { buffer = input_buf, nowait = true })
    vim.keymap.set("n", "<Esc>", cancel, { buffer = input_buf, nowait = true })
    vim.keymap.set("i", "<C-c>", cancel, { buffer = input_buf, nowait = true })
    vim.keymap.set("i", "<S-CR>", "<CR>", { buffer = input_buf, nowait = true })

    -- Template picker with Ctrl-T
    vim.keymap.set("i", "<C-t>", function()
        local cfg = require("review.config").get()
        local templates = cfg.templates
        if not templates or #templates == 0 then
            return
        end

        local picker_lines = {}
        for _, template in ipairs(templates) do
            table.insert(picker_lines, string.format("  %s  %s", template.key, template.label))
        end

        local picker_width = 30
        for _, line in ipairs(picker_lines) do
            picker_width = math.max(picker_width, vim.api.nvim_strwidth(line) + 4)
        end

        local picker_buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(picker_buf, 0, -1, false, picker_lines)

        for line_idx, _ in ipairs(templates) do
            vim.api.nvim_buf_add_highlight(picker_buf, -1, "ReviewTemplateKey", line_idx - 1, 2, 3)
            vim.api.nvim_buf_add_highlight(picker_buf, -1, "ReviewTemplateLabel", line_idx - 1, 5, -1)
        end

        local picker_win = vim.api.nvim_open_win(picker_buf, true, {
            relative = "cursor",
            row = 1,
            col = 0,
            width = picker_width,
            height = #picker_lines,
            style = "minimal",
            border = "rounded",
            title = " Templates ",
            title_pos = "center",
        })

        vim.api.nvim_set_option_value(
            "winhighlight",
            "FloatBorder:ReviewTemplateBorder,FloatTitle:ReviewTemplateTitle",
            { win = picker_win }
        )

        local function close_picker()
            if vim.api.nvim_win_is_valid(picker_win) then
                vim.api.nvim_win_close(picker_win, true)
            end
            if vim.api.nvim_buf_is_valid(picker_buf) then
                vim.api.nvim_buf_delete(picker_buf, { force = true })
            end
            if vim.api.nvim_win_is_valid(input_win) then
                vim.api.nvim_set_current_win(input_win)
                vim.cmd("startinsert!")
            end
        end

        local function apply_template(template)
            close_picker()
            if vim.api.nvim_buf_is_valid(input_buf) then
                vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, { template.text })
                if template.text:match(": $") then
                    vim.api.nvim_win_set_cursor(input_win, { 1, #template.text })
                else
                    submit()
                end
            end
        end

        for _, template in ipairs(templates) do
            vim.keymap.set("n", template.key, function()
                apply_template(template)
            end, { buffer = picker_buf, nowait = true })
        end

        vim.keymap.set("n", "<Esc>", close_picker, { buffer = picker_buf, nowait = true })
        vim.keymap.set("n", "q", close_picker, { buffer = picker_buf, nowait = true })
        vim.keymap.set("n", "<C-t>", close_picker, { buffer = picker_buf, nowait = true })
    end, { buffer = input_buf, nowait = true })

    -- Start in insert mode
    vim.cmd("startinsert")
end

---Add comment with inline input (Tab to cycle type)
local function add_comment()
    if not M.current or not M.current.file then
        return
    end

    local line_num = vim.api.nvim_win_get_cursor(0)[1]

    if M.split_state then
        local new_line = M.split_state.new_lines[line_num]
        if new_line and new_line.type == "padding" then
            vim.notify("Cannot comment on this line", vim.log.levels.WARN)
            return
        end
    end

    local source_line, source_side = get_current_source_line()
    local original_line = source_line or line_num
    local file = M.current.file
    local bufnr = M.current.bufnr

    -- Temporarily disable scrollbind/cursorbind in split mode to prevent scroll jump
    local split_windows = {}
    if M.split_state then
        if layout.current and layout.current.diff_view_old and layout.current.diff_view_new then
            local old_win = layout.current.diff_view_old.winid
            local new_win = layout.current.diff_view_new.winid
            for _, winid in ipairs({ old_win, new_win }) do
                if vim.api.nvim_win_is_valid(winid) then
                    table.insert(split_windows, winid)
                    vim.api.nvim_set_option_value("scrollbind", false, { win = winid })
                    vim.api.nvim_set_option_value("cursorbind", false, { win = winid })
                end
            end
        end
    end

    M.open_comment_input({
        on_submit = function(comment_type, text)
            state.add_comment(file, line_num, comment_type, text, original_line, source_side)
            render_comments(bufnr, file)
            require("review.ui.comment_list").refresh()
        end,
        on_close = function()
            for _, winid in ipairs(split_windows) do
                if vim.api.nvim_win_is_valid(winid) then
                    vim.api.nvim_set_option_value("scrollbind", true, { win = winid })
                    vim.api.nvim_set_option_value("cursorbind", true, { win = winid })
                end
            end
            if #split_windows > 0 then
                vim.cmd("syncbind")
            end
        end,
    })
end

---Add comment anchored to a visual selection range
local function add_comment_range()
    if not M.current or not M.current.file then
        return
    end

    -- Capture visual selection before exiting visual mode
    local start_line = vim.fn.line("v")
    local end_line = vim.fn.line(".")
    if start_line > end_line then
        start_line, end_line = end_line, start_line
    end

    -- Exit visual mode
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)

    local render_lines = M.current.render_lines
    if not render_lines then
        return
    end

    -- Map start and end display rows to source lines
    local source_start, side_start = diff_parser.get_source_line(start_line, render_lines)
    local source_end, side_end_val = diff_parser.get_source_line(end_line, render_lines)

    if not source_start then
        vim.notify("Cannot comment on this line", vim.log.levels.WARN)
        return
    end
    if not source_end then
        source_end = source_start
        side_end_val = side_start
    end

    local original_winid = vim.api.nvim_get_current_win()
    local original_cursor = vim.api.nvim_win_get_cursor(original_winid)
    local file = M.current.file
    local bufnr = M.current.bufnr

    -- Temporarily disable scrollbind/cursorbind in split mode
    local split_windows = {}
    if M.split_state then
        if layout.current and layout.current.diff_view_old and layout.current.diff_view_new then
            local old_win = layout.current.diff_view_old.winid
            local new_win = layout.current.diff_view_new.winid
            for _, winid in ipairs({ old_win, new_win }) do
                if vim.api.nvim_win_is_valid(winid) then
                    table.insert(split_windows, winid)
                    vim.api.nvim_set_option_value("scrollbind", false, { win = winid })
                    vim.api.nvim_set_option_value("cursorbind", false, { win = winid })
                end
            end
        end
    end

    -- Create floating input window
    local type_info = comment_types[comment_type_order[1]]
    local input_buf = ui_util.create_comment_input_buffer()

    local range_label = source_start .. "-" .. source_end
    local win_width = 60
    local win_opts = {
        relative = "cursor",
        row = 1,
        col = 0,
        width = win_width,
        height = 5,
        style = "minimal",
        border = { "┏", "━", "┓", "┃", "┛", "━", "┗", "┃" },
        title = " " .. type_info.icon .. " " .. type_info.label .. " L" .. range_label .. " ",
        title_pos = "left",
    }

    local input_win = vim.api.nvim_open_win(input_buf, true, win_opts)

    ui_util.disable_cmp_for_buffer()

    vim.api.nvim_set_option_value(
        "winhighlight",
        "FloatBorder:" .. type_info.border_hl .. ",FloatTitle:" .. type_info.title_hl,
        { win = input_win }
    )
    vim.api.nvim_set_option_value("wrap", true, { win = input_win })
    vim.api.nvim_set_option_value("linebreak", true, { win = input_win })

    local get_current_type = ui_util.setup_comment_type_cycling(input_buf, input_win, comment_types, comment_type_order)

    local function close_input()
        if vim.api.nvim_win_is_valid(input_win) then
            vim.api.nvim_win_close(input_win, true)
        end
        if vim.api.nvim_buf_is_valid(input_buf) then
            vim.api.nvim_buf_delete(input_buf, { force = true })
        end
        if vim.api.nvim_win_is_valid(original_winid) then
            vim.api.nvim_set_current_win(original_winid)
            local restore_buf = vim.api.nvim_win_get_buf(original_winid)
            local max_row = vim.api.nvim_buf_line_count(restore_buf)
            pcall(vim.api.nvim_win_set_cursor, original_winid, {
                math.min(original_cursor[1], max_row),
                original_cursor[2],
            })
        end
        for _, winid in ipairs(split_windows) do
            if vim.api.nvim_win_is_valid(winid) then
                vim.api.nvim_set_option_value("scrollbind", true, { win = winid })
                vim.api.nvim_set_option_value("cursorbind", true, { win = winid })
            end
        end
        if #split_windows > 0 then
            vim.cmd("syncbind")
        end
    end

    local function submit()
        local lines = vim.api.nvim_buf_get_lines(input_buf, 0, -1, false)

        while #lines > 0 and lines[#lines]:match("^%s*$") do
            table.remove(lines)
        end

        vim.cmd("stopinsert")

        local text = table.concat(lines, "\n")
        if text ~= "" then
            state.add_comment(
                file,
                end_line,
                get_current_type(),
                text,
                source_start,
                side_start,
                source_end,
                side_end_val
            )
        end

        close_input()

        if text ~= "" then
            render_comments(bufnr, file)
            require("review.ui.comment_list").refresh()
        end
    end

    local function cancel()
        vim.cmd("stopinsert")
        close_input()
    end

    vim.keymap.set("i", "<CR>", submit, { buffer = input_buf, nowait = true })
    vim.keymap.set("n", "<CR>", submit, { buffer = input_buf, nowait = true })
    vim.keymap.set("i", "<Esc>", cancel, { buffer = input_buf, nowait = true })
    vim.keymap.set("n", "<Esc>", cancel, { buffer = input_buf, nowait = true })
    vim.keymap.set("i", "<C-c>", cancel, { buffer = input_buf, nowait = true })
    vim.keymap.set("i", "<S-CR>", "<CR>", { buffer = input_buf, nowait = true })

    -- Template picker with Ctrl-T
    vim.keymap.set("i", "<C-t>", function()
        local cfg = require("review.config").get()
        local templates = cfg.templates
        if not templates or #templates == 0 then
            return
        end

        local picker_lines = {}
        for _, tmpl in ipairs(templates) do
            table.insert(picker_lines, string.format(" %s  %s", tmpl.key, tmpl.label))
        end

        local picker_buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(picker_buf, 0, -1, false, picker_lines)
        vim.api.nvim_set_option_value("modifiable", false, { buf = picker_buf })
        vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = picker_buf })

        local picker_width = 0
        for _, pl in ipairs(picker_lines) do
            picker_width = math.max(picker_width, vim.fn.strdisplaywidth(pl))
        end
        picker_width = picker_width + 4

        local picker_win = vim.api.nvim_open_win(picker_buf, true, {
            relative = "win",
            win = input_win,
            row = -#picker_lines - 2,
            col = 0,
            width = picker_width,
            height = #picker_lines,
            style = "minimal",
            border = "rounded",
            title = " Templates ",
            title_pos = "left",
        })

        vim.api.nvim_set_option_value(
            "winhighlight",
            "NormalFloat:Normal,FloatBorder:ReviewFloatBorder,FloatTitle:ReviewFloatTitle",
            { win = picker_win }
        )

        local function close_picker()
            if vim.api.nvim_win_is_valid(picker_win) then
                vim.api.nvim_win_close(picker_win, true)
            end
            if vim.api.nvim_win_is_valid(input_win) then
                vim.api.nvim_set_current_win(input_win)
                vim.cmd("startinsert!")
            end
        end

        vim.keymap.set("n", "<Esc>", close_picker, { buffer = picker_buf, nowait = true })
        vim.keymap.set("n", "q", close_picker, { buffer = picker_buf, nowait = true })
        vim.keymap.set("n", "<C-t>", close_picker, { buffer = picker_buf, nowait = true })

        for _, tmpl in ipairs(templates) do
            vim.keymap.set("n", tmpl.key, function()
                if vim.api.nvim_win_is_valid(picker_win) then
                    vim.api.nvim_win_close(picker_win, true)
                end
                if vim.api.nvim_win_is_valid(input_win) then
                    vim.api.nvim_set_current_win(input_win)
                end
                vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, { tmpl.text })
                if tmpl.text:match(": $") then
                    vim.api.nvim_win_set_cursor(input_win, { 1, #tmpl.text })
                    vim.cmd("startinsert!")
                else
                    submit()
                end
            end, { buffer = picker_buf, nowait = true })
        end
    end, { buffer = input_buf, nowait = true })

    vim.cmd("startinsert")
end

---Delete comment at current line
local function delete_comment()
    if not M.current then
        return
    end

    local cursor = vim.api.nvim_win_get_cursor(0)
    local line_num = cursor[1]

    local comment = state.get_comment_at_line(M.current.file, line_num)
    if comment then
        state.remove_comment(M.current.file, comment.id)
        render_comments(M.current.bufnr, M.current.file)
        require("review.ui.comment_list").refresh()
        vim.notify("Comment deleted", vim.log.levels.INFO)
    else
        vim.notify("No comment at this line", vim.log.levels.WARN)
    end
end

---Open the edit popup for a given comment object
---@param comment ReviewComment
local function open_edit_popup(comment)
    if not M.current then
        return
    end

    local original_winid = vim.api.nvim_get_current_win()
    local original_cursor = vim.api.nvim_win_get_cursor(original_winid)
    local file = comment.file
    local bufnr = M.current.bufnr

    -- Temporarily disable scrollbind/cursorbind in split mode to prevent scroll jump
    local split_windows = {}
    if M.split_state then
        if layout.current and layout.current.diff_view_old and layout.current.diff_view_new then
            local old_win = layout.current.diff_view_old.winid
            local new_win = layout.current.diff_view_new.winid
            for _, winid in ipairs({ old_win, new_win }) do
                if vim.api.nvim_win_is_valid(winid) then
                    table.insert(split_windows, winid)
                    vim.api.nvim_set_option_value("scrollbind", false, { win = winid })
                    vim.api.nvim_set_option_value("cursorbind", false, { win = winid })
                end
            end
        end
    end

    -- Create floating input window with existing type
    local type_info = comment_types[comment.type]
    local input_buf = ui_util.create_comment_input_buffer()

    local win_width = 60
    local win_opts = {
        relative = "cursor",
        row = 1,
        col = 0,
        width = win_width,
        height = 5,
        style = "minimal",
        border = { "┏", "━", "┓", "┃", "┛", "━", "┗", "┃" },
        title = " " .. type_info.icon .. " " .. type_info.label .. " ",
        title_pos = "left",
    }

    local input_win = vim.api.nvim_open_win(input_buf, true, win_opts)

    ui_util.disable_cmp_for_buffer()

    vim.api.nvim_set_option_value(
        "winhighlight",
        "FloatBorder:" .. type_info.border_hl .. ",FloatTitle:" .. type_info.title_hl,
        { win = input_win }
    )
    vim.api.nvim_set_option_value("wrap", true, { win = input_win })
    vim.api.nvim_set_option_value("linebreak", true, { win = input_win })

    -- Pre-fill with existing text
    local existing_lines = vim.split(comment.text, "\n")
    vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, existing_lines)

    local get_current_type =
        ui_util.setup_comment_type_cycling(input_buf, input_win, comment_types, comment_type_order, comment.type)

    local function close_input()
        if vim.api.nvim_win_is_valid(input_win) then
            vim.api.nvim_win_close(input_win, true)
        end
        if vim.api.nvim_buf_is_valid(input_buf) then
            vim.api.nvim_buf_delete(input_buf, { force = true })
        end
        if vim.api.nvim_win_is_valid(original_winid) then
            vim.api.nvim_set_current_win(original_winid)
            local restore_buf = vim.api.nvim_win_get_buf(original_winid)
            local max_row = vim.api.nvim_buf_line_count(restore_buf)
            pcall(vim.api.nvim_win_set_cursor, original_winid, {
                math.min(original_cursor[1], max_row),
                original_cursor[2],
            })
        end
        for _, winid in ipairs(split_windows) do
            if vim.api.nvim_win_is_valid(winid) then
                vim.api.nvim_set_option_value("scrollbind", true, { win = winid })
                vim.api.nvim_set_option_value("cursorbind", true, { win = winid })
            end
        end
        if #split_windows > 0 then
            vim.cmd("syncbind")
        end
    end

    local function submit()
        local lines = vim.api.nvim_buf_get_lines(input_buf, 0, -1, false)

        while #lines > 0 and lines[#lines]:match("^%s*$") do
            table.remove(lines)
        end

        vim.cmd("stopinsert")

        local text = table.concat(lines, "\n")
        if text == "" then
            -- Empty submission deletes the comment
            state.remove_comment(file, comment.id)
            vim.notify("Comment deleted", vim.log.levels.INFO)
        else
            state.update_comment(file, comment.id, get_current_type(), text)
        end

        close_input()
        render_comments(bufnr, file)
        require("review.ui.comment_list").refresh()
    end

    local function cancel()
        vim.cmd("stopinsert")
        close_input()
    end

    vim.keymap.set("i", "<CR>", submit, { buffer = input_buf, nowait = true })
    vim.keymap.set("n", "<CR>", submit, { buffer = input_buf, nowait = true })
    vim.keymap.set("i", "<Esc>", cancel, { buffer = input_buf, nowait = true })
    vim.keymap.set("n", "<Esc>", cancel, { buffer = input_buf, nowait = true })
    vim.keymap.set("i", "<C-c>", cancel, { buffer = input_buf, nowait = true })
    vim.keymap.set("i", "<S-CR>", "<CR>", { buffer = input_buf, nowait = true })

    -- Template picker with Ctrl-T
    vim.keymap.set("i", "<C-t>", function()
        local cfg = require("review.config").get()
        local templates = cfg.templates
        if not templates or #templates == 0 then
            return
        end

        local picker_lines = {}
        for _, template in ipairs(templates) do
            table.insert(picker_lines, string.format("  %s  %s", template.key, template.label))
        end

        local picker_width = 30
        for _, line in ipairs(picker_lines) do
            picker_width = math.max(picker_width, vim.api.nvim_strwidth(line) + 4)
        end

        local picker_buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(picker_buf, 0, -1, false, picker_lines)

        for line_idx, _ in ipairs(templates) do
            vim.api.nvim_buf_add_highlight(picker_buf, -1, "ReviewTemplateKey", line_idx - 1, 2, 3)
            vim.api.nvim_buf_add_highlight(picker_buf, -1, "ReviewTemplateLabel", line_idx - 1, 5, -1)
        end

        local picker_win = vim.api.nvim_open_win(picker_buf, true, {
            relative = "cursor",
            row = 1,
            col = 0,
            width = picker_width,
            height = #picker_lines,
            style = "minimal",
            border = "rounded",
            title = " Templates ",
            title_pos = "center",
        })

        vim.api.nvim_set_option_value(
            "winhighlight",
            "FloatBorder:ReviewTemplateBorder,FloatTitle:ReviewTemplateTitle",
            { win = picker_win }
        )

        local function close_picker()
            if vim.api.nvim_win_is_valid(picker_win) then
                vim.api.nvim_win_close(picker_win, true)
            end
            if vim.api.nvim_buf_is_valid(picker_buf) then
                vim.api.nvim_buf_delete(picker_buf, { force = true })
            end
            if vim.api.nvim_win_is_valid(input_win) then
                vim.api.nvim_set_current_win(input_win)
                vim.cmd("startinsert!")
            end
        end

        local function apply_template(template)
            close_picker()
            if vim.api.nvim_buf_is_valid(input_buf) then
                vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, { template.text })
                if template.text:match(": $") then
                    vim.api.nvim_win_set_cursor(input_win, { 1, #template.text })
                else
                    submit()
                end
            end
        end

        for _, template in ipairs(templates) do
            vim.keymap.set("n", template.key, function()
                apply_template(template)
            end, { buffer = picker_buf, nowait = true })
        end

        vim.keymap.set("n", "<Esc>", close_picker, { buffer = picker_buf, nowait = true })
        vim.keymap.set("n", "q", close_picker, { buffer = picker_buf, nowait = true })
        vim.keymap.set("n", "<C-t>", close_picker, { buffer = picker_buf, nowait = true })
    end, { buffer = input_buf, nowait = true })

    -- Start in insert mode at end of text
    vim.cmd("startinsert!")
end

---Edit comment at current cursor line in the diff pane
local function edit_comment()
    if not M.current or not M.current.file then
        return
    end

    local cursor = vim.api.nvim_win_get_cursor(0)
    local line_num = cursor[1]

    local comment = state.get_comment_at_line(M.current.file, line_num)
    if not comment then
        vim.notify("No comment at this line", vim.log.levels.WARN)
        return
    end

    open_edit_popup(comment)
end

---Edit a specific comment (called from Comments panel callback)
---@param comment ReviewComment
function M.edit_comment_at(comment)
    if not M.current then
        return
    end

    -- Position cursor at the comment's line
    local diff_win = layout.get_diff_view()
    if diff_win and diff_win.winid and vim.api.nvim_win_is_valid(diff_win.winid) then
        vim.api.nvim_set_current_win(diff_win.winid)
        local max_row = vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(diff_win.winid))
        if comment.line <= max_row then
            pcall(vim.api.nvim_win_set_cursor, diff_win.winid, { comment.line, 0 })
        end
    end

    open_edit_popup(comment)
end

---@type {lhs: string, desc: string, group: string}[]
local registered_keymaps = {}

---Show help popup
local function show_help()
    local help = require("review.ui.help")
    help.show("Diff View", registered_keymaps)
end

---Setup keymaps for diff view
---@param bufnr number
---@param callbacks table
---@param old_bufnr number|nil
---Move focus to the Files panel, re-showing the sidebar if it was hidden
local function focus_sidebar()
    if not layout.is_file_tree_visible() then
        layout.show_file_tree()
    end
    local file_tree_component = layout.get_file_tree()
    if file_tree_component and file_tree_component.winid and vim.api.nvim_win_is_valid(file_tree_component.winid) then
        vim.api.nvim_set_current_win(file_tree_component.winid)
    end
end

---Move focus from the split "new" pane to the "old" pane on its left
local function focus_left_of_new()
    local old_component = layout.get_diff_view_old()
    if old_component and vim.api.nvim_win_is_valid(old_component.winid) then
        vim.api.nvim_set_current_win(old_component.winid)
    end
end

---Copy all comments to the clipboard, send them to tmux, and clear them once the paste lands
function M.send_comments()
    local export = require("review.export.markdown")
    local function after_send()
        state.clear_comments()
        M.refresh_comments()
        require("review.ui.comment_list").refresh()
    end
    if state.state.gitlab_mode then
        local cfg = require("review.config").get()
        local branch = state.state.base_end or "unknown"
        local preamble = cfg.gitlab.preamble:gsub("{branch}", branch)
        local content = preamble .. export.generate()
        vim.fn.setreg("+", content)
        vim.fn.setreg("*", content)
        local comment_count = #state.get_all_comments()
        vim.notify(string.format("Exported %d comment(s) to clipboard [MR]", comment_count), vim.log.levels.INFO)
        export.to_tmux_raw(content, nil, after_send)
    else
        export.to_clipboard()
        export.to_tmux(nil, false, after_send)
    end
end

local function setup_keymaps(bufnr, callbacks, old_bufnr)
    registered_keymaps = {}

    local map = ui_util.create_buffer_mapper(bufnr, registered_keymaps)

    local function close_review()
        if callbacks.on_close then
            callbacks.on_close()
        end
    end

    local all_bufnrs = old_bufnr and { bufnr, old_bufnr } or { bufnr }

    map("c", add_comment, { desc = "Add comment", group = "Comments" }, { bufnr })
    vim.keymap.set("x", "c", add_comment_range, { buffer = bufnr, nowait = true, desc = "Add range comment" })
    map("cd", delete_comment, { desc = "Delete comment", group = "Comments" }, { bufnr })
    map("cs", function()
        if not M.current then
            return
        end
        local cursor = vim.api.nvim_win_get_cursor(0)
        local comment = state.get_comment_at_line(M.current.file, cursor[1])
        if comment then
            require("review.export.markdown").single_to_tmux(comment)
        else
            vim.notify("No comment at this line", vim.log.levels.WARN)
        end
    end, { desc = "Send comment to tmux", group = "Comments" }, { bufnr })
    map("cy", function()
        if not M.current then
            return
        end
        local cursor = vim.api.nvim_win_get_cursor(0)
        local comment = state.get_comment_at_line(M.current.file, cursor[1])
        if comment then
            local content = require("review.export.markdown").generate_single(comment)
            vim.fn.setreg("+", content)
            vim.fn.setreg("*", content)
            vim.notify("Comment copied to clipboard", vim.log.levels.INFO)
        else
            vim.notify("No comment at this line", vim.log.levels.WARN)
        end
    end, { desc = "Copy comment to clipboard", group = "Comments" }, { bufnr })
    map("ce", edit_comment, { desc = "Edit comment", group = "Comments" }, { bufnr })
    map("d", jump_to_file, { desc = "Open file at this line", group = "Navigation" }, { bufnr })
    map("X", function()
        local all = state.get_all_comments()
        if #all == 0 then
            vim.notify("No comments to clear", vim.log.levels.WARN)
            return
        end
        vim.ui.select({ "Yes", "No" }, { prompt = string.format("Clear all %d comment(s)?", #all) }, function(choice)
            if choice == "Yes" then
                for _, file_state in pairs(state.state.files) do
                    file_state.comments = {}
                end
                if M.current then
                    render_comments(M.current.bufnr, M.current.file)
                end
                require("review.ui.comment_list").refresh()
                vim.notify("All comments cleared", vim.log.levels.INFO)
            end
        end)
    end, { desc = "Clear all comments", group = "Comments" }, { bufnr })
    map("]c", goto_next_hunk, { desc = "Next hunk", group = "Navigation" }, all_bufnrs)
    map("[c", goto_prev_hunk, { desc = "Previous hunk", group = "Navigation" }, all_bufnrs)
    map("]f", goto_next_file, { desc = "Next file", group = "Navigation" }, all_bufnrs)
    map("[f", goto_prev_file, { desc = "Previous file", group = "Navigation" }, all_bufnrs)
    map("<leader>rf", function()
        require("review.ui.file_picker").open()
    end, { desc = "Pick a changed file", group = "Navigation" }, all_bufnrs)
    map("v", function()
        M.toggle_whole_file(callbacks)
    end, { desc = "Toggle hunks only / whole file", group = "View" }, all_bufnrs)
    map("s", function()
        M.toggle_split(callbacks)
    end, { desc = "Toggle side-by-side", group = "View" }, all_bufnrs)
    map("<C-b>", function()
        local ui = require("review.ui")
        ui.toggle_file_tree()
    end, { desc = "Toggle file tree", group = "View" }, all_bufnrs)
    map("}", function()
        state.state.diff_context = state.state.diff_context + 1
        local ui = require("review.ui")
        ui.show_diff(state.state.current_file)
    end, { desc = "Expand diff context", group = "View" }, all_bufnrs)
    map("{", function()
        state.state.diff_context = math.max(0, state.state.diff_context - 1)
        local ui = require("review.ui")
        ui.show_diff(state.state.current_file)
    end, { desc = "Shrink diff context", group = "View" }, all_bufnrs)
    vim.api.nvim_clear_autocmds({ group = focus_return_augroup })
    for _, target_bufnr in ipairs(all_bufnrs) do
        vim.api.nvim_create_autocmd("BufEnter", {
            group = focus_return_augroup,
            buffer = target_bufnr,
            callback = function()
                vim.api.nvim_create_autocmd("WinLeave", {
                    group = focus_return_augroup,
                    buffer = target_bufnr,
                    once = true,
                    callback = function()
                        vim.schedule(function()
                            local current_win = vim.api.nvim_get_current_win()
                            if layout.is_layout_window(current_win) then
                                return
                            end
                            local win_config = vim.api.nvim_win_get_config(current_win)
                            if win_config.relative and win_config.relative ~= "" then
                                return
                            end
                            local file_tree_component = layout.get_file_tree()
                            if not file_tree_component or not file_tree_component.winid then
                                return
                            end
                            local diff_view_component = layout.get_diff_view()
                            if current_win == (diff_view_component and diff_view_component.winid) then
                                return
                            end
                            if current_win == file_tree_component.winid then
                                return
                            end
                            if vim.api.nvim_win_is_valid(file_tree_component.winid) then
                                vim.api.nvim_set_current_win(file_tree_component.winid)
                            end
                        end)
                    end,
                })
            end,
        })
    end
    local passthrough = require("review.config").get().navigation.passthrough

    if old_bufnr then
        vim.keymap.set("n", "<C-l>", function()
            local new_component = layout.get_diff_view_new()
            if new_component and vim.api.nvim_win_is_valid(new_component.winid) then
                vim.api.nvim_set_current_win(new_component.winid)
            end
        end, { buffer = old_bufnr, nowait = true })
        vim.keymap.set("n", "<C-h>", focus_left_of_new, { buffer = bufnr, nowait = true })
        if not passthrough then
            vim.keymap.set("n", "<C-h>", "<Nop>", { buffer = old_bufnr, nowait = true })
            vim.keymap.set("n", "<C-l>", "<Nop>", { buffer = bufnr, nowait = true })
        end
    elseif not passthrough then
        vim.keymap.set("n", "<C-h>", "<Nop>", { buffer = bufnr, nowait = true })
        vim.keymap.set("n", "<C-l>", "<Nop>", { buffer = bufnr, nowait = true })
    else
        -- Drop the split-mode binding left on this buffer so a global <C-h> reaches it again
        pcall(vim.keymap.del, "n", "<C-h>", { buffer = bufnr })
    end

    for _, target_bufnr in ipairs(all_bufnrs) do
        vim.keymap.set("n", "<C-j>", focus_sidebar, { buffer = target_bufnr, nowait = true })
        if not passthrough then
            vim.keymap.set("n", "<C-k>", "<Nop>", { buffer = target_bufnr, nowait = true })
        end
    end
    map("<Esc>", function()
        if callbacks.on_escape then
            callbacks.on_escape()
        end
        local file_tree_component = layout.get_file_tree()
        if
            file_tree_component
            and file_tree_component.winid
            and vim.api.nvim_win_is_valid(file_tree_component.winid)
        then
            vim.api.nvim_set_current_win(file_tree_component.winid)
        end
    end, { nowait = true, desc = "Focus file tree", group = "Navigation" }, all_bufnrs)
    map("q", close_review, { nowait = true, desc = "Close review", group = "General" }, all_bufnrs)
    map("<leader>s", M.send_comments, { nowait = true, desc = "Copy & send to tmux", group = "General" }, all_bufnrs)
    map("<leader>rt", function()
        require("review.ui.tmux_picker").open()
    end, { desc = "Pick tmux target pane", group = "General" }, all_bufnrs)
    map("<leader>y", function()
        require("review").export()
    end, { nowait = true, desc = "Export comments to clipboard", group = "General" }, all_bufnrs)
    map("?", show_help, { desc = "Show help", group = "General" }, all_bufnrs)
    map("g?", show_help, { desc = "Show help", group = "General" }, all_bufnrs)
end

---Apply common window options to a diff view window
---@param winid number
---@param _bufnr number
local function apply_diff_view_win_options(winid, _bufnr)
    if not winid or not vim.api.nvim_win_is_valid(winid) then
        return
    end

    vim.api.nvim_set_option_value("spell", false, { win = winid })
    vim.api.nvim_set_option_value("list", false, { win = winid })

    local ext = state.state.current_file and vim.fn.fnamemodify(state.state.current_file, ":e") or ""
    local wrap = ext == "md" or ext == "txt"
    vim.api.nvim_set_option_value("wrap", wrap, { win = winid })
    vim.api.nvim_set_option_value("linebreak", wrap, { win = winid })
end

---Set up CursorMoved autocommand to highlight focused comment borders.
---Uses commented_lines_cache (rebuilt by render_comments) and a debounce timer
---so rapid cursor movement does not trigger per-line work.
---@param bufnrs number[] buffers to attach to
---@param comment_bufnr number buffer where comments are rendered
---@param file string
local function setup_comment_focus_autocmd(bufnrs, comment_bufnr, file)
    vim.api.nvim_clear_autocmds({ group = comment_focus_augroup })

    -- Stop any pending debounce from a previous file
    if focus_debounce_timer then
        focus_debounce_timer:stop()
        focus_debounce_timer:close()
        focus_debounce_timer = nil
    end
    focus_debounce_timer = vim.uv.new_timer()

    for _, target_bufnr in ipairs(bufnrs) do
        vim.api.nvim_create_autocmd("CursorMoved", {
            group = comment_focus_augroup,
            buffer = target_bufnr,
            callback = function()
                local t_entry = vim.uv.hrtime()
                local frame_ms = nil
                if last_cursor_moved_time then
                    frame_ms = (t_entry - last_cursor_moved_time) / 1e6
                end
                last_cursor_moved_time = t_entry

                if not vim.api.nvim_buf_is_valid(comment_bufnr) then
                    if focus_debounce_timer then
                        focus_debounce_timer:stop()
                        focus_debounce_timer:close()
                        focus_debounce_timer = nil
                    end
                    return true
                end

                -- Debounce: reset timer on each cursor move, fire after FOCUS_DEBOUNCE_MS idle
                if focus_debounce_timer then
                    focus_debounce_timer:stop()
                    focus_debounce_timer:start(FOCUS_DEBOUNCE_MS, 0, function()
                        vim.schedule(function()
                            if not vim.api.nvim_buf_is_valid(comment_bufnr) then
                                return
                            end

                            local ok, cursor = pcall(vim.api.nvim_win_get_cursor, 0)
                            if not ok then
                                return
                            end
                            local zero_indexed = cursor[1] - 1
                            local new_focus = commented_lines_cache[zero_indexed] and zero_indexed or nil

                            if new_focus ~= focused_comment_line then
                                local t0 = vim.uv.hrtime()
                                local old_focus = focused_comment_line
                                focused_comment_line = new_focus
                                update_comment_focus(comment_bufnr, file, old_focus, new_focus)
                                local elapsed_ms = (vim.uv.hrtime() - t0) / 1e6
                                log.debug(
                                    "diff_view: focus update took ",
                                    string.format("%.2fms", elapsed_ms),
                                    " old=",
                                    tostring(old_focus),
                                    " new=",
                                    tostring(new_focus)
                                )
                            end
                        end)
                    end)
                end
                local elapsed_us = (vim.uv.hrtime() - t_entry) / 1e3
                if frame_ms then
                    log.debug(
                        "diff_view: frame=",
                        string.format("%.1fms", frame_ms),
                        " callback=",
                        string.format("%.0fµs", elapsed_us)
                    )
                end
            end,
        })
    end
end

---Show the review buffer in its window again after a file opened from a picker replaced it
---@param layout_component table { bufnr: number, winid: number }
function M.reclaim_window(layout_component)
    local winid = layout_component.winid
    if
        winid
        and vim.api.nvim_win_is_valid(winid)
        and vim.api.nvim_buf_is_valid(layout_component.bufnr)
        and vim.api.nvim_win_get_buf(winid) ~= layout_component.bufnr
    then
        vim.api.nvim_win_set_buf(winid, layout_component.bufnr)
    end
end

---Create the diff view component
---@param layout_component table { bufnr: number, winid: number }
---@param file string
---@param callbacks table
---@return DiffViewComponent
function M.create(layout_component, file, callbacks)
    local bufnr = layout_component.bufnr
    M.reclaim_window(layout_component)

    if state.state.diff_mode == "split" then
        if not layout.is_split_mode() then
            layout.enter_split_mode()
        end

        local old_component = layout.get_diff_view_old()
        local new_component = layout.get_diff_view_new()

        if not old_component or not new_component then
            state.state.diff_mode = "unified"
            return M.create(layout.get_diff_view(), file, callbacks)
        end

        local old_lines, new_lines = render_split_diff(old_component.bufnr, new_component.bufnr, file)

        if not old_lines then
            state.state.diff_mode = "unified"
            layout.exit_split_mode()
            return M.create(layout.get_diff_view(), file, callbacks)
        end

        M.split_state = {
            old_bufnr = old_component.bufnr,
            new_bufnr = new_component.bufnr,
            old_lines = old_lines,
            new_lines = new_lines,
        }

        M.current = {
            bufnr = new_component.bufnr,
            winid = new_component.winid,
            file = file,
            render_lines = new_lines,
            ns_id = ns_diff,
        }

        focused_comment_line = nil

        if not M.transitioning then
            land_on_first_change(new_component.winid, new_component.bufnr)
            sync_split_panes(vim.api.nvim_win_get_cursor(new_component.winid)[1])
        end

        render_comments(new_component.bufnr, file)

        setup_keymaps(new_component.bufnr, callbacks, old_component.bufnr)
        setup_comment_focus_autocmd({ old_component.bufnr, new_component.bufnr }, new_component.bufnr, file)

        ui_util.rename_buffer(old_component.bufnr, "Review (old): " .. file)
        ui_util.rename_buffer(new_component.bufnr, "Review (new): " .. file)

        apply_diff_view_win_options(old_component.winid, old_component.bufnr)
        apply_diff_view_win_options(new_component.winid, new_component.bufnr)

        return M.current
    end

    if layout.is_split_mode() then
        layout.exit_split_mode()
        layout_component = layout.get_diff_view()
        bufnr = layout_component.bufnr
    end
    M.split_state = nil
    if state.state.diff_mode ~= "inline" then
        inline_view.release(bufnr)
    end

    -- Set up component immediately for keymaps and UI
    M.current = {
        bufnr = bufnr,
        winid = layout_component.winid,
        file = file,
        render_lines = nil,
        ns_id = ns_diff,
    }

    setup_keymaps(bufnr, callbacks)
    setup_comment_focus_autocmd({ bufnr }, bufnr, file)
    ui_util.rename_buffer(bufnr, "Review: " .. file)
    apply_diff_view_win_options(layout_component.winid, bufnr)

    focused_comment_line = nil

    -- Bump generation and start async two-stage rendering
    diff_generation = diff_generation + 1
    local current_generation = diff_generation

    async.run(function()
        local render_lines = render_diff_async(bufnr, file, current_generation)

        -- Check staleness
        if current_generation ~= diff_generation then
            return
        end
        if not vim.api.nvim_buf_is_valid(bufnr) or not state.state.is_open then
            return
        end

        if M.current and M.current.bufnr == bufnr then
            M.current.render_lines = render_lines
        end

        if M.current and vim.api.nvim_win_is_valid(M.current.winid) then
            local restore = M.pending_restore_source_line
            M.pending_restore_source_line = nil

            if restore then
                M.transitioning = false
                local target = 1
                for index, line in ipairs(render_lines or {}) do
                    local line_nr = line.source_line or line.new_line or line.old_line
                    if line_nr and line_nr >= restore then
                        target = index
                        break
                    end
                end
                pcall(vim.api.nvim_win_set_cursor, M.current.winid, { target, 0 })
            elseif not M.transitioning then
                land_on_first_change(M.current.winid, bufnr)
            end
        end

        render_comments(bufnr, file)
    end)

    return M.current
end

---Re-render the current file after `change` switched the view, keeping the cursor on the same source line
---@param callbacks table
---@param change fun(): boolean Updates the view state; returns false to leave everything as it is
local function switch_view(callbacks, change)
    if not M.current then
        return
    end

    local cursor_line = vim.api.nvim_win_get_cursor(0)[1]
    local source_line = nil
    local current_render_lines = M.split_state and M.split_state.new_lines or M.current.render_lines

    if current_render_lines and current_render_lines[cursor_line] then
        source_line = current_render_lines[cursor_line].source_line
            or current_render_lines[cursor_line].new_line
            or current_render_lines[cursor_line].old_line
    end

    if not change() then
        return
    end

    local diff_split = layout.get_diff_view()
    if not diff_split then
        return
    end

    M.transitioning = true
    M.pending_restore_source_line = source_line
    M.create(diff_split, M.current.file, callbacks)

    if state.state.diff_mode ~= "split" then
        return
    end

    M.transitioning = false
    M.pending_restore_source_line = nil

    if source_line and M.current and M.current.render_lines then
        local target_lines = M.split_state and M.split_state.new_lines or M.current.render_lines
        for i, line in ipairs(target_lines) do
            local line_nr = line.source_line or line.new_line or line.old_line
            if line_nr and line_nr >= source_line then
                local new_win = layout.get_diff_view_new()
                pcall(vim.api.nvim_win_set_cursor, new_win and new_win.winid or 0, { i, 0 })
                sync_split_panes(i)
                return
            end
        end
    end
end

---`v`: switch between only the hunks and the whole file (unified ↔ inline, or the split variants)
---@param callbacks table
function M.toggle_whole_file(callbacks)
    switch_view(callbacks, function()
        state.toggle_whole_file()
        return true
    end)
end

---`s`: switch between one pane and side-by-side, keeping the hunks/whole-file choice
---@param callbacks table
function M.toggle_split(callbacks)
    switch_view(callbacks, function()
        state.toggle_split()
        return true
    end)
end

---Render the diff (for refreshing)
---@param opts? { refresh: boolean } refresh: background refresh, skip when unchanged and keep the view
function M.render(opts)
    if not M.current then
        require("review.ui.file_comments").render_all()
        return
    end

    if M.split_state then
        -- Split mode stays sync (less common path)
        local views = {}
        if opts and opts.refresh then
            for _, component in ipairs({ layout.get_diff_view_old(), layout.get_diff_view_new() }) do
                if component and vim.api.nvim_win_is_valid(component.winid) then
                    views[component.winid] = vim.api.nvim_win_call(component.winid, vim.fn.winsaveview)
                end
            end
        end
        local old_lines, new_lines = render_split_diff(M.split_state.old_bufnr, M.split_state.new_bufnr, M.current.file)
        for winid, view in pairs(views) do
            vim.api.nvim_win_call(winid, function()
                vim.fn.winrestview(view)
            end)
        end
        if old_lines then
            M.split_state.old_lines = old_lines
            M.split_state.new_lines = new_lines
            M.current.render_lines = new_lines
        end
        render_comments(M.split_state.new_bufnr, M.current.file)
    else
        local bufnr = M.current.bufnr
        local file = M.current.file

        diff_generation = diff_generation + 1
        local current_generation = diff_generation

        async.run(function()
            local render_lines, unchanged = render_diff_async(bufnr, file, current_generation, opts)

            if unchanged or current_generation ~= diff_generation then
                return
            end
            if not vim.api.nvim_buf_is_valid(bufnr) or not state.state.is_open then
                return
            end

            if M.current and M.current.bufnr == bufnr then
                M.current.render_lines = render_lines
            end

            render_comments(bufnr, file)
        end)
    end
end

---Redraw comment extmarks for the current file without re-fetching the diff
function M.refresh_comments()
    if not M.current then
        require("review.ui.file_comments").render_all()
        return
    end
    render_comments(M.current.bufnr, M.current.file)
end

---Render a full commit diff (all files) into a single buffer for preview
---@param layout_component table { bufnr: number, winid: number }
---@param base string
---@param base_end string
---@param preview_callbacks table { on_close: function }
function M.create_commit_preview(layout_component, base, base_end, preview_callbacks)
    local bufnr = layout_component.bufnr
    M.reclaim_window(layout_component)

    if layout.is_split_mode() then
        layout.exit_split_mode()
    end
    M.split_state = nil

    local files = git.get_changed_files(base, base_end)

    local max_preview_files = 50

    if #files > max_preview_files then
        vim.api.nvim_set_option_value("readonly", false, { buf = bufnr })
        vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
            "",
            "  Commit has " .. #files .. " changed files.",
            "  Preview is disabled for commits with more than " .. max_preview_files .. " files.",
            "",
            "  Press <CR> to select this commit and browse files individually.",
        })
        vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
        vim.api.nvim_set_option_value("readonly", true, { buf = bufnr })

        M.current = {
            bufnr = bufnr,
            winid = layout_component.winid,
            file = nil,
            render_lines = nil,
            ns_id = ns_diff,
        }
        return
    end

    if #files == 0 then
        vim.api.nvim_set_option_value("readonly", false, { buf = bufnr })
        vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
            "",
            "  No changes in this commit.",
        })
        vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
        vim.api.nvim_set_option_value("readonly", true, { buf = bufnr })

        M.current = {
            bufnr = bufnr,
            winid = layout_component.winid,
            file = nil,
            render_lines = nil,
            ns_id = ns_diff,
        }
        return
    end

    local all_display_lines = {}
    local all_render_lines = {}
    local file_sections = {}

    local win_width = 80
    if layout_component.winid and vim.api.nvim_win_is_valid(layout_component.winid) then
        local win_info = vim.fn.getwininfo(layout_component.winid)
        local text_off = win_info[1] and win_info[1].textoff or 0
        win_width = vim.api.nvim_win_get_width(layout_component.winid) - text_off
    end

    local combined_result = git.get_commit_diff(base, base_end)
    if combined_result.success and combined_result.output ~= "" then
        local diff_chunks = vim.split(combined_result.output, "\ndiff --git ", { plain = true })

        for chunk_index, chunk in ipairs(diff_chunks) do
            local raw_chunk = chunk
            if chunk_index > 1 then
                raw_chunk = "diff --git " .. chunk
            end

            local file_path = raw_chunk:match("\n%-%-%- a/(.-)%s*\n") or raw_chunk:match("\n%+%+%+ b/(.-)%s*\n")
            if not file_path then
                file_path = raw_chunk:match("diff %-%-git a/(.-) b/")
            end

            if file_path then
                local parsed = diff_parser.parse(raw_chunk)
                local raw_lines = diff_parser.get_render_lines(parsed)

                local render_line_count = 0
                for _, line in ipairs(raw_lines) do
                    if line.type ~= "header" then
                        render_line_count = render_line_count + 1
                    end
                end

                local max_preview_lines = 1000

                local top_border = string.rep("▁", win_width)
                local bottom_border = string.rep("▔", win_width)

                table.insert(all_display_lines, top_border)
                table.insert(all_render_lines, { type = "file_divider_border_top", content = top_border })

                local label = "  " .. file_path
                table.insert(all_display_lines, label)
                table.insert(all_render_lines, { type = "file_divider", content = label })

                table.insert(all_display_lines, bottom_border)
                table.insert(all_render_lines, { type = "file_divider_border_bottom", content = bottom_border })

                local section_start = #all_display_lines + 1

                if render_line_count > max_preview_lines then
                    local placeholder = "  (diff too large — " .. render_line_count .. " lines)"
                    table.insert(all_display_lines, placeholder)
                    table.insert(all_render_lines, { type = "context", content = placeholder })
                else
                    local is_new_file = parsed.file_old == "/dev/null"
                    local is_deleted_file = parsed.file_new == "/dev/null"

                    for _, line in ipairs(raw_lines) do
                        if line.type ~= "header" then
                            local content = line.content or ""
                            table.insert(all_display_lines, content)
                            table.insert(all_render_lines, line)
                        end
                    end

                    table.insert(file_sections, {
                        file = file_path,
                        start_line = section_start,
                        end_line = #all_display_lines,
                        is_new_file = is_new_file,
                        is_deleted_file = is_deleted_file,
                    })
                end
            end
        end
    end

    vim.api.nvim_set_option_value("readonly", false, { buf = bufnr })
    vim.api.nvim_set_option_value("modifiable", true, { buf = bufnr })
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, all_display_lines)
    vim.api.nvim_set_option_value("modifiable", false, { buf = bufnr })
    vim.api.nvim_set_option_value("readonly", true, { buf = bufnr })

    vim.api.nvim_buf_clear_namespace(bufnr, ns_syntax, 0, -1)

    local line_pairs = find_line_pairs(all_render_lines)

    vim.api.nvim_buf_clear_namespace(bufnr, ns_diff, 0, -1)

    local section_lookup = {}
    for _, section in ipairs(file_sections) do
        for line_index = section.start_line, section.end_line do
            section_lookup[line_index] = section
        end
    end

    for line_index, line in ipairs(all_render_lines) do
        local sign_hl = nil
        local sign_text = "▌"
        local inline_hl = nil
        local line_hl = nil

        local section = section_lookup[line_index]
        local is_new_file = section and section.is_new_file
        local is_deleted_file = section and section.is_deleted_file

        if line.type == "file_divider_border_top" then
            vim.api.nvim_buf_set_extmark(bufnr, ns_diff, line_index - 1, 0, {
                end_col = #(all_display_lines[line_index] or ""),
                hl_group = "ReviewDiffFileDividerBorderTop",
                priority = 10000,
            })
        elseif line.type == "file_divider_border_bottom" then
            vim.api.nvim_buf_set_extmark(bufnr, ns_diff, line_index - 1, 0, {
                end_col = #(all_display_lines[line_index] or ""),
                hl_group = "ReviewDiffFileDividerBorderBottom",
                priority = 10000,
            })
        elseif line.type == "file_divider" then
            vim.api.nvim_buf_set_extmark(bufnr, ns_diff, line_index - 1, 0, {
                end_col = #(all_display_lines[line_index] or ""),
                hl_group = "ReviewDiffFileDivider",
                line_hl_group = "ReviewDiffFileHeaderBg",
                priority = 10000,
            })
        elseif line.type == "add" then
            line_hl = "ReviewDiffAdd"
            sign_hl = "ReviewDiffSignAdd"
            inline_hl = "ReviewDiffAddInline"
        elseif line.type == "delete" then
            line_hl = "ReviewDiffDelete"
            sign_hl = "ReviewDiffSignDelete"
            inline_hl = "ReviewDiffDeleteInline"
        elseif line.type == "context" then
            sign_hl = "ReviewDiffSignContext"
            sign_text = " "
        end

        if sign_hl then
            local extmark_opts = {
                sign_text = sign_text,
                sign_hl_group = sign_hl,
            }
            if line_hl and not is_new_file and not is_deleted_file then
                extmark_opts.line_hl_group = line_hl
            end
            vim.api.nvim_buf_set_extmark(bufnr, ns_diff, line_index - 1, 0, extmark_opts)
        end

        if inline_hl and line_pairs[line_index] then
            local old_content = line_pairs[line_index]
            local new_content = line.content or ""
            local inline_ranges = compute_inline_diff(old_content, new_content)

            for _, range in ipairs(inline_ranges) do
                if range[1] < range[2] then
                    vim.api.nvim_buf_add_highlight(bufnr, ns_diff, inline_hl, line_index - 1, range[1], range[2])
                end
            end
        end
    end

    local total_diff_lines = #all_display_lines
    local max_treesitter_lines = 500

    if total_diff_lines <= max_treesitter_lines then
        for _, section in ipairs(file_sections) do
            local section_render_lines = {}
            local section_display_lines = {}
            for line_index = section.start_line, section.end_line do
                table.insert(section_render_lines, all_render_lines[line_index])
                table.insert(section_display_lines, all_display_lines[line_index])
            end

            apply_treesitter_highlights(
                bufnr,
                section_render_lines,
                section_display_lines,
                section.file,
                section.start_line - 1,
                base,
                base_end
            )
        end
    end

    M.current = {
        bufnr = bufnr,
        winid = layout_component.winid,
        file = nil,
        render_lines = all_render_lines,
        ns_id = ns_diff,
    }

    vim.api.nvim_buf_clear_namespace(bufnr, ns_comments, 0, -1)

    local function close_review()
        if preview_callbacks.on_close then
            preview_callbacks.on_close()
        end
    end

    registered_keymaps = {}
    for _, keymap in ipairs(vim.api.nvim_buf_get_keymap(bufnr, "n")) do
        pcall(vim.api.nvim_buf_del_keymap, bufnr, "n", keymap.lhs)
    end
    vim.keymap.set("n", "q", close_review, { buffer = bufnr, nowait = true })

    -- Navigation keymaps for commit preview
    local passthrough = require("review.config").get().navigation.passthrough
    vim.keymap.set("n", "<C-j>", focus_sidebar, { buffer = bufnr, nowait = true })
    if not passthrough then
        vim.keymap.set("n", "<C-h>", "<Nop>", { buffer = bufnr, nowait = true })
        vim.keymap.set("n", "<C-l>", "<Nop>", { buffer = bufnr, nowait = true })
        vim.keymap.set("n", "<C-k>", "<Nop>", { buffer = bufnr, nowait = true })
    end

    ui_util.rename_buffer(bufnr, "Review: commit preview")

    if vim.api.nvim_win_is_valid(layout_component.winid) then
        vim.api.nvim_set_option_value("spell", false, { win = layout_component.winid })
        vim.api.nvim_set_option_value("list", false, { win = layout_component.winid })
        vim.api.nvim_set_option_value("wrap", false, { win = layout_component.winid })
        vim.api.nvim_set_option_value("linebreak", false, { win = layout_component.winid })
    end
end

---Bind the sidebar-focus key on a diff buffer that never goes through create()
---@param bufnr number
function M.setup_nav_keymaps(bufnr)
    vim.keymap.set("n", "<C-j>", focus_sidebar, { buffer = bufnr, nowait = true })
    -- Bound here too, or they fall through to Neovim's default ("same as gf") on the welcome screen
    vim.keymap.set("n", "]f", goto_next_file, { buffer = bufnr, nowait = true, desc = "Open first file" })
    vim.keymap.set("n", "[f", goto_prev_file, { buffer = bufnr, nowait = true, desc = "Open last file" })
    vim.keymap.set("n", "<leader>rf", function()
        require("review.ui.file_picker").open()
    end, { buffer = bufnr, desc = "Pick a changed file" })
    vim.keymap.set("n", "<C-b>", function()
        require("review.ui").toggle_file_tree()
    end, { buffer = bufnr, nowait = true })
end

---Remember the reviewed file and cursor line so the next open returns to them, or the real
---file buffer shown in the diff window. Call before destroy(). No-op when neither is shown.
function M.remember_position()
    -- A real file opened into the diff window (e.g. from a picker) is restored as that file
    local diff_component = layout.get_diff_view()
    if diff_component and vim.api.nvim_win_is_valid(diff_component.winid or -1) then
        local shown_bufnr = vim.api.nvim_win_get_buf(diff_component.winid)
        local shown_file = shown_bufnr ~= diff_component.bufnr
            and require("review.ui.file_comments").file_for_buf(shown_bufnr)
        if shown_file then
            M.pending_reopen = {
                buffer_file = shown_file,
                cursor = vim.api.nvim_win_get_cursor(diff_component.winid),
                focus_diff = vim.api.nvim_get_current_win() == diff_component.winid,
            }
            return
        end
    end

    local current = M.current
    if not current or not current.file then
        return
    end

    local source_line
    if
        current.winid
        and vim.api.nvim_win_is_valid(current.winid)
        and vim.api.nvim_win_get_buf(current.winid) == current.bufnr
        and current.render_lines
    then
        local row = vim.api.nvim_win_get_cursor(current.winid)[1]
        source_line = diff_parser.get_source_line(row, current.render_lines)
    end

    local current_win = vim.api.nvim_get_current_win()
    local in_diff = current_win == current.winid
    if M.split_state then
        local old_component = layout.get_diff_view_old()
        in_diff = in_diff or (old_component ~= nil and current_win == old_component.winid)
    end

    M.pending_reopen = { file = current.file, source_line = source_line, focus_diff = in_diff }
end

---Get the current component
---@return DiffViewComponent|nil
function M.get()
    return M.current
end

---Destroy the component
function M.destroy()
    diff_generation = diff_generation + 1
    M.current = nil
    M.split_state = nil
    M.transitioning = false
    M.pending_restore_source_line = nil
end

return M
