# Architectural Reset: Unified SQLite Store, Device Nodes + Linked Servers, and Harness Control Plane

Status: accepted on 2026-12-08. Supersedes parts of ADR 0001, ADR 0002 (#651), ADR 0008, ADR 0010, and ADR 0012.

## Context

Helyx is a BEAM-native substrate for malleable software: stateful products with an embedded agent that can modify their own domain data, automations, and native GPUI/SwiftUI surfaces (coding control planes like T3 Code, personal gateways like OpenClaw, and domain apps).

An audit of the codebase identified three major sources of accidental complexity that worked against that thesis:

1. **Split-brain persistence:** Core maintained a hand-rolled JSONL chain DB + Perl `flock` daemon while Hub maintained a SQLite DB with ~1,500 LOC of mirror/drift-repair code (`Hub.RecordFeed`) solely to synchronize them.
2. **Split-session Remote Hands (`Hands.Term`):** Serializing a live `Session.Server` ↔ `ProviderProcess` stream across a WAN added 3,192 LOC of unused serialization in Core and dual-clock lease machinery, whereas real workloads split cleanly into remote device tools (`node.invoke`) and remote full workspaces (linked Helyx servers).
3. **Forced harness tool-parity (ADR 0002 #651):** Disabling Claude Code and Codex native tools only to re-inject Helyx tools via fake stdio MCP servers leaked harness state machines into Core and caused chronic flag/version fragility.

## Decisions

### 1. Unified SQLite Storage (WAL mode)
One SQLite store (WAL mode, behind a thin `Helyx.Store` boundary) is the single source of truth for sessions, transcript messages/events, Hub records/projects/schedules/webhooks, and product domain tables. JSONL/Markdown export is a simple CLI/export function, not the live database.

**Current status:** Both Core (`Helyx.Store`, `helyx.db`, `PRAGMA user_version = 2`) and Hub (`Helyx.Hub.Store.SQLite`, `hub.db`, `PRAGMA user_version = 7`) run directly on SQLite WAL with zero JSONL session files, zero Perl-`flock` persistence daemon, and no `Helyx.Hub.Store` behaviour indirection. They currently remain two separate SQLite files with separate migration owners; because both stores claim SQLite's single `PRAGMA user_version` slot, they cannot share one SQLite file until migration ownership is unified.

### 2. Device Nodes (`node.invoke`) + Linked Helyx Servers
Drop split-session `Hands.Term` serialization.
- **Companion devices (OpenClaw pattern):** Paired devices expose remote tools over the wire via `node.invoke`; to Core they are normal `Helyx.Tool` calls while the session and LLM stay on the server.
- **Remote workspaces (T3 Code pattern):** Remote dev boxes/containers run a linked Helyx server co-located with their repos, worktrees, and providers; cross-machine delegation forwards session operations over the wire.

### 3. Direct API Tool Loop vs. Harness Control-Plane Adapters
- **Direct LLM API providers** (OpenAI, Anthropic HTTP, etc.) use `Helyx.Provider.Loop` and `Helyx.Tool` for malleable product agents and domain tools.
- **External CLI harnesses** (Claude Code, Codex, and future ACP adapters) run their own native tools and compaction; Helyx wraps them as thin control-plane adapters (unified sessions, approvals, UI blocks, worktrees, checkpoints). Optional Helyx tools are exposed alongside native tools via standard MCP, never by fighting CLI flags to cripple the harness.

### 4. Native Clients Share One Lean Rust Core
Desktop (GPUI) and iOS (SwiftUI) share `clients/rust/core` + `net` + `ffi`. Shared UI state (`composer`, `ask`, `controls`) lives in `core`; `core`/`net` use `u64` sequence numbers, `serde_json::Value`, and async WebSockets without server-distrust boilerplate.
