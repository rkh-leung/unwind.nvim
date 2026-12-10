# unwind.nvim

Build and revisit debugging sessions in Neovim. A session is an ordered list of source locations. Import a stacktrace, record locations as you explore code, or combine both in one session. Unwind shows the trace in an editable sidebar and marks the active frame in the source buffer.

## Install

Unwind requires Neovim 0.12.7 or later. Linux and macOS are the primary support platforms. GitHub Actions runs the test suite on Linux with the latest stable Neovim release. macOS testing is local. The core workflow uses Neovim and Lua. Clipboard import uses Neovim's `+` register, and Tree-sitter location lookup and fuzzy picker integrations use the parsers and plugins you have installed.

The optional walkthrough chat uses a signed-in Codex CLI on `PATH`. Attachments and external MCP hosting also require `python3` (3.8 or later). See the [MCP reference](doc/mcp.md) for host setup and the tested CLI version.

With `lazy.nvim`:

```lua
{
  "rkh-leung/unwind.nvim",
  main = "unwind",
  opts = {},
}
```

With other plugin managers, put the plugin on the runtime path and call `require("unwind").setup()` to install the default global mappings.

## Quick demo: Walk through Unwind itself

With Unwind installed, open the runtime capture from the `unwind.nvim` checkout.

```sh
nvim -c 'Unwind doc/unwind_call_trace.txt'
```

Neovim opens the `:UnwindClipboard` command definition on the left. Press `]u` to follow clipboard import through `from_clipboard`, `parse_for_import`, session activation, and the first source jump. Press `[u` to go back, or focus the sidebar and press Enter on any row. Press `a` on a sidebar row to add a note and `s` to save the session. The [capture](doc/unwind_call_trace.txt) explains how the rows were collected and labels the later workflows, including sync, persistence, and walkthrough approval.

To try the Codex walkthrough, run `:UnwindWalkthrough` and select the clipboard import frames. Press `i` to inspect the attachment. Back in the chat, press `e` and ask for a draft explaining how clipboard import reaches the first source jump. Return to Normal mode and press `y` to approve and send. Press `o` when the draft is ready to open it as an editable trace with notes.

## Start a session

Open Neovim in the checkout you want to debug. A new import or manual investigation uses the working directory as its project root. An active session keeps that root when you change directories. After `:UnwindClear`, the next manual investigation and the session manager use the current directory.

- **From a stacktrace.** Copy the trace and press `<leader>c`, or run `:UnwindClipboard`. Unwind creates an untitled session, opens the sidebar, and selects the first frame. Python traceback blocks are presented innermost first.
- **From a file or selection.** Run `:Unwind /tmp/trace.txt`, or visually select trace lines and run `:'<,'>UnwindSelection`. The selection command also accepts an explicit line range.
- **From pasted text.** Run `:Unwind`, paste the trace, then submit with `Ctrl-s` or `:w`. In normal mode, press `q` or `Esc` to cancel. Run `:UnwindSidebar` to show the new session if the sidebar was closed.
- **From source.** Run `:UnwindAdd` in a file to stage your location. With no active session, it creates an untitled trace. Press `=` or run `:w` in the trace to commit the addition.

Larger imports review sources in the background before opening the trace. Keep the originating window and buffer current until the review finishes.

