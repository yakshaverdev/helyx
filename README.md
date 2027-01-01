# Helyx

[![CI](https://github.com/yakshaverdev/helyx/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/yakshaverdev/helyx/actions/workflows/ci.yml?query=branch%3Amaster)
[![Release](https://img.shields.io/github/v/release/yakshaverdev/helyx)](https://github.com/yakshaverdev/helyx/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Elixir](https://img.shields.io/badge/elixir-1.20.5%20%2F%20OTP%2028-6e4a7e.svg)](.tool-versions)

> Experimental. APIs still change without notice.

Helyx is an Elixir framework for stateful, agent-driven desktop and mobile apps. One OTP server owns sessions, tools, SQLite state, and product code; thin desktop (Tauri) and mobile (Expo) shells connect over WebSocket.

- **Hot-reloaded Elixir and UI:** edit `lib/` or `clients/desktop/` and the running server compiles in a staging directory and swaps code without dropping open sessions. If product code crashes, `Helyx.ProductSupervisor` falls back to `:safe` mode so chat and recovery stay up.
- **One server, thin clients:** durable state lives in SQLite on the Elixir server. Prebuilt `Helyx.app` (macOS) and `helyx-desktop` (Linux) binaries download on demand — product repos need no Node.js or Rust toolchain.
- **Direct APIs or CLI harnesses:** plug in direct model providers (`Helyx.Provider.OpenAI`) or local agent harnesses (Claude Code, Codex) behind `Helyx.Provider`.
- **MCP out of the box:** `helyx mcp` exposes two tools (`helyx_discover`, `helyx_run`) so external coding agents can scaffold products, read live BEAM API docs, reload code, and call custom product ops.

## Quickstart

Install the `helyx` CLI (macOS and Linux; Windows via WSL2):

```bash
# Homebrew
brew install yakshaverdev/tap/helyx

# or install script
curl -fsSL https://raw.githubusercontent.com/yakshaverdev/helyx/master/install.sh | sh
```

Create and run a product (requires Elixir `1.20.5` / OTP `28` from `.tool-versions` and a POSIX `cc`):

```bash
helyx new my_app
cd my_app
helyx dev
```

`helyx dev` fetches deps on first run, boots the Elixir server, caches the matching Desktop binary in `~/.helyx/desktop/` (macOS arm64/Intel and Linux x86_64; pass `helyx dev --no-desktop` on Linux arm64), opens the app rendering `lib/my_app/screens/home.ex` (`Helyx.UI`), and reloads `lib/` (plus optional `clients/desktop/` when scaffolded with `--custom-ui`) on save. Pass `helyx dev --public` to pair Helyx Mobile over QR so the exact same `Helyx.UI` screens run natively on iOS/Android.

## Using with Claude Code / Codex

Register the MCP server once:

```bash
claude mcp add --scope user helyx -- helyx mcp
# or for Codex:
codex mcp add helyx -- helyx mcp
```

`helyx_discover` lists running products, guide topics, and custom product ops; `helyx_run` runs `new`, `products`, `status`, `guide`, `reload`, `safe_mode`, and live product `op` calls.

## What a product looks like

In `lib/my_app.ex` (alongside the generated `bare_plugins/0`), declare product plugins, OTP children, and WebSocket extensions:

```elixir
defmodule MyApp do
  # keep generated bare_plugins/0 intact
  def plugins, do: [MyApp.Tools.Notes]
  def children(%{data_dir: dir}), do: [{Helyx.DB.Server, data_dir: dir, name: MyApp.DB}]

  def wire_extensions do
    [{Helyx.UI.Extension, title: "My App", workspace: :canvas, screens: [MyApp.Screens.Home]}]
  end
end
```

`lib/my_app/screens/home.ex` declares cross-platform screens rendered natively on both Desktop and Mobile (`helyx new --custom-ui` also scaffolds optional custom Desktop TSX / Mobile RN templates):

```elixir
defmodule MyApp.Screens.Home do
  @behaviour Helyx.UI.Screen
  alias Helyx.UI

  def meta, do: %{id: "home", title: "Home", icon: "list", default: true}
  def render(_params, _ctx), do: UI.screen("My App", [UI.callout("Ready", "Edit lib/my_app/screens/home.ex")])
end
```

## Architecture

Core exposes five plugin behaviours: `Helyx.Provider`, `Helyx.Tool`, `Helyx.ModelContext`, `Helyx.Compaction`, and `Helyx.Hook`. Server components (`Helyx.Transport.WebSocket`, `Helyx.Hub`, `Helyx.ProductSupervisor`, `Helyx.Changes`, `Helyx.UI`) live in `plugins/bundled`.

```text
Clients (Helyx Desktop, Expo mobile, CLI, MCP)
  ↕ WebSocket JSON frames (protocol 1) + loopback /control
Server (Helyx.Transport.WebSocket, Helyx.Hub, Helyx.ProductSupervisor)
  ├── Supervised sessions + Helyx.Store (SQLite WAL)
  ├── Product plugins, children, wire_extensions, esbuild UI bundles
  └── Helyx.Changes (touch + changes.wait)
```

## Layout

```text
lib/helyx/         Core: plugin registry, OTP supervision, sessions, SQLite store
plugins/bundled/   Bundled plugins, Hub, WebSocket server, ProductSupervisor, priv/guides/
cli/               Standalone `helyx` CLI (`new`, `dev`, `mcp`, `status`, `reload`, `guide`, `op`)
apps/coding_agent/ Helyx Code (`helyx-code-cli`)
clients/rust/      Shared Rust transport tunnel (`core`, `net`, `ffi`)
clients/shared/    Shared TypeScript wire client (`wire/`) and UI helpers
clients/desktop/   Tauri v2 desktop shell
clients/mobile/    Expo / React Native mobile shell
docs/              Architecture and wire protocol reference
```

## Docs

| Topic | Source |
|---|---|
| Architecture & invariants | [docs/architecture.md](docs/architecture.md) |
| Wire protocol & TLS pairing | [docs/wire-protocol.md](docs/wire-protocol.md) |
| Extending products, UI screens, reload | `helyx guide <extend\|ui_screens\|reload_and_safety>` ([priv/guides/](plugins/bundled/priv/guides/)) |
| Live module `@type` / `@callback` / `@spec` | `helyx guide <Helyx.Module>` (allowlisted `Helyx.*` module, served from a running product's BEAM) |

Elixir and TypeScript examples in `priv/guides/` are compiled and type-checked in CI.

## License

[MIT](LICENSE)
