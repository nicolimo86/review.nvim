local new_set = MiniTest.new_set
local expect = MiniTest.expect
local helpers = require("tests.helpers")

local diff = require("review.core.diff")

local T = new_set()

local parse = new_set()
T["parse"] = parse

parse["empty string returns empty result"] = function()
    local result = diff.parse("")
    expect.equality(result.file_old, nil)
    expect.equality(result.file_new, nil)
    expect.equality(result.hunks, {})
end

parse["nil returns empty result"] = function()
    local result = diff.parse(nil)
    expect.equality(result.hunks, {})
end

parse["parses file headers with a/b prefix"] = function()
    local result = diff.parse(helpers.SIMPLE_DIFF)
    expect.equality(result.file_old, "file.lua")
    expect.equality(result.file_new, "file.lua")
end

parse["parses file headers without a/b prefix (dev/null)"] = function()
    local result = diff.parse(helpers.ADD_ONLY_DIFF)
    expect.equality(result.file_old, "/dev/null")
    expect.equality(result.file_new, "new_file.lua")
end

parse["parses hunk header with counts"] = function()
    local result = diff.parse(helpers.SIMPLE_DIFF)
    local hunk = result.hunks[1]
    expect.equality(hunk.old_start, 1)
    expect.equality(hunk.old_count, 3)
    expect.equality(hunk.new_start, 1)
    expect.equality(hunk.new_count, 4)
end

parse["parses hunk header without counts"] = function()
    local result = diff.parse(helpers.NO_COUNT_HEADER_DIFF)
    local hunk = result.hunks[1]
    expect.equality(hunk.old_start, 5)
    expect.equality(hunk.old_count, 1)
    expect.equality(hunk.new_start, 5)
    expect.equality(hunk.new_count, 1)
end

parse["identifies add lines"] = function()
    local result = diff.parse(helpers.ADD_ONLY_DIFF)
    for _, line in ipairs(result.hunks[1].lines) do
        expect.equality(line.type, "add")
    end
end

parse["identifies delete lines"] = function()
    local result = diff.parse(helpers.DELETE_ONLY_DIFF)
    for _, line in ipairs(result.hunks[1].lines) do
        expect.equality(line.type, "delete")
    end
end

parse["identifies context lines"] = function()
    local result = diff.parse(helpers.SIMPLE_DIFF)
    local first_line = result.hunks[1].lines[1]
    expect.equality(first_line.type, "context")
end

parse["strips prefix from content"] = function()
    local result = diff.parse(helpers.SIMPLE_DIFF)
    local lines = result.hunks[1].lines
    expect.equality(lines[1].content, "local M = {}")
    expect.equality(lines[2].content, "local old = true")
    expect.equality(lines[3].content, "local new = true")
end

parse["preserves raw line"] = function()
    local result = diff.parse(helpers.SIMPLE_DIFF)
    local lines = result.hunks[1].lines
    expect.equality(lines[1].raw, " local M = {}")
    expect.equality(lines[2].raw, "-local old = true")
    expect.equality(lines[3].raw, "+local new = true")
end

parse["assigns correct old_line numbers"] = function()
    local result = diff.parse(helpers.SIMPLE_DIFF)
    local lines = result.hunks[1].lines
    expect.equality(lines[1].old_line, 1)
    expect.equality(lines[2].old_line, 2)
    expect.equality(lines[3].old_line, nil)
    expect.equality(lines[4].old_line, nil)
    expect.equality(lines[5].old_line, 3)
end

parse["assigns correct new_line numbers"] = function()
    local result = diff.parse(helpers.SIMPLE_DIFF)
    local lines = result.hunks[1].lines
    expect.equality(lines[1].new_line, 1)
    expect.equality(lines[2].new_line, nil)
    expect.equality(lines[3].new_line, 2)
    expect.equality(lines[4].new_line, 3)
    expect.equality(lines[5].new_line, 4)
end