An import reports how many frames it retained, including frames hidden by the sidebar filter. It warns when the byte limit cuts the input or the frame limit drops a recognized frame. If the byte limit cuts a line in the middle, Unwind skips that line. If both limits apply, the summary names both. Reaching the frame limit exactly, with only non-frame text left, does not produce a warning.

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
| `o` / `O` | Stage the source window's location after or before the selected frame. |
| `e` | Stage a replacement at the source window's location. |
| `a` | Stage a single-line note. Submit an empty note to remove it. A `●` marks an annotated row. |
| `/` or `<leader>f` | Search frames with the configured picker. |
| `r` | Recheck file availability and source resolution. |
| `R` | [Review and stage repairs in bulk](#repair-stale-frames-in-bulk). |
| `s` | Name and save an untitled session. Rename a saved session in the session manager. |
| `E` | Open a Markdown investigation export. |
| `=` or `:w` | Review and sync staged edits and verified line updates. |
| `Backspace` (`<BS>`) | Discard staged edits. |
| `q` | Close this trace view. When the last view has staged changes, the prompt defaults to **Keep staged**. |

From a source window, `:UnwindAddBefore` and `:UnwindAddAfter` stage a frame beside the active frame. Use `:UnwindAdd 3` to stage an insertion at position 3 in the full committed order, including hidden frames. An explicit index must be a whole number from 1 through the committed frame count plus one. Omit it to use the configured insertion position.

### Stage changes and sync across tabs

1. Focus the sidebar. Use `dd` to stage a deletion, cut and paste with `dd` and `p` to reorder, or use `yyp` to duplicate a frame. You can also insert a line such as `src/worker.lua:42` with `i` or `A` on a blank row. To create a blank row, use `:put =''`.
2. Check for `[+]` in the header. Additions, annotations, replacements, and Lua frame moves and deletions all use the same staged trace as native row edits. Use normal Vim undo and redo while editing. Use `a`, `e`, `o`, and `O` on the draft without syncing first.
3. To continue in another tab, toggle the sidebar there with `:UnwindSidebar`. The staged rows are shared. You can hide a sidebar with the same command and reopen it later.
4. Press `=` or run `:w` in any trace view to commit the edits and write a saved session to disk. The confirmation lists additions, deletions, duplicates, reordering, and verified line updates. Choose **Sync**, **Discard**, or **Cancel**. Set `confirm_sync = false` to skip the confirmation at sync time.

Undo can restore a discarded draft. A successful sync that commits changes starts a fresh undo history for the trace buffer.

When the vendor filter is enabled, synchronization preserves hidden frames. Refresh updates file availability while preserving staged text. Resolve staged edits before switching sessions, clearing the active session, changing the filter, or running an action that changes the committed rows.

## Save and manage sessions

Open the session manager with `<leader>w` or `:UnwindMenu`. It lists actions to create a session or import the clipboard, the active session with frame counts and size, and the saved sessions for the project.

- Press `Enter` to run the selected action or open a saved session.
- Choose **Save current session...** for an unsaved session, or press `s` in the sidebar to name and save it.
- On a saved session row, press `r` to rename it or `d` to delete it.
- Press `q` or `Esc` to close the menu.

The sidebar labels sessions **Imported stack trace** or **Generated code walkthrough** when their origin is known. The label travels with the saved session. Untitled sessions live in memory. Saved sessions are stored as JSON under `stdpath("state")/unwind/`, keyed by project root. Changes to saved sessions, including synced frame edits and notes, persist across restarts. `:UnwindClear` clears the active session and its source decorations. Saved sessions remain available in the menu.

Each project has one session file. If another Neovim instance changes it, Unwind rejects a stale write. Choose **Reload saved sessions** in `:UnwindMenu`, then retry the action. Reload opens the latest version of the active saved trace if it still exists. If you have staged sidebar edits, you can keep them in an unsaved copy or cancel the reload. Sync and save the copy under a new name to keep it. A trace deleted on disk also stays open as an unsaved copy.

Older stores with zero line or column coordinates reopen at coordinate 1. Duplicate legacy names and IDs receive unique suffixes so both entries remain available. The next successful save writes the repaired values.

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

Use `:UnwindToggleFilter` to hide or show vendor and out-of-workspace frames. If the selected occurrence remains visible, the selection stays on that occurrence even when another frame shares its location. Set `filter_out_of_project = true` to start new imported sessions with the filter enabled. Extend or replace the default `ignore_patterns` to match dependencies in your workspace.

## Search and export

- **Search.** Run `:UnwindSearch` for visible frames or `:UnwindSearch!` to include hidden frames. Selecting a hidden frame opens its source while preserving the sidebar filter and selection. In `auto` mode, Unwind tries fzf-lua, Telescope, Snacks, and mini.pick in that order, with `vim.ui.select` as the fallback. Select `picker = "select"` to use the built-in fallback directly. With fzf-lua, `Ctrl-a` annotates a selection and `Ctrl-d` removes it from the session.
- **Quickfix.** Run `:UnwindQuickfix` to populate and open the quickfix list for the current frame view. Use `:cnext` and `:cprev` to navigate it. Verified shifts use the updated line. Stale recorded locations still have jump targets when the recorded line is available. Quickfix rechecks captured fingerprints and honors `autoread` for unmodified buffers that changed on disk. It preserves unsaved edits. An outdated buffer that could not reload has no jump target. Reload the source and run `:UnwindQuickfix` again to rebuild the entry.
- **Markdown.** Run `:UnwindExport`, `:UnwindExport full`, or press `E` in the sidebar to export all committed frames in order, including vendor frames hidden in the sidebar and manual steps. In rendered Markdown, frames and their source blocks link to each other. Missing source and recorded lines outside the current file get inline warnings. Exports prefer loaded buffers, including unsaved source changes. Large reports build in slices while you keep the originating window and buffer current. Sync staged trace edits first to include them, then write the export with a command such as `:write /tmp/investigation.md`.
- **Compact signatures.** Run `:UnwindExport compact` for a deduplicated file index, one row per visible frame, inline failure reasons, and one copy of each declaration. It applies the sidebar filter and preserves annotations and manual frame markers. Signature extraction uses Tree-sitter. Use `:UnwindExport compact all` to include hidden frames, or `:UnwindExport visible` (equivalent to `:UnwindExport full visible`) to limit a full report to the sidebar view.

To add investigation context, open `:UnwindMenu` and choose **Edit session note**. Use `:w` to apply the multiline note or `q` in normal mode to cancel. Save an empty editor to clear the note. It is stored with the session and appears as literal text near the top of both export formats.

### Codex walkthrough

Open a trace and run `:UnwindWalkthrough`. The chat belongs to that session and initially selects its visible committed frames. The selector lists hidden and repeated occurrences individually. Press Space on a row or visual range to toggle it, `a` to select all, `x` to clear, or `R` to restore the visible selection from the capture. The selector flags changes to committed evidence or sidebar visibility and keeps the captured selection until you edit or recapture it. Press `r` to recapture the committed trace and seed the selection from the current sidebar. Sync staged trace edits first to include them in a recapture.

Press `i` to inspect the exact attachment JSON and use `:write {file}` to save it. `:UnwindExport mcp` inspects the current selector's attachment or the sole match for the active trace. The attachment contains ordered frame IDs, display paths, one-based lines and byte columns, optional methods, and frame origins. Distinct external files get separate redacted labels. Source excerpts, raw telemetry, checkout details, and trace notes are outside the attachment. Anything you write in the request or explicitly include as draft context goes into the prompt.

Press `e` to edit **Request**, return to Normal mode, then press `y` to approve the selected frames and send to Codex. Use `:UnwindWalkthrough!` for a separate free-text chat or clear the selection for a turn without an attachment. Press `p` to inspect the exact prompt text. Follow-ups replay earlier user and assistant messages and may retain previously shared context. An earlier frame reference includes its snapshot ID. Use `d` to add a completed draft step to the next prompt or `D` to clear included steps. `:UnwindWalkthroughNew[!]` replaces the chat for the current session and mode, clears its history and unsent request, and cancels any running turn in that chat.

Each successful turn displays the reply, any validated draft, available token counts, and the MCP-call count when calls were observed. Press `o` to open the latest completed draft as an editable Unwind session. Use Enter to jump, `a` to edit a step, and `s` to save. A draft can select up to 64 distinct frame IDs. Press `q` to hide the chat, or Ctrl-C in Normal mode to cancel the current turn. Reopen the chat from its source trace in the same Neovim process to recover its history and unsent request.

#### Use the MCP plugin from another host

Run `:UnwindWalkthroughStart` to open the same frame selector. Press `i` to inspect the attachment and `y` to approve and publish it for an external host. Neovim prints the exchange ID and the local directory. Press `q` to close the selector. Published exchanges remain available until you close them or exit Neovim. To install the package for an independent Codex session, run from the repository root:

```sh
codex plugin marketplace add ./mcp
codex plugin add unwind@unwind-local
```

Launch the host with `UNWIND_EXCHANGE=/path/to/exchange codex` and ask it to use `read_investigation` and `propose_walkthrough`. Attachment reads return up to 50 frames. If a result includes `next_after`, pass it as `after` with the returned `snapshot` to continue. A stdio host can launch `python3 /absolute/path/to/mcp/unwind/server.py /path/to/exchange`. In the publishing Neovim process, run `:UnwindWalkthroughOpen [exchange-id]` to validate and open a proposal, or `:UnwindWalkthroughClose [exchange-id]` to remove the exchange and its draft. Both commands show a picker when the ID is omitted. See the [MCP reference](doc/mcp.md) for the tool arguments and response format.

## Git checkout provenance

Unwind records the local Git commit and branch when a session or source location is captured. Manual frames can record a different checkout, and frames in sibling repositories carry their own repository context. The runtime revision identifies the commit that produced the trace and is read automatically from a `Runtime revision: <full SHA>` line when present.

Unwind automatically compares an imported frame's recorded line with the runtime source when the revision and file are available in local Git. A line whose text differs is marked `Stale` for review. When the trace has no runtime revision or Git cannot supply the file, Unwind falls back to the other source checks. Runtime source reads are local and limited to text blobs up to 256 KiB, with up to 4 MiB of new blob data per review.

After you change a path mapping, run `:UnwindRefresh`. A frame whose mapped file differs from its recorded source is marked `Stale`. Navigation opens the current mapping for review, and an explicit replacement records the new location.

Use `:UnwindRefresh` to check the current checkout and compare recorded lines against local source. Unwind stores a fingerprint of the captured line, which can flag changes even within the same checkout. A branch switch at the same SHA is shown as checkout context. Sessions without fingerprints can still show checkout changes.

Recorded-line checks work with imported stack traces such as Raygun's copied trace and plain `file:line` entries. They use the local file bounds and available fingerprints. With a supported Tree-sitter parser, Unwind can also flag an imported coordinate outside the unique declaration of its named function.

If lines are added or removed around an unchanged named method, the sidebar shows the verified current line with a `~` suffix, such as `:42~`. Source writes in Neovim, reopening the trace, and `:UnwindRefresh` can reveal the shift. Navigation and quickfix use the verified line. Press `=` or run `:w` in the trace buffer to save the coordinate. Sync rechecks the written source and retains the first recorded location. Exports report pending shifts and include current source for those frames once you sync them. Saved comparison uses committed coordinates.

Verification uses exact Tree-sitter method and line fingerprints in the same file, with a supported parser and a source file up to 256 KiB. It works outside Git and requires no Git plugin. When a runtime SHA is available, Unwind can also verify a nearby shift without a parser when the recorded line and both adjacent lines match at one location. Ambiguous or changed source stays stale. Capture or replace a frame to start tracking its method.

A `Stale` label in your colorscheme's diagnostic error color marks a recorded location that needs review. Enter and quickfix can still open the recorded line when the file and line are available. Press `R` to review unresolved locations in bulk. Verified line shifts already use the updated coordinate. If a captured method changes and Unwind cannot verify the move, the row stays stale until you provide a destination.

To choose the replacement yourself, place the source cursor at the intended line and column, then run `:UnwindReplace [frame]` or press `e` on that sidebar row. Frame numbers refer to the visible trace and default to the active frame. Press `=` or run `:w` in the trace to save the edit, or press `Backspace` to discard it. A committed replacement preserves the original recorded location and annotation.

Git supplies the current SHA and branch once per repository per checkout check. Source discrepancies use the current file or loaded edits. Saved comparisons use the recorded snapshots alone.

With a trace active, run `:checkhealth unwind` to see whether Neovim can load its language parsers. For a Java and Ruby trace, run `:TSInstall java ruby` if you use `nvim-treesitter`, then rerun the export once installation finishes. Full export uses context excerpts when a method can't be extracted.

### Repair stale frames in bulk

1. **Open the repair buffer.** Press `R` in the sidebar or the trace view opened by `:UnwindBuffer`. The editable buffer lists stale and missing frames, including hidden frames, alongside any repairs you already staged. The numbers refer to the full trace order.
2. **Review the populated rows.** An uncommented row contains a proposed or staged destination, highlighted like an added line in a Git diff. After the inline `#`, the recorded location uses removed-line highlighting and is followed by the match details. Unwind proposes a unique matching source line or declaration in the same file. A row starting with `#` shows a recorded location that needs a destination.

   ```text
   2    lua/unwind/init.lua:480:1    # lua/unwind/init.lua:467:1 · matching declaration
   ```

   This row proposes moving frame 2 from line 467 to line 480. Leave the row as is to accept it, edit the destination to choose another local `file:line:column`, or delete the row with `dd` to skip it. To repair a commented row, remove its leading `#` and replace the recorded coordinates with the intended destination.
3. **Stage and revise.** Run `:w` in the repair buffer to validate and stage the batch. Large reviews and writes validate in the background. Keep the originating trace view current while the review opens. During validation, edits to the repair buffer cancel that write so you can submit again. Press `R` again before syncing to change a staged destination or repair more frames. Skipping a row leaves its current draft state as is. Press `q` to close the repair buffer and discard edits to that batch.
4. **Sync the trace.** Press `=` or run `:w` in the trace buffer to commit the staged repairs. Press `Backspace` there to discard them. Sync writes an already saved session to disk. For an untitled trace, press `s` afterward to name and save it.

## Command reference

See the [command audit](doc/command-audit.md) for each command's role, overlap, and compatibility status.

| Command | Default global key | Action |
| --- | --- | --- |
| `:UnwindMenu` | `<leader>w` | Open or close the session manager. |
| `:UnwindCompare` | | Compare two saved traces from the current project. |
| `:UnwindClipboard` | `<leader>c` | Import the `+` register into a new session. |
| `:Unwind [file]` | | Import a file, or open the paste window without an argument. |
| `:[range]UnwindSelection` | | Import selected or explicitly ranged lines. |
| `:UnwindAdd [index]` | | Stage a source location at the configured or specified position. |
| `:UnwindAddBefore` / `:UnwindAddAfter` | | Insert beside the active frame. |
| `:UnwindSidebar` | | Toggle the current tab's sidebar. |
| `:UnwindBuffer` | | Show the trace in the current window. |
| `:UnwindNext` / `:UnwindPrev` | `]u` / `[u` | Cycle through frames. |
| `:UnwindNextFile` / `:UnwindPrevFile` | `]f` / `[f` | Cycle through distinct files. |
| `:UnwindSearch[!]` | | Search visible frames, or include hidden frames with `!`. |
| `:UnwindAnnotate` | | Stage a note change for the active frame. |
| `:UnwindRefresh` | | Recheck file availability and Git checkout information while preserving staged edits. |
| `:UnwindToggleFilter` | | Toggle vendor and external frame filtering. |
| `:UnwindQuickfix` | | Open the current trace in quickfix. |
| `:UnwindExport [full\|compact] [all\|visible]` | | Export a Markdown investigation report. |
| `:UnwindExport mcp` | | Inspect a walkthrough attachment as JSON. |
| `:UnwindWalkthrough[!]` | | Open or resume Codex chat. Use `!` for free-text chat. |
| `:UnwindWalkthroughNew[!]` | | Start a fresh Codex chat, with or without an attachment. |
| `:UnwindWalkthroughStart` | | Select and publish frames for an external MCP host. |
| `:UnwindWalkthroughOpen [exchange-id]` | | Open a draft from an approved external exchange. |
| `:UnwindWalkthroughClose [exchange-id]` | | Remove an approved external exchange. |
| `:UnwindReplace [frame]` | | Stage a replacement at the current source cursor. |
| `:UnwindRubyInfo` | | Show Ruby environment diagnostics. |
| `:UnwindClear` | | Clear the active session and source decorations. |

## Configuration

Pass any of these options to `require("unwind").setup({ ... })`.

| Option | Default | Purpose |
| --- | --- | --- |
| `filter_out_of_project` | `false` | Start imported sessions with vendor and external frames hidden. |
| `path_mappings` | `{}` | Map remote path prefixes to absolute or project-relative local paths. |
| `ignore_patterns` | `{ "shared/bundle/", "vendor/bundle/", "/gems/", "node_modules/", "^/usr/" }` | Paths to classify as vendor frames. Accepts literal substrings and Lua patterns. |
| `max_input_bytes` | `2 * 1024 * 1024` | Limit the bytes considered during import. Minimum `1`. |
| `max_frames` | `1000` | Limit retained parsed frames. Range `1` to `20000`. |
| `add_position` | `"after_active"` | Default for `:UnwindAdd`. Also accepts `"before_active"` and `"end"`. |
| `confirm_sync` | `true` | Show a summary and confirmation before syncing staged rows. |
| `picker` | `"auto"` | Use `"fzf-lua"`, `"telescope"`, `"snacks"`, `"mini.pick"`, `"select"`, a registered name, or a Lua function. |
| `picker_opts` | `{}` | Options passed to the selected picker integration. The built-in `vim.ui.select` fallback uses its own defaults. |
| `export.fallback_context_lines` | `10` | Total lines in the fallback excerpt around the frame. Minimum `0`. |
| `keymaps` | See below | Configure global normal-mode mappings. Set to `false` to disable them or `true` to restore the defaults. |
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

Numeric counts must be finite and are rounded down when used. Set an individual global mapping to `false` to disable it or `true` to restore its default. The sidebar's buffer-local shortcuts remain available with `keymaps = false`.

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

Starting a new nonempty parse cancels the previous job. The worker uses the running Neovim executable. If the worker fails, Unwind can fall back to parsing in-process.

Use `on_event(event, callback)` for `session_created`, `session_activated`, `session_changed`, and `session_deleted`. The callback receives the session. `session_changed` fires after a successful mutation and any required disk write. The visible frames, file groups, and active selection are ready when listeners run. Editor redraw and source navigation can follow the callback. Pass the returned listener ID to `off_event(event, id)` to unsubscribe. The `unwind.hooks` module also provides named resolver, UI component, and exporter registries for integrations that retrieve and invoke their own extensions.

See the [Lua API reference](doc/api.md) for function signatures, frame item fields, lifecycle events, and compatibility helpers. In Neovim, use `:help unwind-api`. See the [maintainer guide](doc/breakdown.md) for the repository layout.
