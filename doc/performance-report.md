# unwind.nvim performance measurements

This report records the core editor and feature baselines. For MCP pagination, encoding, host forwarding, and conversation replay measurements, see the [walkthrough payload benchmark](../bench/walkthrough-results.md).

## Reproduce a run

From the repository root, run:

```sh
./scripts/benchmark.sh             # both suites
./scripts/benchmark.sh core
./scripts/benchmark.sh features
```

The runner starts a fresh headless Neovim process per suite with isolated XDG and temporary directories. The Git fixtures use repository-local settings and start without user or system Git config. Ruby scenarios use the Ruby environment available on the machine. Missing Git or a missing Lua parser is reported explicitly for workloads that require them.

Each row reports sample count, wall-clock median, and nearest-rank p95 in milliseconds. Fixture preparation, correctness checks, and cleanup sit outside the timer. The runs include warm-ups and normal garbage collection. Filesystem caches and already-open source buffers can be warm. The p95 is the maximum for rows with fewer than 20 samples. Headless window operations include buffer and split work. They exclude terminal paint, human input, and notification display.

When comparing revisions, run the same harness and fixtures on the same machine with the same Neovim build, Ruby environment, and Tree-sitter parsers. Use `./scripts/test.sh` separately to verify behavior.

## What the audited suites measure

| Area | Timed operations and fixture |
| --- | --- |
| Core parsing and editing | Synthetic parser and collector workloads validate retained frame counts. Session creation and mutation have separate timers. The 200-frame reorder times staging and syncing one move in memory and checks the committed occurrence. Sidebar label changes happen before the render timer. The async case verifies that the child worker completed the parse. |
| Full and compact Markdown | The core suite tests one real text excerpt shared by 200 frames and 20 real Lua methods. The feature suite compares both report builders with the project filter on, a multiline note, 80 hidden vendor frames, a manual step, and missing and stale locations. It checks the expected source counts and compact signature content. |
| Session notes | Edit and persist a changed multiline note in a project with two 1,000-frame sessions. Reload and decode those sessions in a separate measurement. Each edit is checked on disk. |
| Checkout telemetry and line tracking | Capture and import 120 tracked files across two repositories. Measure method verification during full review, saved-session activation, active refresh, source write plus sidebar update, explicit trace sync, manual capture, and cursor-based replacement separately. The review fixtures cover one verified shift and twelve affected files, including a rename and an edited method. |
| Saved trace comparison | Measure in-memory rendering for repeated, reordered, and interleaved frames. Measure report building from saved snapshots with checkout metadata separately from the command that loads those snapshots and opens the report split. Automated selection supplies the two choices. |

[Core benchmark harness](../bench/benchmark.lua) and [feature benchmark harness](../bench/features.lua).

## Baseline after the pre-feature fixes

Measured on 28 November 2026 in the working tree based on `656747d`, on macOS arm64 with Neovim 0.12.6 and LuaJIT 2.1.1792588164. Both suites ran twice in sequence. Ranges show the results from those two runs.

| Workload | Samples per run | Median (ms) | Reported p95 (ms) |
| --- | ---: | ---: | ---: |
| Parse a 2 MiB mixed log | 10 | 30.3–36.8 | 32.5–38.9 |
| Write three sessions of 1,000 frames each | 20 | 4.77 | 5.41–5.44 |
| Render 1,000 sidebar rows with changed labels | 20 | 2.62–2.65 | 2.69–2.77 |
| Reorder one frame in a 200-frame trace | 20 | 0.12–0.16 | 0.17–0.26 |
| Edit and persist a note in a project with two 1,000-frame sessions | 20 | 2.95–3.27 | 3.20–3.56 |
| Import and open a trace with 120 tracked sources | 9 | 130.6–132.0 | 136.3–140.8 |
| Write one source and update the 120-frame sidebar | 9 | 4.93–5.51 | 5.70–6.28 |
| Run full export with checkout telemetry for 120 files | 9 | 128.6–135.8 | 135.0–140.0 |
| Build a 4,000-frame interleaved comparison | 9 | 408.2–411.2 | 467.0–471.3 |
| Open and complete the 4,000-frame interleaved report | 5 | 414.5–420.9 | 419.2–424.7 |
| Load saved snapshots and open the 120-frame comparison | 9 | 3.37–3.40 | 3.90–4.09 |

