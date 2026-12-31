# Architecture

## Core and plugins

`Helyx.Core` is a small OTP runtime: plugin registry, supervision, session/turn/event execution, durable SQLite storage (`Helyx.Store`, WAL mode in `helyx.db`), and interface dispatch.

Five plugin behaviours extend Core:
- `Helyx.Provider` — direct HTTP API providers (`Helyx.Provider.OpenAI`) or long-lived harness subprocesses (`Helyx.Provider.ClaudeCode`, `Helyx.Provider.Codex`)
- `Helyx.Tool` — tools callable by models (`read`, `edit`, `write`, `bash`, `find`, `grep`, `mcp`, `product`, etc.)
- `Helyx.ModelContext` — builds system prompts and transforms user text (`/skill` expansion)
- `Helyx.Compaction` — compacts long transcripts when approaching context limits
- `Helyx.Hook` — lifecycle gates (`before_tool`, `after_tool`, `before_settle`)

Events (`Helyx.Event`) are plain data, not an interface.

## Server and clients

- **One server owns state.** Sessions, transcripts, schedules, records, and secrets live on the Elixir server (`Helyx.Transport.WebSocket`, optional `Helyx.Hub`, optional `Helyx.ProductSupervisor`).
- **Clients stay thin.** Desktop (`clients/desktop`) and Mobile (`clients/mobile`) share a Rust transport tunnel (`clients/rust/core` + `net` + `ffi`) for WebSocket/TLS/pairing and a TypeScript wire client (`clients/shared/wire/`) that folds server snapshots and event streams into UI state.
- **Neutral shells.** Desktop and Mobile shells know regions (`screens`, `inspector`, `settings`, `commands`, etc.), not specific products. Products plug into regions without modifying shell code.

## Core invariants

- **OS resource ownership:** Every subprocess, process group, port, or file descriptor is owned by a BEAM process and terminated cleanly via `Helyx.Watchdog` when its owner dies.
- **Session isolation:** A tool crash, provider error, or turn failure produces an error result and ends the turn cleanly — it never crashes the session process.
- **Fail-closed tool hooks:** A raising, timing-out, or invalid `before_tool` hook denies the tool call.
- **Single-server live reload & safe mode:** `Helyx.ProductSupervisor` supervises product children separately from the bare server. `reload/1` compiles into a staging directory before touching running children, refuses `Helyx.*` namespaces, never hard-purges active sessions, and degrades to `:safe` mode on crash without dropping chat.
- **Boundary validation:** Validate wire frames, model tool arguments, subprocess output, and user config at entry; trust inner code.

## Terms

- **Bare shell / bare server:** Core + bundled plugins + transport + recovery UI, without product-owned modules. Stays up in `:safe` mode.
- **Product:** An Elixir OTP app depending on `helyx` and `helyx_plugins` that declares `plugins/0`, `children/1` (or `children/0`), and optional client `screens`.
- **Harness provider:** A CLI agent subprocess (`claude`, `codex`) managed per session; communicates custom Helyx tools back over local `/mcp`.
- **UI block:** Structured JSON payload returned alongside a tool result (diffs, approvals, cards) bounded at 64 KiB.