parse["parses multiple hunks"] = function()
    local result = diff.parse(helpers.MULTI_HUNK_DIFF)
    expect.equality(#result.hunks, 2)
    expect.equality(result.hunks[1].old_start, 1)
    expect.equality(result.hunks[2].old_start, 10)
end

parse["headers only with no hunks returns empty hunks"] = function()
    local input = table.concat({
        "diff --git a/file.lua b/file.lua",
        "index abc..def 100644",
        "--- a/file.lua",
        "+++ b/file.lua",
    }, "\n")
    local result = diff.parse(input)
    expect.equality(result.file_old, "file.lua")
    expect.equality(result.file_new, "file.lua")
    expect.equality(result.hunks, {})
end

parse["lines before first hunk are ignored"] = function()
    local input = table.concat({
        "diff --git a/file.lua b/file.lua",
        "index abc..def 100644",
        "some random line",
        "--- a/file.lua",
        "+++ b/file.lua",
        "@@ -1,1 +1,1 @@",
        "-old",
        "+new",
    }, "\n")
    local result = diff.parse(input)
    expect.equality(#result.hunks, 1)
    expect.equality(#result.hunks[1].lines, 2)
end

local get_render_lines = new_set()
T["get_render_lines"] = get_render_lines

get_render_lines["empty hunks returns empty list"] = function()
    local result = diff.get_render_lines({ hunks = {} })
    expect.equality(result, {})
end

get_render_lines["inserts header line before hunk lines"] = function()
    local parsed = diff.parse(helpers.SIMPLE_DIFF)
    local lines = diff.get_render_lines(parsed)
    expect.equality(lines[1].type, "header")
    expect.equality(lines[1].content, parsed.hunks[1].header)
end

get_render_lines["total line count matches hunks plus headers"] = function()
    local parsed = diff.parse(helpers.MULTI_HUNK_DIFF)
    local lines = diff.get_render_lines(parsed)
    local expected_count = 0
    for _, hunk in ipairs(parsed.hunks) do
        expected_count = expected_count + 1 + #hunk.lines
    end
    expect.equality(#lines, expected_count)
end

get_render_lines["header lines have nil line numbers"] = function()
    local parsed = diff.parse(helpers.SIMPLE_DIFF)
    local lines = diff.get_render_lines(parsed)
    expect.equality(lines[1].old_line, nil)
    expect.equality(lines[1].new_line, nil)
end

local get_split = new_set()
T["get_split_render_lines"] = get_split

get_split["filepath lines at top of both sides"] = function()
    local parsed = diff.parse(helpers.SIMPLE_DIFF)
    local old_lines, new_lines = diff.get_split_render_lines(parsed)
    expect.equality(old_lines[1].type, "filepath")
    expect.equality(new_lines[1].type, "filepath")
    expect.equality(old_lines[1].content, "file.lua")
end

get_split["context lines appear on both sides"] = function()
    local parsed = diff.parse(helpers.SIMPLE_DIFF)
    local old_lines, new_lines = diff.get_split_render_lines(parsed)
    local found_context = false
    for index = 3, #old_lines do
        if old_lines[index].type == "context" then
            expect.equality(new_lines[index].type, "context")
            expect.equality(old_lines[index].content, new_lines[index].content)
            found_context = true
            break
        end
    end
    expect.equality(found_context, true)
end

get_split["paired delete and add have pair_content"] = function()
    local parsed = diff.parse(helpers.SIMPLE_DIFF)
    local old_lines, new_lines = diff.get_split_render_lines(parsed)
    local found_pair = false
    for index = 3, #old_lines do
        if old_lines[index].type == "delete" and old_lines[index].pair_content then
            expect.equality(new_lines[index].type, "add")
            expect.no_equality(new_lines[index].pair_content, nil)
            found_pair = true
            break
        end
    end
    expect.equality(found_pair, true)
end

get_split["unmatched delete gets padding on new side"] = function()
    local parsed = diff.parse(helpers.DELETE_ONLY_DIFF)
    local old_lines, new_lines = diff.get_split_render_lines(parsed)
    local found_padding = false
    for index = 3, #old_lines do
        if old_lines[index].type == "delete" then
            expect.equality(new_lines[index].type, "padding")
            found_padding = true
            break
        end
    end
    expect.equality(found_padding, true)
end

get_split["unmatched add gets padding on old side"] = function()
    local parsed = diff.parse(helpers.ADD_ONLY_DIFF)
    local old_lines, new_lines = diff.get_split_render_lines(parsed)
    local found_padding = false
    for index = 3, #new_lines do
        if new_lines[index].type == "add" then
            expect.equality(old_lines[index].type, "padding")
            found_padding = true
            break
        end
    end
    expect.equality(found_padding, true)
end

get_split["old_lines and new_lines always same length"] = function()
    local diffs = {
        helpers.SIMPLE_DIFF,
        helpers.MULTI_HUNK_DIFF,
        helpers.ADD_ONLY_DIFF,
        helpers.DELETE_ONLY_DIFF,
        helpers.MIXED_DIFF,
    }
    for _, diff_text in ipairs(diffs) do
        local parsed = diff.parse(diff_text)
        local old_lines, new_lines = diff.get_split_render_lines(parsed)
        expect.equality(#old_lines, #new_lines)
    end
end

local get_source_line = new_set()
T["get_source_line"] = get_source_line

get_source_line["add line returns new_line and new"] = function()
    local parsed = diff.parse(helpers.SIMPLE_DIFF)
    local lines = diff.get_render_lines(parsed)
    for index, line in ipairs(lines) do
        if line.type == "add" then
            local source, side = diff.get_source_line(index, lines)
            expect.equality(source, line.new_line)
            expect.equality(side, "new")
            break
        end
    end
end

get_source_line["delete line returns old_line and old"] = function()
    local parsed = diff.parse(helpers.SIMPLE_DIFF)
    local lines = diff.get_render_lines(parsed)
    for index, line in ipairs(lines) do
        if line.type == "delete" then
            local source, side = diff.get_source_line(index, lines)
            expect.equality(source, line.old_line)
            expect.equality(side, "old")
            break
        end
    end
end

get_source_line["context line returns new_line and new"] = function()
    local parsed = diff.parse(helpers.SIMPLE_DIFF)
    local lines = diff.get_render_lines(parsed)
    for index, line in ipairs(lines) do
        if line.type == "context" then
            local source, side = diff.get_source_line(index, lines)
            expect.equality(source, line.new_line)
            expect.equality(side, "new")
            break
        end
    end
end

get_source_line["header line returns nil nil"] = function()
    local parsed = diff.parse(helpers.SIMPLE_DIFF)
    local lines = diff.get_render_lines(parsed)
    local source, side = diff.get_source_line(1, lines)
    expect.equality(source, nil)
    expect.equality(side, nil)
end

get_source_line["out of bounds returns nil nil"] = function()
    local parsed = diff.parse(helpers.SIMPLE_DIFF)
    local lines = diff.get_render_lines(parsed)
    local source, side = diff.get_source_line(999, lines)
    expect.equality(source, nil)
    expect.equality(side, nil)
end

T["binary diff is flagged"] = function()
    local parsed = diff.parse("diff --git a/bin.dat b/bin.dat\nBinary files a/bin.dat and b/bin.dat differ\n")
    expect.equality(parsed.binary, true)
    expect.equality(#parsed.hunks, 0)
end

T["non-binary diff is not flagged"] = function()
    local parsed = diff.parse("--- a/f.txt\n+++ b/f.txt\n@@ -1 +1 @@\n-a\n+b\n")
    expect.equality(parsed.binary, false)
end

get_source_line["split add line returns its source_line"] = function()
    local parsed = diff.parse(helpers.SIMPLE_DIFF)
    local _, new_lines = diff.get_split_render_lines(parsed)
    local found = false
    for index, line in ipairs(new_lines) do
        if line.type == "add" then
            local source, side = diff.get_source_line(index, new_lines)
            expect.equality(source, line.source_line)
            expect.no_equality(source, nil)
            expect.equality(side, "new")
            found = true
            break
        end
    end
    expect.equality(found, true)
end

get_source_line["split delete line returns its source_line"] = function()
    local parsed = diff.parse(helpers.SIMPLE_DIFF)
    local old_lines = diff.get_split_render_lines(parsed)
    local found = false
    for index, line in ipairs(old_lines) do
        if line.type == "delete" then
            local source, side = diff.get_source_line(index, old_lines)
            expect.equality(source, line.source_line)
            expect.no_equality(source, nil)
            expect.equality(side, "old")
            found = true
            break
        end
    end
    expect.equality(found, true)
end

get_source_line["split padding and filepath lines return nil"] = function()
    local parsed = diff.parse(helpers.SIMPLE_DIFF)
    local old_lines = diff.get_split_render_lines(parsed)
    expect.equality(diff.get_source_line(1, old_lines), nil)
    for index, line in ipairs(old_lines) do
        if line.type == "padding" then
            expect.equality(diff.get_source_line(index, old_lines), nil)
            break
        end
    end
end

T["deleted line starting with -- is not mistaken for a file header"] = function()
    local parsed = diff.parse(table.concat({
        "--- a/f.lua",
        "+++ b/f.lua",
        "@@ -1,4 +1,3 @@",
        " local a = 1",
        "--- an old comment",
        "-local b = 2",
        "+local b = 3",
        " local c = 4",
    }, "\n"))

    expect.equality(parsed.file_old, "f.lua")

    local lines = parsed.hunks[1].lines
    expect.equality(lines[2].type, "delete")
    expect.equality(lines[2].content, "-- an old comment")
    expect.equality(lines[2].old_line, 2)
    expect.equality(lines[3].old_line, 3)
    expect.equality(lines[4].type, "add")
    expect.equality(lines[5].type, "context")
    expect.equality(lines[5].old_line, 4)
end

T["added line starting with ++ is not mistaken for a file header"] = function()
    local parsed = diff.parse(table.concat({
        "--- a/f.c",
        "+++ b/f.c",
        "@@ -1,2 +1,3 @@",
        " int a;",
        "+++counter;",
        " int c;",
    }, "\n"))

    expect.equality(parsed.file_new, "f.c")

    local lines = parsed.hunks[1].lines
    expect.equality(lines[2].type, "add")
    expect.equality(lines[2].content, "++counter;")
    expect.equality(lines[3].new_line, 3)
end

T["diff --git resets hunk state between files"] = function()
    local parsed = diff.parse(table.concat({
        "diff --git a/one.lua b/one.lua",
        "--- a/one.lua",
        "+++ b/one.lua",
        "@@ -1 +1 @@",
        "-a",
        "+b",
        "diff --git a/two.lua b/two.lua",
        "--- a/two.lua",
        "+++ b/two.lua",
        "@@ -10 +10 @@",
        "-c",
        "+d",
    }, "\n"))

    expect.equality(parsed.file_new, "two.lua")
    expect.equality(#parsed.hunks, 2)
    expect.equality(parsed.hunks[2].old_start, 10)
    expect.equality(#parsed.hunks[1].lines, 2)
end

T["crlf diff strips carriage returns"] = function()
    local parsed = diff.parse("--- a/f.txt\r\n+++ b/f.txt\r\n@@ -1 +1 @@\r\n-a\r\n+b\r\n")
    expect.equality(parsed.file_new, "f.txt")
    expect.equality(parsed.hunks[1].lines[1].content, "a")
    expect.equality(parsed.hunks[1].lines[2].content, "b")
end

local resolve_new_side = new_set()
T["resolve_new_side_line"] = resolve_new_side

resolve_new_side["cursor on add line returns its new_line"] = function()
    local lines = {
        { type = "context", old_line = 1, new_line = 1 },
        { type = "add", old_line = nil, new_line = 2 },
        { type = "context", old_line = 2, new_line = 3 },
    }
    expect.equality(diff.resolve_new_side_line(lines, 2), 2)
end

resolve_new_side["cursor on context line returns its new_line"] = function()
    local lines = {
        { type = "context", old_line = 1, new_line = 1 },
        { type = "add", old_line = nil, new_line = 2 },
        { type = "context", old_line = 2, new_line = 3 },
    }
    expect.equality(diff.resolve_new_side_line(lines, 3), 3)
end

resolve_new_side["cursor on delete line falls to nearest new-side line above"] = function()
    -- Deletions at the tail of the hunk: the only new-side line is above them.
    local lines = {
        { type = "context", old_line = 1, new_line = 1 },
        { type = "delete", old_line = 2, new_line = nil },
        { type = "delete", old_line = 3, new_line = nil },
    }
    expect.equality(diff.resolve_new_side_line(lines, 3), 1)
end

resolve_new_side["cursor on delete line falls to nearest new-side line below"] = function()
    -- Deletions at the head of the hunk: the nearest new-side line is below.
    local lines = {
        { type = "delete", old_line = 1, new_line = nil },
        { type = "delete", old_line = 2, new_line = nil },
        { type = "context", old_line = 3, new_line = 5 },
    }
    expect.equality(diff.resolve_new_side_line(lines, 1), 5)
end

resolve_new_side["nearest wins when new-side lines exist on both sides"] = function()
    local lines = {
        { type = "context", old_line = 1, new_line = 1 },
        { type = "delete", old_line = 2, new_line = nil },
        { type = "delete", old_line = 3, new_line = nil },
        { type = "context", old_line = 4, new_line = 2 },
    }
    -- Cursor on row 3: distance to row 4 (new_line 2) is 1, to row 1 (new_line 1) is 2.
    expect.equality(diff.resolve_new_side_line(lines, 3), 2)
end

resolve_new_side["all-deletion hunk falls back to line 1"] = function()
    local lines = {
        { type = "delete", old_line = 1, new_line = nil },
        { type = "delete", old_line = 2, new_line = nil },
        { type = "delete", old_line = 3, new_line = nil },
    }
    expect.equality(diff.resolve_new_side_line(lines, 2), 1)
end

resolve_new_side["non-table render_lines falls back to line 1"] = function()
    expect.equality(diff.resolve_new_side_line(nil, 1), 1)
end

local find_display_row = new_set()
T["find_display_row"] = find_display_row

local ROWS = {
    { type = "filepath", content = "a.lua" },
    { type = "context", old_line = 9, new_line = 10, content = "ctx" },
    { type = "delete", old_line = 10, content = "gone" },
    { type = "add", new_line = 11, content = "new" },
    { type = "context", old_line = 11, new_line = 12, content = "ctx" },
}

find_display_row["finds a new-side context line"] = function()
    expect.equality(diff.find_display_row(ROWS, 10, "new"), 2)
end

find_display_row["finds a new-side added line"] = function()
    expect.equality(diff.find_display_row(ROWS, 11, "new"), 4)
end

find_display_row["finds an old-side deleted line"] = function()
    expect.equality(diff.find_display_row(ROWS, 10, "old"), 3)
end

find_display_row["does not match a line number from the other side"] = function()
    expect.equality(diff.find_display_row(ROWS, 9, "new"), nil)
end

find_display_row["nil side searches the new side"] = function()
    expect.equality(diff.find_display_row(ROWS, 12, nil), 5)
end

find_display_row["returns nil for a line outside the rendering"] = function()
    expect.equality(diff.find_display_row(ROWS, 42, "new"), nil)
end

find_display_row["prefers source_line when present"] = function()
    local rows = {
        { type = "add", source_line = 7, new_line = 99, content = "x" },
    }
    expect.equality(diff.find_display_row(rows, 7, "new"), 1)
    expect.equality(diff.find_display_row(rows, 99, "new"), nil)
end

find_display_row["works on parsed diff render lines"] = function()
    local lines = diff.get_render_lines(diff.parse(helpers.SIMPLE_DIFF))
    for index, line in ipairs(lines) do
        if line.type == "add" then
            expect.equality(diff.find_display_row(lines, line.new_line, "new"), index)
            break
        end
    end
end

local change_blocks = new_set()
T["change_block_starts"] = change_blocks

local function rows_of(types)
    local rows = {}
    for _, t in ipairs(types) do
        table.insert(rows, { type = t, content = "" })
    end
    return rows
end

change_blocks["empty rendering has no blocks"] = function()
    expect.equality(diff.change_block_starts({}), {})
end

change_blocks["only context has no blocks"] = function()
    expect.equality(diff.change_block_starts(rows_of({ "filepath", "context", "context" })), {})
end

change_blocks["a delete followed by adds is one block"] = function()
    local rows = rows_of({ "filepath", "context", "delete", "add", "add", "context" })
    expect.equality(diff.change_block_starts(rows), { 3 })
end

change_blocks["context separates blocks"] = function()
    local rows = rows_of({ "add", "context", "delete", "context", "context", "add", "delete" })
    expect.equality(diff.change_block_starts(rows), { 1, 3, 6 })
end

change_blocks["one block per change across parsed hunks"] = function()
    -- header, ctx, delete, add, ctx, header, ctx, add, ctx, ctx
    local lines = diff.get_render_lines(diff.parse(helpers.MULTI_HUNK_DIFF))
    expect.equality(diff.change_block_starts(lines), { 3, 8 })
end

change_blocks["split: a pure deletion counts through the other pane"] = function()
    local new_lines = rows_of({ "filepath", "context", "padding", "padding", "context", "add" })
    local old_lines = rows_of({ "filepath", "context", "delete", "delete", "context", "padding" })
    expect.equality(diff.change_block_starts(new_lines, old_lines), { 3, 6 })
end

change_blocks["split: paired delete/add rows are one block"] = function()
    -- filepath, filepath, ctx, delete|add, padding|add, ctx
    local old, new = diff.get_split_render_lines(diff.parse(helpers.SIMPLE_DIFF))
    expect.equality(diff.change_block_starts(new, old), { 4 })
end

change_blocks["split: a delete-only file is one block through the old pane"] = function()
    local old, new = diff.get_split_render_lines(diff.parse(helpers.DELETE_ONLY_DIFF))
    expect.equality(diff.change_block_starts(new), {})
    expect.equality(diff.change_block_starts(new, old), { 3 })
end

return T
