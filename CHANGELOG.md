# Changelog

All notable changes to `unwind.nvim` are documented in this file.

## [Unreleased]

- Require Neovim 0.12.7 or later and test against the latest stable release.
- Preserve frame data when undo restores a discarded draft and preserve runtime source checks in saved walkthroughs.
- Use refreshed path mappings for navigation, validate large repair batches in the background, and accept repair paths containing `#`.
- Reject invalid explicit annotation indices.
- Use `:Unwind` for pasted traces, `:Unwind {file}` for files, and `:UnwindSearch[!]` for frame search. The `:UnwindInput`, `:UnwindFile`, and `:UnwindFind[!]` aliases were removed.
- Preserve existing global mappings during setup and restore individual defaults with `true`. Validate configuration limits and round excerpt lengths down to whole lines.
- Respect session switches made by lifecycle listeners during import and walkthrough opening. Support interactive exports of explicitly supplied inactive sessions.
- Drain parser worker output before delivering results, suppress cancelled callbacks, and return a retryable save error if the state directory cannot be created.
- Report malformed UTF-8 attachment metadata as an MCP tool error and keep the stdio server available.
- Reject invalid saved coordinates and stale concurrent saves. Recover older zero coordinates and duplicate session names or IDs when loading.
- Keep picker actions tied to the selected frame after reorders. Recheck source when building quickfix and preserve independent same-line method blocks in full exports.
- Keep comparisons responsive during long alignments, show both sessions' recorded runtime and primary checkout, and cancel pending work when the report closes.

- Compare two saved traces with `:UnwindCompare` or the session manager. The read-only report preserves repeated frames, labels manual steps, and shows ordered differences, source and checkout telemetry, and the first imported-frame sequence difference.
- Save multiline session notes and include them in full and compact Markdown exports. Full export includes all committed frames and explains missing or stale source inline.
- Preview verified line shifts for unchanged methods in the same file. Sync the trace to save the new coordinates and preserve the first recorded location.
- Record local checkout and optional runtime revisions. Detect changes at recorded lines and replace frames from the source cursor while retaining their original locations.

## [1.3.0] - 2026-11-12

### Added
- **Hook & Extension API (`unwind.hooks`)**:
  - `register_resolver` / `unregister_resolver`: Register custom language and path resolvers with collision guards and shape validation.
  - `register_ui_component` / `unregister_ui_component`: Register custom UI components.
  - `register_exporter` / `unregister_exporter`: Register custom session exporters.
  - `on_event` / `off_event`: Subscribe/unsubscribe with lifecycle event whitelist validation.
  - `hooks.list()` and `hooks.clear_all()` for inspection and test isolation.
- **Async Parsing (`unwind.async.parser`)**:
  - Spawns background worker process (`lua/unwind/parser_worker.lua`) via `unwind.parse_async(text, cb)`.
  - Returns parsed frames for Lua integrations. Interactive import commands parse in-process.
  - Automatic cancellation of previous in-flight jobs and explicit `unwind.cancel_parse_async(handle)` API.
  - Added microbenchmark measuring async parsing round-trip latency (~16.8 ms).
- **Config Validator (`unwind.config.validator`)**:
  - Strict type and schema validation via `vim.validate` during `setup(opts)`.
  - Deep validation of `path_mappings` key/value types, positive `max_input_bytes`, and upper-bound limits on `max_frames` (≤ 20,000).
  - Sanitized error diagnostics without noisy stack traces.
- **Vim Help Documentation**:
  - Added `:help unwind-config` and `doc/unwind.txt`.
- **Testing & Quality Assurance**:
  - Shared test fixtures in `tests/helpers/init.lua`.
  - Comprehensive edge-case and malformed trace test suite (`tests/edge_case_parser_spec.lua`).
  - Added a GitHub Actions workflow for lint, the test suite, and microbenchmarks on macOS and Linux. See [Contributing](CONTRIBUTING.md#test-platform-policy) for the current policy.

### Refactored
- **Modularized Collector**:
  - Split core collector logic into `lua/unwind/collector/data.lua`, `lua/unwind/collector/ui.lua`, and `lua/unwind/collector/persistence.lua` with pure-logic functional boundaries.
- **Extracted Version Manager Common Helpers**:
  - Introduced `lua/unwind/resolvers/common.lua` for shared environment variable lookups and executable binary presence checks across Ruby version manager adapters (`asdf`, `rbenv`, `mise`, `chruby`, `rvm`).
- **Centralized Keymap Management**:
  - Moved keymap installation and state tracking to `lua/unwind/keymaps.lua`.
