#!/usr/bin/env bash
# Local scoped precommit wrapper for `/ship`.
# Runs scoped `mix precommit` (which acquires `~/.helyx-precommit.lock`) and,
# when `clients/rust/` changed (or `--all` is passed), runs the Rust workspace
# fmt/clippy/test checks. Full multi-project matrix + Dialyzer runs in GitHub
# Actions CI (~2m40s total across all 7 required jobs) or via `mix precommit.full`.
set -uo pipefail

umask 022

root=$(git rev-parse --show-toplevel) || exit 1
cd "$root" || exit 1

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
    if printf '%s\n' "$changed" | grep -q '^clients/rust/'; then
      run_rust=1
    fi
  else
    run_rust=1
  fi
fi

if [ "$run_rust" -eq 1 ] && [ -f clients/rust/Cargo.toml ]; then
  for step in "fmt --check" "clippy --locked --workspace --all-targets -- -D warnings" "test --locked --workspace"; do
    echo "==> precommit clients/rust: cargo $step"
    # shellcheck disable=SC2086 # the step is a list of words
    (cd clients/rust && run_cmd cargo $step) || failed+=("clients/rust: cargo $step")
  done
fi

if [ ${#failed[@]} -gt 0 ]; then
  printf 'precommit failed: %s\n' "$(IFS=';'; echo "${failed[*]}")"
  exit 1
fi
