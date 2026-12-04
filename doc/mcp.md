# Unwind walkthrough MCP reference

The [README walkthrough](../README.md#codex-walkthrough) covers the editor controls and external Codex plugin installation. The bundled chat launches a signed-in Codex CLI. The launcher and plugin manifests were exercised with Codex CLI 0.165.0 in the [walkthrough benchmarks](../bench/walkthrough-results.md). The stdio server uses Python 3.8 or later and the standard library.

## Attachment and exchange lifetime

Unwind assigns `frame-N` IDs in the committed trace order before applying the selection. The visible committed rows seed the selection. Hidden rows can be selected explicitly and repeated coordinates have distinct IDs. Each change to the selection creates a new opaque snapshot ID. The selector flags a change to sidebar visibility separately from a change to committed evidence. Recapture to start a selection from the latest visible rows. Staged sidebar edits enter a capture after sync and recapture. An ID is meaningful together with its snapshot.

`i` and `:UnwindExport mcp` inspect the same attachment used by the tools. The JSON contains `version` (currently 1), `snapshot`, and the ordered `evidence` array. A frame has `id`, `file`, `line`, `column`, `origin` (`stacktrace` or `manual`), and an optional `method`. Lines and byte columns are one-based. Paths inside the project use a project-relative display path. External paths use attachment-local labels with the file basename. Frame metadata still exposes those display names and method names. Raw telemetry, source bodies, checkout revisions, and trace notes are excluded from the wire format. Real navigation paths and captured fingerprints stay in the editor.

- **Bundled chat.** Press `y` to send the request and approve the selected attachment for that turn. Unwind launches a fresh Codex subprocess in a temporary directory on each send and configures the bundled stdio server for turns with attachments. Free-text turns can still include earlier conversation history and explicitly included draft steps. Inspect the prompt text with `p` and the attachment with `i`. The launcher runs Codex in ephemeral, read-only mode. The local MCP subprocess writes a validated draft into the exchange. Turn staging is cleaned up at completion or cancellation. The chat retains the latest validated draft from a successful turn in memory until its buffer is wiped or Neovim exits. Replacing a chat with `:UnwindWalkthroughNew[!]` wipes its buffer, cancels its running turn, and discards its draft and history.
- **External host.** Press `y` in `:UnwindWalkthroughStart` to publish the selection as `snapshot.json` in the reported temporary directory. Press `q` to close the selector. Run `python3 -I -S /absolute/path/to/mcp/unwind/server.py /path/to/exchange` from a stdio client. The positional path takes precedence over `UNWIND_EXCHANGE`. The compatibility launcher `scripts/walkthrough_mcp.py` forwards to the same server. Published exchanges outlive the selector and stay available until explicitly closed or until the publishing Neovim process exits normally. Keep that process open while the external host runs. The directory holds local plaintext.

The editor validates a draft against the exact approved snapshot before opening it. It creates a new unsaved investigation session in proposal order and preserves the captured source checks for navigation. Save that session through the usual Unwind workflow to keep it independently of the chat or exchange. Draft validation checks the structure and frame references. The notes are model-generated text.

## Tool contract

The server accepts newline-delimited JSON-RPC over stdio. It handles `initialize`, `ping`, `tools/list`, and `tools/call`. The supported protocol versions are `2024-11-05`, `2025-03-26`, `2025-06-18`, and `2025-11-25`. The server advertises tools.

| Tool | Arguments | Result |
| --- | --- | --- |
| `read_investigation` | Optional integer `limit` from 1 to 50, optional `snapshot`, and optional `after` cursor. A cursor requires the matching snapshot. | The attachment header and the next page of selected frames in committed order. When `next_after` appears, pass that value as `after` with the returned `snapshot`. A page can have fewer than `limit` entries due to the approximate 8,000-byte target. A single oversized row is returned intact. |
| `propose_walkthrough` | `snapshot` and `steps`, an ordered list of 1 to 64 objects with exactly `id` and `note`. IDs must be distinct and attached. A note must be nonblank single-line text of at most 1,000 Unicode characters, without control characters. | `snapshot` and `accepted`, the step count. A valid proposal atomically replaces `draft.json` in that exchange. |

Each successful tool result holds one text content block containing minified JSON. Tool failures return a text block with `isError: true` on the result. Invalid JSON-RPC requests return a JSON-RPC error. The exchange provides no resources or prompts.
