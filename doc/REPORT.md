# Technical Report: unwind.nvim Architecture & Operational Walkthrough

## Executive Summary

`unwind.nvim` is a lightweight, standalone Neovim plugin designed for Neovim >= 0.10. It establishes the **debugging session as a mutable ordered list of source locations** as its primary abstraction. A stacktrace is only one mechanism to initialize or populate that list; developers can also build debugging paths interactively from cursor locations using Tree-sitter resolution (`:UnwindAdd`), stage steps with native Vim edits and commit them with `=` or `:w`, replace outdated frames (`e`), and save named sessions across Neovim restarts.

Debugging sessions are managed via a persistent session manager (`<leader>w`), inspected with an editable Yazi-style persistent right vertical split sidebar (`sidebar.lua`), and projected as inline virtual line (`virt_lines`) telemetry at fault locations.

Two saved sessions can be selected for a read-only comparison. The report shows where their ordered paths diverge and uses recorded checkout metadata and source fingerprints to explain differences.

Core editing, parsing, and persistence run in Neovim. Checkout provenance uses Git when available, and Ruby source enrichment can query the local Ruby executable. Integrations can request a separate Neovim parser worker. The optional walkthrough chat launches Codex CLI, and its metadata server uses Python over stdio. [Walkthrough MCP reference](mcp.md)

