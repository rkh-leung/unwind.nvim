# Unwind command audit

This inventory covers all 33 Ex commands registered in [plugin/unwind.lua](../plugin/unwind.lua). The command's purpose and usage are based on its implementation, the documented workflow, and in-repo callers such as mappings and specs. Installation and invocation counts are unavailable. Compatibility entries keep their behavior for existing user mappings, scripts, and integrations.

## Import and session management

| Command | Intended functionality | Usage and disposition |
| --- | --- | --- |
| `:Unwind [file]` | Import a trace file or open a paste buffer when invoked without an argument. | Canonical general entry point. Keep both forms. |
| `:UnwindClipboard` | Read the `+` register, import a new trace, and show it in the sidebar. | Default `<leader>c` workflow. The session menu offers the same operation. Keep for mappings and direct invocation. |
| `:[range]UnwindSelection` | Import the full lines of an Ex range. An invocation without a range uses the stored visual selection in the current buffer. | Keep for logs and stack traces already open in Neovim. |
| `:UnwindFile {file}` | Import trace text from a file, with filename completion. | Explicit spelling of `:Unwind {file}`. Keep for scripts, existing examples, and readable command invocation. Both forms use the same importer. |
| `:UnwindInput` | Open the interactive paste buffer and ingest the text on submission. | Compatibility spelling of bare `:Unwind`. Prefer bare `:Unwind` in new introductory examples. |
| `:UnwindMenu` | Toggle the session manager for creating, opening, naming, annotating, reloading, and deleting sessions. | Default `<leader>w` workflow. Use **Reload saved sessions** after a save conflict. Also provides clipboard import and saved trace comparison shortcuts. Keep. |
| `:UnwindCompare` | Select and compare two committed saved traces from the current project. | Keep for direct use. The menu calls the same comparator. |
| `:UnwindClear` | End the active investigation and cancel pending import, refresh, export, and comparison selection after staged edits are resolved. | Keep as the explicit way to leave an investigation. Saved files remain available in their project. |

## Recording, editing, and reviewing frames

| Command | Intended functionality | Usage and disposition |
| --- | --- | --- |
| `:UnwindAdd [index]` | Capture the source cursor's location using the configured insertion position or a whole-number position in the committed trace. Starts a session if needed. | Canonical manual recording command. Keep. An invalid explicit position is rejected before changing the trace. |
| `:UnwindAddBefore` | Capture the source location before the active frame. | Keep for source-window navigation and user mappings. The sidebar's `O` uses the row under the cursor. |
| `:UnwindAddAfter` | Capture the source location after the active frame. | Keep as the explicit after-active action when `add_position` is configured differently. The sidebar's `o` uses the row under the cursor. |
| `:UnwindAnnotate` | Prompt for a single-line note on the active frame. Blank input clears it. | Keep for source-window use. The sidebar and picker can annotate a chosen occurrence. |
| `:UnwindReplace [frame]` | Replace the active or specified visible frame with the current source location, preserving the note and original recorded location. | Keep for resolving stale coordinates and for source-window use. Sidebar `e` uses the selected row. |
| `:UnwindLocation [frame]` | Show recorded coordinates and checkout context for an active or specified visible frame. | Keep as the review step before deciding to replace or sync a shifted frame. Sidebar `g?` opens the same details for its row. |
| `:UnwindRuntimeRevision [sha]` | Set a trace's full runtime commit SHA. Omit the SHA to clear it. | Keep for traces whose runtime revision was supplied separately. |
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
| `:UnwindFind[!]` | Dispatch to the same picker as `:UnwindSearch[!]`. | Compatibility alias. Keep for existing mappings and use `:UnwindSearch` in examples. |
| `:UnwindQuickfix` | Populate Neovim's quickfix list from the visible trace for native jumps. | Keep for built-in `:cnext` and `:cprev` navigation. The picker serves interactive selection. |

## Reports and walkthroughs

| Command | Intended functionality | Usage and disposition |
| --- | --- | --- |
| `:UnwindExport [full\|compact] [all\|visible]` | Open a Markdown report. Full mode defaults to all committed frames and compact mode defaults to visible frames. A scope alone selects full mode. | Keep the two source-detail modes and independent scope. Sidebar `E` uses full/all. |
| `:UnwindExport mcp` | Inspect the current selector's metadata attachment or the sole attachment matching the active trace. | Compatibility route. Prefer `i` in the selector, where the attachment is explicit. |
| `:UnwindWalkthrough[!]` | Open or resume Codex chat for the active investigation. Use `!` for its free-text chat. | Canonical interactive walkthrough entry point. Keep. |
| `:UnwindWalkthroughNew[!]` | Replace the trace or free-text chat, cancel its running turn, and start with empty history. | Keep as an explicit reset. Ordinary reopening resumes the existing conversation. |
| `:UnwindWalkthroughStart` | Open a selector to preview and approve an attachment for an external stdio host. | Keep for independent hosts. Closing the selector disposes of the view. Published exchanges have their own lifetime. |
| `:UnwindWalkthroughOpen [exchange-id]` | Validate a proposal against its approved snapshot and open a new editable investigation. | Keep for the explicit external-host import step. Omit the ID to choose an exchange. |
| `:UnwindWalkthroughClose [exchange-id]` | Remove an approved external exchange and its draft files. | Keep for explicit cleanup. Closing a selector and closing an exchange are separate operations. |

## Maintenance decisions

- Keep the full registered command surface. No command has enough evidence of obsolescence to justify removal. Put canonical spellings first in examples and keep alternate spellings in the command reference.
- Route shared behavior through one implementation. Preserve distinctions such as sidebar versus full-window display, picker versus quickfix, and selector versus approved exchange.
- Treat command completion, global and sidebar mappings, Lua entry points, and saved sessions as part of a command change. Verify them with workflow fixtures that include directory changes, same-coordinate frame occurrences, staged rows, and callbacks that change sessions.
- The state regressions in this audit are covered by [command_workflow_spec.lua](../tests/command_workflow_spec.lua). The [README command reference](../README.md#command-reference) and [Vim help](unwind.txt) remain the user-facing syntax references.
