# `helyx_cli`

Standalone, zero-dependency CLI for creating, running, and controlling Helyx products (`helyx new`, `helyx dev`, `helyx status`, `helyx reload`, `helyx safe-mode`, `helyx guide`, `helyx ops`, `helyx op`, `helyx mcp`) independently of Helyx Code.

## Install

### Homebrew (macOS & Linux — zero Elixir/Erlang prerequisite)

```bash
brew install yakshaverdev/tap/helyx
```

### Shell installer (macOS & Linux, SHA256-verified)

```bash
curl -fsSL https://raw.githubusercontent.com/yakshaverdev/helyx/master/install.sh | sh
```

### Build from source (escript or Burrito single-file binary)

Escript (requires local Elixir 1.20.5 / OTP 28, zero dependencies fetched in `MIX_ENV=prod`):

```bash
cd cli
MIX_ENV=prod mix escript.build
MIX_ENV=prod mix escript.install --force
```

Self-contained Burrito binary (requires `zig` 0.15.2 and `xz`; bundles OTP 28 ERTS):

```bash
cd cli
HELYX_BURRITO=1 MIX_ENV=prod mix deps.get --check-locked
HELYX_BURRITO=1 MIX_ENV=prod BURRITO_TARGET=macos_arm64 mix release helyx --overwrite
# Output: cli/burrito_out/helyx_macos_arm64
```

Valid `BURRITO_TARGET` values: `macos_arm64`, `macos_x86_64`, `linux_x86_64`, `linux_arm64`.

*(Note: on Linux, Burrito extracts its musl loader into `/tmp/libc-musl-<hash>.so`; on untrusted multi-user shared Linux hosts, prefer building the escript from source.)*

## Scaffold and run a product

```bash
helyx new fieldnotes
cd fieldnotes
helyx dev
```

`helyx dev` downloads/caches the matching prebuilt Helyx server runtime (`~/.helyx/runtime/<tag>/<triple>/` — OTP, Elixir, Hex/Rebar, precompiled framework apps, and `esbuild`), compiles and starts the product server with no local Elixir/Erlang/C compiler prerequisite, downloads/caches the matching prebuilt bare Helyx Desktop shell (`~/.helyx/desktop/<tag>/`), opens your app's cross-platform `Helyx.UI` screen (`lib/fieldnotes/screens/home.ex`), and hot-reloads Elixir (`lib/`) changes on save. If you add extra Hex dependencies to `mix.exs`, restarting `helyx dev` switches to Mix using your local `mix` or the bundled runtime's `mix` (Mix mode compiles `helyx_watchdog` and any native NIFs, so a local C compiler such as `cc` / Xcode Command Line Tools is required when using custom dependencies). Pass `--public` to pair Helyx Mobile over QR, `--custom-ui` to `helyx new` to also generate optional `clients/desktop/` TSX and `clients/mobile/` RN templates, or `--no-desktop` for server-only mode.

Generated products include `.tool-versions` (`erlang 28.5.0.6` / `elixir 1.20.5-otp-28`) and pull `:helyx` / `:helyx_plugins` from `yakshaverdev/helyx` on GitHub (`--helyx-ref <ref>` pins a tag or commit SHA, or `--helyx-path <dir>` uses a local checkout).

## Inspect, reload, and invoke product ops

From the product checkout (or with `--product <name>` / `--data-dir <dir>`):

```bash
helyx status --json
helyx reload --json
helyx safe-mode enter
helyx safe-mode exit
helyx guide extend
helyx ops --json
helyx op items.list '{}'
```

## Connect via MCP (Claude Code, Codex, Cursor, Claude Desktop)

`helyx mcp` runs a thin **2-tool progressive stdio MCP server** (`helyx_discover` + `helyx_run`) that can scaffold new products (`action: "new"`), inspect/reload running products, read guides, and discover + invoke any running product's live `wire_extensions` ops:

```bash
# Claude Code (user scope so it works in any directory)
claude mcp add -s user helyx -- helyx mcp

# Codex
codex mcp add helyx -- helyx mcp
```
