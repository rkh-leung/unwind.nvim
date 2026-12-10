# unwind.nvim contributor guide

This guide explains how to run Unwind from a checkout, find the code that owns a behavior, and verify a change. Start with the [README](../README.md) for commands and configuration. Read the [architecture guide](ARCHITECTURE.md) for the design decisions behind session storage, source review, and editor responsiveness.

## Run the checkout in a clean Neovim

Use the latest stable Neovim, Bash, Git, and Python 3.10 or later (as `python3`) for the full suite on macOS or Linux. The runner uses Git to discover specs, and some specs create temporary Git repositories. The MCP suite starts the Python stdio server, and the payload benchmark suite uses Python's strict zip. A Lua Tree-sitter parser lets you exercise method extraction and relocation. Ruby resolver work may also need a local Ruby executable or a test fixture for the relevant version manager. Clipboard tests can run with a fake provider.

From the repository root, copy this setup into your shell. It creates a small project and puts saved sessions and logs in a temporary directory. To reuse the fixture and saved state, rerun only the parenthesized launcher. In a second shell, set `unwind_checkout` and `unwind_sandbox` to the same paths before launching.

```bash
unwind_checkout=$(pwd -P)
unwind_sandbox=$(mktemp -d)
mkdir -p "$unwind_sandbox/project"

cat > "$unwind_sandbox/project/demo.lua" <<'LUA'
local function first()
  return 1
end
local function second()
  return first()
end
LUA

printf '%s\n' 'demo.lua:2' 'demo.lua:5' > "$unwind_sandbox/project/trace.txt"

(
  cd "$unwind_sandbox/project" || exit 1
  export UNWIND_DEV_ROOT="$unwind_checkout"
  export XDG_STATE_HOME="$unwind_sandbox/state"
  export XDG_DATA_HOME="$unwind_sandbox/data"
  export XDG_CONFIG_HOME="$unwind_sandbox/config"
  export XDG_CACHE_HOME="$unwind_sandbox/cache"
  export NVIM_LOG_FILE="$unwind_sandbox/nvim.log"

  nvim -u NONE -i NONE -n \
    --cmd 'lua vim.opt.runtimepath:prepend(vim.env.UNWIND_DEV_ROOT)' \
    -c 'runtime plugin/unwind.lua' \
    -c 'lua require("unwind").setup()' \
    -c 'Unwind trace.txt'
)
```

The sidebar should show two frames, and the source window should open at line 2. Try this sequence:

1. Use `<C-w>l` from the source window to enter the right split.
2. Use `ddp` to move the first row below the second, then press `=` and choose **Sync**.
3. Press `s` in the sidebar, enter a session name, and press Enter. Reopen the checkout with the same sandbox and use `:UnwindMenu` to find the saved trace.

Run `:checkhealth unwind` with the trace active to see whether the language parsers can load. Use `:messages` to review notifications from a command that finished after it returned. The clean launch uses parsers available on its runtime path. Add a parser directory to that path explicitly when testing with a parser installed elsewhere.

## Find the code that owns a change

