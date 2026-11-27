# unwind.nvim architecture

A session is an ordered list of source locations that can come from a stacktrace, source exploration, or both. The active session is shared by the Neovim instance. Each tab can display the active session in its own right-hand split.

For installation, commands, and configuration, see the [README](../README.md). For where to make changes and which tests to run, see the [maintainer guide](breakdown.md).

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

The command entry point in [plugin/unwind.lua](../plugin/unwind.lua) delegates to the public facade in [init.lua](../lua/unwind/init.lua). Interactive imports run the Lua parser in-process and activate a session. The explicit async API runs a headless Neovim worker and returns parsed frames to the caller.

## Session data and persistence

[State](../lua/unwind/state.lua) tracks the active session and caches saved session lists by normalized project root. The session's root is used for relative paths and storage. [Sessions](../lua/unwind/sessions.lua) owns frame mutations and saved-session operations. [Session actions](../lua/unwind/session_actions.lua) resolve source paths and rebuild the visible projection.

| Field | Role |
| --- | --- |
| `raw_frames` | Complete ordered list, including frames hidden by the vendor filter. |
| `frames` | Visible list after filtering. Without filtering, it can share the raw list. |
| `files` | Visible frames grouped by resolved file in first-occurrence order. Each file has a primary frame for file cycling. |
| `uid` | Runtime frame identity used to reconcile buffer rows and preserve selection. |
| `raw_index` / `file_index` | Runtime positions in the full frame list and file groups. |
| `active_index` / `active_file_index` | Current selection in the derived lists. |

[Persistence](../lua/unwind/persistence.lua) uses schema version 1 in `stdpath("state")/unwind/<sha256(normalized-root)>.json`. The payload contains the root and saved sessions. Each saved session includes its ID, name, timestamps, filter state, and serialized frames with source locations, origin, raw text, and optional notes or resolution metadata. Runtime UIDs, resolved paths, availability, active indices, and editor handles are rebuilt in memory.

Saves encode the payload, write and flush a temporary file beside the target, then rename it. Failed persistence rolls back the in-memory mutation. Structural validation protects unreadable or malformed state files from subsequent writes.

## Trace views and synchronization

[Sidebar](../lua/unwind/sidebar.lua) owns split handles and remembered source windows per tab. [Buffer](../lua/unwind/buffer.lua) owns the shared `unwind://sidebar` buffer, render state, extmarks, local mappings, and synchronization. `:UnwindBuffer` displays the same buffer in an existing window.

- Each rendered frame occupies one editable line with a concealed `^<uid>` prefix. The winbar and statusline hold the title, modified indicator, and shortcut hints. Display formatting reserves the line-number suffix before shortening the filename or method.
- Native Vim edits stage changes on the shared buffer. Sync reconciles row UIDs against existing frames, clones duplicate rows, parses manual rows, and merges hidden frames before committing through the session mutation layer.
- Refresh re-resolves source paths and rebuilds the live projection. While the buffer is staged, the renderer defers rewriting rows and sync uses the projection that was originally rendered. Closing a trace view can keep edits staged. Session switches and actions that would replace the committed rows require edits to be resolved first.
- A clean sync preserves the active frame by UID when it survives a reorder. Switching sessions resets the trace buffer's undo history. Rendering refreshes window chrome across views, and navigation moves the trace cursor only in the current tab.

## Source resolution and consumers

- [Parser](../lua/unwind/parser.lua) collects bounded candidates before resolving retained paths. Python traceback blocks preserve the innermost frames and present those frames first. Resolution checks explicit mappings first, then direct paths, loaded buffers, Ruby libraries, prefix stripping, and possible sibling-repository matches.
- [Navigation](../lua/unwind/navigation.lua) rechecks file availability on disk before opening a frame. An unavailable frame can still become active and is marked `N/A`. Source jumps reuse a normal window in the current tab or create a split there. [Decorator](../lua/unwind/decorator.lua) adds virtual lines for the active path and its note.
- [Picker](../lua/unwind/picker.lua) builds frame items and dispatches to the selected provider. Quickfix uses the current projection. [Export](../lua/unwind/export.lua) builds a Markdown report from committed frames and uses [source extraction](../lua/unwind/source_extract.lua) to read loaded buffers or disk, deduplicate methods, and fall back to context excerpts.