The saved-session write includes validation, a project lock, a read and snapshot check, and a temporary-file replacement. The reorder measurement uses one successful move per sample, verifies the new order, and uses a real source file. The previous reorder row timed two moves against a missing source fixture.

The interleaved report benchmark checks that a timer runs while alignment is still in progress and checks the final alignment counts. In a separate single run at 20,000 interleaved frames, the split opened in 8.4 ms and the exact report finished in 5.72 s. A 5 ms timer recorded a 9.0 ms p95 gap and a 17.6 ms maximum observed gap while the report ran. These headless timings describe one fixture. Closing the report cancels pending work.

## Phase profile and editor-loop latency

Measured on macOS arm64 with Neovim 0.12.6 on the working tree based on `656747d`. The instrumented profile wrapped the existing 120-source, two-repository fixture at the Lua function boundaries. Each column is the median across nine completed samples after warm-up. Child phases are included in their callers' timings, so the rows are not additive. Repository polling, file reads, language detection, Tree-sitter parsing, projection rebuild, and rendering were observed separately.

| Command and phase | Before (ms) | After (ms) |
| --- | ---: | ---: |
| Import end to end | 89.30 | 46.50 |
| Import trace parsing and path resolution | 2.69 | 1.01 |
| Import capture, including checkout waits when synchronous | 42.60 | 18.42 |
| Import activation, including freshness review and navigation | 43.46 | 2.42 |
| Import initial source jump | 0.45 | 0.45 |
| Refresh end to end | 48.12 | 43.73 |
| Refresh projection rebuild | 2.12 | 2.28 |
| Refresh provenance and source review | 44.81 | 18.66 |
| Full export end to end | 98.85 | 76.80 |
| Full export provenance and source checks | 34.32 | 21.63 |
| Full export source extraction | 44.33 | 31.64 |
| Full export reads and loaded-buffer lookups within extraction | 21.88 | 8.18 |

Import issued four Git queries before the change and two after. The synchronous Git waits previously accounted for 44.22 ms in import, 23.99 ms in refresh, and 21.99 ms in full export. In the updated command paths, the Git prefetch phase took 23.63, 22.64, and 21.94 ms respectively from dispatch to callback, while permitting other loop work. Reusing the captured method index during activation brought the number of Tree-sitter parses from 241 to 121. Export used one loaded-buffer index per extraction context, reducing realpath calls from 841 to 249. The refreshed fixture already had saved provenance, so it did not take a pending-capture persistence path.

A separate seven-sample trace with 1,000 frames and 20 unresolved Ruby paths spent a median 102.77 ms in the synchronous Ruby subprocess out of 120.04 ms total. The interactive refresh now runs that probe by callback. The synchronous Lua entry point remains available for callers that need the result before returning.

### Command-loop benchmark

The ordinary benchmark ran both suites twice in sequence after the changes. These numbers are separate from the instrumented phase run. The observation helper times the command until dispatch returns, then samples a scheduled callback at a requested 5 ms interval through completion. The largest-gap p95 is the p95 across each run's per-command maximum observed gaps. It includes the final gap through completion and is a headless indicator of loop responsiveness.

| Command | Samples per run | Completion median (ms) | Dispatch median (ms) | Largest gap p95 (ms) |
| --- | ---: | ---: | ---: | ---: |
| Import and open 120 tracked sources | 9 | 51.78–52.69 | 1.54–1.61 | 30.14–31.24 |
| Refresh a saved trace of 120 tracked sources | 9 | 50.70–51.00 | 0.25–0.26 | 29.97–30.58 |
| Full Markdown export of 120 tracked sources | 9 | 91.25–91.59 | 0.24–0.26 | 20.52–20.99 |
| Refresh 1,000 frames with 20 unresolved Ruby paths | 7 | 107.23–108.50 | 0.37–0.41 | 5.68–6.22 |

