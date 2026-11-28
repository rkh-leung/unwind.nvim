# Maintaining unwind.nvim

Start with the [README](../README.md) for the user workflow and [Architecture](ARCHITECTURE.md) for the session model and data flow. This guide maps common changes to the modules and tests that own them.

## Lua and Neovim conventions

Lua frame lists and indices are 1-based. Neovim buffer API row ranges are typically zero-based and end-exclusive, while window cursors carry a 1-based row and a zero-based byte column. At display boundaries, count screen cells with `nvim_strwidth` and truncate at a character boundary with `unwind.text.truncate_display`. Keep module state local. Use `vim.api` for buffers, windows, and extmarks, `vim.uv` for filesystem and process work, and `vim.json` for state and worker payloads.

## Module guide

Paths in the middle column are relative to `lua/unwind/` unless shown as a repository link.

| Area | Start here | Responsibility |
| --- | --- | --- |
| Commands and setup | [`plugin/unwind.lua`](../plugin/unwind.lua), `init.lua`, `keymaps.lua`, `config/validator.lua` | The plugin entry point registers commands. The facade validates setup options and installs global maps through the ownership-tracking keymap module. Sidebar keys are buffer-local. |
| Input | `ingest.lua`, `ui.lua` | Read register `+`, file text, or whole lines from a selection or range. The paste window submits through `:w`, `:W`, `:Write`, or `Ctrl-s`. The UI also owns the session manager, prompt windows, and sidebar shortcut guide. |
| Parsing | `parser.lua`, `path.lua` | Recognize trace formats, retain candidates within the configured limit, and resolve paths only for retained frames. Keep file-stat and resolution caches scoped to the operation where possible. |
| Background parsing | `async/parser.lua`, `parser_worker.lua` | Locate the worker on the runtime path. Launch a separate `nvim` process, pass trace text over stdin, and decode frame JSON. Cancel the previous in-flight worker when a new one starts. The facade exposes `parse_async` and `cancel_parse_async`. |
| Session state | `state.lua`, `sessions.lua`, `persistence.lua` | Track the active session, cache saved lists per project, validate disk state, and apply transactional mutations. `unwind.state` is the compatibility view over runtime state. |
| Derived views and editing actions | `session_actions.lua`, `collector.lua`, `collector/data.lua` | Resolve frames, group them by file, and maintain the visible projection. The collector facade also exposes formatting and serialization helpers under `collector.ui` and `collector.persistence`. The session save path lives in `persistence.lua`. |
| Trace editor | `sidebar.lua`, `buffer.lua`, `text.lua` | Manage tab-local splits and one shared editable buffer. Format rows, conceal UIDs, render view chrome, preserve staged edits, and reconcile them into session mutations. |
| Source navigation | `navigation.lua`, `location.lua`, `decorator.lua` | Choose source windows, recheck availability, jump by frame or file, and annotate the source with virtual lines. Resolve manual locations from Tree-sitter or the cursor. |
| Ruby resolution | `resolvers/ruby/init.lua`, `environment.lua`, `path.lua`, `gems.lua`, `git_gems.lua`, `stdlib.lua` within `resolvers/ruby/` | Discover and cache the project's Ruby environment, then locate versioned gems, Bundler Git gems, and standard-library sources. Shared binary and environment helpers live in `resolvers/common.lua`. The manager adapters cover rbenv, asdf, mise, chruby, RVM, and system Ruby. |
| Search and export | `picker.lua`, `export.lua`, `source_extract.lua` | Pass normalized items to built-in and registered pickers. Generate a Markdown buffer from committed frames, notes, and extracted methods or context. |
| Checkout provenance | `revisions.lua`, `git.lua`, `method_anchor.lua` | Capture checkout context, verify local source, and propose same-file shifts for exact method matches. |
| Saved trace comparison | `compare.lua`, `alignment.lua` | Match full disk snapshots in occurrence order, surface recorded checkout and source differences, and render a read-only report in its own split. |
| Extension API | `hooks.lua`, `events.lua` | Register named pickers and subscribe to `session_created`, `session_activated`, `session_changed`, and `session_deleted`. Resolver, UI component, and exporter registrations are registries for integrations to retrieve and invoke. |

The import and refresh paths call `parser.resolve_and_normalize_path`. The separate `resolvers/init.lua` and `resolvers/workspace.lua` modules expose their own resolution helpers. Check the call site when changing path precedence.

## What to preserve when making changes

