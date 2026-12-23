## Review git diffs in Neovim, comment on lines, send the comments to your AI agent

</div>

<div align="center">

![Lua](https://img.shields.io/badge/Made%20with%20Lua-blueviolet.svg?style=for-the-badge&logo=lua&logoColor=white)

</div>

<div align="center">

![License](https://img.shields.io/badge/License-MIT-brightgreen?style=flat-square)
![Neovim](https://img.shields.io/badge/Neovim-0.10+-green.svg?style=flat-square&logo=Neovim&logoColor=white)

</div>

## ✨ Features

- Diff browser in a dedicated tab: file tree, branches, commits, comments
- Typed comments (note, fix, question) attached to specific diff lines
- Export all comments as markdown with diff context, to the clipboard or a tmux pane
- Quick comments on any line of any buffer, with gutter signs
- Git actions without leaving the tab: stage, commit, amend, push, pull, checkout, branch
- Session persistence, so comments survive a restart
- Auto refresh while an agent writes files

<img src="https://private-user-images.githubusercontent.com/8104698/628927645-dbc3be03-bc70-4bf5-bc5c-e108b2e4f1fc.png?jwt=eyJ0eXAiOiJKV1QiLCJhbGciOiJIUzI1NiJ9.eyJpc3MiOiJnaXRodWIuY29tIiwiYXVkIjoicmF3LmdpdGh1YnVzZXJjb250ZW50LmNvbSIsImtleSI6ImtleTUiLCJleHAiOjE3ODUzOTE0OTIsIm5iZiI6MTc4NTM5MTE5MiwicGF0aCI6Ii84MTA0Njk4LzYyODkyNzY0NS1kYmMzYmUwMy1iYzcwLTRiZjUtYmM1Yy1lMTA4YjJlNGYxZmMucG5nP1gtQW16LUFsZ29yaXRobT1BV1M0LUhNQUMtU0hBMjU2JlgtQW16LUNyZWRlbnRpYWw9QUtJQVZDT0RZTFNBNTNQUUs0WkElMkYyMDI2MDczMCUyRnVzLWVhc3QtMSUyRnMzJTJGYXdzNF9yZXF1ZXN0JlgtQW16LURhdGU9MjAyNjA3MzBUMDU1OTUyWiZYLUFtei1FeHBpcmVzPTMwMCZYLUFtei1TaWduYXR1cmU9OTM3ZmYzZDgxZjM0Nzg3Mzk1ZTU5YTUwMDdlMmY2ZDU4NjgxNzk5MDU1NWUyZGZiMTNlYjA2N2NlNGRjMTc2OCZYLUFtei1TaWduZWRIZWFkZXJzPWhvc3QmcmVzcG9uc2UtY29udGVudC10eXBlPWltYWdlJTJGcG5nIn0.S6S6nMWXZ60as7bcB7yHnbuMXpPdO0oOcd1T1ECzB5s">

## ⚡️ Requirements

- Neovim 0.10 or later (enforced in `plugin/review.lua`)
- `git` on `$PATH`
- **tmux**, optional, only for `:Review send` and the `<leader>s` keymap. Everything else works without it.
- [nvim-web-devicons](https://github.com/nvim-tree/nvim-web-devicons), optional, file icons. Without it the icon column is blank.
- Tree-sitter parsers for the languages you review, optional, syntax highlighting inside the diff. Without a parser the diff still renders, just uncolored.

## 📦 Installation

`:Review` is registered by `plugin/review.lua`, so the command exists as soon as the plugin loads and the defaults in `config.lua` are already in effect. `setup()` is still worth calling: it registers the plugin's highlight groups, loads existing quick comments and sets up their gutter signs, enables autosave for the review session and for quick comments, and creates the optional global keymaps. Without it the quick comment signs are never defined, so `quick_comments.signs.enabled` has no effect.

### lazy.nvim

```lua
{
    "vuki656/review.nvim",
    opts = {},
}
```

With options:

```lua
{
    "vuki656/review.nvim",
    config = function()
        require("review").setup({
            keymaps = { toggle = "<leader>rv" },
        })
    end,
}
```

To lazy-load, give lazy.nvim its own trigger. The plugin is not loaded until that trigger fires, so `keymaps.toggle` does not exist yet either. Use lazy's `keys` instead:

```lua
{
    "vuki656/review.nvim",
    cmd = "Review",
    keys = { { "<leader>rv", "<cmd>Review<cr>", desc = "Toggle review" } },
    opts = {},
}
```

### packer.nvim

```lua
use({ "vuki656/review.nvim", config = function() require("review").setup({}) end })
```

### vim-plug

```vim
Plug 'vuki656/review.nvim'
" after plug#end():
lua require("review").setup({})
```

## 🖼️ Layout

`:Review` opens a dedicated tab of floating windows. A sidebar on the left, the diff on the right.

```
┌─ Branch ────────┐┌───────────────────────────────┐
├─ Files ─────────┤│                               │
│                 ││                               │
├─ Branches ──────┤│            diff               │
│                 ││                               │
├─ Commits ───────┤│                               │
│                 ││                               │
├─ Comments ──────┤│                               │
└─────────────────┘└───────────────────────────────┘
```

**Branch** is a read-only line showing the current branch. **Files**, **Branches**, **Commits** and **Comments** are focusable. `<Tab>` cycles Files → Branches → Commits → Comments → Files; `h`/`l` walk the same chain; `<C-l>` jumps from any sidebar panel to the diff, `<C-h>` from the diff back to Files.

When no diff is selected on open (tree view starts on the root node, or there are no changes), the diff pane shows a welcome screen: whether there is anything to review, a short list of the main keys grouped by the panel they work in, and a reminder of how GitLab MR mode works. `?` / `g?` in any panel lists everything.

## 🤖 Commands

| Command | Description |
| --- | --- |
| `:Review` | Toggle the review UI |
| `:Review close` | Close the review UI |
| `:Review export` | Copy all comments to the clipboard as markdown |
| `:Review send [target]` | Send comments to a tmux pane (defaults to `tmux.target`) |
| `:Review commit <sha>` | Set the diff base to `<sha>` |
| `:Review pick [count]` | Pick a base commit from the last `count` commits (default 20) |
| `:Review qc` | Add a quick comment on the current line of the current buffer |
| `:Review qp` | Toggle the quick comments panel |
| `:Review gitlab` | Toggle GitLab MR mode (`<leader>s` prepends sync instructions with branch name) |
| `:Review inline` | Open the UI in the experimental inline diff mode for this open (reopens if already open) |
| `:Review log` | Open the plugin log file in a new tab |

`:checkhealth review` verifies the Neovim version, git and the repository, tmux and `$TMUX`, whether `setup()` has run, the log level, and the log file path. The "`setup()` has not been called" result is a warning, not an error. The defaults are in effect either way.

Lua API:

```lua
local review = require("review")

review.setup(opts)
review.toggle()
review.open()
review.close()
review.export()          -- to clipboard
review.send(target)      -- to tmux, target optional
review.is_open()         -- boolean
review.get_state()       -- current state table
review.reset()           -- reset state
```

Quick comments have their own module:

```lua
local qc = require("review.quick_comments")

qc.add()            -- comment on the current line
qc.toggle_panel()
qc.export()         -- copy to clipboard
qc.copy()           -- copy to clipboard, then clear all quick comments
```

## ⌨️ Keymaps

All keymaps are buffer-local to the review UI. Press `?` in the Files, Branches, Commits or Comments panel, or in the diff pane, for the in-plugin help overlay listing that panel's keymaps.

`<leader>rf` works in every panel, in the diff pane, on the welcome screen and in any other file opened into the diff window (so you can get back to the changed files from it): it opens a picker over the changed files of the current comparison (status letter, path and comment count) and shows the chosen file's diff. It goes through `vim.ui.select`, so a picker registered for it (fzf-lua's `register_ui_select()`, telescope-ui-select, snacks, dressing) gives you fuzzy filtering.

### Files panel

| Key | Action |
| --- | --- |
| `j` / `k` | Next / previous entry (skips headers, loads its diff) |
| `<CR>` | On a file: load the diff and focus the diff pane. On a directory: collapse/expand |
| `<Space>` | Stage / unstage. On a directory or the `/` root, applies to everything under it |
| `e` | Open the real file at its first change, closing the review |
| `L` | Show the full path in a popup |
| `R` | Refresh the file list |
| `` ` `` | Toggle tree / flat list view |
| `v` | Toggle hunks only / whole file: unified ↔ inline in one pane, or the two side-by-side variants. Inline needs a working-tree comparison, so while a commit or branch is selected the one-pane whole file is a unified diff of the whole file |
| `s` | Toggle side-by-side, keeping the hunks / whole file choice |
| `{` / `}` | Shrink / expand diff context lines |
| `c` | Commit staged changes (subject + description popup) |
| `A` | Amend staged changes into the last commit. With nothing staged, offers to stage everything first |
| `d` | Revert the file's changes (confirms first) |
| `P` | Push to remote |
| `B` | Focus the Commits panel |
| `<C-n>` | Hide / show the whole sidebar |
| `J` / `K` | Scroll the **diff pane** down / up |
| `<Tab>` / `l` | Focus the Branches panel |
| `<C-l>` | Focus the diff pane |
| `<C-j>` | Focus the Branches panel |
| `<C-k>` | *(passthrough to global keymap)* |
| `<Esc>` | Reset the diff base back to `HEAD` (no-op unless a branch or commit is selected) |
| `q` | Close the review |
| `<leader>s` | Copy & send to tmux |
| `<leader>rt` | Pick the tmux pane `<leader>s` sends to |
| `<leader>y` | Export comments to clipboard |
| `?` | Help overlay |

### Diff pane

Selecting a file opens its diff on the first change. The diff window's statusline shows the file, the number of hunks and the current view, e.g. `Review: a.txt · 5 hunks · inline` (it needs a per-window statusline, so it does not show with `laststatus=3`).

| Key | Action |
| --- | --- |
| `c` | Add a comment on the current line |
| `cs` | Send the comment on the current line to tmux |
| `cy` | Copy the comment on the current line to clipboard |
| `cd` | Delete the comment on the current line |
| `ce` | Edit the comment on the current line |
| `d` | Open the real file at the line under the cursor, closing the review. Reopening the review returns to the same file and line |
| `X` | Clear all comments (confirms first) |
| `]c` / `[c` | Next / previous hunk. Each hunk (a run of added/deleted lines) is labelled by a `── hunk N/M` line above it |
| `]f` / `[f` | Next / previous file, wrapping at the ends. With no file open yet (welcome screen), the first / last file |
| `v` | Toggle hunks only / whole file: unified ↔ inline in one pane, or the two side-by-side variants. Inline needs a working-tree comparison, so while a commit or branch is selected the one-pane whole file is a unified diff of the whole file |
| `s` | Toggle side-by-side, keeping the hunks / whole file choice |
| `{` / `}` | Shrink / expand diff context lines |
| `<C-n>` | Hide / show the sidebar |
| `<C-h>` | Focus the Files panel (in side-by-side, from the right pane focuses the left pane) |
| `<C-l>` | In side-by-side, from the left pane focuses the right pane |
| `<Esc>` | Focus the Files panel, and reset the base to `HEAD` if a branch or commit was selected |
| `q` | Close the review |
| `<leader>s` | Copy & send to tmux |
| `<leader>rt` | Pick the tmux pane `<leader>s` sends to |
| `<leader>y` | Export comments to clipboard |
| `?` | Help overlay |

In side-by-side mode, `c` and `cd` are only bound on the right (new) pane. A binary file renders as a `Binary file` placeholder instead of an empty pane.

### Comment input popup

| Key | Mode | Action |
| --- | --- | --- |
| `<CR>` | insert, normal | Submit |
| `<Esc>` | insert, normal | Cancel |
| `<C-c>` | insert | Cancel |
| `<S-CR>` | insert | Newline |
| `<Tab>` / `<S-Tab>` | insert | Cycle comment type: Fix → Note → Question (diff pane comments only) |
| `<C-t>` | insert | Template picker (diff pane comments only) |

Submitting an empty input also discards the comment. The quick comment input has no types or templates, so only `<CR>`, `<Esc>`, `<C-c>` and `<S-CR>` are bound there. In the template picker, press a template's key to apply it, or `<Esc>` / `q` / `<C-t>` to back out.

### Branches panel

| Key | Action |
| --- | --- |
| `j` / `k` | Next / previous branch |
| `<CR>` | Diff the main branch against the selected branch |
| `<Space>` | Check out the branch (refuses on a dirty worktree) |
| `p` | Pull from remote |
| `n` | Create a new branch from the selected one |
| `d` | Delete the branch (confirms first) |
| `P` | Push to remote |
| `<C-d>` / `<C-u>` | Scroll the **diff pane** down / up |
| `<Tab>` / `l` | Focus the Commits panel |
| `h` | Focus the Files panel |
| `<C-l>` | Focus the diff pane |
| `<C-j>` | Focus the Commits panel |
| `<C-k>` | Focus the Files panel |
| `<Esc>` | Reset the diff base back to `HEAD` |
| `q` | Close the review |
| `<leader>s` | Copy & send to tmux |
| `<leader>rt` | Pick the tmux pane `<leader>s` sends to |
| `<leader>y` | Export comments to clipboard |
| `?` | Help overlay |

### Commits panel

| Key | Action |
| --- | --- |
| `j` / `k` | Next / previous commit, previewing its full diff |
| `<CR>` | Set the diff base to that commit and browse its files |
| `u` | Uncommit, soft reset the most recent commit (confirms first) |
| `P` | Push to remote |
| `<C-d>` / `<C-u>` | Scroll the **diff pane** down / up |
| `<Tab>` / `l` | Focus the Comments panel |
| `h` | Focus the Branches panel |
| `<C-l>` | Focus the diff pane |
| `<C-j>` | Focus the Comments panel |
| `<C-k>` | Focus the Branches panel |
| `<Esc>` | Reset the diff base back to `HEAD` |
| `q` | Close the review |
| `<leader>s` | Copy & send to tmux |
| `<leader>rt` | Pick the tmux pane `<leader>s` sends to |
| `<leader>y` | Export comments to clipboard |
| `?` | Help overlay |

### Comments panel

| Key | Action |
| --- | --- |
| `j` / `k` | Next / previous entry |
| `<CR>` | Jump to the comment in the diff. On a directory in tree view: collapse/expand |
| `d` | Delete the comment (confirms first) |
| `e` | Edit the comment |
| `t` | Toggle flat / tree grouping |
| `P` | Push to remote |
| `<C-d>` / `<C-u>` | Scroll the **diff pane** down / up |
| `<Tab>` | Focus the Files panel |
| `h` | Focus the Commits panel |
| `<C-l>` | Focus the diff pane |
| `<C-j>` | *(passthrough to global keymap)* |
| `<C-k>` | Focus the Commits panel |
| `<Esc>` | Reset the diff base back to `HEAD` |
| `q` | Close the review |
| `<leader>s` | Copy & send to tmux |
| `<leader>rt` | Pick the tmux pane `<leader>s` sends to |
| `<leader>y` | Export comments to clipboard |
| `?` | Help overlay |

### Quick comments panel

Quick comments are separate from review comments: they attach to any line of any buffer, outside the review UI, and show up as gutter signs. `:Review qc` adds one, `:Review qp` toggles the panel.

| Key | Action |
| --- | --- |
| `j` / `k` | Standard cursor movement |
| `<CR>` | Jump to the comment's file and line in the previous window |
| `L` | Preview the full comment text in a popup |
| `e` | Edit the comment |
| `d` | Delete the comment |
| `c` | Copy all quick comments to the clipboard as markdown |
| `q` / `<Esc>` | Close the panel |

## ⚙️ Configuration

Full defaults, copy-pasteable:

```lua
require("review").setup({
    keymaps = {
        toggle = nil,
    },
    diff = {
        base = "HEAD",
    },
    ui = {
        file_tree_width = 16,
        diff_view_mode = "unified",
    },
    navigation = {
        passthrough = true,
    },
    tmux = {
        target = ":!",
        auto_enter = false,
    },
    quick_comments = {
        keymaps = {
            add = nil,
            toggle_panel = nil,
        },
        panel = {
            width = 65,
            position = "right",
        },
        signs = {
            enabled = true,
        },
    },
    export = {
        context_lines = 3,
    },
    auto_refresh = {
        enabled = true,
        debounce_ms = 500,
    },
    persistence = {
        enabled = true,
    },
    gitlab = {
        preamble = "Post the following comments as discussions on the GitLab MR for branch `{branch}`. Each ### section is a separate discussion thread positioned on the file and line from its heading.\n\n",
    },
    log_level = "WARN",
    log_file = nil,
    templates = {
        { key = "e", label = "Extract", text = "Extract this into a separate function/component" },
        { key = "r", label = "Rename", text = "Rename to: " },
        { key = "m", label = "Move", text = "Move this to a separate file" },
        { key = "t", label = "Types", text = "Add proper types" },
        { key = "h", label = "Error handling", text = "Add error handling" },
        { key = "p", label = "Performance", text = "Performance concern: " },
        { key = "s", label = "Simplify", text = "Simplify this" },
        { key = "d", label = "Delete", text = "Remove this" },
    },
})
```

The `nil` entries are unset by default. No global keymaps are created unless you give them a value, and `log_file` falls back to the temp path described below.

- `keymaps.toggle`: global normal-mode key that toggles the review UI.
- `diff.base`: git revision the diff compares against. `"HEAD"` means "everything in the worktree".
- `ui.file_tree_width`: sidebar width as a **percentage** of total columns, not a column count.
- `ui.diff_view_mode`: `"unified"`, `"split"` (side-by-side) or `"inline"` on open. `v` toggles hunks only / whole file and `s` toggles side-by-side at runtime; a whole-file side-by-side has no config value, it is only reached with `v` in split or `s` from inline. `"inline"` (experimental) shows the working-tree file itself, with added lines highlighted and deleted lines drawn as virtual lines above the row they were removed from. It applies to working-tree reviews only; deleted files and binary files fall back to unified, and commit and branch ranges to a unified diff of the whole file. Comments attach to the new side only: deleted lines cannot be commented on yet.
- `navigation.passthrough`: when `true` (default), boundary `<C-h>`/`<C-j>`/`<C-k>`/`<C-l>` keys are not captured by the review UI, letting your global keymaps handle them. This enables seamless navigation with plugins like vim-tmux-navigator or smart-splits. When `false`, those keys are swallowed at the UI edges to keep focus inside the review.
- `tmux.target`: tmux target that `:Review send` pastes into. The default `":!"` is tmux's last active window (the paste goes to its active pane), which is normally the window you came from, usually the one running your agent. If the agent runs in another pane of Neovim's window, use `"!"`, the last active pane. Any target `tmux paste-buffer -t` accepts works instead, e.g. a named window `"CLAUDE"`, `"CLAUDE.0"` or a fully qualified `"session:window.pane"`.
- `tmux.auto_enter`: send `Enter` after pasting. Off by default so you can read the prompt before submitting it.
- `quick_comments.keymaps.add` / `.toggle_panel`: global keys for `:Review qc` and `:Review qp`.
- `quick_comments.signs.enabled`: gutter signs for quick comments.
- `export.context_lines`: lines of diff context included above and below each comment in the exported markdown.
- `auto_refresh`: a filesystem watcher re-renders the UI when files change on disk, debounced by `debounce_ms`. It walks the git root and watches each directory individually (libuv has no recursive watching on Linux), skipping `.git`, `node_modules`, `target`, `dist`, `build`, `.venv` and `vendor`, and stops at 2000 directories. Past that a warning goes to the log and the rest of the tree is not watched. The directory list is built when the UI opens, so directories created afterwards are picked up on the next open. The git directory's `HEAD`, `refs/` and `logs/` are watched on a separate channel, so new commits, branches and checkouts auto-refresh the Commits and Branches panels. The open diff refreshes too, even while the diff pane is focused: it is re-rendered only when its content changed, and the cursor stays on the same source line. Useful when an agent is writing while you read.
- `persistence.enabled`: remembers comments across sessions. State lives in `.git/review-session.json` and `.git/review-comments.json`, so nothing needs gitignoring.
- `gitlab.preamble`: template prepended to exported comments when GitLab MR mode is active (`:Review gitlab`). `{branch}` is replaced with the branch selected in the Branches panel. The default instructs an AI agent to post the comments as MR discussion threads.
- `log_level`: `"DEBUG"`, `"INFO"`, `"WARN"` or `"ERROR"`.
- `log_file`: path to write the log to. Unset by default, in which case the log goes to `review.nvim/review.log` under the system temp directory (`vim.uv.os_tmpdir()`, typically `/tmp/review.nvim/review.log`) so it gets cleaned up with the rest of temp. Set this to keep the log somewhere persistent. Either way the file rotates: once it passes 1 MB it is moved to `<path>.old` and a fresh one is started. `:Review log` opens the current file.
- `templates`: canned comment texts reachable with `<C-t>` in the diff comment input. A `text` ending in `": "` leaves the cursor at the end for you to finish; anything else submits immediately.

## 💬 Comments and export

The loop:

1. `:Review` opens the diff against `HEAD`, so you see whatever the agent just wrote.
2. Read the diff. Press `c` on a line to attach a comment, `<Tab>` to pick its type (Fix / Note / Question), `<CR>` to submit. Comments render as boxed virtual lines under the code and collect in the Comments panel.
3. `<Space>` on files in the Files panel to stage the parts you're keeping.
4. Close the review:
   - `q`: closes immediately, preserving the session so `:Review` picks up where you left off.
   - `<leader>s`: copies comments to the clipboard and sends them to the tmux target.
5. Paste into the agent, or let tmux do it for you.

`:Review export` and `:Review send [target]` do the same export without closing the UI.

The generated markdown looks like:

````markdown
# Code Review Comments

## src/api/client.ts

### [FIX] src/api/client.ts:42

```typescript
 const res = await fetch(url)
+return res.json()
 }
```

Handle a non-2xx response here.
````

For the tmux path, `tmux.target` names where the markdown is pasted. The default `":!"` is tmux's last active window, so the export lands in the active pane of whatever window you were in before Neovim, usually the one running your agent. If the agent shares Neovim's window, use `"!"` (last active pane) instead. If your agent lives somewhere fixed, set a name instead (`target = "CLAUDE"`, or a fully qualified `"session:window.pane"`), or pass one per call with `:Review send other-pane`. "Copy & Send" fails quietly outside tmux, you still get the clipboard copy.

To choose the pane interactively, press `<leader>rt`: it lists every pane on the tmux server, across all sessions (Neovim's own pane left out), through `vim.ui.select`, so fzf-lua, telescope or snacks render it when registered as the `vim.ui.select` handler. Picking a pane only sets the target, nothing is sent: `<leader>s`, `S` and `:Review send` without an argument go to that pane until you pick again or Neovim exits (closing the review keeps it). The first entry, `tmux.target` (`":!"` by default), goes back to the configured target; the entry in use is marked `*`. An explicit `:Review send <target>` still wins for that call.

## 📄 License

MIT
