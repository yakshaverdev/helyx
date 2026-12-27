# Helyx

> Experimental — APIs change without notice.

Helyx is an Elixir framework for building stateful, agent-driven desktop and mobile apps. One Elixir server owns agent sessions, tools, and SQLite state; thin Tauri desktop and Expo mobile shells connect over WebSocket. Users can extend and reload a running app from inside the app itself.

## Quickstart

Install the standalone CLI (`cli/`) and scaffold a product:

```bash
cd cli && MIX_ENV=prod mix escript.install --force
export PATH="$HOME/.mix/escripts:$PATH"

helyx new fieldnotes --helyx-path "$PWD/.."
cd fieldnotes
mix deps.get && mix test && mix run --no-halt
```

## Layout

```text
lib/helyx/         Core: plugin registry, OTP supervision, sessions, SQLite store
plugins/bundled/   Bundled plugins, Hub, WebSocket server, ProductSupervisor, priv/guides/
cli/               Standalone `helyx` CLI (`helyx new`)
apps/coding_agent/ Helyx Code (`helyx-code-cli`)
clients/rust/      Shared Rust transport tunnel (`core`, `net`, `ffi`)
clients/shared/    Shared TypeScript wire client (`wire/`) and UI helpers
clients/desktop/   Tauri v2 desktop shell
clients/mobile/    Expo / React Native mobile shell
docs/              Architecture and protocol reference
```

## Architecture

Core stays small and exposes five plugin interfaces: `Helyx.Provider`, `Helyx.Tool`, `Helyx.ModelContext`, `Helyx.Compaction`, and `Helyx.Hook`. Bundled server components (`Helyx.Transport.WebSocket`, `Helyx.Hub`, `Helyx.ProductSupervisor`) live in `plugins/bundled` (`helyx_plugins`) and run in the product's supervision tree.

```text
Clients (Tauri desktop, Expo mobile, CLI)
  ↕ WebSocket JSON frames (protocol 1)
Server (Helyx.Transport.WebSocket, Helyx.Hub, Helyx.ProductSupervisor)
  ├── Supervised sessions + Helyx.Store (SQLite WAL)
  └── Plugins (providers, tools, model context, compaction, hooks)
```

Building `helyx_plugins` and `coding_agent` requires a POSIX C compiler (`cc`, override with `CC`) for their native helpers (`helyx_watchdog`, `helyx_lock`, `helyx_serve`).

See [docs/architecture.md](docs/architecture.md) for invariants and [docs/wire-protocol.md](docs/wire-protocol.md) for the client/server wire contract.

## License

[MIT](LICENSE)
