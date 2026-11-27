# unwind.nvim performance measurements

## Reproduce a run

From the repository root, run:

```sh
./scripts/benchmark.sh
```

The runner starts headless Neovim with temporary XDG directories. [The benchmark harness](../bench/benchmark.lua) builds synthetic traces and source fixtures. It reports wall-clock median and p95 in milliseconds using `vim.uv.hrtime()`. See the harness for each workload's iteration and warm-up counts.

When comparing revisions, run them on the same machine with the same Neovim build, Ruby environment, Tree-sitter parsers, and harness. Check that both runs completed. Use `./scripts/test.sh` separately to verify behavior.

## Before and after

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