| Area | Start here | Responsibility |
| --- | --- | --- |
| Commands and configuration | [plugin/unwind.lua](../plugin/unwind.lua), [init.lua](../lua/unwind/init.lua), [validator.lua](../lua/unwind/config/validator.lua), [keymaps.lua](../lua/unwind/keymaps.lua) | Register commands and route them into the facade. Validate setup options, install global mappings, and handle command arguments. Buffer-local mappings live with the trace buffer. |
| Input and stacktrace parsing | [ingest.lua](../lua/unwind/ingest.lua), [parser.lua](../lua/unwind/parser.lua), [ui.lua](../lua/unwind/ui.lua) | Read clipboard, file, range, or pasted text. Apply the input limit, parse retained frames, and create a transient session. The UI module owns the paste editor, session menu, and prompts. |
| Paths and Ruby | [parser.lua](../lua/unwind/parser.lua), [path.lua](../lua/unwind/path.lua), [Ruby resolver](../lua/unwind/resolvers/ruby/init.lua), [Ruby environment](../lua/unwind/resolvers/ruby/environment.lua) | Resolve incoming paths against the session root. The Ruby resolver uses cached runtime information to locate versioned gems, Bundler Git gems, and standard-library files. The adapters under [managers](../lua/unwind/resolvers/ruby/managers/) discover Ruby installations. |
| Session state and persistence | [state.lua](../lua/unwind/state.lua), [sessions.lua](../lua/unwind/sessions.lua), [persistence.lua](../lua/unwind/persistence.lua) | Own the active session, per-project saved lists, committed mutations, schema validation, and transactional writes. The session manager reloads a validated disk snapshot after a conflict. Use the state module within the plugin. `require("unwind").state` exposes the compatibility view. |
| Frame identity and visible actions | [frames.lua](../lua/unwind/frames.lua), [session_actions.lua](../lua/unwind/session_actions.lua), [collector/data.lua](../lua/unwind/collector/data.lua) | Assign runtime UIDs, resolve occurrences, restore selection, and merge staged visible rows with hidden frames. Rebuild the visible projection and use the same classification for filtering, file grouping, and the session manager's project-frame counts. |
| Trace buffer and layout | [buffer.lua](../lua/unwind/buffer.lua), [sidebar.lua](../lua/unwind/sidebar.lua), [text.lua](../lua/unwind/text.lua) | Render one shared editable trace buffer across tab-local windows. Maintain the row UIDs, highlights, statusline, and buffer-local mappings. Reconcile Vim edits in `buffer.synchronize`. |
| Navigation and source UI | [navigation.lua](../lua/unwind/navigation.lua), [location.lua](../lua/unwind/location.lua), [decorator.lua](../lua/unwind/decorator.lua) | Jump by frame or file, build quickfix entries, select a source window in the current tab, capture the cursor location, and draw source virtual lines. |
| Checkout provenance and source review | [source.lua](../lua/unwind/source.lua), [git.lua](../lua/unwind/git.lua), [revisions.lua](../lua/unwind/revisions.lua), [method_anchor.lua](../lua/unwind/method_anchor.lua) | Read checkout metadata, capture fingerprints, and return a reviewed source target for navigation, previews, quickfix, decorations, and reports. |
| Background requests | [background.lua](../lua/unwind/background.lua), [source_work.lua](../lua/unwind/source_work.lua) | Own probes, cooperative preparation, cancellation, and cleanup. Record the files and buffers used by a request for its final publication check. |
| Search and export | [picker.lua](../lua/unwind/picker.lua), [export.lua](../lua/unwind/export.lua), [source_extract.lua](../lua/unwind/source_extract.lua) | Dispatch search actions by frame identity. Build full reports or compact signatures with source, notes, and provenance. |
| Saved trace comparison | [compare.lua](../lua/unwind/compare.lua), [alignment.lua](../lua/unwind/alignment.lua) | Align ordered occurrences from two saved traces, identify differences, and render a read-only report. |
| Walkthrough and MCP | [walkthrough.lua](../lua/unwind/walkthrough.lua), [attachment.lua](../lua/unwind/attachment.lua), [server.py](../mcp/unwind/server.py) | Capture and select committed rows, manage approval and exchange lifetime, serve approved metadata, and validate and open drafts. Check both validators when changing the [wire contract](mcp.md). |
| Integrations | [hooks.lua](../lua/unwind/hooks.lua), [events.lua](../lua/unwind/events.lua), [async/parser.lua](../lua/unwind/async/parser.lua), [parser_worker.lua](../lua/unwind/parser_worker.lua) | Register pickers and lifecycle listeners, and expose a separate parser API using a headless worker. Resolver, UI component, and exporter registries store extensions for integrations to retrieve and invoke. |

The normal import and refresh paths use `parser.resolve_and_normalize_path`. It checks configured mappings, direct paths, exact loaded-buffer paths, Ruby libraries, stripped deployment paths, and sibling repositories in that order.

## Working with frames and session state

| Representation | Use it for |
| --- | --- |
| `session.raw_frames` | Complete committed order, transactions, persistence, full export, and saved comparison. |
| `session.frames` | Visible order after filtering. It can be the same list as `raw_frames`. Visible rows reference the same frame tables. |
| `session.files` | Visible frames grouped by resolved path in first-occurrence order. Use this for file cycling and file availability. |
| Frame `uid` | Identity for a staged row, delayed action, or selection across reordering. It is runtime-only. Duplicate source locations can have distinct UIDs. |
| `raw_index`, `file_index`, `active_index`, `active_file_index` | Current projection positions and selection. Resolve an identity again after a yield, filter change, or reorder. |
| Shared trace buffer | Working text for staged edits. Synchronization reconciles the rows from the rendered projection into committed frames. |

