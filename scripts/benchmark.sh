#!/usr/bin/env bash
set -euo pipefail

# Run the benchmark suites in separate, isolated Neovim processes.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

case "${1:-all}" in
  all) SUITES=(benchmark features) ;;
  core) SUITES=(benchmark) ;;
  features) SUITES=(features) ;;
  *) echo "Usage: $0 [all|core|features]" >&2; exit 2 ;;
esac
if [[ $# -gt 1 ]]; then
  echo "Usage: $0 [all|core|features]" >&2
  exit 2
fi

TEMP_ISOLATED_DIR="$(mktemp -d -t unwind_bench_XXXXXX)"
cleanup() {
  rm -rf "${TEMP_ISOLATED_DIR}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

cd "${REPO_ROOT}"

revision="$(git -c core.fsmonitor=false describe --always --dirty 2>/dev/null || printf unknown)"
printf 'Revision %s · %s\n' "${revision}" "$(uname -sm)"

for suite in "${SUITES[@]}"; do
  (
    root="${TEMP_ISOLATED_DIR}/${suite}"
    export TMPDIR="${root}/tmp"
    export XDG_STATE_HOME="${root}/state"
    export XDG_DATA_HOME="${root}/data"
    export XDG_CONFIG_HOME="${root}/config"
    export XDG_CACHE_HOME="${root}/cache"
    export NVIM_LOG_FILE="${root}/nvim.log"
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY
    unset GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
    mkdir -p "${TMPDIR}" "${XDG_STATE_HOME}" "${XDG_DATA_HOME}" "${XDG_CONFIG_HOME}" "${XDG_CACHE_HOME}"

    echo "Unwind headless benchmark · ${suite}"
    nvim --headless -u NONE -i NONE -n -c "set rtp+=." \
      -c "lua local ok, err = xpcall(function() dofile('bench/${suite}.lua') end, debug.traceback); if not ok then print(err); vim.cmd('cquit 1') end" \
      -c "qa!"
    echo
  )
done
