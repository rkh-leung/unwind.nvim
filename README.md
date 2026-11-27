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
| `s` | Prompt for a name and save the session. |
| `E` | Open a Markdown investigation export. |
| `=` or `:w` | Review and synchronize staged edits. |
| `Backspace` (`<BS>`) | Discard staged edits. |
| `q` | Close this trace view. When the last view has staged changes, the prompt defaults to **Keep staged**. |

From a source window, `:UnwindAddBefore` and `:UnwindAddAfter` insert beside the active frame. Use `:UnwindAdd 3` to insert at position 3 in the full session order, including any frames hidden by the filter.

### Stage changes and sync across tabs

1. Focus the sidebar. Use `dd` to stage a deletion, cut and paste with `dd` and `p` to reorder, or use `yyp` to duplicate a frame. You can also insert a line such as `src/worker.lua:42` with `i` or `A` on a blank row. To create a blank row, use `:put =''`.
2. Check for `[+]` in the header. The footer switches to the sync and discard shortcuts while edits are staged. Use normal Vim undo and redo while editing.
3. To continue in another tab, toggle the sidebar there with `:UnwindSidebar`. The staged rows are shared. You can hide a sidebar with the same command and reopen it later.
4. Press `=` or run `:w` in any trace view. The confirmation lists additions, deletions, duplicates, and reordering. Choose **Sync**, **Discard**, or **Cancel**. Set `confirm_sync = false` to apply edits directly.

When the vendor filter is enabled, synchronization preserves hidden frames. Refresh updates file availability while preserving staged text. Resolve staged edits before switching sessions, clearing the active session, changing the filter, or running an action that changes the committed rows.

## Save and manage sessions

Open the session manager with `<leader>w` or `:UnwindMenu`. It lists actions to create a session or import the clipboard, the active session with frame counts and size, and the saved sessions for the project.

- Press `Enter` to run the selected action or open a saved session.
- Choose **Save current session...** for an unsaved session, or press `s` in the sidebar to name and save it.
- On a saved session row, press `r` to rename it or `d` to delete it.
- Press `q` or `Esc` to close the menu.

Untitled sessions live in memory. Saved sessions are stored as JSON under `stdpath("state")/unwind/`, keyed by project root. Changes to saved sessions, including synced frame edits and notes, persist across restarts. `:UnwindClear` clears the active session and its source decorations. Saved sessions remain available in the menu.

## Resolve paths and filter dependencies

Unwind checks the local checkout, translates common container and build prefixes such as `/app/` and `/var/task/`, and can resolve matching paths in sibling repositories. If a deployed path needs an explicit translation, set `path_mappings`. For example, this maps `/srv/service/src/main.lua` to `src/main.lua` under the session root:

```lua
require("unwind").setup({
  path_mappings = {
    ["/srv/service/"] = "./",
  },
})
```

Mappings are tried longest prefix first. Missing and non-file sources remain in the trace as `N/A` rows. Use `:UnwindRefresh` or `r` in the sidebar after a file appears, paths change, or Ruby dependencies are installed.

For Ruby traces, Unwind can resolve installed gems by version, Bundler Git gems, and standard-library files. It checks `.ruby-version`, `.tool-versions`, `mise.toml`, `.mise.toml`, and the `Gemfile` for version hints and supports rbenv, asdf, mise, chruby, RVM, and system Ruby. Run `:UnwindRubyInfo` to inspect the detected executable, version, and library paths.

Use `:UnwindToggleFilter` to hide or show vendor and out-of-workspace frames. Set `filter_out_of_project = true` to start new imported sessions with the filter enabled. Extend or replace the default `ignore_patterns` to match dependencies in your workspace.

## Search and export

- **Search.** Run `:UnwindSearch` or `:UnwindFind`, then select a frame. In `auto` mode, Unwind tries fzf-lua, Telescope, Snacks, and mini.pick in that order, with `vim.ui.select` as the fallback. Select `picker = "select"` to use the built-in fallback directly. With fzf-lua, `Ctrl-a` annotates a selection and `Ctrl-d` removes it from the session.
- **Quickfix.** Run `:UnwindQuickfix` to populate and open the quickfix list for the current frame view. Use `:cnext` and `:cprev` to navigate it.
- **Markdown.** Run `:UnwindExport` or press `E` in the sidebar. The scratch buffer contains the investigation path, notes, filter status, source extraction warnings, and byte count. In rendered Markdown, frames and their source blocks link to each other. Each block lists the trace lines that reference it. A recorded line outside the current file gets an inline warning, and context excerpts are reserved for in-range locations. Exports prefer loaded buffers, including unsaved source changes. Sync staged trace edits first to include them, then write the export with a command such as `:write /tmp/investigation.md`.
- **Compact signatures.** Run `:UnwindExport compact` for a deduplicated file index, one row per frame, inline failure reasons, and one copy of each declaration. It uses the same frame filter and preserves annotations and manual frame markers. Signature extraction uses Tree-sitter.

With a trace active, run `:checkhealth unwind` to see whether Neovim can load its language parsers. For a Java and Ruby trace, run `:TSInstall java ruby` if you use `nvim-treesitter`, then rerun the export once installation finishes. Full export uses context excerpts when a method can't be extracted.

## Command reference

| Command | Default global key | Action |
| --- | --- | --- |
| `:UnwindMenu` | `<leader>w` | Open or close the session manager. |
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
| `:UnwindRefresh` | | Recheck file availability while preserving staged edits. |
| `:UnwindToggleFilter` | | Toggle vendor and external frame filtering. |
| `:UnwindQuickfix` | | Open the current trace in quickfix. |
| `:UnwindExport [full\|compact]` | | Generate a Markdown investigation buffer with full source by default. |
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
| `export.fallback_context_lines` | `10` | Context lines on each side of the frame when method extraction falls back to a snippet. |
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

Register a picker by name and select it in setup or for one call. A picker receives normalized frame items, actions for jumping, deleting, and annotating, and any picker options.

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

Use `on_event(event, callback)` for `session_created`, `session_activated`, `session_changed`, and `session_deleted`. The callback receives the session. Pass the returned listener ID to `off_event(event, id)` to unsubscribe. The `unwind.hooks` module also provides named resolver, UI component, and exporter registries for integrations that retrieve and invoke their own extensions.

See the [maintainer guide](doc/breakdown.md) for the repository layout.
