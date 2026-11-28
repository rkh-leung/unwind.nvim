# unwind.nvim

Build and revisit debugging sessions in Neovim. A session is an ordered list of source locations. Import a stacktrace, record locations as you explore code, or combine both in one session. Unwind shows the trace in an editable sidebar and marks the active frame in the source buffer.

## Install

Unwind requires Neovim 0.10 or later. The core workflow uses Neovim and Lua. Clipboard import uses Neovim's `+` register, and Tree-sitter location lookup and fuzzy picker integrations use the parsers and plugins you have installed.

With `lazy.nvim`:

```lua
{
  "rkh-leung/unwind.nvim",
  main = "unwind",
  opts = {},
}
```

With other plugin managers, put the plugin on the runtime path and call `require("unwind").setup()` to install the default global mappings.

## Start a session

Open Neovim in the checkout you want to debug. The working directory at import becomes the session's project root and determines where Unwind looks up relative paths and saved sessions.

- **From a stacktrace.** Copy the trace and press `<leader>c`, or run `:UnwindClipboard`. Unwind creates an untitled session, opens the sidebar, and selects the first frame. Python traceback blocks are presented innermost first.
- **From a file or selection.** Run `:UnwindFile /tmp/trace.txt`, or visually select trace lines and run `:'<,'>UnwindSelection`. The selection command also accepts an explicit line range.
- **From pasted text.** Run `:UnwindInput` or `:Unwind`, paste the trace, then submit with `Ctrl-s` or `:w`. The paste window also accepts `:W` and `:Write`. In normal mode, press `q` or `Esc` to cancel. Run `:UnwindSidebar` to show the new session if the sidebar was closed.
- **From source.** Run `:UnwindAdd` in a file to record your location. With no active session, it also creates an untitled session. To open an empty session first, press `<leader>w` and select **New debugging session**.

Larger imports review sources in the background before opening the trace. Keep the originating window and buffer current until the review finishes.

The parser recognizes Raygun/.NET, Java, Rust backtraces and compiler diagnostics, Node.js/V8, Python, Ruby, and common `file:line[:column]` text. For manual locations, Unwind uses the enclosing function or method when an applicable Tree-sitter parser is available and falls back to the cursor location. It has language-specific adapters for Lua, Python, JavaScript, TypeScript, Rust, Go, C, C++, and Ruby.

## Navigate and edit the trace

`:UnwindSidebar` toggles the right-hand split in the current tab. Use `:UnwindBuffer` to show the same trace in the current window. All views share the active session and its staged edits. Frame jumps use a source window in the current tab and open a split there if necessary.

Use `]u` and `[u` to cycle frames or `]f` and `[f` to cycle through the first frame in each distinct file. The source buffer shows the active frame's position, file and line, and any note. It labels imported frames `[STACK FRAME]` and manual locations `[DEBUG PATH]`. The sidebar shortens long names to keep the line number visible and reflows clean rows when resized.

### Sidebar keys

These normal-mode keys also work in `:UnwindBuffer`.

| Key | Action |
| --- | --- |
| `?` | Open the shortcut guide. Close the guide with `Esc`, `q`, or `?`. |
| `Enter` | Open the frame under the cursor. |
| `o` / `O` | Add the source window's location after or before the selected frame. |
| `e` | Replace the selected frame with the source window's location. |
| `a` | Add or edit a single-line note. Submit an empty note to remove it. A `●` marks an annotated row. |
| `/` or `<leader>f` | Search frames with the configured picker. |
| `r` | Recheck file availability and source resolution. |
| `s` | Name and save an untitled session. Rename a saved session in the session manager. |
| `E` | Open a Markdown investigation export. |
| `=` or `:w` | Review and sync staged edits and verified line updates. |
| `Backspace` (`<BS>`) | Discard staged edits. |
| `q` | Close this trace view. When the last view has staged changes, the prompt defaults to **Keep staged**. |

From a source window, `:UnwindAddBefore` and `:UnwindAddAfter` insert beside the active frame. Use `:UnwindAdd 3` to insert at position 3 in the full session order, including any frames hidden by the filter.

### Stage changes and sync across tabs

1. Focus the sidebar. Use `dd` to stage a deletion, cut and paste with `dd` and `p` to reorder, or use `yyp` to duplicate a frame. You can also insert a line such as `src/worker.lua:42` with `i` or `A` on a blank row. To create a blank row, use `:put =''`.
2. Check for `[+]` in the header. The footer switches to the sync and discard shortcuts while edits are staged. Use normal Vim undo and redo while editing.
3. To continue in another tab, toggle the sidebar there with `:UnwindSidebar`. The staged rows are shared. You can hide a sidebar with the same command and reopen it later.
4. Press `=` or run `:w` in any trace view. The confirmation lists additions, deletions, duplicates, reordering, and verified line updates. Choose **Sync**, **Discard**, or **Cancel**. Set `confirm_sync = false` to apply edits directly.

