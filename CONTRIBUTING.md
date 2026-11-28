# Contributing to unwind.nvim

Thank you for your interest in contributing to `unwind.nvim`!

The [contributor guide](doc/breakdown.md) walks through running a clean checkout, finding the owning modules, and testing changes to commands, session state, and responsiveness.

## Development Setup

1. Clone the repository:
   ```bash
   git clone https://github.com/rkh-leung/unwind.nvim.git
   cd unwind.nvim
   ```

2. Run the test suite:
   ```bash
   ./scripts/test.sh
   ```

3. Run benchmarks:
   ```bash
   ./scripts/benchmark.sh
   ```

   Pass `core` or `features` to run one suite. The feature suite measures source-save previews and trace sync separately. See the [performance report](doc/performance-report.md) for the fixtures and timing boundaries.

## Pull Request Guidelines

- Ensure tests pass with `./scripts/test.sh`.
- Follow standard Neovim / Lua style conventions.
- Document any new configuration options or user-facing commands.
