# Unwind command audit

This inventory covers all 28 global Ex commands registered in [plugin/unwind.lua](../plugin/unwind.lua), the input editor, the [Lua facade](api.md), and the external walkthrough tools. It checks command arguments, implementation paths, mappings, and workflow tests. Private user mappings, scripts, and downstream Lua consumers are outside the audit.

Runtime revision is trace provenance. Import reads it from the trace, and saved sessions carry it forward. Source review and reports consume that value directly. The former manual setter was an additional way to change the metadata and has been removed.

## Import and session management

| Command | Intended functionality | Usage and disposition |
| --- | --- | --- |
| `:Unwind [file]` | Import a trace file or open a paste buffer when invoked without an argument. | Canonical general entry point. Keep both forms. |
| `:UnwindClipboard` | Read the `+` register, import a new trace, and show it in the sidebar. | Default `<leader>c` workflow. The session menu offers the same operation. Keep for mappings and direct invocation. |
| `:[range]UnwindSelection` | Import the full lines of an Ex range. An invocation without a range uses the stored visual selection in the current buffer. | Keep for logs and stack traces already open in Neovim. |
| `:UnwindMenu` | Toggle the session manager for creating, opening, naming, annotating, reloading, and deleting sessions. | Default `<leader>w` workflow. Use **Reload saved sessions** after a save conflict. Also provides clipboard import and saved trace comparison shortcuts. Keep. |
| `:UnwindCompare` | Select and compare two committed saved traces from the current project. | Keep for direct use. The menu calls the same comparator. |
| `:UnwindClear` | End the active investigation and cancel pending import, refresh, export, and comparison selection after staged edits are resolved. | Keep as the explicit way to leave an investigation. Saved files remain available in their project. |

## Recording, editing, and reviewing frames

| Command | Intended functionality | Usage and disposition |
| --- | --- | --- |
| `:UnwindAdd [index]` | Stage the source cursor's location using the configured insertion position or a whole-number position in the committed trace. Starts a session if needed. | Canonical manual recording command. Sync commits the staged addition. |
| `:UnwindAddBefore` | Capture the source location before the active frame. | Keep for source-window navigation and user mappings. The sidebar's `O` uses the row under the cursor. |
| `:UnwindAddAfter` | Capture the source location after the active frame. | Keep as the explicit after-active action when `add_position` is configured differently. The sidebar's `o` uses the row under the cursor. |
| `:UnwindAnnotate` | Prompt for a single-line note on the active frame. Blank input clears it. | Keep for source-window use. The sidebar and picker can annotate a chosen occurrence. |
| `:UnwindReplace [frame]` | Stage the current source cursor location as a replacement. Sync preserves the note and original recorded location. | Used to correct stale or remapped coordinates manually. Sidebar `e` uses the selected row. |
| `:UnwindRefresh` | Re-resolve paths, recheck source availability and checkout state, and preserve staged rows. | Keep as the refresh operation after filesystem, parser, or checkout changes. Sidebar `r` delegates here. |
| `:UnwindToggleFilter` | Toggle vendor and external frames in the visible projection. | Keep. Complete committed order remains available for sync and reports, and repeated rows retain occurrence identity. |
| `:UnwindRubyInfo` | Display Ruby executable, version manager, and library paths discovered for the project. | Keep as the diagnostic entry point for Ruby source lookup. |

## Views and navigation

| Command | Intended functionality | Usage and disposition |
| --- | --- | --- |
| `:UnwindSidebar` | Toggle the dedicated right split for the current tab. | Canonical trace view. Shares the editable trace buffer with other views. |
| `:UnwindBuffer` | Open the shared trace buffer in the current window, creating an empty working session if needed. | Keep for full-window work and custom layouts. |
| `:UnwindNext` | Cycle to the next visible frame and attempt its source jump. | Keep. Default mapping is `]u`. |
| `:UnwindPrev` | Cycle to the previous visible frame and attempt its source jump. | Keep. Default mapping is `[u`. |
| `:UnwindNextFile` | Cycle to the first visible frame in the next distinct file. | Keep for file-level navigation. Default mapping is `]f`. |
| `:UnwindPrevFile` | Cycle to the first visible frame in the previous distinct file. | Keep for file-level navigation. Default mapping is `[f`. |
| `:UnwindSearch[!]` | Open the configured interactive frame picker. With `!`, include hidden frames. | Canonical search command. The sidebar also exposes it through `/` and `<leader>f`. |
| `:UnwindQuickfix` | Populate Neovim's quickfix list from the visible trace for native jumps. | Keep for built-in `:cnext` and `:cprev` navigation. The picker serves interactive selection. |

## Reports and walkthroughs

| Command | Intended functionality | Usage and disposition |
| --- | --- | --- |
| `:UnwindExport [full\|compact] [all\|visible]` | Open a Markdown report. Full mode defaults to all committed frames and compact mode defaults to visible frames. A scope alone selects full mode. | Keep the two source-detail modes and independent scope. Sidebar `E` uses full/all. |
| `:UnwindExport mcp` | Inspect the current selector's metadata attachment or the sole attachment matching the active trace. | Provides inspection from outside the selector when a unique attachment matches. Use `i` inside the selector. |
| `:UnwindWalkthrough[!]` | Open or resume Codex chat for the active investigation. Use `!` for its free-text chat. | Canonical interactive walkthrough entry point. Keep. |
| `:UnwindWalkthroughNew[!]` | Replace the trace or free-text chat, cancel its running turn, and start with empty history. | Keep as an explicit reset. Ordinary reopening resumes the existing conversation. |
| `:UnwindWalkthroughStart` | Open a selector to preview and approve an attachment for an external stdio host. | Keep for independent hosts. Closing the selector disposes of the view. Published exchanges have their own lifetime. |
| `:UnwindWalkthroughOpen [exchange-id]` | Validate a proposal against its approved snapshot and open a new editable investigation. | Keep for the explicit external-host import step. Omit the ID to choose an exchange. |
| `:UnwindWalkthroughClose [exchange-id]` | Remove an approved external exchange and its draft files. | Keep for explicit cleanup. Closing a selector and closing an exchange are separate operations. |

