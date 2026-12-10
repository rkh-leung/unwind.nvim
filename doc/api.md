# Unwind Lua API

Load the facade with `local unwind = require("unwind")`. The following inventory covers its exported names and the editor commands' Lua equivalents. See the [README](../README.md#configuration) for setup defaults, [Vim help](unwind.txt) for Ex commands, and the [MCP reference](mcp.md) for host tools.

## Setup, ingestion, and sessions

| Call | Behavior |
| --- | --- |
| `setup(opts?)` | Validate options, merge them into the current configuration, and install global Normal-mode mappings. An `ignore_patterns` list replaces the previous list. Use `keymaps = false` to remove Unwind's global mappings or `keymaps = true` to restore their defaults. |
| `ingest(text, interactive?)` | Parse text and activate a session rooted at the current working directory. Reuse existing trace views. |
| `ingest_clipboard(interactive?)` | Read the `+` register and activate the imported trace with a sidebar. |
| `ingest_file(path, interactive?)` | Import a trace file and activate it with a sidebar. Source resolution uses the working directory. |
| `ingest_range(first, last, interactive?)` | Import inclusive, one-based lines from the current buffer and activate the new trace with a sidebar. Both endpoints must be whole numbers within the buffer and may be supplied in either order. |
| `ingest_selection(interactive?)` | Import the full lines covered by the stored visual selection and activate the new trace with a sidebar. |
| `open_input()` | Open the paste window. Submission calls `ingest`. |
| `unwind(file?, interactive?)` | Dispatch to file import or open the paste window for a blank or omitted argument. |
| `new_session()` | Create and activate an empty untitled session. Return it if activation succeeds. |
| `activate_session(session, capture_context?)` | Rebuild and open an existing Unwind session, then select its active frame. Returns `false` when staged edits prevent a switch. Omit the internal capture context in integrations. |
| `prompt_save_session(session)` | Prompt for a name and save an untitled session. Use the menu to rename an already saved session. |
| `menu()` | Toggle the session manager. |
| `compare_saved_traces()` | Prompt for two saved sessions in the current project and open an ordered comparison. |
| `clear()` | Clear the active session and trace presentation. Saved sessions stay available through the menu. |

The `ingest*` functions return the session on immediate success. With `interactive = true`, source review can be deferred and the immediate result can be `nil`. Use `session_activated` to observe activation. Invalid input, staged edits, or a callback that switches traces can also leave the import without a result. The `unwind()` dispatcher does not return the imported session.

Import diagnostics use Neovim notifications. The summary counts retained frames before filtering and reports any byte or frame limit that truncated the input. The frame-limit check considers recognized frames on complete input lines within the byte limit.

## Views, navigation, and frame changes

| Call | Behavior |
| --- | --- |
| `open_sidebar()`, `toggle_sidebar()` | Show or toggle the current tab's sidebar for the active trace. |
| `open_buffer()` | Show the shared trace buffer in the current window. Creates an empty session if needed. |
| `jump_to_frame(index)` | Select a visible frame by whole-number index. Indices outside the list clamp to the nearest end. Returns two booleans for selection and whether the jump reached the source location. A stale frame opens its recorded coordinate when available. |
| `jump_to_file(index)` | Select the primary frame of a distinct file by whole-number index, clamped to the list bounds. Returns whether a frame was selected. |
| `next()`, `prev()`, `next_file()`, `prev_file()` | Cycle through visible frames or distinct files. |
| `add_current_location(opts?)` | Stage the current source location. `opts.position` accepts `after_active`, `before_active`, or `end`. An explicit `opts.index` must be an integer from 1 through the committed frame count plus one, including hidden frames. Invalid indices leave the trace unchanged. |
| `annotate(index_or_frame?, session?)` | Prompt for a one-line note on the active trace. Omit the index to use its active frame. An explicit index must identify a visible frame. A frame table identifies a committed occurrence in that session. Submit an empty note to stage its removal. Activate a saved trace before annotating it. The prompt is discarded if the active session changes before submission. |
| `move_frame_in_session(session, from, to)`, `delete_frame_from_session(session, index)` | Stage a move or deletion in the active trace using committed visible indices, even when its draft rows have already moved. A forward move places the source after the destination occurrence, and a backward move places it before. Return `true` when the draft changes, or `false` for an inactive trace, missing draft occurrence, invalid index, or no-op. |
| `replace_frame_in_session(session, index)`, `replace_location(index?)` | Stage the source cursor location as a replacement for a visible frame in the active session. The latter defaults to the active frame. |
| `toggle_filter()`, `reapply_filter()` | Toggle vendor filtering or recompute the visible projection from the current filter. |
| `refresh_availability(interactive?)` | Recheck path resolution and checkout details. Pass `true` to allow probes and larger reviews to run in the background. |
| `ruby_info()` | Show Ruby environment and source discovery diagnostics. |

Frame indices refer to committed rows. Frame edits update the draft only. Use `=` or `:w` from any trace view to commit them, or `Backspace` to discard them. Sync writes a saved session to disk and publishes `session_changed` after the commit. Source and frame coordinates are one-based, with byte columns.

Reopening an annotation prompt prepopulates the staged note when one exists. A failed sync preserves the draft and leaves the committed frame and saved session unchanged. Retry sync to save the draft or discard it from the trace view.

## Search and reports

