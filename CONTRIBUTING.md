# Contributing to unwind.nvim

Thank you for your interest in contributing to `unwind.nvim`!

The [contributor guide](doc/breakdown.md) walks through running a clean checkout, finding the owning modules, and testing changes to commands, session state, and responsiveness.

## Development Setup

1. Clone the repository:
   ```bash
   git clone https://github.com/rkh-leung/unwind.nvim.git
   cd unwind.nvim
   ```

2. Run the test suite from the checkout with Git and Neovim on your `PATH`:
   ```bash
   ./scripts/test.sh
   ```

   On Windows PowerShell, run:
   ```powershell
   .\scripts\test.ps1
   ```

   CI uses the latest upstream stable release of Neovim on Linux only. Run the same script with stable Neovim on your `PATH` for local macOS and Windows checks.

3. Run benchmarks:
   ```bash
   ./scripts/benchmark.sh
   ```

   Pass `core` or `features` to run one suite. The feature suite measures source-save previews and trace sync separately. See the [performance report](doc/performance-report.md) for the fixtures and timing boundaries.

## Pull Request Guidelines

- Ensure tests pass with `./scripts/test.sh`.
- Run `stylua --check lua plugin tests bench` and `luacheck lua/ tests/ plugin/ bench/ --std max+busted --globals vim --no-color` from the repository root.
- Document any new configuration options or user-facing commands.