An intermediate export run with asynchronous Git and indexed source lookup, but before sliced report construction, still had a 76.20 ms p95 largest gap. Local source review and final application account for the remaining import and refresh pauses. For export, a single expensive file read or parse, scratch cleanup, and final buffer population can run past a checkpoint. These fixtures measure mostly small source files and warm filesystem caches. They do not measure terminal paint, real input latency, or slow network mounts.

## Final source review and session application

The follow-up profile used the same 120-source, two-repository fixture on macOS arm64 with Neovim 0.12.6. Each profile used nine samples after warm-up. Phases include their nested calls. Prepared-phase wall time also includes time between coroutine slices.

| Phase | Before median (ms) | After median (ms) |
| --- | ---: | ---: |
| Imported session capture and frame preparation | 18.85 | 20.49 |
| Import activation and initial navigation | 2.28 | 2.61 |
| Refresh provenance and source-review sweep | 17.48 | 18.55 |
| Refresh preparation, including path resolution | — | 19.60 |
| Refresh live publish, projection rebuild, and redraw | — | 1.81 |

Before slicing, the capture and review phases ran in one editor turn. Method capture and method verification accounted for 10.80 ms and 12.44 ms respectively. Language detection alone took roughly 8 ms in each command. Reads took about 2 ms and realpath calls about 4–5 ms. Rendering the trace took less than 0.5 ms. This points to slicing source work while keeping the live update together. The revised command also shares a file's stat result between the availability check and method size check. It checks observed source snapshots again before publishing.

Two ordinary benchmark runs after the changes used a requested 5 ms sampling interval. The p95 below is across per-command maximum observed loop gaps.

| Command | Completion median before (ms) | Completion median after (ms) | Loop-gap p95 before (ms) | Loop-gap p95 after (ms) |
| --- | ---: | ---: | ---: | ---: |
| Import and open 120 tracked sources | 51.78–52.69 | 53.94–55.26 | 30.14–31.24 | 16.17–16.42 |
| Refresh 120 tracked sources | 50.70–51.00 | 44.88–51.87 | 29.97–30.58 | 16.99–17.07 |

A separate headless scale probe used 500 distinct, small Lua files and five samples per workload. Import and ordinary refresh used a single Git repository. The pending-capture workload opened a saved trace, created its previously missing files, then refreshed and persisted the new provenance.

| Scale workload | Completion median (ms) | Loop-gap p95 (ms) |
| --- | ---: | ---: |
| Import 500 tracked sources | 123.45 | 16.22 |
| Refresh 500 captured sources | 116.61 | 15.84 |
| Refresh and persist 500 newly resolved sources | 139.76 | 21.35 |

The gain is in time available to the editor. Import took a few milliseconds longer to finish in the ordinary runs while its longest sampled pauses fell by roughly half. The larger pending-capture case includes synchronous persistence and redraw. A single file read, parser call, or newly discovered Git repository can exceed the review checkpoint deadline. These fixtures use local storage, small source files, and a headless UI.

## Maintenance order timing check

On 5 December 2026, `./scripts/benchmark.sh features` was run twice against an archive of `a8c227f` and twice against the working tree on the same macOS arm64 machine with Neovim 0.12.6. The run order was baseline, working tree, working tree, baseline. Ranges show the two run results. The working tree contains changes from both maintenance stages, so this comparison measures their combined effect.

| Workload | Baseline median completion | Working tree median completion | Baseline p95 largest loop gap | Working tree p95 largest loop gap |
| --- | ---: | ---: | ---: | ---: |
| Import and open 120 tracked sources | 54.9–55.0 ms | 49.8–54.2 ms | 16.2–16.8 ms | 14.9–16.5 ms |
| Refresh a saved 120-source trace | 49.5–53.3 ms | 50.4–51.7 ms | 16.4–17.3 ms | 15.8–16.7 ms |
| Full export with 120 tracked sources | 95.0–96.7 ms | 99.7–101.4 ms | 20.3–21.2 ms | 21.1–21.4 ms |
| Open and complete a 4,000-frame interleaved comparison | 211.9–354.7 ms | 316.4–415.3 ms | — | — |

