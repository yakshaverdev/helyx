---
name: ship
description: Simplify, run one focused review pass, verify with scoped precommit, and commit.
---

# Ship

Keep shipping fast and high-signal. No multi-round paranoia loops, no per-ticket review transcript files.

## 1. Review once

Review the working tree diff (`git diff`) for:
- **Correctness & concurrency:** real bugs, race conditions, resource leaks, broken error paths.
- **Design & simplicity:** essential vs. accidental complexity — prefer deleting or collapsing code over adding defensive layers.
- **Spec & boundaries:** real external boundaries (network input, tool arguments, OS processes) are validated; internal code trusts its callers and lets bugs crash.
- **Test restraint:** every new test must name a regression no existing test catches; delete superseded/redundant tests. Do not add handlers or tests for constructed in-VM adversaries (broken exception modules, 400k-digit bignums, wrong struct types from providers, microsecond local-user races).

## 2. Verify

Run `.claude/skills/ship/precommit.sh` (runs scoped `mix precommit` + Rust checks only if `clients/rust/` changed). Do not run `mix precommit.full` or local Dialyzer unless explicitly asked — GitHub Actions CI runs all 7 required jobs in ~2m40s.

## 3. Commit

Conventional commit: `type(scope): message`. No attribution trailers.