- **Editing and filtering.** Open `buffer.synchronize` for changes to row editing and `frames.merge_visible` for the merge with filtered-out frames. While edits are staged, refresh can update the live projection and preserve the working text. Sync uses the originally rendered rows. Test an edit made in one tab and synced in another, including a repeated or filtered frame. A cancelled or failed sync should leave the draft available.
- **Navigation and windows.** Start with `navigation.jump_to_frame` and `sidebar.get_source_window`. The active session and trace text are shared. Window placement and remembered source windows belong to each tab. Test source jumps from the sidebar, an ordinary window, and a second tab. Verify jumps leave other tabs' cursors and open input floats alone.
- **Persistent mutations.** Route committed changes through the session mutation functions. Use `state.ensure_sessions_loaded(root)` for the project list so the writer has the loaded snapshot for conflict detection. A failed write must roll back saved fields and keep staged edits retryable. Test invalid input, a stale writer, and recovery through **Reload saved sessions**. For a schema change, update both serialization and validation and test reopening old and new state.
- **Lifecycle and extensions.** Lifecycle callbacks run synchronously. `session_changed` observes the committed fields, visible projection, and selection after any required disk write. Redraw and navigation can follow listener delivery. Recheck active-view ownership before either. Resolve delayed actions within their original session by UID. Sidebar sync keeps the UID of a surviving occurrence and explicit source replacement assigns a fresh UID.
- **Source provenance.** A line fingerprint checks recorded text. A unique, unchanged method fingerprint can also verify a shift within the same source file. The `~` location is a preview until trace sync rechecks written source and commits it. Ambiguous or changed source requires review, and cross-file replacement is chosen by the user. Checkout metadata records context for those checks. Preserve the distinction between committed coordinates and previews in navigation, quickfix, and export.
- **Report scope.** Quickfix uses the visible projection. Full Markdown defaults to all committed frames and compact Markdown defaults to visible frames. Exercise both explicit scopes in export changes. Comparison loads two saved snapshots, including filtered-out frames and repeated occurrences. Test that reports preserve the active session and staged row edits. Test both stacktrace and manual frames, and include unavailable source in export coverage.
- **Walkthrough ownership.** Attachments derive IDs from committed order and preserve selection by occurrence. Each draft belongs to the exact approved snapshot. Exercise staged edits, repeated frames, cross-session and cross-exchange isolation, and cleanup after failure or cancellation.

Frame indices and stored frame coordinates are 1-based. Neovim buffer API line ranges are typically zero-based and end-exclusive. Window cursor rows are 1-based, with zero-based byte columns. Keep byte positions separate from display widths. At display boundaries, use `nvim_strwidth` and truncate at a character boundary with `unwind.text.truncate_display`. For a change to row formatting or source columns, include a multibyte input.

## Change a command or a background operation

