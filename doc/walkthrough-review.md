# Historical clipboard walkthrough prototype review

This records the former nine-excerpt prototype. The command flows and trial results below describe that prototype. For the current metadata attachment and host contract, see the [walkthrough guide](../README.md#codex-walkthrough) and the [MCP reference](mcp.md).

The prototype proposed two independent trials, one with Codex CLI and one with Apple's on-device model. The [archived test preview](local-model-test-preview.md) records the excerpts and harness.

## Data flow

1. In the unwind.nvim checkout, `:UnwindWalkthroughStart` reads three files implementing the command: `plugin/unwind.lua`, `lua/unwind/init.lua`, and `lua/unwind/ingest.lua`. It uses loaded Neovim buffer text when available, so excerpts can contain unsaved edits. It does not invoke `:UnwindClipboard` or read your system clipboard.
2. Neovim creates a temporary directory with owner-only permissions on POSIX systems. It writes `snapshot.json` with a snapshot ID and nine entries. Each entry contains an evidence ID, repository-relative filename, line number, and up to five lines of source. The directory path is printed in Neovim. You can open the JSON as text to see exactly what the MCP tool would return.
3. The chosen host starts `python3 scripts/walkthrough_mcp.py <exchange-directory>`. The server receives JSON-RPC messages over standard input and writes responses to standard output. It opens no listening port, makes no network requests, and reads no credentials. The host determines where inference runs.
4. The host calls `read_investigation` to fetch the snapshot. It calls `propose_walkthrough` with the snapshot ID and ordered evidence IDs and notes. The server validates the IDs and note format and atomically replaces `draft.json` in that directory. The notes are data. Validation checks the references, not the accuracy of the explanation.
5. You can inspect `draft.json` before opening it. `:UnwindWalkthroughOpen` checks the source fingerprints and creates an untitled session. You decide whether to edit or save it. Saving persists the session through Unwind's normal project session store. The temporary directory is local plaintext, and other processes running as your user may be able to read it.

## What each proposed approval permits

| | Codex CLI trial | Apple on-device trial |
|---|---|---|
| Purpose | Verify a real Codex agent discovers and calls both MCP tools. | Verify a local model can generate acceptable steps from the same evidence. The Python harness chooses and calls the tools. |
| Process | A Python launcher starts `codex exec --ephemeral --sandbox read-only` with the local MCP server configured for this invocation. | A temporary Python harness starts the MCP server and passes evidence to a Swift executable using Apple's default on-device Foundation Model. |
| Destination | Codex sends its prompt and model context, including returned evidence, to OpenAI using your existing ChatGPT session. Normal account usage limits apply. | The Swift program requests local inference on the Mac. Apple describes this inference as free. This code path needs neither a ChatGPT login nor a paid Studio product. |
| Why approval was requested | The outer process would run outside the Codex desktop task sandbox with access to the signed-in CLI environment and network. | The sandboxed Swift smoke test failed with ModelManager error 1008. Running outside the task sandbox would test whether the local service is reachable. Success is unverified. |
| Scope to review | The inner read-only setting applies to model-generated shell actions. The MCP server still writes the draft. “Use only the Unwind tools” is a prompt instruction, not an enforced tool allowlist. The CLI can load its normal configuration and project context. Ephemeral mode concerns local session history. | The quoted shell command would first **write a Python script in the temporary directory**, then execute it. Its subprocesses are the Python MCP server and the Swift model executable. Approval grants the process ordinary user-level access outside the task sandbox, beyond the operations the script intends to perform. |

The local harness was proposed because no supported local host executable had been found on this Mac. It is test scaffolding. The plugin and its MCP server do not depend on Swift or Apple Intelligence. The earlier sandboxed smoke test compiled the Swift executable and invoked it with empty input. The initial approval requests for both walkthrough trials were declined. The Codex trial was subsequently approved and exercised separately.

## What has been tested

The isolated Neovim run passed 36 of 36 suites. The walkthrough suite starts the real Python server over stdio with a fixed client, reads the snapshot, submits nine sample notes, verifies the actual file and cursor line for every jump, edits and saves a note, reloads the session, and checks stale-source rejection. This establishes the editor and protocol behavior. The live Codex CLI trial on 2 December 2026 used the nine reviewed excerpts, an isolated working directory, and per-run approval for the two Unwind tools. Codex called both tools, submitted nine distinct steps, and Neovim opened the expected file and line for all nine. Both early exits were described correctly. The on-device model trial is still unverified.

## Current implementation and references

- [Snapshot creation and draft import](../lua/unwind/walkthrough.lua)
- [Every MCP method and file write](../mcp/unwind/server.py)
- [Deterministic end-to-end test](../tests/walkthrough_spec.lua)
- [Current usage and Codex launch example](../README.md#codex-walkthrough)
- [Codex authentication](https://learn.chatgpt.com/docs/auth) and [MCP configuration](https://developers.openai.com/codex/mcp)
- [Apple's on-device model and inference cost](https://machinelearning.apple.com/research/apple-foundation-models-2025-updates)
