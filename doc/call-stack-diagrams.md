# Call stack diagram implementation plan

**Status:** Planning. Four of the five readiness checks reviewed on 2026-12-10 are complete. The live Kitty-provider check is open. Implementation is on hold.

## First release

Open the active Unwind session as a diagram. The user can choose native text, `mermaid-ascii` text, or a Rust Mermaid renderer through configuration and override the renderer when opening a diagram. The Rust path supports a PNG preview in a Kitty-compatible terminal. All modes provide source navigation. Users can export deterministic Mermaid source and register another compatible renderer without changing Unwind.

Start with the committed visible frames and offer an explicit all-frames view. Preserve session order and repeated frame occurrences. Label manual steps and distinguish a stack relationship from an investigation step. Use the existing source review for jumps, including stale, shifted, missing, and filtered frames. [Session architecture](ARCHITECTURE.md#session-data-and-persistence) · [Navigation implementation](../lua/unwind/navigation.lua)

Live DAP stacks, structured MCP diagrams, and third-party Mermaid previews are follow-up inputs. The diagram command can consume those inputs later through the same renderer and display contracts. [MCP contract](mcp.md)

## Design boundaries

| Component | Responsibility |
| --- | --- |
| Session projection | Build a read-only diagram model with occurrence IDs, ordered frames, relationship types, and active selection. Keep navigation references local. |
| Mermaid emitter | Produce a deterministic flowchart for export and external renderers. Use synthetic IDs and escaped labels. |
| Renderer adapter | Declare accepted input and output formats, report availability, and return a typed result. Native Lua consumes the diagram model. Mermaid adapters consume the emitter output. External work is asynchronous and cancellable. |
| Display provider | Present text in a scratch buffer or PNG through a Kitty-compatible provider. Own the view and image lifecycle. Provide a navigable frame list where a renderer cannot supply reliable node positions. |

Renderer, output format, and image provider are independent choices. Configuration supplies defaults and the command can override them. Surface unsupported combinations with the supported choices. Any fallback from the selected renderer or format is explicit. Native mode and `.mmd` export require only Neovim and Lua. External tools and the image provider are required for their respective modes. Follow the existing background work and publication rules when a request is superseded or the view closes. [Scheduling rules](ARCHITECTURE.md#import-refresh-and-export-scheduling)

## Pre-implementation checklist

Use temporary fixtures and upstream executables for feasibility checks. Record outcomes in the decision log. Start production implementation once each open item has an evidence-backed decision or an agreed scope change.

- [x] Agree on first-release scope, including user-selectable renderers, a custom adapter, and Kitty-compatible image output.
- [x] Identify the existing session projection, source navigation, and background request lifecycle to reuse.
- [x] Review command and configuration design against the current export routes. [Command design](#command-and-configuration-design)
- [x] Draft the adapter contract and walk through native text, external text, PNG, and a custom CLI. [Adapter contract](#adapter-contract)
- [x] Compare `mermaid-ascii` and `merman-cli` on shared local fixtures, including the failure and coordinate cases. [Renderer comparison](#local-renderer-comparison)
- [ ] Verify PNG placement, resizing, replacement, and cleanup with a Kitty-compatible display provider in a live Neovim 0.12.7 session. [Provider check](#kitty-display-provider)
- [x] Set provisional limits and a reproducible measurement fixture. Validate the headless measurement method. Calibrate visual limits during the provider check and remeasure with the implemented command before release. [Limits and measurement](#limits-and-measurement)

### Command and configuration design

Use `:UnwindDiagram` for the preview and `:UnwindExport mermaid [visible|all]` to open Mermaid source in a scratch buffer that can be saved as `.mmd`. Route `mermaid` before the Markdown exporter so it can use the diagram snapshot and emitter directly. Default diagram preview and Mermaid export to `visible`. The existing Markdown and MCP routes retain their own scope rules. Keep SVG as a renderer capability and decide its command syntax if an SVG export is added.

The proposed override is `:UnwindDiagram renderer=merman format=png scope=all`. Use a `diagram` setup table with default `renderer`, `format`, `scope`, and optional `image_provider`. A per-command value takes precedence. Validate keys, values, and capability combinations before starting work. The shorthand defaults are `native`, `unicode`, and `visible`. Default external jumps to the companion frame list. Allow a named custom adapter through a proposed `require('unwind').register_diagram_renderer(name, adapter)` entry point. Reject duplicate registrations with a clear diagnostic. The names are design decisions for review before they become public API.

A temporary headless Neovim probe exercised the existing `UnwindExport` full, compact, scope-only, and MCP routes with stubbed handlers. It also verified that `UnwindDiagram` was available as a command name and that Neovim delivers the proposed overrides as three command arguments. [Command entry point](../plugin/unwind.lua) · [Configuration validation](../lua/unwind/config/validator.lua)

### Adapter contract

| Part | Proposed contract |
| --- | --- |
| Capabilities | A registered adapter declares supported formats and the input kind, `model` or `mermaid`. An availability check returns a reason the user can act on. The image provider has an independent availability check. |
| Request | Supply the detached model or emitted Mermaid, desired format, viewport bounds, and resource limits. Keep live buffers, sessions, and local navigation references with Unwind. |
| Completion | Report one result or a diagnostic through a callback. A result carries its format and text or image bytes. Text results can include an optional occurrence-ID map to output row and byte-column ranges. Validate map bounds and IDs. Keep renderer diagnostics out of the display payload. |
| Cancellation | A renderer can complete immediately or return a cancellation function. The host owns the request deadline, bounded subprocess output, cleanup, and final publication. Launch CLI adapters with argument arrays. |
| Publication | The request belongs to one diagram view and captured session revision and projection. Discard a result when its request is superseded, the view closes, the trace or filter changes, or the selected renderer or viewport is replaced. Use current selection to highlight the active occurrence where the result allows it. |

Native text supplies a row map directly. `mermaid-ascii` and Merman text use the companion frame list with the tested output formats. Merman PNG sends bytes to the provider and keeps the frame list available. A custom CLI such as `mmdflux` can consume the same Mermaid input and return text without a map. Any adapter-specific label display policy belongs at the emitter boundary so syntax generation stays shared. A headless probe against `unwind.background` confirmed that replacing a request calls its cancellation function and discards its late callback. Full adapter integration is an implementation check. [Background requests](../lua/unwind/background.lua) · [mmdflux CLI](https://github.com/kevinswiber/mmdflux)

### Local renderer comparison

Tested checksum-verified Apple Silicon releases on macOS 27.2.1 with Neovim 0.12.7. The shared fixture was a top-down chain with one synthetic `f_0001`-style ID per occurrence. The nine-label cycle included two `dispatch` labels, `parse(buf[0])`, `std::vector#60;T#62;`, `say #quot;hi#quot; #35;pipe#124;semi#59;`, `解析 café λ`, `end`, `A & B`, and a manual step. The 120- and 1,000-frame cases repeated the cycle. The malformed fixture contained an unterminated quoted label and opening bracket. [mermaid-ascii 1.6.2](https://github.com/AlexanderGrooff/mermaid-ascii/releases/tag/1.6.2) · [Merman 0.12.3](https://github.com/Latias94/merman/releases/tag/v0.12.3)

| Case | `mermaid-ascii` 1.6.2 | `merman-cli` 0.12.3 |
| --- | --- | --- |
| Nine frames | Text rendered with both `dispatch` occurrences and Unicode. Numeric and quoted Mermaid entities appeared literally. `--coords` printed ruler coordinates with no stable node IDs. The release version came from the asset tag because `--version` exited 1. | Text rendered both occurrences and decoded the tested entities. The Unicode JSON report gave bounds and text without stable node IDs. SVG included synthetic IDs. PNG was a valid 168 × 762 image. |
| Malformed input | Returned exit 0 with partial text and empty stderr. Treat it as a renderer for trusted emitter output. | Render and lint both exited 1. The text report and lint provided machine-readable diagnostics. |
| 120 frames | Succeeded with 77,576 bytes of text. | Succeeded with 24,023 bytes in the Unicode JSON report. PNG fit the height cap and became 26 × 1600, too narrow for a practical full-depth preview. |
| 1,000 frames | Exceeded the three-second probe deadline. | Default flowchart policy rejected the edge count in both text and PNG paths. |

Reproduction commands for a fixture named `stack.mmd`:

```sh
mermaid-ascii --max-width 60 -f stack.mmd
mermaid-ascii --max-width 60 --coords -f stack.mmd
merman-cli render stack.mmd --format unicode --ascii-max-width 60 --ascii-layout-profile auto --ascii-overflow fallback --ascii-report --output -
merman-cli lint stack.mmd --format json
merman-cli render stack.mmd --format svg --output -
merman-cli render stack.mmd --format png --raster-fit-width 1200 --raster-fit-height 1600 --output stack.png
```

Use the companion frame list for navigation with these text and PNG outputs. Keep canonical escaped labels in `.mmd` export. For `mermaid-ascii` previews, use short display labels with delimiter-safe substitutions and retain full labels in the frame list. A nine-frame variant with Unicode substitutions rendered in 40, 60, and 100 columns. This is a display policy to cover in emitter integration tests. Test a Linux binary and supported CLI version ranges during release verification.

### Kitty display provider

Start with Snacks Image in Kitty or Ghostty using a local PNG in a dedicated diagram view. The upstream documentation identifies a PNG path that can work without ImageMagick and a Kitty compatibility check. Keep `image.nvim` as the alternate provider if the first candidate cannot handle the view lifecycle. The test host had WezTerm 20240203 and a headless execution session. Snacks documents limited Kitty support in WezTerm and excludes inline placement there. Neovim 0.12.7 also reported no `vim.ui.img` API. Generating the PNG was verified. Display, replacement, resize, close, and cleanup in a supported terminal are still open. [Snacks Image](https://github.com/folke/snacks.nvim/blob/main/docs/image.md) · [image.nvim API](https://github.com/3rd/image.nvim#api)

The open decision is which provider and minimum provider version to support. Run the first smoke check in a direct Kitty or Ghostty session with the 9- and 16-frame PNGs and record display and cleanup evidence. Add a passthrough case if tmux or SSH is part of the intended support matrix.

### Limits and measurement

| Item | Provisional first-release limit or target |
| --- | --- |
| External text viewport | Render up to 120 occurrences around the selected frame and show the displayed range. Keep the full frame list available. Fit to the window in display cells and verify 40, 60, and 100 columns. |
| Image viewport | Start with up to 16 occurrences around the selected frame. Cap encoded dimensions at 1200 × 1600. Recheck label readability in the real terminal before locking the size. The probe produced 168 × 1378 at 16 occurrences and 26 × 1600 at 120. |
| External process | Start with a three-second deadline, 256 KiB of Mermaid input, 2 MiB of output, and 64 KiB of diagnostics. Stop a process that crosses a limit. These are per-render limits. Provide a range selector or explicit native view when a diagram exceeds them. |
| Responsiveness | Aim for feedback within 50 ms and investigate p95 editor-loop gaps around or above 16 ms, including projection and final apply. Record completion, time to feedback, largest loop gaps, and cancellation latency separately. |

Use the nine-frame correctness fixture, 120 frames for the normal timing run, and 1,000 frames for oversized behavior. Run at least 20 timing samples after warm-up using the existing 5 ms loop sampler. The temporary Neovim process-and-buffer probe at 120 frames measured completion median/p95 of 145.3/152.1 ms for `mermaid-ascii` and 7.6/8.1 ms for Merman. The p95 largest loop gaps were 5.8 and 5.1 ms respectively. These timings include subprocess invocation and headless buffer population. Measure projection, real terminal paint, image display, and user-visible feedback when those paths exist. [Performance methodology](performance-report.md#command-loop-benchmark) · [Timing helper](../bench/timing.lua)

## Implementation checklist

- [ ] **Session projection and native view.** Open a diagram from the active session, switch frame scope, show the active occurrence, and jump via the existing source checks. Cover repeated frames, manual steps, and stale or missing source.
- [ ] **Deterministic Mermaid export.** Share one emitter between `.mmd` export and adapters. Verify deterministic output and validate tricky labels with the selected CLI.
- [ ] **External adapters and extension API.** Ship `mermaid-ascii` and `merman-cli` adapters. Exercise the registration contract with `mmdflux` or an equivalent external CLI. Verify that changing backends leaves the diagram model and frame list consistent.
- [ ] **Kitty image provider.** Display PNG output, preserve access to source navigation, and clean up images and pending work on resize, replacement, and close as appropriate.
- [ ] **User documentation and diagnostics.** Document configuration, per-view overrides, backend requirements, compatibility checks, and a custom-adapter example. Provide actionable diagnostics for missing executables, provider failures, and unsupported combinations.

## Release checklist

- [ ] Open the same trace as native text, `mermaid-ascii` text, Rust CLI text, and a Rust-rendered PNG in a Kitty-compatible terminal. Demonstrate switching via both configuration and a command override.
- [ ] Verify that every mode can jump to the intended occurrence through a node or the frame list. Check hidden frames, repeated labels, missing and stale sources, and session or filter changes while the view is open.
- [ ] Confirm that missing tools, invalid Mermaid, oversized output, timeouts, and closed or superseded requests leave navigation usable and cannot publish old results into the current view.
- [ ] Run the existing headless suite with no external renderers installed. Run renderer and terminal smoke checks separately and record the tested Neovim, OS, CLI, provider, and terminal versions.
- [ ] Measure time to first feedback, total render time, and editor-loop gaps on a representative deep trace. Record results and any deferred compatibility cases.

## Decision and evidence log

Update the relevant checkbox and this log together. Record the date, checked versions or fixture, outcome, and a link to evidence where available. Keep checks open when only upstream documentation has been reviewed.

| Date | Decision or finding | Evidence and next check |
| --- | --- | --- |
| 2026-12-10 | User-selectable renderers and Kitty-compatible PNG display are first-release requirements. Native, `mermaid-ascii`, and `merman-cli` are the initial targets. | User direction. Verify the backend and provider combinations before implementation. |
| 2026-12-10 | Existing Unwind sessions can supply frame order, identity, and source navigation. | [Architecture](ARCHITECTURE.md) · [Navigation implementation](../lua/unwind/navigation.lua) |
| 2026-12-10 | Use a separate diagram command, an explicit Mermaid export mode, and named adapters. | [Command and scheduler probes](#command-and-configuration-design) · [Adapter contract](#adapter-contract) |
| 2026-12-10 | Both CLIs render trusted small or medium inputs. The tested external text outputs need companion-list navigation. | [Versions, fixture results, and diagnostic differences](#local-renderer-comparison) |
| 2026-12-10 | PNG generation passed. The Kitty display provider and version are open. | [Capability check and terminal smoke criteria](#kitty-display-provider) |
| 2026-12-10 | Start with bounded viewports and cancellable rendering. Headless process and apply timings support the initial text thresholds. | [Provisional limits and timing results](#limits-and-measurement) |