The [maintenance order](upcoming-features.md#suggested-maintenance-order) tracks current implementation and release checks. The [architecture guide](ARCHITECTURE.md) owns the current contracts for source review and background publication.

---

## 1. High-Level Architecture & Persistence Model

The plugin follows a centralized session-centric architecture:

```text
  clipboard / stacktrace ──► parser ──┐
                                      ▼
             menu (<leader>w) ──► session manager ◄── :UnwindAdd / Tree-sitter
                                      │
                               session changed
                                      │
                         ┌────────────┼────────────┐
                         ▼            ▼            ▼
                      sidebar     navigator    decorator
```

```text
unwind.nvim/
├── plugin/
│   └── unwind.lua       # Auto-loaded entry point registering Vim commands (:UnwindAdd, etc.)
├── lua/unwind/
│   ├── init.lua         # Public API facade and high-level orchestration
│   ├── state.lua        # Multi-root session state tracking and lifecycle
│   ├── frames.lua       # Occurrence identity and active selection
│   ├── ingest.lua       # Ingestion from clipboard, text, files, and ranges
│   ├── navigation.lua   # Buffer jumping, cursor positioning, and frame cycling
│   ├── session_actions.lua # Frame mutations, filter reapplication, refresh
│   ├── sessions.lua     # Session domain model and mutation rollback
│   ├── persistence.lua  # Atomic JSON disk persistence layer with structural validation
│   ├── revisions.lua   # Checkout telemetry and local source review
│   ├── source.lua      # Shared reviewed source target
│   ├── background.lua  # Request scheduling, ownership, and cancellation
│   ├── method_anchor.lua # Same-file shift verification from Tree-sitter fingerprints
│   ├── git.lua         # Current checkout SHA and branch lookup
│   ├── compare.lua     # Saved snapshot comparison and report buffer
│   ├── alignment.lua   # Bidirectional ordered frame alignment
│   ├── events.lua       # Monotonic event bus for session state changes
│   ├── location.lua     # Tree-sitter function resolver and cursor extraction
│   ├── sidebar.lua      # Persistent right-hand call-trace sidebar
│   ├── walkthrough.lua # Session chat and external exchange lifecycle
│   ├── attachment.lua  # Committed frame selection and proposal validation
│   ├── parser.lua       # Stacktrace pattern matcher with ring buffer
│   ├── path.lua         # Canonical path and filesystem stat cache
│   ├── collector.lua    # Frame aggregation, deduplication, and vendor filtering
│   ├── decorator.lua    # Neovim extmarks & virt_lines inline telemetry
│   ├── text.lua         # UTF-8 safe display width truncation
│   ├── ui.lua           # Floating UI modals and prompts
│   └── resolvers/       # Multi-tiered path resolution subsystem
│       ├── common.lua   # Shared resolver utilities
│       └── ruby/        # Ruby environment detection, gems, git gems, and stdlib resolver
├── mcp/unwind/         # Codex plugin manifest and Python stdio server
├── scripts/
│   ├── test.sh          # Headless test runner in isolated environment
│   └── benchmark.sh     # Headless benchmark runner in isolated environment
└── tests/
    ├── helpers/         # Test environment isolation utilities
    ├── fixtures/        # Sample stack traces (Raygun, Rust, Node.js, Ruby, dummy fixtures)
    ├── annotation_spec.lua
    ├── clipboard_spec.lua
    ├── collector_spec.lua
    ├── correctness_spec.lua
    ├── decoration_sync_spec.lua
    ├── ingestion_spec.lua
    ├── isolation_spec.lua
    ├── leak_spec.lua
    ├── location_spec.lua
    ├── parser_spec.lua
    ├── path_spec.lua
    ├── perf_spec.lua
    ├── persistence_validation_spec.lua
    ├── regression_fixes_spec.lua
    ├── ruby_resolver_spec.lua
    ├── ruby/git_gems_spec.lua
    ├── ruby/stdlib_spec.lua
    ├── session_spec.lua
    ├── trace_alignment_spec.lua
    ├── trace_compare_spec.lua
    ├── sidebar_spec.lua
    ├── state_spec.lua
    ├── attachment_spec.lua
    └── walkthrough*_spec.lua
```

### End-to-End Execution Flow

```text
[Clipboard (+)] or [Visual Selection] or [Log File]
                        │
                        ▼
               unwind.ingest*()
                        │
                        ▼
               parser.parse_for_import(text, opts)
         ├── Pattern Matchers (Raygun, Rust, Node, Python, Ruby, Generic)
         ├── Bounded frame retention (innermost frames for Python)
         └── parser.resolve_and_normalize_path(path)
                        │
                        ▼
             sessions.prepare_create(...)  --> activate captured session
                        │
                        ▼
             collector.collect(session.raw_frames)
         ├── Deduplicate unique files (preserving occurrence order)
         ├── Tag vendor / out-of-workspace library frames
         └── Group frames & determine primary fault line
                        │
                        ▼
             unwind.jump_to_frame(1)
         ├── ui.ensure_source_window()
         ├── sidebar.ensure_source_window()
         ├── source.review(session, frame) [local path and verified location]
         ├── open or reuse the source buffer
         ├── vim.api.nvim_win_set_cursor(...)
         ├── decorator.render(bufnr, line, depth, method, file)
         └── sidebar.set_active(session, 1)
```

---

## 2. Component Deep Dive

### 2.1 Entry Point (`plugin/unwind.lua`)
The runtime entry point registers Ex commands and lazily delegates to the Lua facade or the walkthrough module. Calling `setup()` installs the global keymaps and tracks which mappings Unwind owns. The [command reference](../README.md#command-reference) and [Vim help](unwind.txt) list the current commands.

### 2.2 Core Controller & State (`lua/unwind/init.lua`)
`init.lua` orchestrates session management and navigation:
```lua
raw_state = {
  root = nil,               -- Last root recorded by the state module
  sessions = {},            -- Selected cached list of saved sessions
  sessions_loaded = false,  -- Whether a saved list has been selected
  sessions_root = nil,      -- Root for the selected list
  active_session = nil,     -- Currently active session, which owns its root
}
```
Key invariants & responsibilities:
- **Shared Source Review**. `source.review()` checks the resolved target, local availability, and recorded fingerprints as needed. It can use an edited source buffer. Navigation, quickfix, previews, decorations, and exports use the review result.
- **Background Publication**. `unwind.background` owns probes and cooperative work. Each operation applies its own [final publication checks](ARCHITECTURE.md#import-refresh-and-export-scheduling).
- **Re-Resolution on Saved Session Activation**: Persisted sessions deliberately do not store runtime `resolved_path` or availability. When a saved session is activated, `ensure_frames_resolved` re-runs normalization on the original frame paths against the current project root and path mappings, guaranteeing reliable navigation across Neovim restarts.
- **Synchronized Deletion**: When deleting a frame via `delete_frame_from_session()`, if the deleted frame was active, the nearest surviving frame is selected via `jump_to_frame()`, keeping the source buffer, cursor, extmark decorator, and sidebar strictly in sync. Non-active frame deletions preserve the active frame's identity.
- **Window Isolation**: `ui.ensure_source_window()` and `sidebar.ensure_source_window()` guarantee navigation operates strictly in a normal source window, never in a floating window or the sidebar split.
- **Sidebar Callback Isolation**: Sidebar buffer-local keymaps query the active session dynamically rather than closing over a captured session instance, preventing mutations from targeting stale sessions.

### 2.3 Persistent Sessions Store (`lua/unwind/sessions.lua`)
- **Storage Scope**: Sessions are persisted per project root in `stdpath("state")/unwind/<sha256(root)>.json`.
- **Stable Debugging Facts Only**: Persists session identity, timestamps, filter state, optional origin, session note, runtime SHA, and per-repository checkout baselines. Frames retain their recorded coordinates, method, origin, and optional annotation, checkout override, line and method fingerprints, and the first recorded location. Verified shifts appear as live previews and sync persists them together with any staged trace edits. Runtime buffer and window IDs, extmarks, availability, and active indices are rebuilt in memory.
- **Transactional Persistence**: `save_working()`, `rename()`, `delete()`, and frame deletion perform in-memory rollback if disk write fails.
- **Atomic File Writes and Conflicts**. Validates the snapshot before saving, checks for concurrent changes under a project lock, and atomically replaces the file. Use **Reload saved sessions** in `:UnwindMenu` after a conflict. The [architecture guide](ARCHITECTURE.md#session-data-and-persistence) explains recovery and legacy state.

### 2.4 Call-Trace Sidebar (`lua/unwind/sidebar.lua`)
- **Persistent Pane**: Renders active call frames in trace order inside a reusable right vertical split (`unwind://sidebar`).
- **Missing File Highlighting**: Missing frames are highlighted red (`UnwindSidebarMissing`), including active missing frames.
- **Window chrome**. The winbar and statusline carry the title, active frame, and shortcut hints. Each trace row can be edited with normal Vim commands.
- **Row actions**. Use Enter to open a frame. Stage a deletion with `dd` and review the change with `=` or `:w`.
- **Fallback Split**: If the user closes all other windows leaving only the sidebar, `ensure_source_window()` opens a normal split window before navigating.

### 2.5 Pure Lua Parsing & Normalization (`lua/unwind/parser.lua`)
Processes text line-by-line across Raygun/.NET, Java, Rust, Node.js/V8, Python, Ruby, and generic formats. Python tracebacks invert frames per traceback block so innermost crash frames appear first. Container path prefixes (`/app/`, `/var/task/`, `C:\workspace\`) are normalized to local workspace paths.
- **Deferred Path Resolution**: Syntactic parsing collects raw candidates first, bounded by `max_frames` and ring buffer pruning, before resolving paths against the filesystem only for the retained frames.
- **Generic Matcher Space Handling**: Prioritizes delimiter-anchored candidates so log lines such as `[ERROR] /Users/Jane Doe/project/main.go:50:10` capture the complete path without premature whitespace truncation.
- **Quickfix Targets**. Navigation builds entries from reviewed source targets. Missing and stale rows retain their display details without a jump target.

### 2.6 Extmarks & Floating Menu (`lua/unwind/decorator.lua` & `lua/unwind/ui.lua`)
- Injects non-invasive `virt_lines` telemetry above fault lines using `unwind_diagnostics` namespace.
- Contextual headers: renders `● [DEBUG PATH] Step X/Y: method()` for manual frames (`UnwindDecorManual`) and `● [STACK FRAME] Frame X/Y: method()` for imported traces (`UnwindDecorStack`).
- Frame annotations: when a frame has a note, renders an additional virtual line `💬 <note>` with `UnwindAnnotation` highlight group.
- Session manager modal (`ui.open_session_manager`) handles saving, selecting, renaming, and deleting saved sessions. It also opens the multiline session note editor and the saved trace comparison picker.
- Input scratchpad (`ui.open_input`) enables direct pasting of trace text with `<C-s>` / `:w` submission.

### 2.7 Multi-Tiered Path Resolvers (`lua/unwind/resolvers/`)
- **Import and refresh resolution**. `parser.resolve_and_normalize_path` checks configured mappings first, then direct paths, loaded buffers, Ruby sources, stripped deployment paths, and sibling repositories. Relative checks use the session root.
- **Ruby Resolver (`resolvers/ruby/`)**:
  - `environment.lua`: Version discovery across `.ruby-version`, `.tool-versions`, `mise.toml`, `.mise.toml`, and `Gemfile`.
  - `managers/`: Non-shell filesystem inspection for `rbenv`, `asdf`, `mise`, `chruby`, `rvm`, and system Ruby.
  - Probes discovered binary once via JSON for `gem_paths`, `gem_dir`, `rubylibdir`, caching results per project root.
  - `gems.lua`: Exact gem-version matching without fuzzy version fallback.
  - `git_gems.lua`: Bundler git gem resolution under `bundler/gems/`.
  - `stdlib.lua`: Standard library resolution against Ruby runtime library directories.

---

### 2.8 Saved Trace Comparison (`lua/unwind/compare.lua`)

The session manager and `:UnwindCompare` use `vim.ui.select` to choose a baseline and a comparison from a single project's persisted sessions. Comparison reads a snapshot of each full committed sequence. Runtime frame UIDs and the sidebar filter play no role in matching.

Matching uses the repository path, recorded coordinates, origin, and known method or column hints. The ordered alignment retains repeat occurrences. Additions and removals, source discrepancies, and checkout changes appear in a read-only split. Its header shows recorded runtime revisions and primary checkouts. The report shows the first difference with surrounding rows and a separate first imported sequence difference. That summary skips manual steps. The active session, staged edits, and saved sessions remain intact.

### 2.9 Walkthrough chat and external exchanges

The editor captures committed frame metadata and seeds the attachment selection from the visible trace. The bundled chat starts a Codex subprocess for each approved turn. External hosts read an exchange explicitly published from Neovim. Both paths validate proposals against the approved snapshot and open the selected steps as a new unsaved session with local source checks. [Architecture](ARCHITECTURE.md#walkthrough-attachments-and-proposals) · [MCP reference](mcp.md)

## 3. Configuration & Keybindings

See the [configuration reference](../README.md#configuration) for defaults and the [Lua API reference](api.md) for setup and integration signatures.

| Action | Command | Default Keymap | Description |
|---|---|---|---|
| Session Manager | `:UnwindMenu` | `<leader>w` | Open persistent session manager |
| Compare Saved Traces | `:UnwindCompare` | - | Open a read-only comparison of two saved paths |
| Ingest Clipboard | `:UnwindClipboard` | `<leader>c` | Ingest stacktrace from clipboard (`+`) |
| Next Frame | `:UnwindNext` | `]u` | Jump to next stack frame |
| Previous Frame | `:UnwindPrev` | `[u` | Jump to previous stack frame |
| Next File | `:UnwindNextFile` | `]f` | Jump directly to next unique file |
| Previous File | `:UnwindPrevFile` | `[f` | Jump directly to previous unique file |
| Toggle Sidebar | `:UnwindSidebar` | - | Toggle persistent call-trace sidebar |
| Toggle Filter | `:UnwindToggleFilter` | - | Toggle hiding/showing vendor & external frames |
| Quickfix | `:UnwindQuickfix` | - | Open visible committed frames in Neovim's quickfix list |
| Markdown Export | `:UnwindExport` | `E` (sidebar) | Open a full report of all committed frames by default |
| Walkthrough | `:UnwindWalkthrough[!]` | - | Open Codex chat for the active trace or free-text mode |
| Clear Telemetry | `:UnwindClear` | - | Clear active decorations and deactivate session |
