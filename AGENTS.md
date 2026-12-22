# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Overview

review.nvim is a Neovim plugin for reviewing AI-generated code changes. `:Review` opens a dedicated tab of floating windows: a sidebar of five stacked floats (Branch, Files, Branches, Commits, Comments) on the left and a diff pane on the right. It browses git diffs, attaches typed comments to lines, and exports review feedback to the clipboard or tmux (designed for Claude Code workflows).

## Commands

```bash
# Lint
luacheck lua/

# Run all tests
make test

# Run a single test file
make test-file FILE=tests/test_diff.lua

# Format code
stylua lua/
```

## Workflow

After every code change, run `luacheck lua/` and `make test`. Fix ALL luacheck warnings (not just errors) before considering the task done — zero warnings is the target. When adding new features or logic to pure modules (non-UI, non-git-shelling), always add corresponding tests in `tests/`. If a module is testable (pure logic, no vim.api dependencies), it should have tests.

CI (`.github/workflows/ci.yml`) runs three jobs: `make test` on Neovim stable and nightly, `luacheck lua/`, and `stylua --check lua/` (pinned to stylua 2.5.2). Formatting is enforced, so run `stylua lua/` before committing or CI fails.

Behavior changes are documented in three places that are expected to stay in sync: `README.md`, `doc/review.txt` (vimdoc), and this file.

The plugin targets Neovim 0.10+; `plugin/review.lua` hard-refuses to load below that.

## Testing

Uses **mini.test** (from mini.nvim). Dependencies are auto-cloned into `.deps/` (gitignored) by the Makefile.

Test files live in `tests/` and follow the naming convention `test_<module>.lua`. Each test file requires only the modules it needs — the plugin is not loaded globally.

Shared fixtures and factories are in `tests/helpers.lua`.

Tested modules: `comment_types`, `config`, `core/diff`, `core/inline`, `core/word_diff`, `core/format`, `core/json_persistence`, `core/paths`, `export/markdown`, `quick_comments/markdown`, `quick_comments/state`, `state`. `core/git` is tested only for its pure parsers (`tests/test_git_parse.lua` covers name-status and commit-line parsing); everything in it that shells out to git is not. `ui/util` is tested only for `rename_buffer` and `step_file_index` (`tests/test_ui_util.lua`). `ui/help` is tested only for `welcome_lines` (`tests/test_help.lua`), `ui/file_picker` only for `build_items` (`tests/test_file_picker.lua`).

Not tested (integration-heavy): `core/async`, `core/log`, `core/persistence`, `core/watcher`, `commands`, `health`, `quick_comments/init`, `quick_comments/panel`, `quick_comments/persistence`, `quick_comments/signs`, `ui/*` (apart from `ui/util.rename_buffer`, `ui/util.step_file_index`, `ui/help.welcome_lines` and `ui/file_picker.build_items`).

## Architecture

```
lua/review/
├── init.lua                    # Public API: setup(), toggle(), open(), close(), export()
├── config.lua                  # Default config merged with user options
├── state.lua                   # Centralized state: comments, files, review status
├── comment_types.lua           # Static comment type definitions (note, fix, question)
├── commands.lua                # :Review command routing (registered from plugin/review.lua)
├── health.lua                  # :checkhealth review
├── core/
│   ├── git.lua                 # Git operations (diffs, status, staging) + pure parsers
│   ├── diff.lua                # Unified diff parsing into structured hunks
│   ├── inline.lua              # Inline mode layout: maps hunks onto working-tree file rows
│   ├── word_diff.lua           # Word-level changed-span detection for a pair of lines
│   ├── format.lua              # Date shortening, author initials, UTF-8 truncation
│   ├── paths.lua               # Path helpers (relative paths, fence language, test files)
│   ├── async.lua               # Coroutine-based async utilities
│   ├── log.lua                 # File-based logger (DEBUG/INFO/WARN/ERROR), rotates at 1 MB
│   ├── json_persistence.lua    # JSON file read/write, resolves paths inside the git dir
│   ├── persistence.lua         # Session persistence (wraps json_persistence + state)
│   └── watcher.lua             # Per-directory fs watchers for auto-refresh
├── ui/
│   ├── init.lua                # UI orchestration (open/close/toggle), wires panel callbacks
│   ├── layout.lua              # Floating-window tab layout (sidebar floats + diff pane)
│   ├── file_tree.lua           # Files panel: file list with status icons
│   ├── file_picker.lua         # <leader>rf changed-file picker (vim.ui.select)
│   ├── diff_view.lua           # Diff pane: diff, inline comments, comment input
│   ├── inline_view.lua         # Inline mode: working-tree file plus extmark/virt_lines decoration
│   ├── comment_list.lua        # Comments panel
│   ├── commit_list.lua         # Commits panel
│   ├── branch_list.lua         # Branches panel
│   ├── panel_keymaps.lua       # Keymaps shared by the sidebar panels
│   ├── push.lua                # Shared push action
│   ├── highlights.lua          # Highlight groups, re-applied on ColorScheme
│   ├── palette.lua             # Semantic color names the highlight groups are built from
│   ├── help.lua                # Help overlay built from tracked keymaps
│   └── util.lua                # UI utilities (buffer mapper, scrolling, type cycling)
├── quick_comments/
│   ├── init.lua                # Quick comments public API
│   ├── state.lua               # Quick comments state management
│   ├── panel.lua               # Side panel UI for quick comments
│   ├── markdown.lua            # Quick comments markdown export
│   ├── persistence.lua         # Quick comments persistence
│   └── signs.lua               # Gutter signs for quick comments
└── export/
    └── markdown.lua            # Export comments to clipboard/file/tmux
```

