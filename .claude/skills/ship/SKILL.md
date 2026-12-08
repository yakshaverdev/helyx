---
name: ship
description: Simplify, run one focused review pass, verify with precommit, and commit.
---

# Ship

Keep shipping fast and high-signal. No multi-round paranoia loops, no per-ticket review transcript files.

## 1. Review once

Review the working tree diff (`git diff`) for:
- **Correctness & concurrency:** real bugs, race conditions, resource leaks, broken error paths.
- **Design & simplicity:** essential vs. accidental complexity — prefer deleting or collapsing code over adding defensive layers.
- **Spec & boundaries:** real external boundaries (network input, tool arguments, OS processes) are validated; internal code trusts its callers and lets bugs crash.

Fix real defects found. Do not add handlers or tests for constructed in-VM adversaries (broken exception modules, 1,025-digit integers, microsecond local-user races).

## 2. Verify

Run `.claude/skills/ship/precommit.sh` (or `mix precommit` + Rust checks in `clients/rust/`). Everything must compile with `--warnings-as-errors`, format cleanly, and pass tests.

## 3. Commit

Conventional commit: `type(scope): message`. No attribution trailers.
