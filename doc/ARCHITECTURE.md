# unwind.nvim architecture

A session is an ordered list of source locations that can come from a stacktrace, source exploration, or both. The active session is shared by the Neovim instance. Each tab can display the active session in its own right-hand split.

The [README](../README.md) covers installation, commands, and configuration. The [Lua API reference](api.md) inventories the facade and extensions. The [maintainer guide](breakdown.md) maps implementation and tests.

## Responsiveness goals

Optimize for the time Neovim cannot respond to input. Measure command completion separately from the time to first feedback, the longest editor-loop pauses, and how quickly a cancel action takes effect. A report can take seconds to finish and still let the user navigate while it runs.

Keep small, predictable editor operations on the main loop. For work that scales with trace size, source bytes, or repository count, reduce the work first, then choose an execution model based on where the time goes. Use the following as review targets, with p95 and slow fixtures informing the decision.

| Interaction | Review target |
| --- | --- |
| Frame navigation, trace editing, source-write callbacks | Aim for single-digit milliseconds of plugin work on representative fixtures. Investigate p95 pauses around or above 16 ms, including cold jumps into source that needs parsing. |
| Explicit commands | Treat roughly 16–50 ms as a range to profile. When a representative command regularly spends more than about 50 ms on the editor loop, identify the expensive phase and give the user feedback before doing it. |
| Large, cancellable operations | Measure dispatch, time to feedback, editor-loop gaps, completion, and cancellation separately. Keep each slice short and include input preparation and result application in the measurement. |