When the vendor filter is enabled, synchronization preserves hidden frames. Refresh updates file availability while preserving staged text. Resolve staged edits before switching sessions, clearing the active session, changing the filter, or running an action that changes the committed rows.

## Save and manage sessions

Open the session manager with `<leader>w` or `:UnwindMenu`. It lists actions to create a session or import the clipboard, the active session with frame counts and size, and the saved sessions for the project.

- Press `Enter` to run the selected action or open a saved session.
- Choose **Save current session...** for an unsaved session, or press `s` in the sidebar to name and save it.
- On a saved session row, press `r` to rename it or `d` to delete it.
- Press `q` or `Esc` to close the menu.

Untitled sessions live in memory. Saved sessions are stored as JSON under `stdpath("state")/unwind/`, keyed by project root. Changes to saved sessions, including synced frame edits and notes, persist across restarts. `:UnwindClear` clears the active session and its source decorations. Saved sessions remain available in the menu.

Each project has one session file. If another Neovim instance changes that file after you open the session list, Unwind rejects the stale write and keeps your in-memory edits. Preserve any unsaved work you need, then reopen Neovim to load the current saved sessions. Older stores with zero line or column coordinates reopen at coordinate 1. Duplicate legacy names and IDs receive unique suffixes so both entries remain available. The next successful save writes the repaired values.

### Compare two saved traces

Run `:UnwindCompare` or choose **Compare saved traces...** from the session menu. Select the baseline first, then a second saved session from the same project. The read-only split shows additions, removals, source discrepancies, and checkout changes in trace order. It shows the first difference with nearby frames and separately identifies the first imported-frame sequence difference. The header shows the recorded primary checkout and runtime revision for both sessions. Press `q` to close the report or cancel a comparison that is still running.

The comparison uses all committed frames, including hidden vendor frames, repeated occurrences, and manual investigation steps. Matching uses repository paths and available line, column, and method information. An aligned coordinate with different captured text is flagged for review. A path or line change appears as a removal and an addition. The report leaves both sessions, the active session, and staged sidebar edits intact.

## Resolve paths and filter dependencies

Unwind checks the local checkout, translates common container and build prefixes such as `/app/` and `/var/task/`, and can resolve matching paths in sibling repositories. If a deployed path needs an explicit translation, set `path_mappings`. For example, this maps `/srv/service/src/main.lua` to `src/main.lua` under the session root:

```lua
require("unwind").setup({
  path_mappings = {
    ["/srv/service/"] = "./",
  },
})
```

Mappings are tried longest prefix first. Missing and non-file sources remain in the trace as `N/A` rows. Use `:UnwindRefresh` or `r` in the sidebar after a file appears, paths change, or Ruby dependencies are installed. Git and Ruby checks and larger source reviews can run while you continue editing. If reviewed sources change during a refresh, run it again to apply current results.

For Ruby traces, Unwind can resolve installed gems by version, Bundler Git gems, and standard-library files. It checks `.ruby-version`, `.tool-versions`, `mise.toml`, `.mise.toml`, and the `Gemfile` for version hints and supports rbenv, asdf, mise, chruby, RVM, and system Ruby. Run `:UnwindRubyInfo` to inspect the detected executable, version, and library paths.

Use `:UnwindToggleFilter` to hide or show vendor and out-of-workspace frames. Set `filter_out_of_project = true` to start new imported sessions with the filter enabled. Extend or replace the default `ignore_patterns` to match dependencies in your workspace.

## Search and export

- **Search.** Run `:UnwindSearch` or `:UnwindFind`, then select a frame. In `auto` mode, Unwind tries fzf-lua, Telescope, Snacks, and mini.pick in that order, with `vim.ui.select` as the fallback. Select `picker = "select"` to use the built-in fallback directly. With fzf-lua, `Ctrl-a` annotates a selection and `Ctrl-d` removes it from the session.
- **Quickfix.** Run `:UnwindQuickfix` to populate and open the quickfix list for the current frame view. Use `:cnext` and `:cprev` to navigate it. Quickfix rechecks captured source fingerprints when it builds the list. Locations that require source review are marked `[STALE]` and are invalid entries.
- **Markdown.** Run `:UnwindExport`, `:UnwindExport full`, or press `E` in the sidebar to export all committed frames in order, including vendor frames hidden in the sidebar and manual steps. In rendered Markdown, frames and their source blocks link to each other. Missing source and recorded lines outside the current file get inline warnings. Exports prefer loaded buffers, including unsaved source changes. Large reports build in slices while you keep the originating window and buffer current. Sync staged trace edits first to include them, then write the export with a command such as `:write /tmp/investigation.md`.
- **Compact signatures.** Run `:UnwindExport compact` for a deduplicated file index, one row per visible frame, inline failure reasons, and one copy of each declaration. It applies the sidebar filter and preserves annotations and manual frame markers. Signature extraction uses Tree-sitter.