| Call | Behavior |
| --- | --- |
| `get_frames(opts?)` | Return normalized items for the active session or `opts.session`. Set `opts.all` to include hidden frames. A saved filtered trace can be queried before activation. Returns an empty list without a session. |
| `search(opts?)` | Search committed frames in the active session. Accepts `all`, `picker`, and `picker_opts`. Per-call picker options override the setup options. |
| `quickfix()` | Populate and open Neovim's quickfix list for the current frame view. Honors `autoread` for outdated clean buffers. Stale rows can jump to their recorded coordinates when available. |
| `export(session?, opts?, interactive?)` | Open a Markdown buffer. Defaults to the active session. `opts.mode` is `full` or `compact`. `opts.scope` is `all` or `visible`. Full defaults to all committed frames and compact defaults to visible committed frames. `opts.fallback_context_lines` overrides the setup value. Returns the buffer number on immediate success, `-1` if no report buffer can be opened, or `nil` when deferred. Use `:UnwindExport mcp` for attachment inspection. |

Queries and visible exports for an inactive filtered saved trace build a temporary projection using the current path mappings and ignore patterns. They leave the saved trace unchanged.

Each search item has `index`, `raw_index`, `uid`, `file`, `resolved_path`, `line`, `col`, `method`, `origin`, `note`, `available`, `display`, `frame`, and `session`. Some fields can be absent. `index` is the position in the returned list and `raw_index` identifies the committed position at collection time. The runtime `uid` follows an occurrence through reordering and sidebar sync. Explicit source replacement assigns a fresh UID. Read `frame` and `session` as data and use the editor APIs for mutations.

## Extensions and lifecycle

- `register_picker(name, callback)`, `get_picker(name)`, and `unregister_picker(name)` manage a searchable picker backend. A picker callback receives `(items, actions, opts)`. Its `actions.jump(item)`, `actions.annotate(item)`, and `actions.delete(item)` re-resolve the item by identity and ignore it after a session switch. Jump selects visible frames. For a hidden frame, it opens the reviewed source and preserves the sidebar selection.
- `register_resolver(name, resolver)`, `register_ui_component(name, component)`, and `register_exporter(name, exporter)` store named extensions. Use `unregister_resolver(name)`, `unregister_ui_component(name)`, or `unregister_exporter(name)` to remove them. The resolver must expose `resolve(frame, root)`, the exporter must expose `export(session, opts)`, and the UI component must be a table. The built-in workflows use their own resolver, UI, and report pipelines. Consumers retrieve these registrations from `unwind.hooks.get_resolver`, `unwind.hooks.get_ui_component`, or `unwind.hooks.get_exporter` and invoke them directly.
- `unwind.hooks.events` lists recognized events and `unwind.hooks.list()` lists registered names by category. `unwind.hooks.clear_all()` resets the extension registries, primarily for tests. Event subscriptions are managed separately.
- `on_event(event, callback)` returns a listener ID. The callback receives a session table. `off_event(event, id)` removes that listener. Delivery is synchronous and follows registration order. Listeners added during delivery start with the next emission. Removed listeners are skipped, and listener errors are caught. If a listener switches sessions after a commit, the original mutation is retained and its UI updates yield to the active session. Schedule follow-on editor actions with `vim.schedule()` when they need the initiating operation to finish first.

| Event | When it fires |
| --- | --- |
| `session_created` | A new session object is created, including imports and opened walkthrough drafts. This can precede activation. |
| `session_activated` | The session is set active through activation or text ingest. The initial frame jump follows the event. |
| `session_changed` | Fires after the update commits and the visible frames, file groups, and active selection are consistent. An update to a saved session also completes its disk write before this event. Redraw and navigation can follow it. |
| `session_deleted` | A saved session is removed successfully. |

## Parser worker

`parse_async(text, callback?)` parses raw text in a headless worker launched with the current Neovim executable and calls back with `(frames, err)`. Pass a string or `nil`. Empty strings and `nil` deliver an empty list. Other input types deliver `nil, err`. The worker and fallback resolve paths from the working directory at the time of the call. The session ingest pipeline applies its own configuration, source review, and activation.

Save the returned process handle for `cancel_parse_async(handle?)`. Omit the handle to cancel the current parse, including a pending fallback. Starting a new nonempty parse replaces pending work from the previous parse. Cancelled and superseded parses skip the callback. Empty input or a worker launch failure can return no handle, with the result still delivered through the callback. If the worker cannot start, exits unexpectedly, or returns unreadable output, Unwind tries the in-process parser.

## Facade helpers and compatibility

| Export | Purpose |
| --- | --- |
| `config` | Current merged configuration. Use `setup` to validate and apply options. |
| `state` | Legacy state table proxy. Exposes `active_session`, `sessions`, `sessions_loaded`, `root`, and active-session fields. Use the facade's actions to update sessions. |
| `ensure_sessions_loaded(root?)` | Load or select the cached saved-session list for a project. The facade returns no list. |
| `check_file_availability(path, root)` | Resolve a path with configured mappings. Returns availability and the path considered. |
| `rebuild_derived(session)` | Recompute the session's runtime projection and availability. |
| `install_keymaps(keymaps, force?)`, `_installed_keymaps` | Install or remove global maps and expose the installed-map tracking list for compatibility. Use `setup` for normal configuration. |

`unwind.walkthrough` implements the walkthrough commands with `preview(plain?, new_chat?)`, `start()`, `open(exchange_id?)`, `close(exchange_id?)`, and `export()`. Call the Ex commands for the editor workflow. `unwind.attachment` and other implementation modules are described in the [architecture guide](ARCHITECTURE.md).