Import and refresh stayed in the same editor-loop latency range. Full export took about 4.7 ms longer at the median in both run pairs, while its sampled loop gap stayed near 21 ms. The sliced comparison medians varied by run and overlap. Its synchronous build medians were 402.3–417.8 ms at baseline and 408.3–426.6 ms in the working tree. The current comparison fixture checks that timers run during the build and does not sample loop gaps. Measure dispatch, loop gaps, and completion in a dedicated compare fixture before attributing the timing variation or tuning the scheduler.

## Verified line shifts

Measured on macOS arm64 with Neovim 0.12.6 and LuaJIT, with nine samples per row in a saved trace of 120 sources across two repositories.

| Workload | Median (ms) | p95 (ms) |
| --- | ---: | ---: |
| Capture 120 locations across two repositories | 62.266 | 67.413 |
| Import and open the trace | 135.010 | 139.479 |
| Review current source with one shifted file | 56.848 | 63.967 |
| Review current source with twelve affected files | 65.159 | 68.180 |
| Load and activate the saved trace | 67.504 | 70.329 |
| Refresh the active saved trace | 67.168 | 71.353 |
| Write one source and update the sidebar | 5.570 | 6.711 |
| Sync a verified line shift and persist | 18.537 | 24.908 |
| Add and persist a manual frame | 24.758 | 27.875 |
| Replace an edited frame at the source cursor and persist | 19.343 | 25.585 |
| Build a comparison from saved checkout snapshots | 1.239 | 1.775 |
| Read the snapshots and open a comparison split | 3.114 | 3.824 |
| Run full export with checkout telemetry | 131.552 | 138.399 |

The source-write row includes the disk write, a source check scoped to the saved file, and the sidebar update. Sync includes fresh verification, checkout capture, persistence, and rendering. The full refresh and export rows check all included sources. These took longer than in the earlier line-only run. Saved comparisons continue to read recorded snapshots.

## Checkout telemetry before method fingerprints

Measured on macOS arm64 with Neovim 0.12.6 and LuaJIT, using nine samples per row and the 120-source, two-repository fixture.

| Workload | Median (ms) | p95 (ms) |
| --- | ---: | ---: |
| Capture 120 locations across two repositories | 31.376 | 33.339 |
| Import and open the trace | 73.602 | 77.791 |
| Review current source with one shifted file | 33.419 | 36.430 |
| Review current source with twelve affected files | 38.953 | 40.576 |
| Load and activate the saved trace | 37.697 | 41.973 |
| Refresh the active saved trace | 36.713 | 41.443 |
| Add and persist a manual frame | 15.697 | 17.235 |
| Replace a stale frame at the source cursor and persist | 16.751 | 18.814 |
| Build a comparison from saved checkout snapshots | 1.233 | 1.701 |
| Read the snapshots and open a comparison split | 2.546 | 3.013 |
| Run full export with checkout telemetry | 100.497 | 102.436 |

Refresh and export read the live SHA and branch and check the recorded line against local source. Comparison uses the persisted paths, fingerprints, and checkout metadata. The earlier Git-history implementation timed a different operation. Its relocation suggestions and historical comparison mappings are outside the current scope. The 4,000-frame interleaved alignment remains a separate CPU workload at 668 ms median on this run.

## Audited results before checkout telemetry

Selected results from 28 November 2026 on macOS arm64 with Neovim 0.12.6 and LuaJIT.

| Workload | Samples | Median (ms) | p95 (ms) |
| --- | ---: | ---: | ---: |
| Full export build, 200 references to one real text excerpt | 20 | 1.120 | 1.251 |
| Edit and persist a note with two 1,000-frame sessions | 20 | 1.940 | 2.239 |
| Reload two saved sessions with a note | 20 | 2.149 | 2.681 |
| Full report build, 243 committed frames | 20 | 8.732 | 10.624 |
| Compact report build, 163 visible frames | 20 | 5.807 | 7.815 |
| Import and open a trace with 120 tracked sources | 9 | 311.510 | 320.889 |
| Review Git locations with one shifted file | 9 | 344.278 | 356.458 |
| Review Git locations with twelve affected files | 9 | 803.749 | 830.363 |
| Add and persist a manual frame from a different checkout | 9 | 80.940 | 85.597 |
| Accept and persist a reviewed relocation | 9 | 461.734 | 489.286 |
| Build a Git comparison from loaded snapshots | 9 | 193.528 | 238.018 |
| Read saved sessions and open a comparison split | 9 | 208.388 | 225.174 |
| Build a comparison of 4,000 reordered, interleaved frames | 9 | 433.381 | 478.724 |

