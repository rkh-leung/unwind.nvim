# Feature plans and review checklists

Full export defaults to the complete committed trace, and saved trace comparison always compares complete committed paths. The checked items below record the design and implementation history. See the [README](../README.md) for the current editor workflow and the [MCP reference](mcp.md) for the current tool contract. Host-dependent resources and prompts remain conditional.

## Suggested maintenance order

The workflow changes in stages 1 and 2 and the import diagnostics in stage 3 landed in the current commit. Historical timing measurements are tied to the revisions identified in the performance report.

| Stage | Current status | Evidence and remaining work |
| --- | --- | --- |
| **1. Stabilize the existing workflows** | Implemented. | The menu reloads stale saved sessions, can preserve staged edits in an unsaved copy, and rolls back failed writes. `session_changed` observes the rebuilt projection. All-frame search can open hidden source, and walkthroughs distinguish sidebar visibility changes from evidence changes. The count, grouping, and filter share a classifier. The menu uses current path mappings to count inactive saved traces without changing their cached frames or saved records. [Commit and reload workflows](../tests/session_commit_workflow_spec.lua) · [Classifier, search, and walkthrough workflows](../tests/audit_followup_spec.lua) |
| **2. Consolidate frame identity, source review, and scheduling** | Implemented. Performance and release checks remain open. | Frame UIDs and selection restoration share an owner. Source consumers use the same reviewed target. Import, refresh, export, and compare share a scheduler with explicit publication and cancellation rules. The timing check shows similar sampled editor-loop gaps on the tested 120-source fixtures and a modest increase in full export completion time. Comparison completion varied between runs. [Frame and source workflows](../tests/frame_source_workflow_spec.lua) · [Background workflows](../tests/background_workflow_spec.lua) · [Publication rules](ARCHITECTURE.md#import-refresh-and-export-scheduling) · [Maintenance timing check](performance-report.md#maintenance-order-timing-check) |
| **3. Choose the next product work** | Import diagnostics implemented. | Imports report retained frames and which limits truncated the input. Portable session backup and restore and source jumps from comparison rows remain open. If walkthroughs become a primary feature, prioritize their lifecycle and packaging. [Import diagnostics workflows](../tests/import_diagnostics_spec.lua) · [Walkthrough checklist](#mcp-walkthrough-and-command-consolidation) |

Release review includes a terminal smoke test. Use the latest stable Neovim release for development and release checks. The minimum supported version is 0.12.7. The existing CI workflow exercises upstream stable on Linux.

## Call stack diagrams

The [call stack diagram implementation plan](call-stack-diagrams.md) tracks pre-implementation checks, user-selectable renderers, Kitty image display, and release acceptance.

## Full export coverage

- [x] Include every committed frame in session order in `:UnwindExport full` and the default `:UnwindExport`. Include imported frames, manual steps, and frames hidden by the sidebar's project filter. Either Markdown mode accepts an explicit `all` or `visible` scope.
- [x] Keep a frame in the report when its source is missing or its line is stale. Show the reason on the frame. Link available source blocks to every frame that references them.
- [x] Test a filtered session containing project frames, vendor frames, and manual steps. Confirm the full report covers the complete ordered session.

## Session note

- [x] Add one optional **Session note** per debugging session. It can capture the symptom, expected behavior, or question the reader should investigate.
- [x] Add an **Edit session note** action to the session menu. Open a multiline editor for adding, editing, and clearing the note. Keep per-frame annotations available in the sidebar for observations tied to specific locations.
- [x] Persist the note when a session is saved and restore it when reopened. Existing saved sessions open with an empty note.
- [x] Include a nonempty note near the top of compact and full exports. Preserve paragraph breaks and omit the section for sessions with an empty note.
- [x] Test saving, reopening, editing, clearing, and exporting a note. Verify the note stays with the session when switching between saved traces.

## Checkout telemetry and stale locations

Each session saves a checkout revision per repository. A frame can override it when captured from a different revision. This covers cross-repository traces and branch changes during one session.

- [x] Record the full Git HEAD SHA and branch name, when available, for the session's primary repository at creation or import. Capture sibling-repository revisions when sources in those repositories first resolve.
- [x] When a manual frame is added or replaced, record the HEAD of its source repository at that moment. Reuse the session's repository revision when it matches and store a frame-level override when the SHA or branch differs. Save this metadata with the session and preserve it across subsequent saves and reopens.
- [x] Distinguish checkout provenance from runtime provenance. An imported frame's local checkout SHA records the source used for inspection. A runtime SHA is recorded only when available from the trace or supplied by the user. Older sessions without revision metadata open with unknown provenance.
- [x] Report the current SHA and branch on reopen, refresh, and export. A same-SHA branch switch is checkout context.
- [x] Capture a fingerprint of each source line as it is recorded or first resolves. Compare it to local source during review and flag discrepancies without changing frames. Older sessions continue to show available provenance.
- [x] Preview a verified same-file line shift when the named method and captured text still match. Use the existing trace synchronization to save the new coordinates and retain the initial location.
- [x] Let the user replace a frame from the source cursor, including across files and modules. Preserve the original location and annotation.
- [x] Cover branch changes, sibling repositories, shifted and missing source, legacy sessions, and replacement after a rebase.

## Compare two saved traces

Select a baseline and a comparison session. The first version should highlight where the ordered paths diverge and give the reader enough location information to investigate the difference.

- [x] Show the two session names and which side is the baseline. Start with two saved sessions available from the current project.
- [x] Compare the complete saved frame sequences. Align repeated frames in order and retain their occurrence counts. Show added and removed frames, including changes after the first divergence.
- [x] Match by source identity and available location details. Use the repository and relative path to distinguish files with the same name. Treat runtime frame IDs as session-local.
- [x] Show the location on each side, including the recorded line and method when available. Show recorded revisions for differing repositories or frames. Show source differences at aligned coordinates using recorded fingerprints. A different coordinate is a removal and an addition.
- [x] Label manual steps so a difference in investigation steps is distinguishable from a difference in imported frames. Show the capture revision when manual steps were recorded from different checkouts.
- [x] Open a readable comparison buffer. Show a concise summary, the first differing frame with surrounding context, and the remaining differences in order. Keep the saved sessions and active session intact.
- [x] Test identical traces, an insertion or removal in the middle, repeated frames, manual steps, and frames in different repositories with the same filename.

### Decisions

- [x] **Manual divergence summary.** Report the first imported sequence difference separately. Manual steps remain in the main comparison.
- [x] **Checkout telemetry.** Read the live SHA and branch once per repository per checkout check. Use current source for discrepancy checks and captured data for saved comparisons.
- [x] **Verified shifts.** Use a unique Tree-sitter method fingerprint with the existing line fingerprint. Source writes update live locations. The user explicitly syncs and can still replace a changed or cross-file location. Git provides checkout context.
- [x] **User-driven replacement.** The user chooses the exact source location. Keep the first recorded location for reference after subsequent replacements.

## MCP walkthrough and command consolidation

The walkthrough shares an explicitly approved set of trace frames. Neovim owns the attachment, resolves frame IDs to local source, and validates proposals before opening them as editable sessions.

### Attachment format

Inspection shows the version 1 object. The MCP tool returns the same ordered evidence as minified JSON text. A page contains up to 50 rows. If more remain, it includes a `next_after` frame ID. Pass it as `after` with the returned `snapshot` to continue.

```json
{
  "version": 1,
  "snapshot": "1f4ed9822d8ce3bf39d9add505df1730",
  "evidence": [
    { "id": "frame-2", "file": "app/payments.rb", "line": 18, "column": 5, "method": "settle", "origin": "stacktrace" },
    { "id": "frame-4", "file": "…/external-1/worker.rb", "line": 41, "column": 1, "origin": "manual" }
  ]
}
```

IDs follow committed trace order. Gaps and repeated coordinates preserve occurrence identity. Display paths leave local navigation paths in Neovim. Lines and byte columns start at one. A missing method is omitted. A proposal supplies the same snapshot ID and 1–64 ordered, distinct attached IDs with single-line notes.

### Command boundaries and consolidation

The compatibility commands share the Markdown and attachment workflows below.

| Entry point | Responsibility |
| --- | --- |
| `:UnwindExport`, `:UnwindExport full`, sidebar `E` | Produce a human-readable Markdown investigation report. Keep the bare command and `E` as the default full report over all committed frames. Keep `full` as an explicit spelling of that default. Label the scope and source detail in the report. |
| `:UnwindExport compact` | Keep the declaration-only report for readers who need a shorter Markdown artifact. Reuse the same report pipeline. Add explicit `all` and `visible` scope options that work with either source detail level. Preserve the existing visible-frame behavior of `compact` without a scope during migration. |
| `:UnwindExport mcp` | Inspect the matching attachment as readable JSON with its frame count and approval state. When there is no unambiguous match, point to the walkthrough selector and publish nothing. |
| `:UnwindWalkthrough[!]`, `:UnwindWalkthroughNew[!]` | Open or resume the chat bound to the active trace, or start a fresh conversation when requested. Preserve `!` for free-text chat. Keep attachment selection, inspection, approval, and opening that chat's draft together. |
| `:UnwindWalkthroughStart`, `:UnwindWalkthroughOpen` | Keep external-host publishing and draft import as an advanced workflow. Reuse the chat's attachment selector and draft validator. Associate import with a specific exchange. Use `:UnwindWalkthroughClose` to remove it. |
| `:UnwindQuickfix`, `:UnwindSearch` | Keep quickfix for native `:cnext` and `:cprev` navigation and search for interactive frame selection. |
| `:UnwindCompare`, session menu comparison | Keep one deterministic comparison of complete committed saved traces. Treat the command and menu action as two ways to open it. A future model explanation can reuse the comparison or two approved attachments. |
| Sidebar filter, refresh, location review, replacement, and sync | The filter controls the editor view and seeds attachment selection. Refresh and location review check the source. Replacement and sync update the trace with user intent. Reuse their stale-location checks for walkthrough jumps and keep attachment selection independent of trace edits. |

### Implementation sequence

#### 1. Bind attachments and drafts to their owners

- [x] Capture the source session and its committed frame revision. Reopen a matching chat or explicitly show that a conversation has an older attachment. Display the source session and the attachment count. Switching traces in the same project must never silently select the previous trace.
- [x] Assign frame IDs in committed trace order before filtering. Seed selection from the visible committed frame identities. Use frame identity or raw index to distinguish repeated coordinates. Ignore staged row edits until sync and show when the chat is based on an earlier capture. Provide single-row, range, select-all, and clear-all actions. Allow explicit selection of hidden rows. Keep free-text chat available with zero selected frames.
- [x] Approve the exact selected rows before publishing to any host. Freeze a new opaque snapshot ID when the selection changes. Preview, attachment inspection, MCP reads, and validation must use the same ordered frame data. Changes during a running turn apply to the next attachment revision. The draft keeps its original attachment. Excluded rows stay outside the attachment and its tool results.
- [x] Define a versioned readable JSON contract first. It carries a snapshot ID and ordered frame objects with an ID, display path, one-based line and byte column, optional method, and `stacktrace` or `manual` origin. Preserve omitted methods, ID gaps, and repeated occurrences. Use distinct attachment-local labels when redaction makes different external files look identical. Local navigation retains real paths and checkout data. Source excerpts, raw telemetry, and session and frame notes stay local.
- [x] Keep `read_investigation` scoped to the approved attachment. Keep `propose_walkthrough` scoped to that snapshot and its ordered `{id, note}` steps. Give each turn its own staging location. Promote a validated proposal only after successful completion and keep the previous completed draft available when a turn fails or is cancelled. Open the completed draft by explicit action to avoid switching the user's active session while a reply is arriving. For external hosts, validate and open the draft for the explicitly chosen exchange.
- [x] Use the same proposal constraints in the server and editor. Keep the 64-step limit and explain that a walkthrough may select a subset of a larger attachment. Reject repeated IDs within a proposal. Repeated trace occurrences remain independently selectable through distinct IDs. Preserve stale-source checks and the existing edit and save path. Clean up turn staging after completion or cancellation, and give external exchanges an explicit close action.
- [x] Validate the stdio request envelope and return stable errors for invalid requests, unavailable attachments, and invalid proposals. Keep local filesystem paths in local diagnostics. Test the bundled MCP server and the external-host entry point against the same contract.
- [x] Add tests for same-project trace switches, filtered and staged traces, range and empty selections, duplicate coordinates, exact preview and MCP parity, rejected excluded IDs, exchange isolation, and cancellation or failure after a draft is written. Verify that valid drafts reopen and jump to the recorded file, line, and column.

#### 2. Control follow-up replay

- [x] Store the assistant reply, draft, and usage separately. Keep all three visible when the float reopens. Replay the user and assistant messages. Let users explicitly include a draft step or other draft context and inspect what will be sent.
- [x] Qualify prior frame references with their attachment revision so an old `frame-3` cannot silently resolve to the current attachment. Explain that earlier replies can retain previously shared context and that starting a fresh chat omits that history from subsequent requests.
- [x] Separate the cost of replaying messages from the cost of rereading the attachment. The current launcher starts a fresh Codex process for every send. Test follow-ups that need no trace, a specific frame, or a draft step, including after the attachment changes. Measure this multi-turn behavior independently of single-turn encodings.

#### 3. Benchmark payloads and host compatibility

- [x] Compare current JSON text, minified object text, structured objects with serialized compatibility text, and structured fixed rows. Keep the readable object contract as the round-trip reference. For rows, fix the column order and decode a missing method from `null` to an omitted field. Evaluate an optional path table separately and validate every index if it ships.
- [x] Use small, repeated-path and mostly-distinct-path 50+ frame fixtures, plus a fixture near the default 1,000-frame import limit. Include repeated coordinates, ID gaps, non-default columns, absent methods, manual steps, and IDs near the end of the attachment.
- [x] Tested Codex CLI 0.165.0 and the external stdio entry points. The loopback test captured the CLI’s model-facing result and found truncation on the 995-frame fixture under its probe profile. Codex CLI 0.165.0 prefers structured content on its ordinary tool-result path. MCP recommends serialized text for compatibility. Use these as test expectations and check whether a host includes both copies. [Codex result conversion](https://github.com/openai/codex/blob/rust-v0.165.0/codex-rs/protocol/src/models.rs#L2330-L2367) · [MCP structured content](https://modelcontextprotocol.io/specification/2025-11-25/server/tools#structured-content)
- [x] Interleaved paired live trials on approved synthetic traces with the same model, request, selection, and fresh-chat settings. Hold tool definitions fixed for encoding-only trials, then compare the full contract with its schema and fallback overhead. Record serialized bytes, input and cached input tokens, output tokens, calls, retries, and failures. Compare median turn input per fixture and report cache effects separately.
- [x] Scored frame counts and sampled citations separately from editor jumps. Keep objects unless rows consistently save model input while preserving meaning and navigation. Consider a path table only if repeated-path traces show additional savings and a documented per-attachment rule avoids regressions on mostly distinct paths.

The initial two small local fixtures round-tripped through each candidate. These figures are UTF-8 payload bytes for 12 frames and exclude MCP envelopes.

| Encoding | Repeated paths | Distinct paths |
| --- | ---: | ---: |
| Original spaced MCP response text | 1,881 | 1,913 |
| Minified JSON objects | 1,735 | 1,767 |
| Column list and ordered rows | 1,237 | 1,269 |
| Ordered rows and path table | 776 | 1,305 |

The pinned host results, paired live token measurements, and replay token measurements are recorded in the [walkthrough benchmark report](../bench/walkthrough-results.md). The production tool uses paginated minified object text.

#### 4. Finish command consolidation

- [x] Review call sites in keymaps, the README, help, tests, and the external MCP package before retiring entry points. Make **Inspect attachment** available in both the chat and manual-host flow before redirecting `:UnwindExport mcp`. Remove the separate serializer once callers use the common attachment. Keep a compatibility route for documented invocations while users migrate.
- [x] Consolidate Markdown report controls around explicit frame scope and source detail. Verify that the default report still covers hidden frames, repeats, manual steps, and missing or stale sources. Keep the compact report's declaration deduplication and mark local or unsaved source in the output. Keep the sidebar export key and command on the same report path.
- [x] Prefer canonical commands in help and examples. Keep aliases used by existing mappings or host configurations while the replacement is documented. Mark the nine-excerpt prototype review as historical and document the current metadata-only sharing workflow, including which action publishes to an external host.

#### 5. Add resources and prompts when a host needs them

- [ ] Add a trace resource when a supported host exposes a context picker that can use it. Resolve the resource URI through the same immutable attachment lookup and read policy as the tool. Verify that resource retrieval and tool calls do not send duplicate evidence.
- [ ] Add a prompt when a supported host offers a user-invoked workflow for it. Scope comparison to two explicitly approved snapshots and qualify every frame reference by snapshot. Keep the existing tools usable by tool-only clients.
- [ ] Revisit the stdio implementation and compare the cost of maintaining the small dispatcher with adopting an MCP SDK when adding protocol surfaces.

Supported workflows currently use the two stdio tools. The resource and prompt checklist applies when a host exposes a suitable user-invoked workflow.
