# Helyx

```
 ! Highly experimental, use at your own risk !
```

**A BEAM-native substrate for malleable software.**

Helyx is an Elixir framework for building agent-native, stateful products. A product adds Helyx as a dependency, selects plugins, and adds its own domain code. Users can talk to a product and change how it works.

## Shape

Helyx has four kinds of components.

| Component | Elixir form | Role |
|---|---|---|
| Core | `Helyx.Core` | Registers, resolves, and supervises plugins. |
| Interface | `Helyx.<Interface>` | Defines a public API and the callbacks a plugin must implement. |
| Plugin | `<Root>.<Interface>.<Name>` | Implements an interface or adds behaviour through an extension point. Bundled plugins use the `Helyx` root, for example `Helyx.Provider.OpenAI`. External plugins use their own root, for example `Acme.Provider.Bedrock`. |
| Product | `<ProductName>` | Uses Helyx, selects plugins, and owns domain code. |

Core stays small. It contains plugin registration, OTP supervision, clean session/turn/event execution, durable storage (`Helyx.Store`, SQLite WAL in `helyx.db`), and interface dispatch.
Everything else, including providers, tools, model context, compaction, memory, and hooks, is a plugin.
The six interfaces are `Helyx.Provider`, `Helyx.Tool`, `Helyx.ModelContext`, `Helyx.Compaction`, `Helyx.Memory` (`docs/adr/0009-memory-interface.md`), and `Helyx.Hook` (`docs/adr/0013-hooks.md`, `docs/features/hooks.md`).
Bundled server modules beside Core — `Helyx.Transport.WebSocket` (`docs/adr/0008-client-server-wire.md`) and `Helyx.Hub` (identity, projects, records, schedules, webhooks; `docs/adr/0010-hub.md`) — are started in a product's supervision tree and use the public session API rather than registering as Core plugins.
A user interface, such as the TUI, is a client host: it attaches over the wire (`Helyx.Client.Wire`) and is not registered as a Core plugin.

The plugins that ship with Helyx live in one Mix project, `plugins/bundled` (app `helyx_plugins`). A product depends on it and registers the modules it wants. The project also holds bundled server/client code that is not a Core plugin, including `Helyx.Transport.WebSocket`, `Helyx.Hub`, and `Helyx.Client.Wire` (`docs/adr/0005-one-project-for-bundled-plugins.md`). The optional terminal client lives in its own Mix package, `plugins/tui` (app `helyx_tui`), so headless products do not pull in `ex_ratatui`. External plugins are separate packages under their own module root.

## Architecture

One server owns agent/session processes and durable state in `Helyx.Store` (SQLite WAL). Every client holds only a rendered copy of session state built from snapshots and the event stream over the WebSocket wire (JSON frames, protocol 17; `docs/features/wire-protocol.md`). Shipped clients include the bundled TUI (via `Helyx.Client.Wire`), the Tauri v2 desktop app (`clients/desktop`), and the mobile apps (`clients/mobile`, with SwiftUI reference in `clients/ios`), with the native apps sharing `clients/rust/core` + `net` (+ `ffi` on mobile).

```text
Clients (TUI via Helyx.Client.Wire, Tauri v2 desktop, mobile)
  ↕ the wire: WebSocket, JSON frames (protocol 17)
Server (Helyx.Transport.WebSocket, optional Helyx.Hub)
  ├── Session processes (OTP supervised)
  ├── Helyx.Store (SQLite WAL)
  ├── Plugins (provider, tools, model context, compaction, memory, hooks)
  └── Event stream (every client renders from snapshots & events)
```

## License

MIT

## Upgrade from JSONL sessions

Stop the server. Back up the sessions directory, including the Hub database.
From the repository root, run `mix helyx.import /absolute/path/to/sessions`.
The command reads version 1 files in the project and child directories. It
preserves session ids and source files. Each session is one SQLite transaction.
It skips existing ids. Check any reported errors before restarting the server.
Keep the backup until you have resumed and checked your sessions.