The full and compact report rows have different frame scopes because the fixture applies the sidebar filter. The checkout review rows reuse one fixture while varying the number of affected Git paths. They exclude source re-resolution and sidebar updates, which are included in the separate active refresh workload.

The same corrected core harness was also run back-to-back against an archive of `f641a15` and the working tree.

| Core workload | HEAD median (ms) | Working-tree median (ms) |
| --- | ---: | ---: |
| Create a transient session with 1,000 missing frames | 0.054 | 0.474 |
| Ten add/remove pairs in an existing 1,000-frame session | 0.008 | 1.279 |
| Refresh 1,000 frames with 20 unresolved Ruby paths | 130.781 | 130.694 |
| Full export build, 200 references to one real text excerpt | 1.876 | 0.940 |
| Full export build, 200 frames across 20 Lua methods | 2.287 | 1.273 |
| Async worker startup through the parse callback | 18.608 | 18.911 |

## Interpreting the earlier results

The earlier “repeated text fixture” pointed at a file missing from the benchmark's temporary project. Its measurement covered missing-source report assembly. The current text-excerpt workload creates the file and verifies that extraction succeeds. The earlier “session mutation” row also included session creation. Compare that row only against runs of the same older harness. The new Git feature fixture spans two repositories, so its timings also have a different scope from the earlier single-repository fixture.

## Pre-commit feature review

Measured on 28 November 2026 on macOS arm64 with Neovim 0.12.6 and LuaJIT. The feature baseline is the working tree before this review. The existing suite uses an archive of commit `f641a15` as its baseline and ran both versions sequentially with the same harness.

| Feature workload | Before median (ms) | Reviewed median (ms) | Reviewed p95 (ms) |
| --- | ---: | ---: | ---: |
| Compare 20,000 repeated frames, one insertion | 49.932 | 52.047 | 79.197 |
| Compare 1,000 reversed unique frames | 111.043 | 8.134 | 8.855 |
| Compare 20,000 frames in swapped repeated runs | 6,276.5 (single sample) | 104.131 | 135.280 |
| Capture 120 files in one checkout | 61.654 | 67.076 | 68.530 |
| Refresh 120 files after one source change | 4,212.830 | 202.336 | 207.100 |
| Compare 120 files across two commits | 4,309.396 | 215.409 | 221.135 |
| Full export of 120 files with checkout review | 4,386.548 | 277.596 | 293.636 |

| Selected existing workloads | HEAD median (ms) | Reviewed median (ms) |
| --- | ---: | ---: |
| 2 MiB mixed parse | 29.328 | 29.698 |
| 1,000-frame session creation and mutation | 0.088 | 1.735 |
| Saved-session persistence | 2.689 | 2.981 |
| 1,000-row sidebar render | 2.668 | 2.556 |
| Ruby refresh | 128.396 | 129.880 |
| Markdown export, repeated text fixture | 1.095 | 0.323 |
| Markdown export, multi-method source | 2.231 | 1.211 |
| Async parser latency | 18.675 | 18.467 |

The historical implementation queried Git objects and patch data synchronously. Exact alignment of heavily interleaved repeats can still spend longer in the Myers search.

## Earlier sidebar and session tuning

Measured on 27 November 2026 on macOS arm64 with Neovim 0.12.6 and LuaJIT 2.1. The baseline includes the working-tree sidebar and session changes on top of commit `14a9169`. Both versions ran the same harness twice, sequentially. Each table entry is the median of the two per-run statistics.

