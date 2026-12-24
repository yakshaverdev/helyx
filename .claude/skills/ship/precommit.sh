#!/usr/bin/env bash
# Local scoped precommit wrapper for `/ship`.
# Holds `~/.helyx-precommit.lock` across both Elixir (`mix precommit`) and
# scoped Rust checks (when `clients/rust/` or `test/fixtures/wire/` changed, or
# `--all` is passed), with process-group cleanup on termination. Full matrix +
# Dialyzer runs in GitHub Actions CI (~2m40s) or via `mix precommit.full`.
set -uo pipefail

umask 022

root=$(git rev-parse --show-toplevel) || exit 1
cd "$root" || exit 1

if [ "${HELYX_PRECOMMIT_LOCKED:-}" != "1" ] && command -v flock >/dev/null 2>&1; then
  flock -n "$HOME/.helyx-precommit.lock" true || echo "precommit: waiting for machine lock"
  trap '[ -z "${!:-}" ] || kill -KILL -- "-$!" "$!" 2>/dev/null; exit 143' TERM INT HUP
  setsid flock "$HOME/.helyx-precommit.lock" \
    env HELYX_PRECOMMIT_LOCKED=1 --default-signal=INT,QUIT \
    bash "$0" "$@" &
  wait "$!"
  exit $?
fi

mise=$(command -v mise || echo "$HOME/.local/bin/mise")
run_cmd() {
  if [ -x "$mise" ]; then
    "$mise" exec -- "$@"
  else
    "$@"
  fi
}

failed=()

run_cmd mix precommit "$@" || failed+=("mix precommit")

run_rust=0
for arg in "$@"; do
  [ "$arg" = "--all" ] && run_rust=1
done

if [ "$run_rust" -eq 0 ]; then
  if base=$(git merge-base origin/master HEAD 2>/dev/null || git merge-base master HEAD 2>/dev/null); then
    changed=$({ git diff --name-only --no-renames "$base" && git ls-files --others --exclude-standard; } 2>/dev/null)
    if printf '%s\n' "$changed" | grep -Eq '^(clients/rust/|test/fixtures/wire/)'; then
      run_rust=1
    fi
  else
    run_rust=1
  fi
fi

if [ "$run_rust" -eq 1 ] && [ -f clients/rust/Cargo.toml ]; then
  # `dejatest`, when it is installed, skips a test run that already passed on
  # this exact tree (`.dejatest.toml`).
  cached=""
  command -v dejatest >/dev/null 2>&1 && cached="dejatest -- "
  for step in "cargo fmt --check" "cargo clippy --locked --workspace --all-targets -- -D warnings" "${cached}cargo test --locked --workspace"; do
    echo "==> precommit clients/rust: $step"
    # shellcheck disable=SC2086 # the step is a list of words
    (cd clients/rust && run_cmd $step) || failed+=("clients/rust: $step")
  done
fi

if [ ${#failed[@]} -gt 0 ]; then
  printf 'precommit failed: %s\n' "$(IFS=';'; echo "${failed[*]}")"
  exit 1
fi