## Redundancy and maintenance findings

| Surface | Finding |
| --- | --- |
| `:W`, `:Write` | Removed exact aliases from the paste and repair editors. Both editors use Neovim's `:w` to submit. |
| `:UnwindAddBefore`, `:UnwindAddAfter` | Both delegate to `add_current_location` with a fixed relative position. They are candidates for consolidation if `:UnwindAdd` gains explicit relative positions. The current numeric argument uses the full committed index, and the sidebar mappings target the row under the cursor. |
| `unwind.unwind(file?, interactive?)` | A dispatcher for `ingest_file` and `open_input`. The Ex command is its only production caller in this repository. Lua callers can use either specific operation directly. Calling `ingest_file` also gives them access to the returned session. |
| Resolver, UI component, and exporter registrations | The facade and `unwind.hooks` expose the same registry functions. Imports, rendering, and reports never look up those registrations. The in-repository tests exercise storage and lookup only. These are documented registries that downstream code can call directly. Picker registration and lifecycle events have built-in consumers. |
| `navigation.check_file_availability` | An exact forwarding alias for the function in `unwind.source`. The picker, trace buffer, and facade use the alias and could import the owning module directly. The public facade helper supplies configured path mappings. |
| `move_frame_in_session`, `delete_frame_from_session`, `annotate` | These Lua methods stage edits in the active trace, using the same sync and discard workflow as the editor. The previous direct commits for Lua moves, deletions, and inactive-frame annotations bypassed that workflow. |
| Walkthrough API and launcher | The editor's report and attachment inspection share an Ex command but produce different outputs. Attachment inspection via `i` and `:UnwindExport mcp` shares one implementation. The Ex form also works with a sole matching approved attachment outside the selector. The compatibility Python launcher forwards to the canonical stdio server. Its two MCP tools have distinct read and proposal operations. |

### Exports with only test or benchmark callers

| Export | In-repository use |
| --- | --- |
| `unwind.ensure_sessions_loaded`, `unwind.reapply_filter`, `unwind._installed_keymaps` | Compatibility helpers checked by tests. Editor workflows use state and configuration directly. |
| `unwind.get_frames` | Documented query API exercised by tests. The built-in picker queries its own items. |
| `unwind.rebuild_derived` | Compatibility helper used by tests and a benchmark. |
| `unwind.hooks.get_resolver`, `unwind.hooks.list`, `unwind.hooks.clear_all`, `unwind.events.clear_all` | Registry lookup, inspection, or reset used by tests. The three non-picker extension registries have no editor consumers. |
| `unwind.parser.normalize_path`, `unwind.decorator.get_namespace` | Legacy normalization wrapper and an accessor used to inspect extmarks in tests. |
| `unwind.sessions.add_frame`, `unwind.sessions.remove_frame`, `unwind.sessions.update_frame`, `unwind.sessions.move_frame` | Direct storage mutations used by tests. Add and remove are also benchmarked. The editor commits staged frame edits through `sessions.replace_frames`. |

The documented facade exports `check_file_availability`, `parse_async`, and `cancel_parse_async` have no direct callers in this checkout. Parser worker tests exercise the underlying module. Check downstream compatibility before changing documented exports.

The former direct annotation helpers `session_actions.annotate_frame_in_session`, `session_actions.annotate_frame_by_key`, and `sessions.set_frame_note` were removed. [Annotation workflow tests](../tests/annotation_spec.lua) exercise the public prompt and trace sync, including filtered occurrences, failed saves, retry, discard, and clearing a saved note. Picker, repair, and walkthrough specs cover annotation within those workflows.

## Maintenance decisions

- Check who produces the data a command writes and who consumes it. A stored field can support several features independently of a manual setter.
- Route shared behavior through one implementation. Check the resulting window layout, selection scope, insertion position, and chat or exchange lifecycle before classifying two commands as equivalent.
- Treat command completion, global and sidebar mappings, Lua entry points, and saved sessions as part of a command change. Verify them with workflow fixtures that include directory changes, same-coordinate frame occurrences, staged rows, and callbacks that change sessions.
- The state regressions in this audit are covered by [command_workflow_spec.lua](../tests/command_workflow_spec.lua). The [README command reference](../README.md#command-reference) and [Vim help](unwind.txt) remain the user-facing syntax references.

## Local usage simulation

From the checkout, run the scripted editor workflow and optionally profile a test suite separately.

```sh
nvim --headless -u NONE -i NONE -n -l scripts/trace-api-usage.lua
nvim --headless -u NONE -i NONE -n -l scripts/trace-api-usage.lua tests/command_workflow_spec.lua
```

The last stdout line contains JSON counts for global Unwind commands and functions on the public Lua facade. The built-in simulation uses a temporary project and isolated session storage. Counts include calls made internally through the same facade. A zero means the chosen scenario did not exercise that name. Compare multiple workflows before deciding whether an API is redundant. The probe records no trace text, source paths, or function arguments, and it makes no network requests.