| Workload | Before median (ms) | After median (ms) | Before p95 (ms) | After p95 (ms) |
| --- | ---: | ---: | ---: | ---: |
| 2 MiB mixed parse | 28.573 | 27.648 | 30.247 | 29.004 |
| 1000 repeated path parse | 3.034 | 2.779 | 3.254 | 3.028 |
| 1000 unique path parse | 122.160 | 18.100 | 125.647 | 18.658 |
| 5000 Python frames | 130.572 | 25.566 | 132.163 | 26.723 |
| collector filter off | 0.458 | 0.091 | 0.569 | 0.154 |
| collector filter on | 0.280 | 0.073 | 0.348 | 0.092 |
| 1000-frame session mutation | 0.078 | 0.089 | 0.261 | 0.275 |
| saved-session persistence | 2.460 | 2.431 | 3.100 | 3.002 |
| 1000-row sidebar render | 21.450 | 2.458 | 22.306 | 2.690 |
| 1000-row sidebar changed render | 22.567 | 2.636 | 24.134 | 2.834 |
| Ruby repeated-path resolve | 0.216 | 0.212 | 0.472 | 0.500 |
| Ruby refresh | 114.190 | 107.890 | 114.190 | 107.890 |
| Markdown export build — repeated text fixture | 0.988 | 0.952 | 1.252 | 1.296 |
| Markdown export build — multi-method source | 5.464 | 5.298 | 6.890 | 6.880 |
| Session frame reorder action (200 frames) | 0.218 | 0.051 | 0.290 | 0.102 |
| Async parser latency (small trace) | 15.592 | 14.812 | 17.791 | 16.023 |

Profiling the baseline identified two hotspots. Sidebar truncation repeatedly converted character offsets. It now slices printable ASCII directly and uses whole-character slices for Unicode. The parser spent most of its unique-path workload searching Neovim buffer names for missing files. It now indexes exact loaded file paths once per batch. Availability checks reuse that index and filesystem results within each pass. Path normalization skips component rebuilding for already-clean paths.

The first sidebar case repeatedly renders the same clean trace. The second changes all 1,000 method labels before each render. Neither measures the terminal display or editing latency. Ruby refresh takes one sample per run with zero warm-up, so its median and p95 represent the same observation. The async workload includes process startup and result handling. Small changes on unrelated workloads can reflect run-to-run variation.

## Historical optimization measurements

The previous tuning report recorded the following medians on macOS with Neovim 0.10.4. Its baseline was commit `21ea8d105e39a7e4b4ff7f6745de6fe09af4b604`. These figures describe that optimization pass. The comparison above uses a different Neovim build and code revision.

| Workload | Baseline (ms) | PR #24 (ms) | Post-fix snapshot (ms) |
| --- | ---: | ---: | ---: |
| 2 MiB mixed-log parse | 3269.725 | 73.744 | 74.117 |
| 5,000 Python frames | 324.478 | 156.113 | 169.815 |
| 1,000 unique path parse | 171.781 | 129.438 | 139.947 |
| 1,000 repeated path parse | 11.965 | 10.056 | 11.012 |
| Collector with filter off | 2.022 | 1.084 | 1.791 |
| Collector with filter on | 1.306 | 1.084 | 1.083 |
| 1,000-frame session mutation | 0.348 | 0.285 | 0.388 |
| Saved-session persistence | 14.164 | 12.009 | 12.548 |
| 1,000-row sidebar render | 6.965 | 5.551 | 5.852 |
| Ruby repeated-path resolve | 1.329 | 1.009 | 0.985 |
| Ruby refresh | 120.456 | 111.022 | 120.689 |
| Markdown export, repeated text fixture | | 2.954 | 2.865 |
| Markdown export, multi-method source | | | 11.018 |
| Session frame reorder action, 200 frames | | 0.698 | 0.687 |

The optimization pass added a fast candidate-line check, deferred filesystem resolution until the parser had retained its frames, and tightened Ruby resolver caching. The active code resolves only unresolved paths during routine collection and forces a fresh resolution on explicit refresh. [Parser golden fixtures](../tests/parser_equivalence_spec.lua), [path tests](../tests/path_spec.lua), and [Ruby resolver tests](../tests/ruby_resolver_spec.lua) check the corresponding behavior.

For older Linux measurements, see the [benchmark baseline](../bench/baseline.md) and [benchmark report](../bench/report.md).