To add investigation context, open `:UnwindMenu` and choose **Edit session note**. Use `:w` to apply the multiline note or `q` in normal mode to cancel. Save an empty editor to clear the note. It is stored with the session and appears as literal text near the top of both export formats.

## Git checkout provenance

Unwind records the local Git commit and branch when a session or source location is captured. Manual frames can record a different checkout, and frames in sibling repositories carry their own repository context. If you know the commit that produced a trace, include a `Runtime revision: <full SHA>` line in the trace or set it with `:UnwindRuntimeRevision <full SHA>`. Running the command without a SHA clears it.

Use `:UnwindRefresh` to check the current checkout and compare recorded lines against local source. Unwind stores a fingerprint of the captured line, which can flag changes even within the same checkout. A branch switch at the same SHA is shown as checkout context. Sessions without fingerprints can still show checkout changes.

If lines are added or removed around an unchanged named method, the sidebar shows the verified current line with a `~` suffix, such as `:42~`. Source writes in Neovim, reopening the trace, and `:UnwindRefresh` can reveal the shift. Navigation and quickfix use the verified line. Press `=` or run `:w` in the trace buffer to save the coordinate. Sync rechecks the written source and retains the first recorded location. Exports report pending shifts and include current source for those frames once you sync them. Saved comparison uses committed coordinates.

Verification uses exact Tree-sitter method and line fingerprints in the same file, with a supported parser and a source file up to 256 KiB. It works outside Git and requires no Git plugin. Older frames without a method fingerprint keep their recorded-line checks. Capture or replace a frame to start tracking its method.

Use `:UnwindLocation [frame]` or `g?` to inspect the recorded location. A `!` suffix marks a recorded line that needs review. For an edited or ambiguous method, or a move to another file, put the source cursor at the intended line and column and run `:UnwindReplace [frame]`, or select the row in the sidebar and press `e`. Frame numbers refer to the visible trace and default to the active frame. Replacement keeps the annotation and original recorded location and captures the new checkout. A refactor into another module follows the same workflow.

Git supplies the current SHA and branch once per repository per checkout check. Source discrepancies use the current file or loaded edits. Saved comparisons use the recorded snapshots alone.

With a trace active, run `:checkhealth unwind` to see whether Neovim can load its language parsers. For a Java and Ruby trace, run `:TSInstall java ruby` if you use `nvim-treesitter`, then rerun the export once installation finishes. Full export uses context excerpts when a method can't be extracted.

## Command reference

| Command | Default global key | Action |
| --- | --- | --- |
| `:UnwindMenu` | `<leader>w` | Open or close the session manager. |
| `:UnwindCompare` | | Compare two saved traces from the current project. |
| `:UnwindClipboard` | `<leader>c` | Import the `+` register into a new session. |
| `:Unwind [file]` | | Import a file, or open the paste window without an argument. |
| `:UnwindFile {file}` | | Import a stacktrace file. |
| `:[range]UnwindSelection` | | Import selected or explicitly ranged lines. |
| `:UnwindInput` | | Open the paste window. |
| `:UnwindAdd [index]` | | Add a source location at the configured or specified position. |
| `:UnwindAddBefore` / `:UnwindAddAfter` | | Insert beside the active frame. |
| `:UnwindSidebar` | | Toggle the current tab's sidebar. |
| `:UnwindBuffer` | | Show the trace in the current window. |
| `:UnwindNext` / `:UnwindPrev` | `]u` / `[u` | Cycle through frames. |
| `:UnwindNextFile` / `:UnwindPrevFile` | `]f` / `[f` | Cycle through distinct files. |
| `:UnwindSearch` / `:UnwindFind` | | Search for a frame. |
| `:UnwindAnnotate` | | Add or edit a note for the active frame. |
| `:UnwindRefresh` | | Recheck file availability and Git checkout information while preserving staged edits. |
| `:UnwindToggleFilter` | | Toggle vendor and external frame filtering. |
| `:UnwindQuickfix` | | Open the current trace in quickfix. |
| `:UnwindExport [full\|compact]` | | Generate a Markdown investigation buffer with full source by default. |
| `:UnwindLocation [frame]` | | Show the recorded checkout and source discrepancies. |
| `:UnwindReplace [frame]` | | Replace a frame with the current source cursor location. |
| `:UnwindRuntimeRevision [sha]` | | Set or clear the trace runtime commit. |
| `:UnwindRubyInfo` | | Show Ruby environment diagnostics. |
| `:UnwindClear` | | Clear the active session and source decorations. |