1. **Trace the entry point.** Start at the Ex command or buffer-local mapping, then follow the facade into the owning module. Check the same operation through its Lua API when the behavior should apply there. Update configuration defaults, validation, command completion, help, and tests where the new behavior affects them.
2. **Keep the current completion contract.** Small imports and refreshes can finish in the command call. Starting at 32 frames, interactive import and refresh can defer Git queries and prepare source review in slices. Interactive full export at that size builds the report in slices. Ruby refresh can wait for its environment probe independently of the frame-count gate. Direct Lua ingestion, refresh, and export retain synchronous entry points. `parse_async` is a separate worker API and returns parsed frames to its callback. Pasting calls the facade's interactive ingestion path and opens no new sidebar when one was closed.
3. **Prepare separately from publish.** Use the request in `unwind.background` to own external probes and cooperative work. Prepare detached inputs or output data before publication. Publish session mutations or report buffers only after the request and any used source have passed their final checks. Refresh keeps the original live frame objects and uses the existing rollback path for newly resolved provenance.
4. **Recheck ownership after yielding.** Use the [publication conditions](ARCHITECTURE.md#import-refresh-and-export-scheduling) for each operation. Track the files and buffers used during source review, including files that were absent. Keep final validation and publication in the same editor turn. Add a regression for the specific stale-result or cleanup case a change introduces.
5. **Use the editor loop deliberately.** Scheduled callbacks and coroutines still execute on the editor loop. A read, parse, or render that runs without a checkpoint can exceed its slice budget. Keep ordinary selection updates narrow, and prefer bounded preparation for work that grows with frame count or source size. Measure the result through final publication. [Responsiveness goals](ARCHITECTURE.md#responsiveness-goals), [recent source review measurements](performance-report.md#final-source-review-and-session-application).

## Run and write tests

Run the complete suite from the repository root:

```bash
./scripts/test.sh
```

The runner finds tracked and unignored `*_spec.lua` files and starts a fresh headless Neovim process for each, with isolated XDG directories. An empty suite selection fails. The spec launcher gives queued callbacks a turn and treats editor errors as failures. Specs must wait for the timers and processes they start and assert expected results. To iterate on one spec, run the following from the repository root and substitute the path at the end:

```bash
(
  unwind_test_dir=$(mktemp -d)
  export XDG_STATE_HOME="$unwind_test_dir/state"
  export XDG_DATA_HOME="$unwind_test_dir/data"
  export XDG_CONFIG_HOME="$unwind_test_dir/config"
  export XDG_CACHE_HOME="$unwind_test_dir/cache"
  export NVIM_LOG_FILE="$unwind_test_dir/nvim.log"

  nvim --headless -u NONE -i NONE -n --cmd 'set runtimepath^=.' \
    -l scripts/run-spec.lua tests/perf_spec.lua
)
```

Allocate and clean up fixture directories with [environment.lua](../tests/helpers/environment.lua), including directories that hold test Git repositories. Use its in-memory clipboard provider for tests of the `+` register. If a test changes editor globals, a module function, a provider, or the working directory, restore it when done. Drive at least one case through the real command or mapping so the test covers routing as well as the implementation. For scheduled work, wait for an observable change such as trace activation or a new location status. Exercise failure by controlling the dependency that can fail, then assert the old state and side effects. Prefer assertions on behavior and call counts to elapsed-time checks in the ordinary suite.

| Change | Start with |
| --- | --- |
| Public workflows and documentation | [user stories](../tests/user_stories_spec.lua), [command workflows](../tests/command_workflow_spec.lua), [README and Vim help checks](../tests/documentation_spec.lua), [setup validation](../tests/config_validator_spec.lua) |
| Input, parser, or path behavior | [ingestion](../tests/ingestion_spec.lua), [clipboard](../tests/clipboard_spec.lua), [parser edge cases](../tests/edge_case_parser_spec.lua), [golden parser output](../tests/parser_equivalence_spec.lua), [paths](../tests/path_spec.lua) |
| Ruby resolution | [Ruby resolver](../tests/ruby_resolver_spec.lua), [Bundler Git gems](../tests/ruby/git_gems_spec.lua), [standard library](../tests/ruby/stdlib_spec.lua) |
| Views, staging, and navigation | [sidebar](../tests/sidebar_spec.lua), [buffer edits](../tests/buffer_edit_spec.lua), [decoration sync](../tests/decoration_sync_spec.lua), [navigation and UI regressions](../tests/regression_fixes_spec.lua) |
| Sessions, annotations, and persistence | [session model](../tests/session_spec.lua), [annotations](../tests/annotation_spec.lua), [session notes](../tests/session_note_spec.lua), [persistence validation](../tests/persistence_validation_spec.lua), [persistence integrity](../tests/persistence_integrity_spec.lua), [commit and recovery workflows](../tests/session_commit_workflow_spec.lua), [isolation](../tests/isolation_spec.lua) |
| Search, extraction, and reports | [picker](../tests/picker_spec.lua), [cursor location](../tests/location_spec.lua), [source extraction](../tests/source_extract_spec.lua), [export](../tests/export_spec.lua) |
| Walkthrough and MCP | [attachment validation](../tests/attachment_spec.lua), [external stdio and editor import](../tests/walkthrough_spec.lua), [chat with a simulated Codex process](../tests/walkthrough_preview_spec.lua), [payload benchmark harness](../tests/walkthrough_bench_spec.lua) |
| Checkout and relocation | [checkout metadata](../tests/checkout_metadata_spec.lua), [Git revision](../tests/git_revision_spec.lua), [method shifts](../tests/method_shift_spec.lua) |
| Alignment and report behavior | [alignment](../tests/trace_alignment_spec.lua), [trace comparison](../tests/trace_compare_spec.lua) |
| Frame identity and source review | [frame and source workflows](../tests/frame_source_workflow_spec.lua), [filter, search, and walkthrough workflows](../tests/audit_followup_spec.lua) |
| Async ownership and resources | [background publish and cancellation workflows](../tests/background_workflow_spec.lua), [async parser](../tests/async_parser_spec.lua), [deterministic performance and cancellation cases](../tests/perf_spec.lua), [resource lifecycle](../tests/leak_spec.lua), [extension hooks](../tests/hooks_spec.lua) |

For a new parser format, add a representative input plus a similar line that should be ignored. Assert order, path, coordinates, and method where applicable. Each file directly under [tests/fixtures](../tests/fixtures/) must have a corresponding `.golden` file under [parser_golden](../tests/fixtures/parser_golden/). Put fixtures that a spec creates, edits, or removes in a temporary project. A self-contained parser spec is suitable for small inline inputs.

The normal runner includes two deterministic simulations. The [import simulation](../tests/import_simulation_spec.lua) generates mixed Python and plain-text traces with noise, line endings, and byte and frame limits. It checks text and file imports against the expected order, coordinates, diagnostics, and activation behavior. The [trace edit simulation](../tests/trace_edit_simulation_spec.lua) drives Neovim row edits, sync, discard, and retry after a failed write in filtered and unfiltered saved traces. It checks the committed order against a list model, checks hidden occurrences and sidebar identities, and reloads the saved session from disk after each batch. Failures print the fixed seed and case number or edit sequence for reproduction with the single-spec command above.

## Check responsiveness and the terminal UI

Use the benchmark suites that match the change:

```bash
./scripts/benchmark.sh core
./scripts/benchmark.sh features
./scripts/benchmark.sh
```

The core suite covers parsing, collection, session operations, sidebar rendering, Ruby resolution, source extraction, and parser worker startup. The feature suite covers larger command workflows including import, refresh, checkout review, export, and comparison. For an interactive change, use [bench/timing.lua](../bench/timing.lua) to measure dispatch and completion, and inspect the largest sampled editor-loop gap. Include correctness checks and keep fixture setup and cleanup outside the timed operation. Compare the same harness and fixture on the same machine and Neovim build. Record sample count, median, and p95, along with skips or differences in setup. Git, Ruby, and parser availability can affect which workloads run. [Benchmark methodology](performance-report.md).

Before submitting a UI or source behavior change, try the corresponding workflow in the terminal:

- **Staging across tabs.** Move or delete a row, keep the edits staged when closing the view, reopen it in another tab, then sync. Check the order and selection in both views.
- **Verified method shifts.** Save a trace, insert lines above a method, and write the file. Check the `~` preview and jump to it. Sync and reopen the session to verify the saved coordinate. Then edit the method itself and check that the location requires review.
- **Long-running commands.** Try an import or refresh with at least 32 frames. Check that higher-latency work allows the editor to respond. Switch the originating view or edit a reviewed source while the job is active, then verify cancellation or retry behavior. Close an in-progress comparison with `q`.
- **Reports and persistence.** Stage a trace edit and open a comparison between saved traces. Check the occurrence order and checkout metadata, then verify the staged text is still present when you close it. To exercise conflicting writes, open the same saved session in two Neovim instances using the disposable project and state directory above. Commit an annotation in the first, then attempt an annotation in the second. Expect a conflict. In the second instance, choose **Reload saved sessions** in `:UnwindMenu` and verify the first write is present before retrying. Repeat with staged rows and verify they survive in the unsaved copy.

The [CI workflow](../.github/workflows/ci.yml) runs the test suite on Linux only, with the latest stable Neovim release in `debian:trixie-slim`. The upstream binary needs glibc, and the job installs only the required dependencies. Advisory Lua lint runs separately in Alpine. macOS testing is local only. Use `./scripts/test.sh` with the latest stable Neovim for local Linux and macOS checks, `.\scripts\test.ps1` for an optional Windows run, and `./scripts/benchmark.sh` for local benchmarks.

In a pull request, include the user-facing behavior, the entry points exercised, any state or cancellation cases covered, and comparable benchmark figures if the work changes an interactive path. Keep the [README](../README.md) and [Vim help](unwind.txt) in step with command and configuration changes. Record design decisions and performance measurements in the [architecture guide](ARCHITECTURE.md) and [performance report](performance-report.md).