These are engineering targets. Terminal paint, user configuration, file sizes, and filesystem latency all affect the experience. The current [performance measurements](performance-report.md#baseline-after-the-pre-feature-fixes) are headless baselines.

## Data flow

```text
clipboard / file / range / pasted text ──► ingest ──► parser
                                                        │
source cursor ────► location (Tree-sitter or cursor)     │
                                      │                 │
                                      ▼                 ▼
                             sessions + active state
                                      │
                  session_actions rebuilds frames and files
                                      │
              ┌───────────────┬───────┴────────────┬───────────────┐
              ▼               ▼                    ▼               ▼
       sidebar + buffer   navigation          picker / quickfix  export
                              │
                              ▼
                       source decorator
```

The command entry point in [plugin/unwind.lua](../plugin/unwind.lua) delegates to the public facade in [init.lua](../lua/unwind/init.lua). Interactive imports parse in-process and resolve against the live editor and project. Imports of at least 32 retained frames can fetch the checkout metadata before activating the session. Direct Lua ingestion retains its immediate result. The explicit `parse_async` integration runs a separate headless Neovim over stdin and JSON. It returns frames to its caller and can fall back to in-process parsing. The child has its own buffer state, and its request carries trace text alone, so it needs an explicit context contract before it can replace the interactive path. Its startup-through-callback median was 18.3–22.6 ms for three frames in the two baseline runs. [Import implementation](../lua/unwind/ingest.lua), [parser worker adapter](../lua/unwind/async/parser.lua), [core benchmark](../bench/benchmark.lua).

## Session data and persistence

[State](../lua/unwind/state.lua) tracks the active session and caches saved session lists by normalized project root. The session's root is used for relative paths and storage. Without an active session, project lookup uses the current working directory or an explicit root set through the legacy state API. Loading a project's saved list populates the cache. [Sessions](../lua/unwind/sessions.lua) owns frame mutations and saved-session operations. [Session actions](../lua/unwind/session_actions.lua) resolve source paths and rebuild the visible projection.

Keeping committed frames separate from the visible projection lets filtering and grouping run in memory while preserving the complete ordered path for saving, comparison, and full export. The collector can reuse the raw list when filtering is off. Frame UIDs let staged rows and delayed picker actions follow an occurrence through reordering, including repeated locations. Positions remain useful for display and iteration when an operation already owns the current projection. [Collector](../lua/unwind/collector/data.lua), [picker](../lua/unwind/picker.lua).

| Field | Role |
| --- | --- |
| `raw_frames` | Complete ordered list, including frames hidden by the vendor filter. |
| `frames` | Visible list after filtering. Without filtering, it can share the raw list. |
| `files` | Visible frames grouped by resolved file in first-occurrence order. Each file has a primary frame for file cycling. |
| `uid` | Runtime frame identity used to reconcile buffer rows and preserve selection. |
| `raw_index` / `file_index` | Runtime positions in the full frame list and file groups. |
| `active_index` / `active_file_index` | Current selection in the derived lists. |

[Persistence](../lua/unwind/persistence.lua) uses schema version 1 in `stdpath("state")/unwind/<sha256(normalized-root)>.json`. The payload contains the root and saved sessions. Each saved session includes its ID, name, timestamps, filter state, and optional origin, session note, runtime SHA, and checkout baselines keyed by repository. Session origin is `imported` or `walkthrough` when known. Older entries can infer origin from stored frame metadata or the prototype's session note. Serialized frames retain source locations, frame origin, raw text, and optional annotation, checkout override, recorded line and named-method fingerprints, or original location after updating a frame. Runtime UIDs, resolved paths, availability, active indices, and editor handles are rebuilt in memory.

Saves validate the records, acquire a per-project lock, and compare the current bytes with the snapshot observed by the writer. The lock covers both the comparison and replacement, so two writers cannot both validate the same old snapshot and then overwrite each other. A matching snapshot permits a temporary file to be written, closed, and renamed over the target through libuv. Failed persistence rolls back the in-memory mutation. The session manager's reload action reads and validates a fresh disk snapshot before replacing the project's cached list. An active clean saved trace is rebound by ID. A staged trace can retain its buffer and frame identities as an unsaved copy with a new session ID. The reader normalizes legacy zero coordinates to 1 and gives duplicate names and IDs unique suffixes. These repairs reach disk with the next successful save.

The write stays synchronous so a saved mutation has one success or failure boundary. After a successful write, frame and filter mutations rebuild the visible projection and restore its selection before emitting `session_changed`. Editor effects check the active session again after listeners run. A failed trace sync leaves the draft available for retry. Mutations generally use operation-specific undo rather than copying the session first. The trade-off is that even a small saved change validates and rewrites the project's whole snapshot. A three-session, 3,000-frame write had a 4.77 ms median on the local fixture. Large session libraries or slow state storage can make this path visible. Measure it before changing the store or introducing a write queue. Any queue needs ordered commits, conflict checks, and clear failure behavior. [Mutation executor](../lua/unwind/sessions.lua), [persistence](../lua/unwind/persistence.lua).

Writers acquire the same lock directory with exclusive `mkdir` as versions that introduced session locking. A current writer adds a host and process owner marker before accessing the store. A later save can take ownership if the local operating system reports that the previous process no longer exists. The writer still compares the on-disk snapshot before writing. An ownerless lock can belong to a legacy writer or to a writer interrupted before recording its owner. Close every Neovim instance that could be writing the store before removing an ownerless lock directory named in an error.

## Trace views and synchronization

[Sidebar](../lua/unwind/sidebar.lua) owns split handles and remembered source windows per tab. [Buffer](../lua/unwind/buffer.lua) owns the shared `unwind://sidebar` buffer, render state, extmarks, local mappings, and synchronization. `:UnwindBuffer` displays the same buffer in an existing window.

One shared buffer gives every tab the same draft and native Vim undo history without copying and reconciling text on each edit. The trace stays editable as ordinary lines. A commit reconciles the whole staged projection once. Window placement and source cursors are tab-local, so another tab can share the draft without following every jump.

- Each rendered frame occupies one editable line with a concealed `^<uid>` prefix. The winbar and statusline hold the title, modified indicator, and shortcut hints. Display formatting reserves the line-number suffix before shortening the filename or method.
- Native Vim edits and editor actions stage changes on the shared buffer. Captured source locations and annotations attach draft data to a row UID. Sync reconciles UIDs against existing frames, clones duplicate rows, parses manual rows, and merges hidden frames before committing through the session mutation layer. Verified shifts join the same transaction after a fresh disk check.
- Refresh re-resolves source paths and rebuilds the live projection. While the buffer is staged, the renderer defers rewriting rows and sync uses the projection that was originally rendered. Closing a trace view can keep edits staged. Session switches and actions that would replace the committed rows require edits to be resolved first.
- [Frame identity](../lua/unwind/frames.lua) owns runtime UIDs, raw and visible lookups, staged-row merging, and active selection. Sync preserves UIDs for surviving occurrences, even when their frame tables are rebuilt. An explicit source replacement gives the occurrence a fresh UID, so an already-open annotation or picker cannot silently target the new location. Undo can restore discarded rows and their staged edits. Switching sessions or committing trace changes resets the trace buffer's undo history. Rendering refreshes window chrome across views, and navigation moves the trace cursor only in the current tab.

An ordinary selection updates the active marker and window chrome without rebuilding the trace rows. A full render formats the rows and rebuilds their marks, and can skip replacing unchanged text. The changed-label 1,000-row render measured 2.62–2.65 ms median and 2.69–2.77 ms reported p95. This supports keeping current renders synchronous on the measured fixture. It leaves open how very large traces, multiple visible tabs, or automated resize events affect the tail. [Active marker and render](../lua/unwind/buffer.lua), [performance results](performance-report.md#baseline-after-the-pre-feature-fixes).

## Source resolution and consumers

- [Parser](../lua/unwind/parser.lua) collects bounded candidates before resolving retained paths and uses the same frame resolver as session refresh. Python traceback blocks preserve the innermost frames and present those frames first. Resolution checks explicit mappings first, then direct paths, loaded buffers, Ruby libraries, prefix stripping, and possible sibling-repository matches.
- [Source review](../lua/unwind/source.lua) returns the local path, recorded and reviewed coordinates, source availability, and any reason the target needs review. Navigation and quickfix can open stale recorded coordinates when the file and line are available. Picker previews and reports use reviewed source excerpts, including live buffer text when it supplies the reviewed source.
- [Navigation](../lua/unwind/navigation.lua) reuses a normal window in the current tab or creates a split there. [Decorator](../lua/unwind/decorator.lua) adds virtual lines for the active path and its note. [Export](../lua/unwind/export.lua) defaults to all committed frames for full Markdown reports and the visible projection for compact signatures. Either mode accepts an explicit scope.
- [Revisions](../lua/unwind/revisions.lua) captures and reviews checkout provenance. [Git](../lua/unwind/git.lua) reads live checkout metadata once per repository per operation. Source checks compare persisted line fingerprints with local disk or buffer text. [Method anchors](../lua/unwind/method_anchor.lua) use a per-operation Tree-sitter index of uniquely named declarations to verify exact method text and the captured line at its relative offset. A source write checks only matching frames in the active trace, using local source alone. Exports retain committed coordinates and withhold current source for pending shifts.

Resolving only retained frames and sharing path, stat, source, repository, and parser results within an operation prevents repeated frames from multiplying expensive work. Operation-scoped caches also let an explicit refresh see changes from outside Neovim. Source writes recheck the affected file without calling Git. A jump to an anchored frame performs fresh local source checks, which can include disk reads or Tree-sitter work. Direct jumps and quickfix both reconcile disk changes with loaded clean buffers, honor `autoread`, and withhold jump targets for buffers that remain outdated. Quickfix checks for reload once per file.

Checkout metadata explains where the frame was captured. Local source fingerprints determine whether the recorded coordinate can be used. A verified same-file method shift is a preview until trace sync rechecks written source and commits the new coordinate. This keeps frequent checks out of persistence, limits automatic relocation to verifiable changes, and avoids consulting Git history on navigation. An ambiguous or changed location can be replaced from the source cursor.

## Import, refresh, and export scheduling

Profiling separated subprocess waits from source resolution, provenance checks, extraction, and presentation. Import was spending time on two passes over the same capture data. Export was repeatedly scanning loaded buffers as its own scratch buffers accumulated. Ruby-heavy refresh spent most of its time in the Ruby executable. The [phase measurements](performance-report.md#phase-profile-and-editor-loop-latency) quantify those costs and the changes below.

Import, refresh, export, comparison, and bulk repair use the same [request scheduler](../lua/unwind/background.lua). A request owns its probes, pending slice timer, and cleanup. A new request of the same kind supersedes the pending one. Clearing Unwind cancels pending imports, refreshes, exports, and comparison selections, and invalidates pending repairs. An open comparison has its own lifetime. Results from cancelled probes are ignored, including callbacks that arrive after the process was asked to stop.

| Operation | Publication condition |
| --- | --- |
| Import | The captured trace text still belongs to the current request, originating window, buffer, and working directory. The original active session and its committed revision and projection, if any, still match. The configuration is the same and the original trace has no staged edits. If a creation listener runs, the request and source observations are checked again before activation. |
| Refresh | The active session, committed revision, projection, and configuration still match. The user can move the active selection or stage edits while review runs. Preparation uses detached frames and prepares file availability. The final update retains the live frame identities, current selection, and staged rows. Newly resolved provenance uses the existing save transaction. |
| Export | The originating window, buffer, and active session still match. The target session's committed revision and projection must also match, including when a Lua caller supplies an inactive session. The builder receives a detached copy and creates no report buffer during preparation. Only a successful final check can open the Markdown report. |
| Compare | The selected pair is copied when the report opens. Once selected, that pair is independent of active sessions, source files, and later saved writes. The original report window must still display its unchanged progress buffer when results arrive. Closing the report cancels its work. |
| Bulk repair | A large review opens only while the originating view, trace, configuration, and sources still match. A large write also checks that the repair buffer still contains the submitted text. Successful validation stages the batch as one undoable buffer change. |

For import, refresh, and background export, [source observations](../lua/unwind/source_work.lua) cover filesystem probes and source reads used during preparation, including the absence of a file. Used buffers are checked by identity, name, modification state, and change tick. A modified buffer that appears for an observed path also invalidates the result. The final source check and publication run in one editor turn, so a file checked early cannot become stale during a later yielded validation slice. External changes after the final checks remain possible. Git and Ruby probe results are sampled metadata for the request. A Ruby environment prepared for refresh is installed in the shared cache at publication.

The 32-frame gate preserves synchronous small imports and full exports. Compact exports and direct Lua ingestion and export remain synchronous. While a refresh can use an asynchronous Ruby probe regardless of size, its small-trace source review remains synchronous. Large imports and refreshes check an approximately 6 ms deadline between explicit checkpoints. Full export and comparison use approximately 8 ms. Individual filesystem reads, parsing, the final source scan, and editor updates can exceed a slice budget. Git prefetch batches up to four subprocesses. Discovery and a cache miss for a repository discovered during preparation may still block. [Import and capture](../lua/unwind/ingest.lua) · [Refresh and export entry points](../lua/unwind/init.lua) · [Git prefetch](../lua/unwind/git.lua)

## Saved trace comparison

`:UnwindCompare` reads the current project's persisted sessions and selects two snapshots through `vim.ui.select`. [Compare](../lua/unwind/compare.lua) builds descriptors from both `raw_frames` lists. The matching key combines source path, line, and origin. Known method and column values must agree when available on both sides. Repository paths in recorded checkouts take precedence over display aliases. A difference in captured line text or checkout is reported on aligned coordinates. The matcher reads only persisted data.

[Alignment](../lua/unwind/alignment.lua) retains a longest ordered set of compatible frames. Single-candidate frames use a longest increasing subsequence of target positions when lookup keys are unique. Homogeneous runs that occur once per side use a weighted version to align whole runs. Other cases use a bidirectional Myers search. The report keeps occurrence counts and indices from each full trace. A second alignment of the imported frames provides the imported sequence summary when manual steps are present. The header shows recorded primary checkout and runtime provenance for both sessions. The command performs expensive alignment in short slices. The comparison split is excluded from source window selection. No session is activated or persisted by the comparison.

The fast paths reduce CPU work while preserving exact ordered matching. A coroutine lets the command keep those fast paths and yield during expensive alignment without copying the snapshots to a worker. Snapshot reads, decoding, and the in-memory copy happen before the split opens. Some build phases run between checkpoints, and final text and highlighting are applied synchronously. All of these can still contribute to editor-loop pauses. [Comparison command](../lua/unwind/init.lua), [report scheduling and final render](../lua/unwind/compare.lua).

The 120-frame command completed in 3.37–3.40 ms median. The 4,000-frame interleaved report completed in 414.5–420.9 ms median and the benchmark checked that a timer ran during alignment. In one 20,000-frame interleaved probe, the split opened in 8.4 ms and the report finished in 5.72 s. The timer gap was 9.0 ms at p95 and 17.6 ms at the maximum observed sample. That probe started from in-memory snapshots. It demonstrates yielding during a costly build and leaves file loading, real input latency, and terminal paint to separate measurements. [Benchmark results and methodology](performance-report.md#baseline-after-the-pre-feature-fixes).

## Walkthrough attachments and proposals

[Attachment capture](../lua/unwind/attachment.lua) copies committed frames, records the capture's source session and revision, and derives metadata rows from that copy. It assigns IDs before filtering and maps selected IDs back to private frame records. A selection change gets a fresh snapshot. Captured paths, checkout metadata, and fingerprints let a validated proposal resolve back to local source.

[Walkthrough](../lua/unwind/walkthrough.lua) owns chat buffers, approved external exchanges, and process callbacks. Its chat key uses the project root, session ID, and trace or free-text mode. Each send uses its own temporary working directory and can stage one attachment. The callback promotes a validated proposal into chat state after a successful turn. Fresh chat requests explicitly dispose of the matching chat, cancel its running turn, remove its staging, and wipe its buffer. External selectors live with their windows. Published exchanges own their temporary directories and survive closure of the selector.

The [stdio server](../mcp/unwind/server.py) reads the approved JSON, pages the selected evidence, and validates and atomically replaces the proposed draft. The editor revalidates the proposal before constructing a working session with the original capture's source checks. Chat and exchange files have process-local lifetimes. Only the opened, explicitly saved session is stored in the project session file. See the [MCP contract](mcp.md).

## Choosing an execution model

| Mechanism | Where it fits | Design cost |
| --- | --- | --- |
| Synchronous main-loop work | Buffer and window changes, small bounded computations, and current saved commits | Simple ordering and immediate feedback. Filesystem calls, parsing, and full renders can outgrow their budget. |
| Nonblocking I/O | Git or Ruby subprocesses that can be collected by an exit callback, and independent file reads | Keep concurrency bounded and marshal completion back to the editor loop. Spawning a child and immediately calling `:wait()` still blocks the caller. |
| Cooperative coroutine | Comparison or other main-loop work with safe checkpoints | Preserves access to editor APIs and avoids serialization. CPU stays on one thread, and every stretch between checkpoints can delay input. |
| Lua worker thread | A measured CPU hotspot with plain-data inputs and outputs, such as the exact alignment core | Workers have separate Lua states and cannot access live buffers or windows. Allow for dispatch, data transfer, and completion. `vim.uv.new_work` shares libuv's pool with async file operations. A dedicated `new_thread` adds lifecycle and message handling. |
| Headless Neovim process | Isolated Lua work that needs Neovim APIs or its own Tree-sitter setup | The child can use its own editor APIs. Transfer source snapshots explicitly when the result must reflect open or unsaved buffers in the parent. Include startup and serialization in the measured cost. |

The current plugin uses synchronous execution, callback-based Git and Ruby probes on the relevant command paths, cooperative source review and report construction, and a headless parser. An I/O wait should use async I/O before it consumes a CPU worker. Moving a CPU task to a worker is justified when timing shows a meaningful improvement to editor-loop delays or completion after including handoff. If alignment needs offload, isolate the plain-data matcher and alignment core first. Keep report rendering on the editor loop and use fallback complexity or observed time to choose the fast path. Frame count alone cannot distinguish a cheap unique-key trace from interleaved repeats. [Neovim Lua threading reference](https://neovim.io/doc/user/lua/#lua-loop-threading), [libuv thread pool](https://docs.libuv.org/en/v1.x/threadpool.html).

## Priorities for further responsiveness work

1. **Measure the remaining synchronous work.** Profile large-file parsing, import-time Ruby discovery, activation-time source review, and final report rendering on cold caches and slower filesystems. The remaining import and refresh risks are unbounded individual reads or parses, newly discovered Git repositories, and the final projection, rendering, and saved write for very large traces. Use the dispatch, editor-loop gap, and completion measurements to catch changes that move work into a different phase.
2. **Protect frequent paths as input grows.** Add end-to-end measurements for an anchored frame jump, quickfix generation, source writes, and large or multi-tab renders. Preserve the single-frame update and file-scoped refresh. Use fixtures with already-loaded buffers, unsaved text, and external writes to measure the actual freshness checks. For comparison, track snapshot loading, loop gaps, and the final text and highlights at the supported trace limit.
3. **Keep async application explicit.** Capture the minimal input needed for a job on the editor loop. For work tied to the active session, check a monotonically increasing request generation, session identity, and the relevant buffer change tick before applying a result. A read-only comparison can instead use its saved snapshots and report-buffer lifetime. Keep dispatch bounded, batch results, and recheck ownership in the scheduled apply callback. Verify superseded requests, closed views, and persistence failures before enabling a new async path.

## Readiness for feature work

The current session model and publish boundary support new features that operate on the active frame, staged trace, or a completed snapshot. Regression coverage verifies supersession, source-change rejection, frame and selection preservation, and rollback after a failed saved capture. The [maintenance order](upcoming-features.md#suggested-maintenance-order) records remaining review items. The [current timing check](performance-report.md#maintenance-order-timing-check) compares the working tree with the previous commit on the same machine. The earlier 500-source probes also measured a refresh that persisted newly resolved provenance and reached about 21 ms at p95. [Earlier source review measurements](performance-report.md#final-source-review-and-session-application)

For features that add work proportional to source count or output size, extend the relevant command benchmark with a representative large fixture and measure editor-loop gaps through publication. GitHub Actions runs the tests only on Linux in Debian slim with the latest stable Neovim release. macOS testing is local only. Terminal workflows can be checked with the contributor smoke tests. [Contributor guide](breakdown.md)