## Configuration

Pass any of these options to `require("unwind").setup({ ... })`.

| Option | Default | Purpose |
| --- | --- | --- |
| `filter_out_of_project` | `false` | Start imported sessions with vendor and external frames hidden. |
| `path_mappings` | `{}` | Map remote path prefixes to absolute or project-relative local paths. |
| `ignore_patterns` | `{ "shared/bundle/", "vendor/bundle/", "/gems/", "node_modules/", "^/usr/" }` | Paths to classify as vendor frames. Accepts literal substrings and Lua patterns. |
| `max_input_bytes` | `2 * 1024 * 1024` | Limit command ingestion to 2 MiB by default. |
| `max_frames` | `1000` | Limit retained parsed frames. The configured value can be at most `20000`. |
| `add_position` | `"after_active"` | Default for `:UnwindAdd`. Also accepts `"before_active"` and `"end"`. |
| `confirm_sync` | `true` | Show a summary and confirmation before syncing staged rows. |
| `picker` | `"auto"` | Use `"fzf-lua"`, `"telescope"`, `"snacks"`, `"mini.pick"`, `"select"`, a registered name, or a Lua function. |
| `picker_opts` | `{}` | Options passed to the selected picker integration. The built-in `vim.ui.select` fallback uses its own defaults. |
| `export.fallback_context_lines` | `10` | Total lines in the fallback excerpt around the frame. |
| `keymaps` | See below | Configure global normal-mode mappings. Set to `false` to disable them. |
| `force_keymaps` | `false` | Allow Unwind's global mappings to override existing mappings. |

```lua
require("unwind").setup({
  keymaps = {
    menu = "<leader>w",
    clipboard = "<leader>c",
    next = "]u",
    prev = "[u",
    next_file = "]f",
    prev_file = "[f",
  },
})
```

To disable an individual global mapping, set its value to `false`. The sidebar's buffer-local shortcuts remain available with `keymaps = false`.

## Lua integrations

Use `require("unwind").ingest(text)` to parse text and activate a session from Lua. It updates any existing trace views without opening a sidebar in a tab that had none. Use `get_frames()` to read the current frame list, or `get_frames({ all = true })` to include frames hidden by the filter.

### Custom picker

Register a picker by name and select it in setup or for one call. A picker receives normalized frame items, actions for jumping, deleting, and annotating, and any picker options. Actions follow the selected frame through reorders and ignore results from a different active session.

```lua
local unwind = require("unwind")

unwind.register_picker("my-picker", function(items, actions, opts)
  vim.ui.select(items, {
    prompt = opts.prompt or "Select a frame",
    format_item = function(item) return item.display end,
  }, function(item)
    if item then actions.jump(item) end
  end)
end)

unwind.setup({ picker = "my-picker", picker_opts = { prompt = "Debug frames" } })
-- Or use unwind.search({ picker = "my-picker" }) for a single search.
```

### Async parsing and lifecycle hooks

`parse_async` parses text in a background Neovim process and passes parsed frames or an error to the callback. The async API returns frames for your integration to use. Interactive imports use the in-process parser to create and activate a session.

```lua
local unwind = require("unwind")

local job = unwind.parse_async(trace_text, function(frames, err)
  if err then
    vim.notify(err, vim.log.levels.ERROR)
    return
  end
  vim.notify(("Parsed %d frames"):format(#frames))
end)

-- To cancel an in-flight job, call unwind.cancel_parse_async(job).
```

Starting a new worker cancels the previous job. The worker uses `nvim` from `PATH` and can fall back to parsing in-process.

Use `on_event(event, callback)` for `session_created`, `session_activated`, `session_changed`, and `session_deleted`. The callback receives the session. `session_changed` includes successful filter changes and saved trace edits. Pass the returned listener ID to `off_event(event, id)` to unsubscribe. The `unwind.hooks` module also provides named resolver, UI component, and exporter registries for integrations that retrieve and invoke their own extensions.

See the [maintainer guide](doc/breakdown.md) for the repository layout.
