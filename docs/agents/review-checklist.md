# Review checklist

Core invariants worth checking on real changes. Focus on real bugs, races, resource leaks, and accidental complexity — not constructed adversaries or synthetic worst-case inputs.

## Threat model, scale & blocking bar
- **Zero shipped users, zero backwards-compat tax:** flag legacy migrations, version shims, and fallback branches for deletion rather than preserving them.
- **Single-owner personal/workspace server (+ paired devices):** normal scale is tens to a few thousand sessions — not hostile multi-tenant public cloud infrastructure. Do **not** invent 100k-row skewed benchmarks, 1-byte-per-packet TCP trickle fuzzers, `0444` WAL permission races, or crafted corrupt foreign SQLite views.
- **Simplicity & deletion first:** if a diff grows net `lib/` LOC or adds a new layer, state machine, or boundary workaround, challenge it first and look for what can be deleted.
- **Blocking bar (P1/P2):** block only on real bugs — data loss/corruption, crashes, OS process/FD leaks, broken build/clean/packaging, wire contract mismatches, real auth/secret/path-traversal holes, or real normal-use concurrency bugs. Do **not** block on micro-optimizations, synthetic worst-case inputs, or speculative future callers; when a fix adds more complexity than a rare edge case is worth, recommend accepting it as-is.
- **Question stale ADRs and docs:** if a change cleanly diverges from an old ADR or feature doc, flag the doc/ADR as stale instead of bending the code back to match it.

## Design & simplicity
- Keep essential complexity; cut accidental complexity. Prefer collapsing modules and deleting dead code over adding layers.
- Validate at real external boundaries (network frames, tool arguments from models, OS subprocesses, untrusted paths). Inner Elixir/Rust code trusts its callers ("let it crash").
- Never split a module purely for line count; split only when a module owns distinct state or decisions.

## Concurrency & resources
- Every OS resource (subprocess, process group, port, file descriptor) must die when its BEAM owner dies.
- A `receive` loop with a deadline checks the deadline before each `receive` so a chatty sender cannot starve `after`.
- A `Task` that shutdown must end promptly does not trap exits without an explicit grace bound.
- Cleanups act on the pid/handle they started, never by re-looking up a reused name or OS id.

## Sessions & events
- A turn failure never crashes the session process; the session remains usable for the next prompt.
- Every `message_start` gets a `message_end`, and every turn ends with one `turn_end` with its outcome.
- Sequence numbers increase monotonically with no gaps within a session instance.
- A tool Task that crashes still produces an error tool result so the turn can settle cleanly.

## Security & secrets
- Remote listeners require authentication and reject unauthorized browser `Origin` headers.
- Do not log raw secrets/tokens or echo them into client error text.

## Tests
- Each new test must name a concrete regression that no existing test catches (this overrides any global "test every property" rule).
- Fold small config/edge checks into existing scenario tests or table-driven loops instead of booting fresh apps, SQLite stores, or helper GenServers per assertion.
- Test observable behavior and real external boundaries, not private GenServer state (`:sys.get_state`), exact log/ANSI/error wording, tautological assertions against production constants, or constructed in-VM adversaries.
- Delete superseded, redundant, or tautological tests when simplifying code — and prune orphaned test helpers, fake error modes, and fixtures that lose their last caller.
- Safe-compaction guardrails: when folding tests, check for vacuous loops (`for`/`zip` that silently pass on empty/short lists), shared-state/resource bleed between sub-cases, and silently dropped boundary cases.
- Failure localizability & anti-golfing: include a case label in table/loop assertions (`assert ..., label`), and never shrink LOC by cramming unrelated assertions onto unreadable lines.
- Keep default tests fast and deterministic; tag external-toolchain tests `@tag :integration` (runs on PR CI) and multi-second timer/soak tests `@tag :slow` (runs nightly).
