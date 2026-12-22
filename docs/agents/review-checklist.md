# Review checklist

Core invariants worth checking on real changes. Focus on real bugs, races, resource leaks, and accidental complexity — not constructed in-VM adversaries.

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
- Test observable behavior and real external boundaries, not private GenServer state (`:sys.get_state`), exact log/ANSI/error wording, or constructed in-VM adversaries.
- Delete superseded or redundant tests when simplifying code.
- Keep default tests fast and deterministic; tag external-toolchain tests `@tag :integration` (runs on PR CI) and multi-second timer/soak tests `@tag :slow` (runs nightly).
