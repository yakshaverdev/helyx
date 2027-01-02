# Architecture

## Core and plugins

`Helyx.Core` is a small OTP runtime: plugin registry, supervision, session/turn/event execution, durable SQLite storage (`Helyx.Store`, WAL mode in `helyx.db`), and interface dispatch.

Five plugin behaviours extend Core:
- `Helyx.Provider` — direct HTTP API providers (`Helyx.Provider.OpenAI`) or long-lived harness subprocesses (`Helyx.Provider.ClaudeCode`, `Helyx.Provider.Codex`)
- `Helyx.Tool` — tools callable by models (`read`, `edit`, `write`, `bash`, `find`, `grep`, `mcp`, `product`, etc.)
- `Helyx.ModelContext` — builds `Helyx.Context` (`system` blocks ordered most static first, `ephemeral` per-turn reminders) and transforms user text (`/skill` expansion)
- `Helyx.Compaction` — compacts long transcripts when approaching context limits
- `Helyx.Hook` — lifecycle gates (`before_tool`, `after_tool`, `before_settle`)

Events (`Helyx.Event`) are plain data, not an interface.

## Server and clients

- **One server owns state.** Sessions, transcripts, schedules, records, and secrets live on the Elixir server (`Helyx.Transport.WebSocket`, optional `Helyx.Hub`, optional `Helyx.ProductSupervisor`).
- **Clients stay thin.** Desktop (`clients/desktop`) and Mobile (`clients/mobile`) share a Rust transport tunnel (`clients/rust/core` + `net` + `ffi`), a TypeScript wire client (`clients/shared/wire/`), and shared `Helyx.UI` schema/controllers (`clients/shared/ui/`).
- **Neutral shells.** Desktop and Mobile shells render declarative `Helyx.UI` screens from any connected server and also support optional product region plugins (`screens`, `inspector`, `settings`, `commands`).

## Core invariants

- **OS resource ownership:** Every subprocess, process group, port, or file descriptor is owned by a BEAM process and terminated cleanly via `Helyx.Watchdog` when its owner dies.
- **Session isolation:** A tool crash, provider error, or turn failure produces an error result and ends the turn cleanly — it never crashes the session process.
- **Fail-closed tool hooks:** A raising, timing-out, or invalid `before_tool` hook denies the tool call.
- **Single-server live reload & safe mode:** `Helyx.ProductSupervisor` supervises product children separately from the bare server. `reload/1` compiles into a staging directory before touching running children, refuses `Helyx.*` namespaces, never hard-purges active sessions, and degrades to `:safe` mode on crash without dropping chat.
- **Boundary validation:** Validate wire frames, model tool arguments, subprocess output, and user config at entry; trust inner code.
- **Prompt-cache prefix stability:** `Helyx.Context` separates ordered `system` blocks (workspace-static first, session-specific last) from per-turn `ephemeral` reminders emitted after the conversation tail. `ToolRegistry` keeps fixed and direct tools ahead of appended activated tools; prefer `codemode` when an app exposes many dynamic tools so the tool schema prefix stays constant.
- **Linear session history & copy-on-fork:** Each session in `Helyx.Store` owns a strictly linear, monotonic `(session_id, seq)` log (preserving simple wire replay, ack back-pressure, client folds, and compaction). Branching uses copy-on-fork (`Helyx.Sessions.fork/3` / wire `fork`) to create a new session referencing `parent: %{kind: :fork, id: source_session_id, at: message_id}` with copied prefix entries up to `at` (or latest). Provider-scoped harness entries (`"resume_id"`, `"compaction"`) are stripped on fork so forked sessions start fresh CLI harness processes and replay the forked history without reusing or mutating the parent's harness session on disk.
- **Durable tool execution IDs:** Every Helyx-executed tool call receives a unique `execution_id` (`"#{message_id}:#{position}"` for message-backed calls, `"x:#{id}"` for unmapped harness `/mcp` calls, and `"#{parent_execution_id}/#{nested_id}"` for nested calls) while preserving the provider's `call_id` (forked sessions inherit copied prefix execution IDs). For persisted sessions, the identity is written to `Helyx.Store` before the tool or approval hook starts (via the persisted assistant message or a `"tool_execution"` entry, failing closed if store persistence has failed; SQLite WAL uses `synchronous = NORMAL`), carried across tool context, hooks, `"hook"` audit entries, `:ask` (with `parent_execution_id` for nested asks), `:tool_execution_update`, `:tool_execution_end`, and `Transcript.repair/2` (which preserves bound `"x:..."` IDs across resume/fork and backfills older transcripts). Explicit in-memory sessions populate `execution_id` in-process without durability across restarts. Each distinct attempt receives its own `execution_id`; deliberate retries across turns or products that group multiple attempts under one workflow carry a product-level operation ID.

## Terms

- **Bare shell / bare server:** Core + bundled plugins + transport + recovery UI, without product-owned modules. Stays up in `:safe` mode.
- **Product:** An Elixir OTP app depending on `helyx` and `helyx_plugins` that declares `plugins/0`, `children/1` (or `children/0`), and optional client `screens`.
- **Harness provider:** A CLI agent subprocess (`claude`, `codex`) managed per session; communicates custom Helyx tools back over local `/mcp`.
- **UI block:** Structured JSON payload returned alongside a tool result (diffs, approvals, cards) bounded at 64 KiB.
