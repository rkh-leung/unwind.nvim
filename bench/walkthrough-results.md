# Walkthrough payload benchmark

2 December 2026. Codex CLI 0.165.0 on macOS. Live trials used GPT‑6.1 Sol through ChatGPT sign-in. All trace data was synthetic. Each encoding trial used the same request and a fresh process. There were two shuffled repetitions per fixture, encoding, and phase.


## Host truncation follow-up

The original loopback profile used `gpt-5`, an unknown model slug in the pinned CLI’s bundled catalog. Its fallback profile sets a 10,000-byte tool-output limit. Codex applies a 20% allowance and truncates the model-facing MCP result after adding its output header. This accounts for the roughly 12,000-byte cutoff seen in the original probe. The server had produced the complete attachment. [Fallback model metadata](https://github.com/openai/codex/blob/rust-v0.165.0/codex-rs/models-manager/src/model_info.rs#L89-L119) · [MCP result forwarding](https://github.com/openai/codex/blob/rust-v0.165.0/codex-rs/core/src/tools/context.rs#L212-L237) · [Serialization allowance](https://github.com/openai/codex/blob/rust-v0.165.0/codex-rs/utils/output-truncation/src/lib.rs#L14-L18)

The production tool now returns at most 50 frames per call and targets 8,000 UTF-8 bytes for the JSON payload. It keeps a single frame intact if that frame alone exceeds the target. Additional pages use the returned snapshot and cursor. The pinned CLI integration test uses only 50 approved frames. Its loopback provider checks both a default read and a 20/20/10 traversal against every original frame object in order.

## Original benchmark

The measurements below are historical. The current harness caps fixtures at 50 frames.

## Serialized payloads

Each cell shows UTF-8 payload text bytes / serialized MCP result bytes. Result bytes include the compatibility copy and JSON escaping where applicable. They omit the JSON-RPC envelope.

| Fixture | Spaced JSON text | Minified object text | Structured objects | Structured rows | Rows with path table |
| --- | ---: | ---: | ---: | ---: | ---: |
| 12 frames | 1,471 / 1,822 | 1,329 / 1,680 | 1,329 / 3,246 | 877 / 2,159 | 711 / 1,722 |
| 64 repeated paths | 7,672 / 9,335 | 6,926 / 8,589 | 6,926 / 16,668 | 4,222 / 10,181 | 2,860 / 6,624 |
| 64 mostly distinct paths | 7,722 / 9,385 | 6,976 / 8,639 | 6,976 / 16,768 | 4,272 / 10,281 | 4,256 / 10,196 |
| 995 frames | 121,861 / 146,986 | 110,315 / 135,440 | 110,315 / 263,294 | 67,389 / 160,349 | 49,795 / 114,234 |

The loopback provider captured the ordinary model-facing result from the pinned CLI. The 12- and 64-frame fixtures reached it intact as one copy per encoding. When the server returned both structured data and serialized compatibility text, the CLI forwarded its serialization of the structured data. The probe profile truncated all four 995-frame results. Its near-limit observations apply to the local probe configuration.

## Live encoding trials

Each cell shows median input / cached input / output tokens. Cached input is part of input. Encoding-only trials kept tool definitions constant. Full-contract trials also advertised the structured output schema for the structured candidates.

| Fixture | Phase | Spaced JSON text | Minified object text | Structured objects | Structured rows |
| --- | --- | ---: | ---: | ---: | ---: |
| 12 frames | Encoding only | 48,808 / 35,456 / 336 | 48,528 / 29,440 / 328 | 49,398 / 29,056 / 316 | 48,940 / 35,136 / 314 |
| 12 frames | Full contract | 48,802 / 40,128 / 324 | 48,526 / 40,576 / 326 | 49,546 / 40,832 / 318 | 49,129 / 46,208 / 344 |
| 64 repeated paths | Encoding only | 54,016 / 37,952 / 358 | 52,526 / 43,072 / 354 | 57,008 / 39,808 / 346 | 54,313 / 24,768 / 378 |
| 64 repeated paths | Full contract | 54,020 / 45,568 / 356 | 52,524 / 39,232 / 352 | 57,162 / 48,256 / 348 | 54,480 / 40,960 / 379 |
| 64 mostly distinct paths | Encoding only | 54,012 / 36,352 / 366 | 52,522 / 35,776 / 350 | 57,012 / 44,288 / 358 | 54,307 / 30,912 / 385 |
| 64 mostly distinct paths | Full contract | 54,028 / 48,320 / 366 | 52,528 / 37,056 / 362 | 57,164 / 36,928 / 348 | 54,485 / 36,288 / 381 |
| 995 frames | Encoding only | 75,400 / 54,592 / 368 | 70,683 / 29,056 / 360 | 71,928 / 52,480 / 379 | 75,951 / 54,656 / 407 |
| 995 frames | Full contract | 75,390 / 45,376 / 363 | 70,688 / 57,216 / 364 | 72,066 / 52,928 / 368 | 76,094 / 54,848 / 398 |

All 64 measured turns reported the correct frame count, reproduced all four sampled frame objects, and proposed the expected ordered IDs. The sample included the last frame of every attachment. Each turn made two MCP calls. There were no recorded retries or failures in these 64 turns. Independent editor tests verified file, line, and byte-column jumps after import and reopening, plus stale-source rejection.

Minified object text had the lowest median total input in each paired comparison, about 0.6% to 6.2% below the spaced object baseline. Production keeps the readable version 1 object contract and minifies its MCP text. The path table was a local byte experiment. Its additional savings were small for mostly distinct paths, and it was left out of the shipped format.

## Follow-ups

One 64-frame run compared the same two-message replay with empty history. It repeated each scenario against the original selection and a revision excluding the first frame. The replay added 1,151 UTF-8 bytes to the prompt. The explicit step added 97 bytes. All 12 requests completed with the expected tool behavior.

| Request | Attachment reads per turn | Input increase from adding replay |
| --- | ---: | ---: |
| Reply without trace | 0 | 342 tokens |
| Cite the last current frame | 1 | 207–1,029 tokens |
| Explain an explicitly included prior draft step | 0 | 332–336 tokens |

At the same replay setting, requesting the attachment read added 26,713–27,474 input tokens compared with the no-read request. This is a whole-turn difference that includes the extra model request, tool result, and answer path. Cache hits varied by trial. It measures the cost of the read workflow separately from the smaller replay delta.

## Reproduce

The local checks use Python 3.10 or newer. The host check uses a loopback fake model. The live commands check for ChatGPT login and remove API-key environment variables.

```sh
python3 -B bench/walkthrough_payloads.py
python3 -B bench/walkthrough_payloads.py --verify-host --fixture distinct
python3 -B bench/walkthrough_payloads.py --live encodings --model gpt-6.1-sol --repetitions 2
python3 -B bench/walkthrough_payloads.py --live followups --model gpt-6.1-sol --repetitions 1
```
