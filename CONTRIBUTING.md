# Contributing to unwind.nvim

Thank you for your interest in contributing to `unwind.nvim`!

The [contributor guide](doc/breakdown.md) walks through running a clean checkout, finding the owning modules, and testing changes to commands, session state, and responsiveness.

## Test platform policy

GitHub Actions runs the full suite on Linux only, in `debian:trixie-slim` with the upstream binary from the latest stable Neovim release. The test job installs only Git, Python, curl, and CA certificates, with APT recommendations disabled. Advisory Lua lint runs separately in Alpine.

macOS testing is local only. Use the latest stable Neovim release for local testing. The minimum supported version is 0.12.7. Keep the GitHub Actions test job Linux-only and use a slim glibc-based image with the minimum dependencies needed to run the suite.

## Development Setup

1. Clone the repository:
   ```bash
   git clone https://github.com/rkh-leung/unwind.nvim.git
   cd unwind.nvim
   ```

2. Run the test suite from the checkout with Git, the latest stable Neovim, and Python 3.10 or later available as `python3`.
   ```bash
   ./scripts/test.sh
   ```

   The optional Windows runner uses PowerShell.
   ```powershell
   .\scripts\test.ps1
   ```

3. Run benchmarks:
   ```bash
   ./scripts/benchmark.sh
   ```

   Pass `core` or `features` to run one suite. The feature suite measures source-save previews and trace sync separately. See the [performance report](doc/performance-report.md) for the fixtures and timing boundaries.

## Pull Request Guidelines

- Ensure tests pass with `./scripts/test.sh`.
- Run `stylua --check lua plugin tests bench scripts` locally from the repository root.
- Run `luacheck lua/ tests/ plugin/ bench/ scripts/ --std max+busted --globals vim --no-color`. CI runs the same lint command as an advisory check.
- Document any new configuration options or user-facing commands.