- **Ingestion.** Command imports create a new session. Direct Lua ingestion reuses open trace views and leaves the local sidebar closed when it was closed. The paste window submits through this direct ingestion path. The background parsing API is separate from session activation.
- **Staged edits.** Treat visible row indices as positions in the rendered projection. Use frame UIDs for identity and `raw_index` when mutating the full list. Refresh can change which frames qualify for the filter, so sync uses the original rendered projection while editing. Confirmations and save failures should leave staged text recoverable.
- **Tab scope.** Split ownership and preferred source windows are local to a tab. The active session, staged text, and session metadata are shared. Closing a view preserves the other views and their ability to sync. Jumps should leave other tabs' cursors and editable floating input alone.
- **Files and presentation.** Navigation checks the filesystem before opening a source file. A loaded buffer can supply unsaved text to an export. Source decorators and sidebar extmarks are runtime presentation state.
- **Persistence.** Keep durable frame details separate from runtime indexes and window handles. Test rollback after failed writes and protection of malformed saved data when changing the schema or mutations.
- **Output.** Quickfix and compact Markdown use the visible projection. Full Markdown and saved trace comparison use the complete committed path. Comparison reads disk snapshots and must preserve the active session and any staged edits. Keep manually recorded and imported frame origins distinguishable.

## Tests and benchmarks

Run the full suite with `./scripts/test.sh`. The runner starts each tracked or unignored test suite in a separate headless Neovim process with isolated XDG directories.

| Change | Start with |
| --- | --- |
| Input and command behavior | [`ingestion_spec.lua`](../tests/ingestion_spec.lua), [`clipboard_spec.lua`](../tests/clipboard_spec.lua) |
| Parsing and path resolution | [`parser_spec.lua`](../tests/parser_spec.lua), [`edge_case_parser_spec.lua`](../tests/edge_case_parser_spec.lua), [`parser_equivalence_spec.lua`](../tests/parser_equivalence_spec.lua), [`path_spec.lua`](../tests/path_spec.lua), [`ruby_resolver_spec.lua`](../tests/ruby_resolver_spec.lua), and [`tests/ruby/`](../tests/ruby/) |
| Editing and navigation | [`sidebar_spec.lua`](../tests/sidebar_spec.lua), [`buffer_edit_spec.lua`](../tests/buffer_edit_spec.lua), [`decoration_sync_spec.lua`](../tests/decoration_sync_spec.lua), and [`regression_fixes_spec.lua`](../tests/regression_fixes_spec.lua) |
| Session storage and lifecycle | [`session_spec.lua`](../tests/session_spec.lua), [`persistence_validation_spec.lua`](../tests/persistence_validation_spec.lua), [`state_spec.lua`](../tests/state_spec.lua), [`isolation_spec.lua`](../tests/isolation_spec.lua), and [`hooks_spec.lua`](../tests/hooks_spec.lua) |
| Search, source extraction, and export | [`picker_spec.lua`](../tests/picker_spec.lua), [`location_spec.lua`](../tests/location_spec.lua), [`source_extract_spec.lua`](../tests/source_extract_spec.lua), and [`export_spec.lua`](../tests/export_spec.lua) |
| Notes and checkout provenance | [`session_note_spec.lua`](../tests/session_note_spec.lua), [`checkout_metadata_spec.lua`](../tests/checkout_metadata_spec.lua), and [`git_revision_spec.lua`](../tests/git_revision_spec.lua) |
| Verified line shifts | [`method_shift_spec.lua`](../tests/method_shift_spec.lua) |
| Saved trace comparison | [`trace_alignment_spec.lua`](../tests/trace_alignment_spec.lua) and [`trace_compare_spec.lua`](../tests/trace_compare_spec.lua) |
| Background jobs and resources | [`async_parser_spec.lua`](../tests/async_parser_spec.lua), [`leak_spec.lua`](../tests/leak_spec.lua), and [`perf_spec.lua`](../tests/perf_spec.lua) |

For sidebar changes, also try the workflow in the terminal UI. Stage an edit with a native Vim command, hide the sidebar, open it in another tab, then sync and check both views. Run `./scripts/benchmark.sh` for wall-clock measurements. See the [performance report](performance-report.md) for how to interpret those results.

For line shifts, save a trace, insert lines above a traced method, and write the source. Verify the sidebar shows the new line with a `~` suffix and follows it when jumping. Sync with `=` and reopen the trace to verify the saved coordinate. An edit inside the method should require review.

For comparison changes, save two traces on separate checkouts, stage a sidebar edit, then open the comparison from the session menu. Inspect the baseline labels, repeat counts, checkout metadata, and remaining differences. Close the report with `q` and verify the staged edit is still present.