### Data Flow

1. User calls `:Review` → `commands.lua` routes to `ui/init.lua`
2. `layout.lua` creates a new tab and opens the sidebar floats plus the diff float
3. `git.lua` fetches changed files and diffs
4. `file_tree.lua` renders the file list, `diff_view.lua` renders the selected file's diff, the other panels render branches, commits and comments
5. Comments stored in `state.lua`, exported via `export/markdown.lua`

### Comparison Model

Everything the UI shows is derived from two fields in `state.lua`: `base` and `base_end`. They define the diff range, and every panel reads them rather than holding its own notion of what is being compared.

- `base = "HEAD"`, `base_end = nil` — working tree changes. This is the default and the reset target.
- `base = <rev>`, `base_end = <rev>` — a fixed range. Selecting a commit in the commits panel sets `base = <hash>~1`, `base_end = <hash>`; selecting a branch sets `base = <main branch>`, `base_end = <branch>`.
- `:Review commit <sha>` is the exception: it sets `base = <sha>` with `base_end = nil`, so it means "everything since that sha", not "that one commit".

`state.is_history_mode()` is just `base ~= "HEAD"`. `<Esc>` in any panel calls `ui.reset_to_head()`, which restores the default and refreshes every panel. Any revision arriving from user input or the session file must pass `git.is_safe_rev()` first, so a value like `--upload-pack=...` is not handed to git as an option.

### Comment Anchoring

`comment.line` is a display row in the current rendering, not a durable location — `diff_view.render_comments` overwrites it on every render via `display_row_for()`. The durable anchor is `original_line` plus `side` (`"old"` or `"new"`), captured from the source line when the comment is submitted; re-anchoring scans `render_lines` for the row whose source line matches on the matching side, and falls back to the old `comment.line` if the line no longer exists in the diff. Export prefers `original_line` when reporting a location. Anything that changes diff parsing or rendering must keep `original_line`/`side` intact, or comments silently drift onto the wrong lines.

### Inline Diff Mode (experimental)

`ui.diff_view_mode = "inline"` fills the diff pane's scratch buffer with the working-tree file (read from disk) and decorates it instead of rendering hunks. `core/inline.lua` maps parsed hunks onto file rows; `ui/inline_view.lua` draws them. Added lines are real rows, so `render_lines` has one entry per file row and a display row is the source line; `get_source_line` and `display_row_for` therefore work unchanged on the new side. Deleted lines have no row: they are `virt_lines` attached above the next surviving row (below the last row for deletions at EOF), and `M.current.inline.change_rows` drives `]c`/`[c` since pure deletions are invisible in `render_lines`. It only applies when `base_end == nil` and the file still exists; otherwise `render_diff_async` falls through to the unified renderer. Known gaps: `side = "old"` comments have nowhere to attach, and `v` leaves inline for unified.

### Session Persistence

Sessions live at `review-session.json` inside the resolved git dir (`git rev-parse --absolute-git-dir`), not the working tree, so worktrees and submodules get their own file. The format is versioned (`version = 1`); an unknown version is left untouched.

`core/persistence.lua` is deliberately conservative, and each guard exists because of a bug:

- Never overwrite or delete a file that exists but failed to parse, or one whose version is unsupported.
- Never save into a path different from the one loaded (cross-repo write).
- On close, the file is deleted only when comments were successfully exported; when the clipboard write does not land, the session is kept instead.
- If the file's mtime changed since load, the on-disk comments are merged in by id before writing, so two Neovim instances do not clobber each other. When state has no comments and the file changed, it is left in place rather than removed.
- Writes go through a pid-suffixed temp file plus rename.

Autosave (`VimLeavePre`) is registered from `plugin/review.lua`, so sessions persist even when `setup()` is never called.

### Key Patterns

- **State centralization**: All mutable state lives in `state.lua`
- **Namespace isolation**: Uses Neovim namespaces for extmarks/highlights
- **Async git**: `core/git.lua` carries two variants of most operations. The plain ones call `vim.system():wait()`; the `*_async` ones (`get_diff_async`, `get_changed_files_async`, `get_all_file_statuses_async`, `get_file_at_rev_async`, plus the `*_streaming` commit helpers) must run inside `async.run()` and use `async.system()`/`async.all()`, which are coroutine wrappers that yield until the callback fires. The hot render paths — file tree refresh, diff rendering, treesitter highlight fetch — use the async variants and fan out concurrent git calls with `async.all()`; everything else stays synchronous
- **Git root caching**: Cached to avoid repeated syscalls
- **Keymap tracking**: Panels register keymaps through `ui/util.lua`'s buffer mapper so `?` can render the help overlay from the same list
- **Welcome screen**: `ui.show_welcome()` fills the diff pane when no diff is shown, including on open when `file_tree` selects no file (`on_no_initial_file`: tree view lands on the root, or a clean tree). Its hints come from the curated `help.welcome_sections`, not from the registered keymaps, because the diff pane's keys are only bound after a diff renders. Keep it in sync when those keys change. `diff_view.setup_nav_keymaps` binds `<C-j>`, `<C-b>` and `]f`/`[f` on it (first/last file); anything unbound falls through to Neovim defaults, e.g. `]f` is "same as gf"
- **Navigation passthrough**: `config.navigation.passthrough` (default `true`) controls whether boundary `<C-h/j/k/l>` keys are bound to `<Nop>` at UI edges. When `true`, those keys are not captured, letting global keymaps (e.g. vim-tmux-navigator) handle them. Internal navigation (sidebar `<C-l>` to diff, diff `<C-h>` to sidebar, split-mode pane switching) is always bound regardless of this setting. The logic lives in `panel_keymaps.lua` and `diff_view.lua`.
- **Auto-refresh**: `core/watcher.lua` triggers `diff_view.render({ refresh = true })` on file and git-metadata changes, even while the diff pane is focused. A refresh compares the new `git diff` output to the last rendered one and returns early when unchanged (no buffer rewrite, no treesitter pass); otherwise it keeps the cursor on the same source line
- **Highlight defaults**: Groups in `highlights.lua` use the `ui/palette.lua` colors and are set with `default = true`, and re-applied on `ColorScheme` so they survive a theme change

## User Commands

- `:Review` – Toggle review UI
- `:Review close` – Close review UI
- `:Review export` – Export comments to clipboard
- `:Review send [target]` – Send comments to tmux pane
- `:Review commit <sha>` – Change git comparison base
- `:Review pick [count]` – Interactive commit picker
- `:Review qc` – Add a quick comment on the current line
- `:Review qp` – Toggle the quick comments panel
- `:Review gitlab` – Toggle GitLab MR mode (S prepends sync preamble with branch name)
- `:Review inline` – Open the UI in inline diff mode for that open only (`ui.open({ diff_mode = "inline" })`); reopens if already open
- `:Review log` – Open the log file in a new tab

`:Review` is registered from `plugin/review.lua`, so it exists without `setup()`.

## Logging

Log file: `review.nvim/review.log` under `vim.uv.os_tmpdir()` (typically `/tmp/review.nvim/review.log`). Temp is deliberate so it is cleaned up. Rotates at 1 MB: the current file becomes `<path>.old` and a fresh one starts.

Config: `log_level = "WARN"` (options: DEBUG, INFO, WARN, ERROR) and `log_file` (a path, defaults to nil, overrides the temp path). Set via `require("review").setup({ log_level = "DEBUG" })`.

Use `:Review log` to open the log file. Key flows logged: git operations (stage, commit, push), layout lifecycle, commit/amend UI flow.

## Code Style

StyLua configuration: 120-char lines, 4-space indentation, Unix line endings. Run `stylua lua/` before committing.
