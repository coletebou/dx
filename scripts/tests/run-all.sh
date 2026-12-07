#!/usr/bin/env bash
# run-all.sh: every test suite in the repo, in parallel through a job pool, then a summary.
# A failing suite prints its failing checks and the end of its output. Exit 1 if any failed.
#
#   bash scripts/tests/run-all.sh [PATTERN...]     (only suites whose path contains a PATTERN)
#   RUN_ALL_JOBS=N                                 how many at once (default: CPU count, max 6; 1 is serial)
#
# Every suite sandboxes its own temp dir (and tmux suites put their sockets inside it via
# lib/tmux-sandbox.sh), so suites share nothing. Slowest start first so wall time approaches
# the slowest suite instead of the sum of all of them.
# mcp-agent-safety's suite needs Node 21 or newer; with an older node it is skipped, said so.
# With RUN_ALL_LOG_DIR set, each failing suite's whole output is also saved there (CI keeps it).
# Bash 3.2 compatible (macOS /bin/bash).
set -uo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd -P)"
cd "$root" || exit 1

if [[ "${1:-}" == --job ]]; then
  dir="$2" name="$3"
  slug="$(printf '%s' "$name" | tr '/ ' '__')"
  start=$SECONDS
  out="$dir/$slug.out"
  case "$name" in
    plugins/review/skills/mcp-agent-safety)
      major="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
      if (( major >= 21 )); then
        # The glob, quoted: node --test given a directory runs it as a module on Node 21+.
        sh -c "cd '$name' && node --test 'test/*.test.mjs'" >"$out" 2>&1 </dev/null
        rc=$?
      else
        printf '%-48s skip  (needs Node 21+, found %s)\n' "$name" "$(node --version 2>/dev/null || echo none)"
        printf 'skip\n' > "$dir/$slug.rc"
        exit 0
      fi ;;
    *.py) python3 "$name" >"$out" 2>&1 </dev/null; rc=$? ;;
    *)    bash "$name" >"$out" 2>&1 </dev/null; rc=$? ;;
  esac
  secs=$((SECONDS - start))
  printf '%s\n' "$rc" > "$dir/$slug.rc"
  if [[ "$rc" -eq 0 ]]; then
    printf '%-48s ok    %3ss\n' "$name" "$secs"
  else
    printf '%-48s FAIL  %3ss\n' "$name" "$secs"
    if [[ -n "${RUN_ALL_LOG_DIR:-}" ]] && mkdir -p "$RUN_ALL_LOG_DIR"; then
      cp "$out" "$RUN_ALL_LOG_DIR/$slug.log"
    fi
  fi
  exit 0
fi

selected() {
  local p
  (( $# > 1 )) || return 0
  for p in "${@:2}"; do [[ "$1" == *"$p"* ]] && return 0; done
  return 1
}

# Slowest first (measured on ubuntu-latest CI, 2026-11-25) so long suites start immediately;
# any other discovered suites follow in glob order.
slow_first=(
  scripts/tests/cc-handoff.test.sh
  scripts/tests/pw.test.sh
  scripts/tests/autoreview.test.sh
  scripts/tests/claude-worktree-hook.test.sh
  scripts/tests/dotsync-runtime.test.py
  scripts/tests/codesync.test.sh
  scripts/tests/install.test.sh
  scripts/tests/api-error-recovery.test.py
  scripts/tests/dotsync.test.sh
  scripts/tests/context-advisor.test.py
  scripts/tests/dotsync-commit-message.test.py
  plugins/review/skills/mcp-agent-safety
  scripts/tests/autoreview-pair.test.sh
  scripts/tests/bootstrap.test.sh
  scripts/tests/pre-push-memory.test.py
  scripts/tests/fable-second-opinion.test.sh
  scripts/tests/reflections.test.py
  scripts/tests/session-reflector.test.py
)

all_discovered=(base/claude/statusline.test.sh scripts/tests/*.test.sh scripts/tests/*.test.py plugins/review/skills/mcp-agent-safety)

# Order selected suites: slow_first entries that exist, then the rest without duplicates.
suites=()
seen="|"
add_suite() {
  local s="$1"
  [[ -e "$s" ]] || return 0
  [[ "$seen" == *"|$s|"* ]] && return 0
  selected "$s" "${filter_args[@]+"${filter_args[@]}"}" || return 0
  seen="${seen}${s}|"
  suites+=("$s")
}
filter_args=("$@")
for s in "${slow_first[@]}"; do add_suite "$s"; done
for s in "${all_discovered[@]}"; do add_suite "$s"; done

if (( ${#suites[@]} == 0 )); then
  printf '\n0 passed, 0 failed\n'
  exit 0
fi

jobs="${RUN_ALL_JOBS:-}"
if ! [[ "$jobs" =~ ^[1-9][0-9]*$ ]]; then
  jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 2)"
  [[ "$jobs" =~ ^[1-9][0-9]*$ ]] || jobs=2
  [[ "$jobs" -le 6 ]] || jobs=6
fi
if (( ${#suites[@]} < jobs )); then jobs="${#suites[@]}"; fi

dir="$(mktemp -d "${TMPDIR:-/tmp}/dx-run-all-XXXXXX")" || exit 1
trap 'rm -rf "$dir"' EXIT
started=$SECONDS
printf 'run-all: %d suites, %d at a time\n' "${#suites[@]}" "$jobs"

# xargs -P is the job pool: bash 3.2 has no `wait -n`. Pass the suite name directly
# without `bash -c` so macOS BSD xargs stays well under its 255-byte -I replacement limit.
printf '%s\n' "${suites[@]}" | xargs -P "$jobs" -I{} bash "$root/scripts/tests/run-all.sh" --job "$dir" {}

passed=0 failed=0 failures=""
for name in "${suites[@]}"; do
  slug="$(printf '%s' "$name" | tr '/ ' '__')"
  rc="$(cat "$dir/$slug.rc" 2>/dev/null || echo missing)"
  out="$dir/$slug.out"
  if [[ "$rc" == skip ]]; then
    :
  elif [[ "$rc" == 0 ]]; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    failures="$failures $name"
    printf '\n──── %s (exit %s) ────\n' "$name" "$rc"
    if [[ -f "$out" ]]; then
      # Every failing check with its want/got lines (the suites'\'' formats: FAIL, not ok, unittest),
      # then the end of the output.
      grep -E -A3 '^[[:space:]]*FAIL|^not ok|^(FAIL|ERROR):' "$out" | head -n 80 | sed 's/^/  ! /'
      # Python tracebacks whole, through the exception line.
      awk '/^Traceback/ { t = 1 } t { print } t && /^[^ \t]/ && !/^Traceback/ { t = 0 }' "$out" | head -n 60 | sed 's/^/  ! /'
      tail -n 25 "$out" | sed 's/^/    /'
    fi
  fi
done

printf '\n%d passed, %d failed in %ds%s\n' "$passed" "$failed" "$((SECONDS - started))" "${failures:+:$failures}"
(( failed == 0 ))
