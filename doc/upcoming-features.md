# Upcoming feature checklist

The full export and saved trace comparison use complete committed debugging paths.

## Full export coverage

- [x] Include every committed frame in session order in `:UnwindExport full` and the default `:UnwindExport`. Include imported frames, manual steps, and frames hidden by the sidebar's project filter.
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
